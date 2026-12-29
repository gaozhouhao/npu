"""Exercise the compiler-produced stream independently of the RTL sequencer."""
import json
from pathlib import Path
import struct
import subprocess
import sys
import tempfile
import unittest

from check_graph_compiler import FixtureGraph, fixture
from check_program import run_serial
from graph_compiler import benchmark_quantization, compile_graph
from program import (LOCAL, L1M_BYTES, assemble, compile_program, disassemble,
                     instruction)
from reference_int8 import execute
from target import decode, encode
from test_onnx_frontend import model, node


class ProgramTests(unittest.TestCase):
    def test_assembly(self):
        trans = instruction('TRANS', 64, 0, 64, 1)
        self.assertEqual(trans, struct.pack('<8I', 0x4e500103, 1, 64, 0, 0, 0, 64, 0))
        code = assemble([trans, dict(op='WAIT', mode=4), dict(op='END')])
        self.assertEqual(assemble(disassemble(code)), code)
        instruction('TRANS', 0, 32, 32, 3)
        instruction('LOAD', LOCAL-8, L1M_BYTES-8, 8)
        instruction('MATRIX', LOCAL-64)
        for fields in [('LOAD', 0, 0, 0), ('LOAD', 1, 0, 8), ('STORE', 0, LOCAL-8, 16),
                       ('LOAD', LOCAL, 0, 8), ('LOAD', 0, L1M_BYTES, 8),
                       ('TRANS', 0, 8, 32, 2), ('TRANS', 0, 32, 32, 1),
                       ('TRANS', 0, 32, 32, 4), ('WAIT',), ('WAIT', 0, 0, 0, 16),
                       ('POOL', LOCAL-56), ('GEMV', 64, 8), ('END', 8)]:
            with self.subTest(fields=fields), self.assertRaises(ValueError):
                instruction(*fields)
        for bad in (b'', code[:-1], code[:-32], code+code, b'\x05'+code[1:],
                    code[:-1]+b'\x01', code[:2]+b'\x00'+code[3:]):
            with self.assertRaises(ValueError):
                disassemble(bad)

    def test_residual_graph(self):
        graph, cfg, profile, inputs = fixture()
        cfg['conv_buf_enable'] = True
        plan, image, desc = compile_graph(graph, cfg, profile, inputs)
        self.assertIn('conv_buf', decode(desc[:64]))
        meta, ddr, code = compile_program(plan, image, desc)
        self.assertEqual(ddr[:len(image)], image)
        self.assertEqual(ddr[meta['base']:], code)
        self.assertEqual(meta['count']*32, len(code))
        ops = [item['op'] for item in meta['listing']]
        self.assertEqual(ops[-3:], ['GEMV', 'WAIT', 'END'])
        self.assertEqual(ops.count('LOAD'), 6)  # Input once, five weights.
        self.assertNotIn('STORE', ops)  # 10-byte tail uses masked engine output.
        configs = [decode(ddr[pos:pos+64]) for pos in range(meta['config_base'], meta['base'], 64)]
        self.assertTrue(all(c['param'] < LOCAL and 'conv_buf' not in c for c in configs))
        self.assertTrue(configs[2]['c'] & LOCAL)
        self.assertEqual(configs[2]['c'], configs[3]['a'])
        self.assertEqual(configs[2]['c'], configs[4]['a'])
        self.assertEqual(configs[3]['c'], configs[5]['a'])
        self.assertEqual(configs[4]['c'], configs[5]['b'])
        expected, _ = execute(image, desc)
        start = meta['output']['address']
        self.assertEqual(run_serial(ddr, code)[start:start+10], expected[start:start+10])

        # B-stationary FC is legal on the matrix engine but not GEMV.
        fc = decode(desc[-64:])
        fc['flags'] = (fc['flags'] & ~32) | 64
        desc = desc[:-64] + encode(fc)
        table = plan['descriptor_base']
        image = image[:table] + desc + image[table+len(desc):]
        fallback, _, _ = compile_program(plan, image, desc)
        self.assertEqual(fallback['listing'][-3]['op'], 'MATRIX')

    def test_ddr_fallback_and_safe_prefetch(self):
        # A 72 KiB intermediate is too large. The second weight LOAD may
        # overlap Conv 1 only if it does not overwrite the first weights.
        for channels, overlap in ((1, False), (8, True)):
            nodes = []
            for name, x, ci, co in [('big', 'x', 1, 36), ('y', 'big', 36, channels)]:
                nodes.append(dict(name=name, op='Conv', inputs=[x], output=name, shape=[32, 64, co],
                                  attrs=dict(kernel=[1, 1], strides=[1, 1], pads=[0]*4),
                                  weights=dict(name=name+'.w', shape=[co, ci])))
            graph = FixtureGraph(input=dict(name='x', shape=[32, 64, 1]), nodes=nodes, output='y')
            package = compile_graph(graph, fixture()[1], benchmark_quantization(graph),
                                    bytes(2048), benchmark_only=True)
            meta, ddr, _ = compile_program(*package)
            pos = meta['config_base']
            self.assertEqual(decode(ddr[pos:pos+64])['c'], package[0]['regions']['big']['address'])
            self.assertEqual(decode(ddr[pos+64:pos+128])['a'], package[0]['regions']['big']['address'])
            listing = meta['listing']
            idx = next(i for i, item in enumerate(listing) if item['op'] == 'MATRIX')
            self.assertEqual(listing[idx+1]['op'], 'LOAD' if overlap else 'WAIT')
            self.assertEqual(listing[idx+2 if overlap else idx+1]['mode'], 9 if overlap else 8)

    def test_onnx_cli_layout_and_store(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp)
            onnx = path / 'gap.onnx'
            onnx.write_bytes(model([node('GlobalAveragePool', ['input'], 'out')],
                                   input_shape=[1, 8, 8, 1], outputs=[('out', [1, 8, 1, 1])]))
            compiler = Path(__file__).with_name('compile_onnx.py')
            subprocess.check_output([sys.executable, str(compiler), 'compile', '--model', str(onnx),
                                     '--out', tmp, '--benchmark-only', '--program',
                                     '--program-input-layout', 'tiles4x4'])
            image = (path / 'ddr.bin').read_bytes()
            desc = (path / 'descriptors.bin').read_bytes()
            ddr = (path / 'program.ddr.bin').read_bytes()
            code = (path / 'program.bin').read_bytes()
            meta = json.loads((path / 'program.json').read_text())
            self.assertEqual([item['op'] for item in meta['listing']],
                             ['LOAD', 'WAIT', 'TRANS', 'WAIT', 'POOL', 'WAIT', 'STORE', 'WAIT', 'END'])
            expected, _ = execute(image, desc)
            start = meta['output']['address']
            self.assertEqual(run_serial(ddr, code)[start:start+8], expected[start:start+8])

    def test_reject_stale_output_lane(self):
        plan, image, desc = compile_graph(*fixture())
        plan['regions']['logits']['logical_bytes'] += 1
        with self.assertRaisesRegex(ValueError, 'Inconsistent tensor size'):
            compile_program(plan, image, desc)

    def test_invalid_graph_or_capacity(self):
        plan, image, desc = compile_graph(*fixture())
        with self.assertRaisesRegex(ValueError, 'tiles4x4'):
            compile_program(plan, image, desc, 'tiles4x4')
        with self.assertRaisesRegex(ValueError, 'mismatch'):
            compile_program(plan, image, desc[::-1])
        plan['target']['ddr_capacity_bytes'] = len(image)
        with self.assertRaisesRegex(ValueError, 'capacity'):
            compile_program(plan, image, desc)


if __name__ == '__main__':
    unittest.main()
