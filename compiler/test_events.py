"""Event encoding, dependency coverage and interleaved residual results."""
import unittest

import program
import test_program
from check_graph_compiler import fixture
from check_program import run_serial
from graph_compiler import compile_graph
from reference_numpy import execute
from target import decode, encode


class EventTests(unittest.TestCase):
    @staticmethod
    def stream(*tasks):
        return program.assemble([dict(op='QUEUE', mode=1), *tasks, dict(op='END')], sc_pe4=True)

    def check_graph(self, package, **options):
        meta, image, code = program.compile_program(
            *package, sc_pe4=True, queued=True, events=True, **options)
        version = 'v1' if options.get('gemm_prefetch') == 'legacy' else 'v2'
        if any('move' in op for op in meta['listing']):
            version = 'v3'
        self.assertEqual(meta['target_isa'], 'systemc-pe4-events-'+version)
        self.assertEqual(program.assemble(meta['listing'], sc_pe4=True), code)
        program.validate_events(code, image, package[0]['target'])
        expected, golden = execute(*package[1:])
        traces = []
        actual = run_serial(image, code, execute, traces.append, meta=meta)
        self.assertEqual([t['index'] for t in traces], list(range(len(golden))))
        for result, original in zip(traces, golden):
            self.assertEqual(result['values'], original['values'])
        pos = meta['output']['address']
        end = pos + meta['output']['logical_bytes']
        self.assertEqual(actual[pos:end], expected[pos:end])
        return meta, image, code

    def test_residual_tail_and_live_weights(self):
        meta, image, _ = self.check_graph(test_program.ProgramTests.branch_package())
        commands = [decode(image[op['src']:op['src']+64]) for op in meta['listing']
                    if op['op'] in ('MATRIX', 'ADD')]
        _, head, add, tail, last = commands
        self.assertEqual((head['m'], tail['m']), (56, 8))
        self.assertEqual((add['m'], last['m']), (896, 128))
        self.assertEqual(last['c'], add['c'] + add['m'])
        self.assertTrue(add['c'] >= tail['b']+tail['n']*tail['k']
                        or add['c']+add['m'] <= tail['b'])

    def test_matrix_loop_stream_and_legacy(self):
        pkg = test_program.ProgramTests.conv_package(5, 5, 40, 23, 3, buffered=False)
        old, initial, original = self.check_graph(pkg, gemm_prefetch='legacy')
        meta, image, code = self.check_graph(pkg, gemm_prefetch=4, gemm_group=3)
        self.assertEqual(initial[:old['base']], image[:meta['base']])
        self.assertEqual(len(original), len(code))
        task, = [i for i in meta['listing'] if i['op'] == 'MATRIX']
        loop = task['loop']
        self.assertEqual(loop, dict(mt=7, nt=6, kt=2, tail_k=104, group=3, lead=3, resident='B'))
        self.assertEqual(program.disassemble(code, sc_pe4=True), meta['listing'])
        with self.assertRaises(ValueError):
            program.assemble([task, dict(op='END')], sc_pe4=True)
        for changes in (dict(group=5), dict(lead=0), dict(lead=4), dict(tail_k=257),
                        dict(resident='A'), dict(kt=3), dict(tail_k=105), dict(nt=7)):
            task['loop'] = dict(loop, **changes)
            with self.subTest(changes=changes), self.assertRaises(ValueError):
                bad = program.assemble(meta['listing'], sc_pe4=True)
                program.validate_events(bad, image, pkg[0]['target'])

    def test_loop_geometry_and_admission(self):
        target = fixture()[1]
        cmd = dict(m=196, n=256, k=2304, flags=47)
        plan = program.program_events.matrix_loop(cmd, target, 3)
        self.assertEqual(plan, dict(mt=49, nt=64, kt=9, tail_k=256,
                                    resident='A', group=4, lead=3))
        self.assertEqual(program.program_events.matrix_loop(cmd, target), dict(plan, lead=4))
        self.assertEqual(program.program_events.matrix_loop(dict(cmd, flags=79), target),
                         dict(plan, resident='B', lead=2))
        direct = program.program_events.matrix_loop(dict(cmd, flags=15), target, 4)
        self.assertEqual((direct['resident'], direct['group'], direct['lead']), ('none', 1, 1))
        self.assertIsNone(program.program_events.matrix_loop(dict(cmd, flags=175), target))
        for options in (dict(gemm_prefetch=2), dict(gemm_group=0), dict(gemm_group=3)):
            with self.assertRaisesRegex(ValueError, 'GEMM loop'):
                program.compile_program(*test_program.ProgramTests.branch_package(), **options)

    def test_l1m_ping_pong_dependencies(self):
        package = test_program.ProgramTests.conv_package(16, 16, 256, 8, buffered=False)
        single, _, _ = self.check_graph(package, l1m_buffering='single')
        meta, image, _ = self.check_graph(package)
        plan, = meta['layout_plan']
        self.assertEqual(plan['a_slots'], [4096, 49152])
        self.assertEqual([w['rows'] for w in plan['windows']], [112, 64, 80])
        self.assertEqual(meta['config_count'], single['config_count'])
        self.assertEqual(meta['count'], single['count'])
        self.assertEqual(plan['trans_bytes'], 65536)
        self.assertLessEqual(plan['b_l1m'] + plan['scratch_bytes'], program.L1M_BYTES)
        # The old schedule must wait for the previous reader. Check the
        # actual encoded instructions and descriptors, independent of metadata.
        old = [op for op in single['listing'] if 'deps' in op]
        tasks = [op for op in meta['listing'] if 'deps' in op]
        self.assertEqual([op['op'] for op in tasks],
                         ['LOAD'] + ['LOAD', 'TRANS', 'MATRIX']*3 + ['STORE'])
        for tile in range(3):
            i = 1 + 3*tile
            load, trans, matrix = tasks[i:i+3]
            cfg = decode(image[matrix['src']:matrix['src']+64])
            self.assertEqual(trans['src'], load['dst'])
            self.assertEqual(trans['dst'], plan['a_slots'][tile%2])
            self.assertEqual(cfg['a'], program.LOCAL | trans['dst'])
            self.assertTrue(trans['deps'] & (1 << i))
            self.assertTrue(matrix['deps'] & (1 << (i+1)))
            if tile:
                self.assertTrue(old[i+1]['deps'] & (1 << (i-1)))
                self.assertFalse((load['deps'] | trans['deps']) & (1 << (i-1)))
        # Reusing slot 0 requires MATRIX 0 to finish, even if TRANS 1 has
        # already completed. Corrupting that edge must fail validation.
        self.assertTrue(tasks[8]['deps'] & (1 << 3))
        tasks[8]['deps'] ^= 1 << 3
        with self.assertRaisesRegex(ValueError, 'Missing event dependency'):
            program.validate_events(self.stream(*tasks), image, package[0]['target'])

    def test_l1m_buffering_policy(self):
        package = test_program.ProgramTests.branch_package(side=32)
        auto, _, _ = self.check_graph(package)
        left, right = auto['layout_plan'][:2]
        self.assertEqual(len(left['a_slots']), 2)
        self.assertEqual(right['buffer_fallback'], 'extra_tiles')
        double, _, _ = self.check_graph(package, l1m_buffering='double')
        for layer in double['layout_plan'][:2]:
            self.assertEqual(len(layer['a_slots']), 2)
            self.assertNotIn('retain_until', layer)
        self.assertGreater(double['config_count'], auto['config_count'])
        small = test_program.ProgramTests.branch_package()
        meta, _, _ = self.check_graph(small, l1m_buffering='double')
        self.assertEqual(meta['layout_plan'][1]['source'], 'pe4_l1m')
        self.assertEqual(sum(op['op'] == 'TRANS' for op in meta['listing']), 1)
        tight = test_program.ProgramTests.conv_package(12, 12, 128, 200, buffered=False)
        meta, _, _ = self.check_graph(tight, l1m_buffering='double')
        self.assertEqual(meta['layout_plan'][0]['buffer_fallback'], 'l1m_capacity')
        with self.assertRaisesRegex(ValueError, 'event mode'):
            program.compile_program(*small, sc_pe4=True, queued=True, l1m_buffering='double')

    def test_l1m_resident_source(self):
        package = test_program.ProgramTests.branch_package(side=32, stem=True)
        meta, _, _ = self.check_graph(package, force_trans=True, l1m_buffering='double')
        layer = meta['layout_plan'][1]
        self.assertEqual(layer['source'], 'hwc_l1m')
        self.assertEqual(len(layer['a_slots']), 2)
        for w in layer['windows']:
            self.assertEqual(program.LOCAL | w['raw_l1m'], meta['layer_outputs'][0]+w['row']*32)

    def test_interleaved_branches(self):
        for stem in (False, True):
            package = test_program.ProgramTests.branch_package(stem=stem)
            for force in (False, True):
                for tiles in (1, 2, 4):
                    with self.subTest(stem=stem, force=force, tiles=tiles):
                        meta, _, _ = self.check_graph(package, force_trans=force, event_tiles=tiles)
                        self.assertEqual(meta['event_tiles'], tiles)
                        right = 1 + stem
                        self.assertEqual(meta['config_layers'], list(range(right)) + [right, right+1]*tiles)
                        tasks = [op for op in meta['listing'] if 'deps' in op]
                        matrices = [i for i, op in enumerate(tasks) if op['op'] == 'MATRIX']
                        left = matrices[-tiles-1]
                        for index, m in enumerate(matrices[-tiles:]):
                            add = tasks[m+1]
                            self.assertEqual(add['op'], 'ADD')
                            self.assertTrue(add['deps'] & (1 << m))
                            self.assertTrue(add['deps'] & (1 << left))
                            if index:
                                # No dependency on the previous tile's ADD.
                                self.assertFalse(tasks[m]['deps'] & (1 << (m-1)))

    def test_tiled_layer_observer_rejects_overlap(self):
        package = test_program.ProgramTests.branch_package()
        meta, image, code = self.check_graph(package)
        first, second = [i['src'] for i in meta['listing'] if i['op'] == 'ADD']
        bad = bytearray(image)
        cfg = decode(bad[second:second+64])
        bad[second:second+64] = encode(dict(cfg, c=decode(bad[first:first+64])['c']))
        with self.assertRaisesRegex(ValueError, 'Overlapping or missing'):
            run_serial(bad, code, execute, lambda trace: None, meta=meta)

    def test_alias_dependencies(self):
        target = fixture()[1]
        # Equal DDR sources require no edge. A STORE reading the first block
        # and overwriting the source must wait for both readers. A subsequent
        # LOAD straddles both L1M blocks and reads back the stored bytes.
        tasks = [dict(op='LOAD', src=0, dst=0, size=16, deps=0),
                 dict(op='LOAD', src=0, dst=16, size=16, deps=0),
                 dict(op='STORE', src=0, dst=0, size=16, deps=3),
                 dict(op='LOAD', src=0, dst=8, size=16, deps=7)]
        def validate(items):
            code = self.stream(*items)
            program.validate_events(code, bytes(64)+code, target)
        validate(tasks)
        for i, j in ((2, 0), (2, 1), (3, 0), (3, 1), (3, 2)):
            with self.subTest(task=i, missing=j), self.assertRaises(ValueError):
                bad = list(tasks)
                bad[i] = dict(bad[i], deps=bad[i]['deps'] ^ (1 << j))
                validate(bad)

    def test_projection_sampling(self):
        package = test_program.ProgramTests.conv_package(7, 9, 16, 8, stride=2)
        meta, image, _ = self.check_graph(package, nd_moves=True)
        load, mat = meta['listing'][1:3]
        self.assertEqual(load['move'], dict(nx=5, ny=4, sx=32, sy=288, dx=16, dy=80, pad=0))
        self.assertEqual(mat['deps'], 1)
        d = decode(image[mat['src']:mat['src']+64])
        self.assertEqual(d['words10_12'][::2], [4 | 5<<16, 257])
        with self.assertRaises(ValueError):
            program.compile_program(*package, sc_pe4=True, nd_moves=True)

    def test_projection_reuses_one_slot_across_stripes(self):
        large = test_program.ProgramTests.conv_package(34, 32, 256, 512, stride=2, buffered=False)
        # Single-K A reuse does not need staging for the cycles policy.
        large[0]['target']['conv_buf_policy'] = 'cycles'
        baseline, _, _ = self.check_graph(large, nd_moves=True)
        self.assertFalse(any('move' in i for i in baseline['listing']))
        large[0]['target']['conv_buf_policy'] = 'traffic'
        meta, _, _ = self.check_graph(large, nd_moves=True)
        loads = [x for x in meta['listing'] if 'move' in x]
        self.assertEqual(len(loads), 2)
        self.assertEqual(loads[0]['dst'], loads[1]['dst'])
        matrices = [i for i in meta['listing'] if i['op']=='MATRIX']
        self.assertTrue(all(i['loop']['resident']=='B' for i in matrices))
        self.assertEqual(sum(x['move']['ny'] for x in loads), 17)
        self.assertEqual(loads[1]['src']-loads[0]['src'], loads[0]['move']['ny']*2*32*256)
        self.assertTrue(loads[1]['deps'] & 2)  # Wait for the first MATRIX reader.
        self.assertEqual(meta['layout_plan'][0]['sampled_bytes'], 17*16*256)

    def test_multik_stripes_preserve_output_positions(self):
        package = test_program.ProgramTests.conv_package(29, 28, 512, 16, stride=2, buffered=False)
        meta, image, _ = self.check_graph(package, nd_moves=True)
        matrices = [decode(image[i['src']:i['src']+64]) for i in meta['listing'] if i['op']=='MATRIX']
        self.assertGreater(len(matrices), 1)
        self.assertEqual(sum(c['m'] for c in matrices), 15*14)
        self.assertTrue(all(c['m'] % 4 == 0 for c in matrices[:-1]))
        for left, right in zip(matrices, matrices[1:]):
            self.assertEqual(right['c'], left['c']+left['m']*16)
            self.assertEqual(right['a'], left['a'])

    def test_projection_axes_and_small_gap(self):
        from program_conv import sampled_windows
        cmd = dict(opcode=2, flags=2, k=16, n=8, a=1000, c=0,
                   words10_12=[9 | 7<<16, 16 | 0x1010000, 0x102])
        self.assertFalse(list(sampled_windows(cmd, (0, 64), None)))
        for spatial, h, w in [(0x102, 5, 7), (0x201, 9, 4)]:
            cmd['words10_12'][2] = spatial
            jobs = list(sampled_windows(cmd, (2048, 448), (0, 1008)))
            self.assertGreater(len(jobs), 1)
            source = []
            for task, cfg in jobs:
                self.assertEqual(task['op'], 'TRANS')
                p = task['move']
                self.assertLessEqual(task['size']*p['nx']*p['ny'], 448)
                self.assertEqual(cfg['c'], len(source)*8)
                for y in range(p['ny']):
                    for x in range(p['nx']):
                        a = task['src']+y*p['sy']+x*p['sx']
                        source.extend(range(a, a+task['size'], 16))
            self.assertEqual(source, [16*(y*7*(spatial & 255)+x*(spatial >> 8))
                                      for y in range(h) for x in range(w)])

    def test_traffic_halo_and_signed_padding(self):
        package = test_program.ProgramTests.conv_package(56, 56, 64, 64, kernel=3)
        plan = package[0]
        plan['target']['conv_buf_policy'] = 'traffic'
        base, _, _ = self.check_graph(package)
        meta, _, _ = self.check_graph(package, nd_moves=True)
        def load_bytes(m):
            return sum(i['size'] for i in m['listing'] if i['op']=='LOAD')
        copies = [i for i in meta['listing'] if i['op']=='TRANS']
        self.assertTrue(copies)
        self.assertTrue(all(i['move']['ny']==2 for i in copies))
        saved = sum(i['size']*i['move']['ny'] for i in copies)
        self.assertEqual(saved, load_bytes(base)-load_bytes(meta))
        self.assertEqual(meta['layout_plan'][0]['halo_bytes'], saved)

    def test_move_bounds(self):
        p = dict(nx=2, ny=2, sx=16, sy=64, dx=8, dy=16, pad=0)
        load = dict(op='LOAD', src=2**32-88, dst=65536-32, size=8, move=p)
        store = dict(op='STORE', src=65536-32, dst=2**32-88, size=8, deps=1,
                     move=dict(p, sx=8, sy=16, dx=16, dy=64))
        code = self.stream(load, store)
        self.assertEqual(len(code), 4*32)
        self.assertEqual(program.assemble(program.disassemble(code, sc_pe4=True), sc_pe4=True), code)
        for task in (dict(load, src=load['src']+8), dict(load, dst=load['dst']+8),
                     dict(store, dst=store['dst']+8, deps=0),
                     dict(load, op='TRANS', src=65536-88),
                     *(dict(load, move=dict(p, **inv)) for inv in
                       (dict(nx=0), dict(ny=257), dict(pad=8), dict(sy=2), dict(dy=8)))):
            with self.subTest(task=task), self.assertRaises(ValueError):
                self.stream(task)
        with self.assertRaises(ValueError):
            program.assemble([load, dict(op='END')], sc_pe4=True)

    def test_move_dependency_spans(self):
        p = dict(nx=2, ny=2, sx=16, sy=64, dx=24, dy=64, pad=8)
        trans = dict(op='TRANS', src=0, dst=256, size=8, move=p)
        # Last source, last payload and last pad must all be protected.
        for task in (dict(op='LOAD', src=0, dst=80, size=8),
                     dict(op='LOAD', src=0, dst=344, size=8),
                     dict(op='STORE', src=352, dst=0, size=8)):
            with self.subTest(task=task):
                for a,b in ((task,trans), (trans,task)):
                    with self.assertRaises(ValueError):
                        program.validate_events(self.stream(a,b), bytes(512), fixture()[1])
                    program.validate_events(self.stream(a,dict(b,deps=1)), bytes(512), fixture()[1])

    def test_event_encoding_boundaries(self):
        loads = [dict(op='LOAD', src=0, dst=i*8, size=8, deps=0) for i in range(32)]
        loads[-1]['deps'] = 1 << 30
        fence = dict(op='WAIT', mode=15)
        code = self.stream(*loads, fence, loads[0])
        listing = program.disassemble(code, sc_pe4=True)
        self.assertEqual(listing[32]['deps'], 1 << 30)
        self.assertEqual(listing[34]['deps'], 0)
        self.assertEqual(program.assemble(listing, sc_pe4=True), code)
        with self.assertRaises(ValueError):
            program.disassemble(code)
        for bad in (loads+[loads[0]], [dict(loads[0], deps=1)],
                    [loads[0], dict(loads[1], deps=4)],
                    [loads[0], fence, dict(loads[1], deps=1)],
                    [loads[0], dict(op='WAIT', mode=1)]):
            with self.assertRaises(ValueError):
                self.stream(*bad)

    def test_parameter_and_config_overwrites(self):
        target = fixture()[1]
        image = encode(dict(opcode=5, flags=0, m=64, n=0, k=0, param=128,
                            a=program.LOCAL, b=program.LOCAL+64, c=program.LOCAL+128,
                            words10_12=[0]*3)) + bytes(128)
        add = dict(op='ADD', src=0)
        # An independent STORE targets part of ADD's 24-byte parameter block.
        store = dict(op='STORE', src=256, dst=144, size=8, deps=1)
        program.validate_events(self.stream(add, store), image, target)
        with self.assertRaises(ValueError):
            program.validate_events(self.stream(add, dict(store, deps=0)), image, target)
        # Configs are immutable even across event fences.
        overwrite = dict(store, dst=56, deps=0)
        with self.assertRaises(ValueError):
            program.validate_events(self.stream(overwrite, dict(op='WAIT', mode=15), add), image, target)

    def test_graph_crosses_event_boundary(self):
        package = test_program.ProgramTests.branch_package(side=92)
        for policy in ('auto', 'double'):
            meta, _, _ = self.check_graph(package, l1m_buffering=policy)
            listing = meta['listing']
            self.assertEqual((listing[33]['op'], listing[33]['mode']), ('WAIT', 15))
            self.assertEqual(listing[34]['deps'], 0)

    def test_mixed_engines(self):
        meta, _, _ = self.check_graph(compile_graph(*fixture()))
        self.assertTrue({'MATRIX', 'ADD', 'POOL', 'GEMV'} <= {i['op'] for i in meta['listing']})


if __name__ == '__main__':
    unittest.main()
