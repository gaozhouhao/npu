"""Cross-check the router's packed task headers against graph dependencies."""
import json
from pathlib import Path
import tempfile
import unittest

from check_graph_compiler import fixture
from flexcross_tasks import plan_tasks
from graph_compiler import plan_graph, write_package
from target import encode


class FlexCrossTaskTests(unittest.TestCase):
    def setUp(self):
        graph, cfg, _, _ = fixture()
        self.plan = plan_graph(graph, cfg)
        self.raw = b''.join(encode(d) for d in self.plan['commands'])

    def test_sidecar_is_opt_in_and_preserves_descriptors(self):
        with tempfile.TemporaryDirectory() as tmp:
            sidecar = Path(tmp) / 'flexcross_tasks.json'
            write_package(tmp, self.plan)
            self.assertFalse(sidecar.exists())
            self.plan['target']['flexcross_p4'] = True
            write_package(tmp, self.plan)
            self.assertEqual(json.loads(sidecar.read_text()), plan_tasks(self.plan, self.raw))
            self.assertEqual(self.raw, b''.join(encode(d) for d in self.plan['commands']))

    def test_serial_barriers_and_residual_dependencies(self):
        sidecar = plan_tasks(self.plan, self.raw)
        tasks = json.loads(json.dumps(sidecar))['tasks']
        self.assertEqual(sidecar['max_active'], 1)
        self.assertEqual([t['header'] for t in tasks],
                         [0x050000, 0x450001, 0x4a0002, 0x450003,
                          0x450004, 0x4f0005, 0x4a0006, 0x450007])
        for i, task in enumerate(tasks):
            self.assertEqual(task['task_id'], i)
            self.assertEqual(task['descriptor_addr'], self.plan['descriptor_base'] + 64*i)
            self.assertEqual(task['wait_for'], i-1 if i else None)
        self.assertEqual(tasks[0]['producers'], [])
        self.assertEqual(tasks[4]['producers'], [2])  # skip waits for 3, reads 2
        self.assertEqual(tasks[5]['producers'], [3, 4])

    def test_buffered_fused_conv_routes_output_to_pool(self):
        # A single 1x1 Conv on a 2x2 image with fused 2x2 pooling.
        cmd = dict(opcode=2, flags=130, m=4, n=4, k=4, a=0, b=32, c=64, param=96,
                   words10_12=[0x20002, 0x1010004, 0x101],
                   conv_buf=dict(mode=1, data_banks=1, weight_outer=False,
                                 output_tile_h=2, oc_tile=4))
        graph = dict(input=dict(name='x'), nodes=[dict(op='Conv', inputs=['x'], output='y')])
        regions = dict(x=dict(address=0, logical_bytes=16), y=dict(address=64, logical_bytes=4))
        plan = dict(descriptor_base=2**32, descriptor_count=1, image_bytes=2**32+64,
                    graph=graph, regions=regions)
        task = plan_tasks(plan, encode(cmd))['tasks'][0]
        self.assertEqual(task['header'], 0x390000)
        self.assertEqual(task['descriptor_addr'], 2**32)
        self.assertEqual((task['read_dst'], task['write_src']), (1, 2))
        self.assertTrue(task['buffered'] and task['fused_pool'])

    def test_reject_table_opcode_order_and_address_mismatch(self):
        with self.assertRaises(ValueError):
            plan_tasks(self.plan, self.raw[:-1])
        with self.assertRaises(ValueError):
            plan_tasks(self.plan, bytes([3]) + self.raw[1:])
        add = self.plan['graph']['nodes'][5]
        add['inputs'][1] = 'logits'
        with self.assertRaises(ValueError):
            plan_tasks(self.plan, self.raw)
        add['inputs'][1] = 'main'
        with self.assertRaises(ValueError):
            plan_tasks(self.plan, self.raw)


if __name__ == '__main__':
    unittest.main()
