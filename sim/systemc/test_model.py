"""Directed checks for transaction semantics and the archived V22 comparison."""

import csv
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

from run import REF, ROOT, V22_DIGEST, Workload, commands, defaults, points, simulate, target
from workloads import conv_buf

BINARY = Path(os.environ.get('SC_BINARY', ROOT/'build/sc-perf/npu_perf'))


def gemm(m=5, n=9, k=17, flags=32):
    return dict(opcode=1, flags=flags, m=m, n=n, k=k, a=0, b=8192, c=65536, param=0,
                words10_12=[target.align(k, 8), target.align(k, 8), n*4])


def conv(size, channels, outputs, kernel=1, pad=0):
    d = gemm(size**2, outputs, kernel**2*channels, flags=2)
    d.update(opcode=2, param=4096, words10_12=[
        size | size << 16, channels | kernel << 16 | kernel << 24, 257 | pad << 16 | pad << 24])
    return d


def model(program, **changes):
    p = dict(defaults(), policy='keep', flow='keep')
    p.update(changes)
    return simulate(BINARY, Workload(program), p)


class TimingTests(unittest.TestCase):
    def test_resnet50_v22(self):
        program = commands(None)
        summary, layers = model(program, policy='cycles', flow='auto')
        self.assertEqual(summary['descriptors_sha256'], V22_DIGEST)
        self.assertEqual(summary['useful_macs'], 3948253952)
        self.assertEqual((summary['a_loads'], summary['b_loads']), (893940, 803128))
        self.assertEqual((summary['total_read_beats'], summary['write_beats'],
                          summary['written_bytes']), (29471728, 3494011, 16837097))
        self.assertLess(abs(summary['error_pct']), 3)
        self.assertLess(summary['layer_mape_pct'], 4)
        self.assertLess(summary['max_error_pct'], 15)
        # The iDMA paths and traffic counters are unchanged through V22.
        with (REF/'resnet50_idma_aux_layers.csv').open() as f:
            traffic = list(csv.DictReader(f))
        self.assertEqual(len(traffic), len(layers))
        for row, ref in zip(layers, traffic):
            with self.subTest(index=row['index']):
                for key in ('read_beats', 'write_beats'):
                    self.assertEqual(row[key], int(ref[key+'_after']))
                self.assertEqual(row['useful_macs'], int(ref['useful_macs']))
                self.assertEqual(row['b_loads'], row['v22_b_loads'])
                self.assertEqual(row['cycles'], sum(row[k] for k in (
                    'compute_cycles', 'input_wait', 'output_wait', 'fill_cycles',
                    'startup_cycles', 'aux_cycles')))
        # On layer 21 A falls back to PE accumulation (one N per strip).
        # Changing only the flow restores the V20 load count.
        a, _ = model([program[21]], policy='cycles', flow='a')
        self.assertNotIn('v22_cycles', a)
        self.assertEqual(a['grouped_tiles'], 0)
        self.assertEqual(a['b_loads'], 31360)
        self.assertEqual(layers[21]['b_loads'], 8000)
        self.assertEqual(a['read_beats'], layers[21]['read_beats'])
        self.assertGreater(a['cycles'], layers[21]['cycles'])

    def test_grouped_gemm_and_tails(self):
        # Mt=2 Nt=3 Kt=2, group=2. Strided K tail reads one beat per valid lane.
        a, _ = model([gemm()], group=2, k_tile=16)
        self.assertEqual((a['a_loads'], a['b_loads'], a['grouped_tiles']), (8, 12, 12))
        self.assertEqual(a['read_beats'], (5*2+9*2)*3)
        self.assertEqual(a['written_bytes'], 5*9*4)
        self.assertEqual(a['useful_macs'], 5*9*17)
        b, _ = model([gemm(flags=64)], group=2, k_tile=16)
        self.assertEqual((b['a_loads'], b['b_loads']), (12, 6))
        self.assertEqual(b['read_beats'], (5*3+9)*3)
        single, _ = model([gemm()])
        self.assertEqual((single['a_loads'], single['b_loads']), (2, 6))
        self.assertEqual(single['grouped_tiles'], 0)

    def test_latency_bandwidth_backpressure(self):
        d = gemm(20, 24, 264)
        base, _ = model([d])
        for setting in (dict(latency=80), dict(bandwidth=2), dict(a_buffers=1),
                        dict(b_buffers=1), dict(write_latency=500, outstanding=1)):
            with self.subTest(setting=setting):
                slower, _ = model([d], **setting)
                self.assertGreater(slower['cycles'], base['cycles'])
                self.assertEqual(slower['read_beats'], base['read_beats'])
                self.assertEqual(slower['write_beats'], base['write_beats'])

    def test_padding(self):
        d = conv(2, 1, 4, kernel=3, pad=1)
        totals, _ = model([d])
        self.assertEqual(totals['useful_macs'], 4*4*4)
        self.assertEqual(totals['read_beats'], 8+8+1)
        self.assertEqual(totals['written_bytes'], 16)

    def test_layer_and_mapping_reuse(self):
        workload = Workload([gemm(), gemm(20, 24, 264)], layer=1)
        point = next(points([], custom=True))
        a, layers = simulate(BINARY, workload, point)
        b, _ = simulate(BINARY, workload, dict(point, bandwidth=1))
        self.assertEqual([r['index'] for r in layers], [1])
        self.assertEqual(workload.prepare.cache_info().hits, 1)
        self.assertGreater(b['cycles'], a['cycles'])
        self.assertEqual(b['descriptors_sha256'], a['descriptors_sha256'])
        with self.assertRaises(ValueError):
            Workload([gemm()], layer=1)

    def test_cbuf_prefetch_overlaps_compute(self):
        d = conv(4, 16, 128)
        config = dict(conv_buf_banks=4, conv_buf_bank_bytes=256)
        options = list(conv_buf.candidates(d, config))
        stats = []
        for banks in (3, 1):
            choice = next(c for c in options if c['data_banks'] == banks and c['oc_tile'] == 16)
            conv_buf.configure(d, choice)
            totals, _ = model([d], banks=4, bank_bytes=256)
            self.assertEqual(totals['subcommands'], 8)
            self.assertEqual(totals['read_beats'], (256+2048)//8+8)
            stats.append(totals)
        self.assertLess(stats[1]['fill_cycles'], stats[0]['fill_cycles'])
        self.assertEqual(stats[0]['cycles']-stats[1]['cycles'],
                         stats[0]['fill_cycles']-stats[1]['fill_cycles'])

    def test_auxiliary_ops(self):
        pool = dict(opcode=3, flags=0, m=3, n=3, k=4, a=4, b=0, c=128, param=0,
                    words10_12=[target.pack_pool_padding(1, 1, 1, 1), 0, 0],
                    pool_config=target.pack_pool_config(3, 3, 1, 1))
        gap = dict(pool, opcode=4, words10_12=[0]*3, pool_config=0)
        add = dict(gap, opcode=5, m=132, n=0, k=0, b=256, c=516, param=768)
        _, layers = model([pool, gap, add])
        self.assertEqual([r['read_beats'] for r in layers], [49, 9, 38])
        self.assertEqual([r['write_beats'] for r in layers], [9, 1, 18])
        self.assertEqual([r['written_bytes'] for r in layers], [36, 4, 132])
        self.assertTrue(all(r['cycles'] == r['aux_cycles'] for r in layers))

    def test_reject_invalid_input(self):
        for change in (dict(group=0), dict(a_buffers=3), dict(k_tile=12), dict(bandwidth=0)):
            with self.assertRaises(ValueError):
                model([gemm()], **change)
        for d in (gemm(flags=96), gemm(flags=130), gemm(n=0)):
            with self.assertRaises(ValueError):
                model([d])
        with self.assertRaises(ValueError):
            list(points(['unknown=1']))
        with tempfile.TemporaryDirectory() as temp:
            path = Path(temp)/'short.bin'
            path.write_bytes(b'x'*63)
            with self.assertRaises(ValueError):
                commands(path)

    def test_cli_sweep_raw_package(self):
        with tempfile.TemporaryDirectory() as out:
            subprocess.run([sys.executable, str(ROOT/'sim/systemc/run.py'), '--binary', str(BINARY),
                            '--commands', str(ROOT/'artifacts/npu/commands.bin'), '--out', out,
                            '--sweep', 'rows=4,8', '--sweep', 'latency=20,50'],
                           capture_output=True, check=True)
            with (Path(out)/'summary.csv').open() as f:
                summary = list(csv.DictReader(f))
            self.assertEqual(len(summary), 4)
            times = [int(r['total_cycles']) for r in summary]
            self.assertEqual(times, sorted(times))
            self.assertEqual(len({r['descriptors_sha256'] for r in summary}), 1)
            self.assertEqual([r['speedup_vs_first'] for r in summary if r['point'] == '0'], ['1.0'])
            with (Path(out)/'layers.csv').open() as f:
                self.assertEqual(len(list(csv.DictReader(f))), 4*5)


if __name__ == '__main__':
    unittest.main()
