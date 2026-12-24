"""Regression tests for the evidence required from a memory benchmark."""
import subprocess
import tempfile
import unittest
from pathlib import Path

from benchmark_memory import ROOT, SIM, native_width, parse_args, process

LOG = """AXI_WRITE_WIDTH,64
DDR_BACKEND,litedram
LITEDRAM_PRELOAD PASS bytes=8
LAYER_CHECK PASS index=0 opcode=5 checked_bytes=5
PERF_LAYER,index=0,opcode=5,cycles=20,aw=1,write_beats=1,written_bytes=5
LITEDRAM_READBACK PASS bytes=8
PERF_COUNTER_CHECK,PASS
PERF_TOTAL,cycles=32,ar=2,read_beats=4,aw=1,write_beats=1,written_bytes=5
PERF_WAIT,ar_stall=0,r_wait=4,aw_stall=0,w_stall=0,b_wait=3
MODEL_NPU FINISHED: cycles=32
DDR SNAPSHOT FINISHED: words=2
"""


class PerformanceDefaultsTests(unittest.TestCase):
    def test_default_and_explicit_runs(self):
        default = parse_args([])
        self.assertEqual((default.workload, default.modes), ('resnet50', ['litedram64']))
        self.assertIsNone(default.core)
        self.assertFalse(default.prepare_only)
        smoke = parse_args(['--workload', 'smoke', '--modes', 'fast32', 'fast64'])
        self.assertEqual((smoke.workload, smoke.modes), ('smoke', ['fast32', 'fast64']))
        self.assertEqual(parse_args(['--package', 'example']).workload, 'package')

    def test_make_entry_points(self):
        for target in ('perf', 'memory-benchmark', 'resnet50-benchmark', 'conv-buf-benchmark',
                       'perf-prepare', 'memory-smoke'):
            with self.subTest(target=target):
                cmd = subprocess.check_output(['make', '-n', target], cwd=ROOT, text=True)
                self.assertIn('scripts/model/benchmark_memory.py', cmd)
                self.assertIn('--modes litedram64', cmd)
                self.assertNotIn('fast32', cmd)
                self.assertNotIn('fast64', cmd)
                workload = 'smoke' if target == 'memory-smoke' else 'resnet50'
                self.assertIn('--workload ' + workload, cmd)
                self.assertEqual('--prepare-only' in cmd, target == 'perf-prepare')

    def test_ddr3_widths(self):
        for name, module, lanes in [('ddr3.yml', 'MT41K256M8', 1), ('ddr3_x16.yml', 'MT41K128M16', 2)]:
            with self.subTest(config=name):
                config = (SIM / name).read_text()
                self.assertIn('sdram_module: ' + module, config)
                self.assertIn(f'sdram_module_nb: {lanes}', config)
                self.assertIn('data_width: 64', config)
                bits = 64 * lanes
                source = '\n'.join(f'wire [{width-1}:0] soc_litedramcore_interface_{signal};'
                                   for signal, width in [('rdata', bits), ('wdata', bits), ('wdata_we', bits//8)])
                converter = '// (LiteDRAMNativePortUpConverter)'
                self.assertEqual(native_width(source + (converter if lanes == 2 else '')), bits)
                with self.assertRaises(RuntimeError):
                    native_width(source + (converter if lanes == 1 else ''))


class MemoryReportTests(unittest.TestCase):
    def parse(self, text, dump='04030201\n00000005\n'):
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp)
            (path / 'simulation.log').write_text(text)
            (path / 'ddr.hex').write_text(dump)
            ref = {'layers': [{'opcode': 5, 'logical_bytes': 5}]}
            return process(path, 'litedram64', ref, bytes([1, 2, 3, 4, 5, 0, 0, 0]))[0]

    def test_partial_mask(self):
        result = self.parse(LOG)
        self.assertEqual(result['write_bus_bytes'], 8)
        self.assertEqual(result['written_bytes'], 5)
        self.assertEqual(result['write_util_pct'], 62.5)

    def test_reject_missing_transfers_or_wrong_counts(self):
        for old, new in [('READBACK PASS bytes=8', 'READBACK PASS bytes=4'),
                         ('PRELOAD PASS', 'PRELOAD FAILED'), ('WIDTH,64', 'WIDTH,32'),
                         ('checked_bytes=5', 'checked_bytes=4'), ('index=0', 'index=2'),
                         ('aw=1', 'aw=2'), ('PERF_COUNTER_CHECK,PASS', '')]:
            with self.subTest(old=old), self.assertRaises(ValueError):
                self.parse(LOG.replace(old, new, 1))
        with self.assertRaises(ValueError):
            self.parse(LOG.replace('written_bytes=5', 'written_bytes=9'))

    def test_reject_corrupt_padding(self):
        with self.assertRaisesRegex(ValueError, 'Full image mismatch'):
            self.parse(LOG, '04030201\n80000005\n')


if __name__ == '__main__':
    unittest.main()
