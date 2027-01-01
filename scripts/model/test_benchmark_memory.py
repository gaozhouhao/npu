"""Regression tests for the evidence required from a memory benchmark."""
import contextlib
import hashlib
import importlib.util
import io
import subprocess
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

from benchmark_memory import (ROOT, SIM, check_program_trace, check_systemc_trace, check_task_trace,
                              native_width, parse_args, prepare_program, process, systemc_pgo)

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
        self.assertEqual((default.dma, default.outstanding), ('idma', 4))
        self.assertIsNone(default.core)
        self.assertFalse(default.prepare_only)
        smoke = parse_args(['--workload', 'smoke', '--modes', 'fast32', 'fast64'])
        self.assertEqual((smoke.workload, smoke.modes), ('smoke', ['fast32', 'fast64']))
        self.assertEqual(smoke.dma, 'legacy')
        self.assertEqual(parse_args(['--dma', 'legacy']).dma, 'legacy')
        self.assertEqual(parse_args(['--outstanding', '1']).outstanding, 1)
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
        cmd = subprocess.check_output(['make', '-n', 'perf', 'DMA=idma', 'IDMA_OUTSTANDING=2'],
                                      cwd=ROOT, text=True)
        self.assertIn('--dma idma --outstanding 2', cmd)

    def test_flexcross_requires_idma_and_explicit_opt_in(self):
        self.assertFalse(parse_args([]).flexcross)
        routed = parse_args(['--flexcross'])
        self.assertTrue(routed.flexcross)
        self.assertEqual(routed.dma, 'idma')
        with contextlib.redirect_stderr(io.StringIO()), self.assertRaises(SystemExit):
            parse_args(['--dma', 'legacy', '--flexcross'])
        default = subprocess.check_output(['make', '-n', 'perf', 'FLEXCROSS=0'], cwd=ROOT, text=True)
        self.assertNotIn('--flexcross', default)
        cmd = subprocess.check_output(['make', '-n', 'perf', 'FLEXCROSS=1'], cwd=ROOT, text=True)
        self.assertIn('--flexcross', cmd)
        self.assertNotIn('--no-gemv', cmd)

    def test_program_perf_uses_its_own_frontend(self):
        self.assertFalse(parse_args(['--flexcross']).program)
        options = parse_args(['--program'])
        self.assertTrue(options.flexcross and options.program)
        self.assertEqual(options.dma, 'idma')
        for extra in (['--no-gemv'], ['--dma', 'legacy'], ['--workload', 'smoke']):
            with contextlib.redirect_stderr(io.StringIO()), self.assertRaises(SystemExit):
                parse_args(['--program'] + extra)
        cmd = subprocess.check_output(['make', '-n', 'perf', 'PROGRAM=1'], cwd=ROOT, text=True)
        self.assertNotIn('--whole-tensors', cmd)
        self.assertTrue(parse_args(['--program', '--whole-tensors']).whole_tensors)
        with contextlib.redirect_stderr(io.StringIO()), self.assertRaises(SystemExit):
            parse_args(['--whole-tensors'])
        baseline = subprocess.check_output(['make', '-n', 'perf', 'PROGRAM=1', 'PROGRAM_WHOLE=1'],
                                           cwd=ROOT, text=True)
        self.assertIn('--whole-tensors', baseline)
        for option in ('--program', '--flexcross', '--dma idma', '--workload resnet50'):
            self.assertIn(option, cmd)

    def test_systemc_model_opt_in(self):
        self.assertFalse(parse_args(['--program']).systemc)
        sc = parse_args(['--program', '--systemc', '--lockstep'])
        self.assertTrue(sc.systemc and sc.lockstep)
        for flags in (['--systemc'], ['--program','--lockstep'],
                      ['--program','--systemc','--modes','fast64'],
                      ['--program','--systemc','--outstanding','1']):
            with contextlib.redirect_stderr(io.StringIO()), self.assertRaises(SystemExit):
                parse_args(flags)
        cmd = subprocess.check_output(['make', '-n', 'perf', 'PROGRAM=1', 'SC_MODEL=1',
                                       'SC_LOCKSTEP=1'], cwd=ROOT, text=True)
        self.assertIn('--systemc --lockstep', cmd)

    def test_systemc_pgo(self):
        with contextlib.redirect_stderr(io.StringIO()), self.assertRaises(SystemExit):
            parse_args(['--program', '--sc-pgo', '1'])
        flags = ['--program', '--systemc']
        self.assertFalse(systemc_pgo(parse_args(flags + ['--lockstep'])))
        self.assertTrue(systemc_pgo(parse_args(flags + ['--sc-pgo', '1'])))
        self.assertFalse(systemc_pgo(parse_args(flags + ['--sc-pgo', '0'])))
        with patch('benchmark_memory.shutil.which', return_value='/usr/bin/c++'), \
             patch('benchmark_memory.subprocess.run') as probe:
            probe.return_value = subprocess.CompletedProcess([], 0, stderr='gcc version 14')
            self.assertTrue(systemc_pgo(parse_args(flags)))
            probe.return_value = subprocess.CompletedProcess([], 0, stderr='clang version 18')
            self.assertFalse(systemc_pgo(parse_args(flags)))
        cmd = subprocess.check_output(['make', '-n', 'perf', 'PROGRAM=1', 'SC_MODEL=1',
                                       'SC_PGO=0'], cwd=ROOT, text=True)
        self.assertIn('--sc-pgo 0', cmd)

    def test_systemc_datapath_evidence(self):
        program = dict(count=4, config_count=1, listing=[dict(op='LOAD')])
        log = ('SYSTEMC_FRONTEND cycles=31 fetched=4 compute=1 loads=1 concurrent_loads=0 wait_cycles=2\n'
               'SYSTEMC_CROSSBAR accepted=12 delivered=12 blocked_port_cycles=0 queued=0 busy=0\n'
               'SC_ARRAY,executed_macs=8\n')
        lock = 'SYSTEMC_LOCKSTEP PASS cycles=31\n'
        check_systemc_trace(log, program, 32, False)
        check_systemc_trace(lock+log, program, 32, True)
        for bad in (log, lock+log.replace('delivered=12', 'delivered=11'),
                    lock+log.replace('cycles=31', 'cycles=30'),
                    lock+log.replace('SC_ARRAY', 'NO_ARRAY')):
            with self.assertRaises(ValueError):
                check_systemc_trace(bad, program, 32, True)

    def test_gemv_is_a_flexcross_only_build_option(self):
        self.assertFalse(parse_args(['--flexcross']).no_gemv)
        self.assertTrue(parse_args(['--flexcross', '--no-gemv']).no_gemv)
        with contextlib.redirect_stderr(io.StringIO()), self.assertRaises(SystemExit):
            parse_args(['--no-gemv'])
        for routed in (0, 1):
            cmd = subprocess.check_output(
                ['make', '-n', 'perf', f'FLEXCROSS={routed}', 'GEMV=0'], cwd=ROOT, text=True)
            self.assertEqual('--no-gemv' in cmd, bool(routed))

    def test_idma_filelists(self):
        paths = [line for name in ('third_party/idma/rtl.f', 'sim/filelists/idma.f')
                 for line in (ROOT / name).read_text().splitlines()]
        self.assertEqual(len(paths), len(set(paths)))
        for name in paths:
            self.assertTrue((ROOT / name).is_file(), name)
        self.assertIn('third_party/idma/rtl/idma_backend_synth_rw_axi_rw_axis.sv', paths)
        pkg = paths.index('rtl/dma/npu_idma_pkg.sv')
        for module in ('rtl/dma/idma_result_writer.sv', 'rtl/dma/idma_read_align.sv',
                       'rtl/dma/flexcross_tensor_reader.sv'):
            self.assertLess(pkg, paths.index(module))
        self.assertIn('rtl/compute/idma_pool_engine.sv', paths)
        self.assertIn('rtl/compute/idma_add_engine.sv', paths)
        self.assertIn('rtl/control/npu_flexcross.sv', paths)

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
    def test_multi_tile_compute_maps_gemv_back_to_layer_index(self):
        listing = [dict(op=name) for name in ('MATRIX', 'MATRIX', 'GEMV', 'END')]
        program = dict(count=4, config_count=3, config_layers=[0, 0, 1], base=256, listing=listing)
        text = ('PROGRAM_CONFIG,ports=6,base=0000000000000100,instructions=4,layers=2\n'
                'PROGRAM_COMPUTE,index=0,op=10,a=0,b=0,c=8,cycle=120\n'
                'PROGRAM_COMPUTE,index=1,op=10,a=0,b=0,c=0,cycle=150\n'
                'PROGRAM_COMPUTE,index=2,op=13,a=0,b=0,c=0,cycle=350\n'
                'PROGRAM_FETCH PASS instructions=4 configs=3\n')
        self.assertEqual(check_program_trace(text, program), [1])
        for before, after in [('layers=2', 'layers=3'), ('configs=3', 'configs=2'),
                              ('index=1', 'index=0')]:
            with self.assertRaises(ValueError):
                check_program_trace(text.replace(before, after), program)
        for mapping in ([0, 2, 2], [0, 1, 0], [0, 1], [1, 1, 1]):
            with self.assertRaises(ValueError):
                check_program_trace(text, dict(program, config_layers=mapping))

    @unittest.skipUnless(importlib.util.find_spec('numpy'), 'NumPy model reference required')
    def test_tile_checks_cover_strided_l1m_output_once(self):
        from program import LOCAL, assemble, disassemble
        from target import encode

        # Two GEMMs fill the right and left halves of a 1x1 Conv output in that order.
        image = bytes([1]*8 + [2]*8 + [3]*64 + [4]*64 + [1]) + bytes(15)
        configs = b''.join(encode(dict(opcode=1, flags=2, m=2, n=8, k=8, a=0, b=b,
                                       c=LOCAL+offset, param=144, words10_12=[8, 8, 16]))
                           for b, offset in [(16, 8), (80, 0)])
        code = assemble([dict(op='MATRIX', src=160), dict(op='WAIT', mode=8),
                         dict(op='MATRIX', src=224), dict(op='WAIT', mode=8), dict(op='END')])
        meta = dict(config_count=2, config_layers=[0, 0], layer_outputs=[LOCAL], listing=disassemble(code))
        payload = bytes([32]*8 + [24]*8 + [64]*8 + [48]*8)
        ref = dict(layers=[dict(opcode=2, logical_bytes=32, expected_hex='gold.hex',
                                sha256=hashlib.sha256(payload).hexdigest())])
        initial = image + configs + code
        with tempfile.TemporaryDirectory() as tmp, patch('program.compile_program', return_value=(meta, initial, code)):
            directory = Path(tmp)
            (directory / 'ddr.bin').write_bytes(image)
            (directory / 'descriptors.bin').write_bytes(bytes(64))
            _, _, expected = prepare_program(directory, {}, ref, directory)
            self.assertEqual(initial, expected)
            self.assertEqual((directory / 'program_layers.txt').read_text().splitlines(),
                             ['0 0 1 8000000000000008 0', '1 0 1 8000000000000000 1',
                              '0 2 8000000000000000 32 gold.hex'])
            ref['layers'][0]['sha256'] = 'bad'
            with self.assertRaisesRegex(ValueError, 'differs from descriptor'):
                prepare_program(directory, {}, ref, directory)

    def test_fetched_program_matches_expected_compute_and_transfers(self):
        listing = [dict(op='LOAD', size=64), dict(op='WAIT'), dict(op='GEMV'), dict(op='END')]
        program = dict(count=4, config_count=1, base=256, listing=listing)
        text = ('PROGRAM_CONFIG,ports=6,base=0000000000000100,instructions=4,layers=1\n'
                'PROGRAM_MOVE,op=01,bytes=64,cycle=210\n'
                'PROGRAM_COMPUTE,index=0,op=13,a=0,b=0,c=0,cycle=350\n'
                'PROGRAM_FETCH PASS instructions=4 configs=1\n')
        self.assertEqual(check_program_trace(text, program), [0])
        for before, after in [('ports=6', 'ports=5'), ('op=13', 'op=10'),
                              ('bytes=64', 'bytes=8'), ('configs=1', 'configs=0')]:
            with self.assertRaises(ValueError):
                check_program_trace(text.replace(before, after), program)

    def test_router_task_order_route_and_completion(self):
        tasks = [dict(task_id=0, header=0x050000), dict(task_id=1, header=0x4f0001)]
        first = 'FLEXCROSS_TASK header=00050000 error=0\n'
        second = 'FLEXCROSS_TASK header=004f0001 error=0\n'
        check_task_trace(first + second, tasks)
        for log in (first, first + first, second + first, first + second + second,
                    first + second + 'FLEXCROSS_TASK header=xxxxxxxx error=0\n',
                    first + second.replace('4f00', '4a00'), first + second.replace('error=0', 'error=1')):
            with self.assertRaises(ValueError):
                check_task_trace(log, tasks)

    def parse(self, text, dump='04030201\n00000005\n', dma='legacy'):
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp)
            (path / 'simulation.log').write_text(text)
            (path / 'ddr.hex').write_text(dump)
            ref = {'layers': [{'opcode': 5, 'logical_bytes': 5}]}
            return process(path, 'litedram64', ref, bytes([1, 2, 3, 4, 5, 0, 0, 0]), dma=dma)[0]

    def test_require_matching_dma_build(self):
        log = LOG + 'PERF_OUTSTANDING,max_write=1\n'
        self.assertEqual(self.parse(log, dma='idma')['max_write_outstanding'], 1)
        self.assertEqual(self.parse(log, dma=None)['max_write_outstanding'], 1)
        self.assertNotIn('max_write_outstanding', self.parse(LOG, dma=None))
        with self.assertRaises(ValueError):
            self.parse(log)
        for invalid in (LOG, log + log.splitlines()[-1]+'\n', log.replace('max_write=1','max_write=17')):
            with self.assertRaises(ValueError):
                self.parse(invalid, dma='idma')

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
