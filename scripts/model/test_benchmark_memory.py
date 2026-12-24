"""Regression tests for the evidence required from a memory benchmark."""
import tempfile
import unittest
from pathlib import Path

from benchmark_memory import process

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
