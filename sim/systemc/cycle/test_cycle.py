"""End-to-end cycle equivalence and an independent graph testbench anchor."""
import csv
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

from run_cycle import ROOT, compare, prepare, target
from workloads import conv_buf

BIN = Path(os.environ.get('CYCLE_BIN', ROOT/'build/sc-cycle'))


def directed():
    # Aligned but close to natural iDMA and AXI boundaries. Include a sequence
    # where the previous B-stationary command leaves the arbiter favoring B.
    def matrix(m, n, k, flags):
        stride = target.align(k, 8)
        return dict(opcode=1, flags=flags, m=m, n=n, k=k, a=16376, b=49144,
                    c=131068, param=4084 if flags & 3 else 0, words10_12=[stride, stride, n*4])

    for flow in (0, 32, 64):
        yield matrix(5, 9, 17, flow)
    for flow in (32, 64, 0):
        yield matrix(17, 19, 267, flow)
    for flags in (1, 2, 3, 10, 11):
        yield matrix(3, 3, 1, flags)
    yield matrix(8, 8, 32, 64)
    yield matrix(5, 17, 259, 43)

    # CBUF modes 1..4, both loop orders, halo reuse and speculative weights.
    for size, ci, n, banks, outer, double, kernel in (
            (4, 16, 16, 1, False, False, 1), (4, 128, 36, 15, True, False, 1),
            (4, 128, 68, 14, True, True, 1), (8, 80, 12, 1, False, False, 3),
            (4, 288, 28, 1, True, True, 3), (4, 288, 28, 1, False, False, 3)):
        d = matrix(size**2, n, ci*kernel**2, 66)
        pad = kernel//2
        d.update(opcode=2, param=4096, words10_12=[
            size | size << 16, ci | kernel << 16 | kernel << 24, 257 | pad << 16 | pad << 24])
        choice = next(c for c in conv_buf.candidates(d, target.hardware_defaults())
                      if (c['data_banks'], c['weight_outer'], c['prefetch']) == (banks, outer, double))
        conv_buf.configure(d, choice)
        yield d

    pool = dict(opcode=3, flags=0, m=3, n=3, k=4, a=16380, b=0, c=131068, param=0,
                words10_12=[target.pack_pool_padding(1, 1, 1, 1), 0, 0],
                pool_config=target.pack_pool_config(3, 3, 1, 1))
    gap = dict(pool, opcode=4, words10_12=[0]*3, pool_config=0)
    add = dict(gap, opcode=5, m=132, n=0, k=0, b=49148, param=4092)
    yield from (pool, gap, add, dict(add, m=256), dict(gap, k=68),
                dict(pool, k=72), dict(gap, m=5, n=37, k=8))


class CycleTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.out = Path(temp.name)

    def run_diff(self, *args):
        result = subprocess.run([sys.executable, Path(__file__).with_name('run_cycle.py'),
                                 '--diff', '--bindir', BIN, '--out', self.out,
                                 '--limit', '1000000', *args], text=True, stdout=subprocess.PIPE)
        self.assertEqual(result.returncode, 0, result.stdout)
        self.assertIn('MATCH', result.stdout)
        self.assertEqual((self.out/'reference.csv').read_bytes(), (self.out/'hybrid.csv').read_bytes())
        return result.stdout

    def test_full_system_counters(self):
        # graph_model_npu_tb + benchmark_memory.py --workload smoke --dma idma
        # --modes litedram64, native64 DDR3 sim/litedram/ddr3.yml.
        text = self.run_diff()
        self.assertIn('cycles=82414 layers=5 tiles=459 ar=2013 read_beats=24941 aw=673 '
                      'write_beats=907 written_bytes=4681', text)
        self.assertIn('ar_stall=0 r_wait=36713 aw_stall=980 w_stall=0 b_wait=7059', text)
        with (self.out/'hybrid.csv').open() as report:
            self.assertEqual([int(d['cycles']) for d in csv.DictReader(report)],
                             [57118, 1253, 1624, 158, 20581])

    def test_replan(self):
        self.run_diff('--policy', 'cycles', '--flow', 'auto')

    def test_directed(self):
        ds = list(directed())
        raw = b''.join(map(target.encode, ds))
        image = bytes(256) + raw
        image = image.ljust(135168, b'\0')
        (self.out/'manifest.json').write_text(json.dumps(dict(descriptor_base=256,
                                                             descriptor_count=len(ds))))
        (self.out/'ddr.bin').write_bytes(image)
        (self.out/'descriptors.bin').write_bytes(raw)
        self.run_diff('--package', self.out)
        self.assertEqual((self.out/'input.bin').read_bytes(), image)
        (self.out/'descriptors.bin').write_bytes(raw[64:]+raw[:64])
        with self.assertRaisesRegex(ValueError, 'matching DDR'):
            prepare(self.out, self.out, 10000)

    def test_diagnostic(self):
        ref, model = self.out/'ref', self.out/'model'
        rows = 'cycle events axi\n0 0 0\n'
        ref.write_text(rows + '1 64 2\n')
        model.write_text(rows + '1 0 3\n')
        with self.assertRaisesRegex(ValueError, 'cycle 1 .*launch=1/0, arvalid=0/1'):
            compare(ref, model)


if __name__ == '__main__':
    unittest.main()
