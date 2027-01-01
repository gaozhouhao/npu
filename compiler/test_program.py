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
                     instruction, validate_events)
from program_conv import pack4
from reference_int8 import execute
from target import decode, encode
from test_onnx_frontend import initializer, model, node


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
            first_a = decode(ddr[pos+64:pos+128])['a']
            if channels == 1:
                self.assertEqual(first_a, package[0]['regions']['big']['address'])
            else:
                self.assertGreaterEqual(first_a, LOCAL)
                self.assertGreater(meta['config_count'], 2)
                old, baseline, _ = compile_program(*package, whole_tensors=True)
                self.assertEqual(old['config_count'], 2)
                offset = old['config_base'] + 64
                self.assertEqual(decode(baseline[offset:offset+64])['a'],
                                 package[0]['regions']['big']['address'])
            listing = meta['listing']
            idx = next(i for i, item in enumerate(listing) if item['op'] == 'MATRIX')
            self.assertEqual(listing[idx+1]['op'], 'LOAD' if overlap else 'WAIT')
            self.assertEqual(listing[idx+2 if overlap else idx+1]['mode'], 9 if overlap else 8)

    @staticmethod
    def conv_package(h, w, ci, co, kernel=1, stride=1, pads=None, buffered=True):
        pads = [kernel//2]*4 if pads is None else pads
        oh = (h+pads[0]+pads[2]-kernel)//stride+1
        ow = (w+pads[1]+pads[3]-kernel)//stride+1
        graph = FixtureGraph(input=dict(name='x', shape=[h, w, ci]), output='y',
                             nodes=[dict(name='proj', op='Conv', inputs=['x'], output='y',
                                         shape=[oh, ow, co],
                                         attrs=dict(kernel=[kernel]*2, strides=[stride]*2, pads=pads),
                                         weights=dict(name='w', shape=[co, ci*kernel*kernel]))])
        cfg = dict(fixture()[1], conv_buf_enable=buffered, flexcross_p4=True)
        profile = benchmark_quantization(graph)
        profile['tensors']['x']['zero_point'] = -11
        data = bytes(((i*13+i//103) % 61-31) & 255 for i in range(h*w*ci))
        return compile_graph(graph, cfg, profile, data, benchmark_only=True)

    def check_tiled(self, package):
        from reference_numpy import execute as evaluate
        meta, ddr, code = compile_program(*package)
        self.assertGreater(meta['config_count'], 1)
        self.assertEqual(meta['config_layers'], [0]*meta['config_count'])
        self.assertEqual(ddr[:len(package[1])], package[1])
        expected, _ = evaluate(*package[1:])
        traces = []
        mem = run_serial(ddr, code, evaluate, traces.append, meta=meta)
        start = meta['output']['address']
        end = start + meta['output']['logical_bytes']
        self.assertEqual(len(traces), 1)
        self.assertEqual(mem[start:end], expected[start:end])
        self.assertEqual(bytes(v & 255 for v in traces[0]['values']), expected[start:end])
        configs = [decode(ddr[pos:pos+64]) for pos in range(meta['config_base'], meta['base'], 64)]
        self.assertTrue(all('conv_buf' not in x for x in configs))
        return meta, configs

    def test_row_ping_pong_and_capacity_fallback(self):
        package = self.conv_package(25, 48, 64, 64)
        meta, configs = self.check_tiled(package)
        self.assertEqual(len({x['b'] for x in configs}), 1)
        self.assertEqual(len({x['a'] for x in configs}), 2)
        self.assertEqual(sum(i['mode'] == 9 for i in meta['listing']), len(configs)-1)
        self.assertEqual(sum(i['size'] for i in meta['listing'] if i['op'] == 'LOAD'),
                         25*48*64 + 64*64)
        for a, b in zip(configs, configs[1:]):
            self.assertTrue(a['a'] + a['m']*64 <= b['a'] or b['a'] + b['m']*64 <= a['a'])
        _, baseline, code = compile_program(*package, whole_tensors=True)
        package[0]['target']['ddr_capacity_bytes'] = len(baseline)
        fallback, ddr, stream = compile_program(*package)
        self.assertTrue(fallback['whole_tensors'])
        self.assertEqual((ddr, stream), (baseline, code))

    def test_nonzero_boundary_and_halo(self):
        for kernel, stride in ((3, 1), (7, 2)):
            with self.subTest(kernel=kernel):
                package = self.conv_package(65, 64, 24, 16, kernel, stride)
                meta, configs = self.check_tiled(package)
                self.assertTrue(all(x['opcode'] == 2 and x['a'] >= LOCAL for x in configs))
                self.assertEqual(sum(x['m'] for x in configs), decode(package[2])['m'])
                self.assertTrue(all(i['mode'] != 9 for i in meta['listing']))

    def test_pointwise_strided_channel_groups(self):
        package = self.conv_package(24, 24, 128, 512, buffered=False)
        meta, configs = self.check_tiled(package)
        self.assertTrue(all(x['opcode'] == 1 and x['words10_12'] == [128, 128, 512]
                            and min(x['a'], x['b']) >= LOCAL for x in configs))
        self.assertGreater(len({x['param'] for x in configs}), 1)
        self.assertEqual(meta['layer_outputs'], [package[0]['regions']['y']['address']])
        # An overlapping group must fail even if the overwritten values match.
        from reference_numpy import execute as evaluate
        meta, ddr, code = compile_program(*package)
        image = bytearray(ddr)
        pos = meta['config_base'] + 64
        image[pos:pos+64] = encode(configs[0])
        with self.assertRaisesRegex(ValueError, 'Overlapping or missing'):
            run_serial(image, code, evaluate, lambda trace: None, meta=meta)

    def test_unsupported_width_retains_same_padding(self):
        # SAME_UPPER has one extra right column. A local VALID window would
        # yield the wrong output width, so keep the original descriptor.
        package = self.conv_package(64, 64, 24, 16, 3, 2, [0, 0, 1, 1])
        meta, image, _ = compile_program(*package)
        self.assertEqual(meta['config_count'], 1)
        pos = meta['config_base']
        self.assertEqual(decode(image[pos:pos+64])['words10_12'], decode(package[2])['words10_12'])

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

    def test_pe4_encoding_and_byte_order(self):
        self.assertEqual(pack4(bytes(range(64)), 8)[:8], bytes([0, 8, 16, 24, 1, 9, 17, 25]))
        for k in range(8, 257, 8):
            data = bytes((i*37+i//256) % 256 for i in range(8*k))
            listing = [dict(op='LOAD', size=len(data)),
                       dict(op='TRANS', dst=len(data), size=len(data), mode=3+k//8),
                       dict(op='STORE', src=len(data), size=len(data)), dict(op='END')]
            code = assemble(listing, sc_pe4=True)
            self.assertEqual(run_serial(data, code), pack4(data, k))
            self.assertEqual(assemble(disassemble(code, sc_pe4=True), sc_pe4=True), code)
            with self.assertRaises(ValueError):
                disassemble(code)
        for args in [('TRANS', 0, 32, 32, 5), ('TRANS', 0, 2048, 2048, 36),
                     ('MATRIX', 0, 0, 0, 3), ('GEMV', 0, 0, 0, 2)]:
            with self.assertRaises(ValueError):
                instruction(*args, sc_pe4=True)

    def test_dot4_instruction(self):
        code = assemble([dict(op='GEMV', src=64, mode=1), dict(op='END')], sc_pe4=True)
        self.assertEqual(code[:32], struct.pack('<8I', 0x4e500113, 1, 64, 0, 0, 0, 0, 0))
        self.assertEqual(assemble(disassemble(code, sc_pe4=True), sc_pe4=True), code)
        with self.assertRaises(ValueError):
            disassemble(code)
        with self.assertRaisesRegex(ValueError, 'SC PE4'):
            compile_program(*compile_graph(*fixture()), fc_engine='dot4')

    def test_fc_engines_share_image_and_events(self):
        # Two full A buffers, or a short final K block. The large weight
        # matrix stays in DDR. The smaller one is loaded into L1M.
        for k, n in ((2048, 33), (1032, 8)):
            graph = FixtureGraph(input=dict(name='x', shape=[1, 1, k]), output='y',
                                 nodes=[dict(name='fc', op='FullyConnected', inputs=['x'], output='y',
                                             shape=[n], weights=dict(name='w', shape=[n, k]))])
            data = bytes((i*13+i//257) % 256 for i in range(k))
            package = compile_graph(graph, fixture()[1], benchmark_quantization(graph), data,
                                    benchmark_only=True)
            expected, _ = execute(*package[1:])
            opts = dict(sc_pe4=True, queued=True, events=True)
            auto = compile_program(*package, **opts)
            self.assertEqual(compile_program(*package, **opts, fc_engine='dot4'), auto)
            self.assertEqual(compile_program(*package), compile_program(*package, fc_engine='dot8'))
            layout, = auto[0]['layout_plan']
            self.assertTrue(layout['shared_operands'])
            self.assertEqual((layout['a_resident_bytes'], layout['b_buffer_bytes']), (k, 1024))
            for engine, op, mode in [('dot4', 'GEMV', 1), ('dot8', 'GEMV', 0), ('gemm', 'MATRIX', 0)]:
                with self.subTest(engine=engine, k=k):
                    meta, image, code = compile_program(*package, **opts, fc_engine=engine)
                    self.assertEqual(meta['layout_plan'][0]['engine'], engine)
                    self.assertEqual(image[:meta['base']], auto[1][:auto[0]['base']])
                    task, = (i for i in meta['listing'] if i['op'] == op)
                    self.assertEqual((task['mode'], task['deps']), (mode, 1 if n == 33 else 3))
                    validate_events(code, image, package[0]['target'])
                    start = meta['output']['address']
                    actual = run_serial(image, code, meta=meta)
                    self.assertEqual(actual[start:start+n], expected[start:start+n])

    def test_queue_marker(self):
        marker = instruction('QUEUE', sc_pe4=True)
        self.assertEqual(marker, struct.pack('<8I', 0x4e500105, *([0]*7)))
        code = assemble([marker, dict(op='WAIT', mode=8), dict(op='END')], sc_pe4=True)
        self.assertEqual(assemble(disassemble(code, sc_pe4=True), sc_pe4=True), code)
        with self.assertRaises(ValueError):
            disassemble(code)
        for bad in (marker+code, instruction('WAIT', mode=1)+code):
            with self.assertRaisesRegex(ValueError, 'first'):
                disassemble(bad, sc_pe4=True)
        for field in ('src', 'dst', 'size', 'mode'):
            with self.assertRaises(ValueError):
                instruction('QUEUE', sc_pe4=True, **{field: 8})

    def check_pe4(self, package, force=False, queued=False):
        from reference_numpy import execute as evaluate
        meta, ddr, code = compile_program(*package, sc_pe4=True, force_trans=force, queued=queued)
        self.assertEqual(meta['input_layout'], 'hwc')
        pos = meta['input']['address']
        end = pos + meta['input']['logical_bytes']
        self.assertEqual(ddr[pos:end], package[1][pos:end])
        expected, golden = evaluate(*package[1:])
        traces = []
        actual = run_serial(ddr, code, evaluate, traces.append, meta=meta)
        self.assertEqual(len(traces), len(golden))
        for a, b in zip(traces, golden):
            self.assertEqual(list(a['values']), list(b['values']))
        pos = meta['output']['address']
        end = pos + meta['output']['logical_bytes']
        self.assertEqual(actual[pos:end], expected[pos:end])
        return meta

    def test_pe4_split_and_fallback(self):
        for shape in [(25, 48, 64, 64), (24, 24, 128, 512), (16, 16, 256, 8)]:
            package = self.conv_package(*shape, buffered=False)
            auto = self.check_pe4(package)
            layout = auto['layout_plan'][0]
            self.assertEqual(layout['weights_ddr'], decode(package[2])['b'])
            forced = self.check_pe4(package, True)
            if shape[3] == 512:
                self.assertEqual((layout['mode'], layout['reason']), (2, 'l1m_capacity'))
                self.assertFalse(any(op['op'] == 'TRANS' for op in auto['listing']))
                self.assertEqual(forced['layout_plan'][0]['reason'], 'l1m_capacity')
            else:
                self.assertEqual(layout['mode'], 1)
                self.assertGreater(auto['config_count'], 1)
                self.assertEqual(auto['listing'], forced['listing'])
                self.assertEqual(sum(op['size'] for op in auto['listing'] if op['op'] == 'TRANS'),
                                 auto['input']['logical_bytes'])
        for shape in [(7, 7, 8, 8), (2, 2, 264, 8), (2, 2, 8, 7), (2, 2, 16, 8, 3)]:
            package = self.conv_package(*shape)
            meta, ddr, code = compile_program(*package, sc_pe4=True)
            self.assertEqual(meta['layout_plan'][0]['layout'], 'legacy')
            self.assertEqual((ddr, code), compile_program(*package)[1:])

    def test_rgb_input_direct_hwc(self):
        for shape in [(8, 8, 3, 8), (16, 16, 3, 8, 7, 2)]:
            with self.subTest(shape=shape):
                meta = self.check_pe4(self.conv_package(*shape), queued=True)
                self.assertEqual(meta['layout_plan'][0]['layout'], 'legacy')
                self.assertFalse(any(op['op'] == 'TRANS' for op in meta['listing']))

    @staticmethod
    def branch_package(side=8, stem=False, mixed=False, alignment=8):
        class BranchGraph(FixtureGraph):
            def load_weights(self, node):
                n, k = node['weights']['shape']
                seed = {'stem': 3, 'left': 11, 'right': 29, 'wide': 19}[node['output']]
                return [(((o*13+j*(seed+o%3)+o*j//7+seed*2) % 37)-18)*0.008
                        for o in range(n) for j in range(k)]

        nodes = []
        def conv(name, src, n, kernel=1):
            nodes.append(dict(name=name, op='Conv', inputs=[src], output=name, shape=[side, side, n],
                              attrs=dict(kernel=[kernel]*2, strides=[1, 1], pads=[kernel//2]*4),
                              weights=dict(name=name+'.w', shape=[n, 32*kernel*kernel])))
        def add(name, a, b):
            nodes.append(dict(name=name, op='Add', inputs=[a, b], output=name, shape=[side, side, 16]))

        if stem:
            conv('stem', 'x', 32)
        src = 'stem' if stem else 'x'
        conv('left', src, 16)
        if mixed:
            conv('wide', src, 16, 3)
        conv('right', src, 16)
        add('sum', 'left', 'right')
        if mixed:
            add('y', 'sum', 'wide')
        graph = BranchGraph(input=dict(name='x', shape=[side, side, 32]), nodes=nodes,
                            output=nodes[-1]['output'])
        profile = benchmark_quantization(graph)
        for name, zp in [('x', -11), ('stem', 3), ('left', -2), ('right', 7), ('sum', 1)]:
            if name in profile['tensors']:
                profile['tensors'][name]['zero_point'] = zp
        data = bytes(((13*i+i//103) % 61-31) & 255 for i in range(side*side*32))
        cfg = dict(fixture()[1], alignment_bytes=alignment, flexcross_p4=True, conv_buf_enable=False)
        return compile_graph(graph, cfg, profile, data, benchmark_only=True)

    def test_pe4_shared_input_and_residual(self):
        package = self.branch_package()
        original = compile_program(*package)
        for force in (True, False):
            meta = self.check_pe4(package, force)
            self.assertEqual([op['mode'] for op in meta['listing'] if op['op'] == 'MATRIX'],
                             [1, 1])
            trans, = [op for op in meta['listing'] if op['op'] == 'TRANS']
            self.assertEqual(meta['merged_loads'], 1)
            self.assertEqual([op['size'] for op in meta['listing'] if op['op'] == 'LOAD'],
                             [1024, 2048])
            a, b = meta['layout_plan'][:2]
            self.assertEqual(b['b_l1m'], a['b_l1m']+512)
            self.assertEqual(b['weights_ddr'], a['weights_ddr']+512)
            self.assertEqual(a['source'], 'hwc_ddr')
            self.assertEqual((trans['src'], trans['dst'], trans['size']),
                             (a['raw_l1m'], a['a_l1m'], 2048))
            self.assertEqual(b['a_l1m'], a['a_l1m'])
            self.assertEqual(b['source'], 'pe4_l1m')
            self.assertEqual(b['trans_bytes'], 0)
        self.assertEqual(compile_program(*package), original)

    def test_queued_branches(self):
        for stem in (False, True):
            package = self.branch_package(stem=stem)
            for force in (False, True):
                with self.subTest(stem=stem, force=force):
                    old, image, _ = compile_program(*package, sc_pe4=True, force_trans=force)
                    meta = self.check_pe4(package, force, queued=True)
                    self.assertTrue(meta['queued'])
                    self.assertEqual(meta['target_isa'], 'systemc-pe4-queued-v1')
                    self.assertEqual(meta['listing'][0]['op'], 'QUEUE')
                    self.assertEqual(meta['listing'][1:], [item for item in old['listing']
                                                           if item['op'] != 'WAIT'])
                    self.assertEqual(meta['removed_waits'], old['count'] - meta['count'] + 1)
                    self.assertEqual(meta['layout_plan'], old['layout_plan'])
                    self.assertEqual(meta['image_bytes'], len(image) - (meta['removed_waits']-1)*32)

    def test_queued_target_and_capacity(self):
        package = self.branch_package()
        with self.assertRaisesRegex(ValueError, 'SC PE4'):
            compile_program(*package, queued=True)
        cfg = package[0]['target']
        result = compile_program(*package, sc_pe4=True, queued=True)
        cfg['ddr_capacity_bytes'] = len(result[1])
        self.assertEqual(compile_program(*package, sc_pe4=True, queued=True), result)
        cfg['ddr_capacity_bytes'] -= 1
        with self.assertRaisesRegex(ValueError, 'capacity'):
            compile_program(*package, sc_pe4=True, queued=True)

    def test_pe4_dynamic_fanout(self):
        package = self.branch_package(stem=True)
        auto = self.check_pe4(package)
        self.assertEqual([x['mode'] for x in auto['layout_plan'][:3]], [1, 2, 2])
        self.assertEqual([op['size'] for op in auto['listing'] if op['op'] == 'TRANS'], [2048])
        forced = self.check_pe4(package, True)
        self.assertEqual([op['size'] for op in forced['listing'] if op['op'] == 'TRANS'], [2048, 2048])
        a, b = forced['layout_plan'][1:3]
        self.assertEqual(a['retain_until'], 2)
        self.assertEqual(a['a_l1m'], b['a_l1m'])
        self.assertEqual(LOCAL | a['raw_l1m'], forced['layer_outputs'][0])

    def test_pe4_mixed_consumers(self):
        for stem in (False, True):
            package = self.branch_package(stem=stem, mixed=True)
            auto = self.check_pe4(package)
            self.assertEqual(auto['layout_plan'][int(stem)]['mode'], 2 if stem else 1)
            forced = self.check_pe4(package, True)
            self.assertEqual(forced['merged_loads'], 0)
            a, wide, b = forced['layout_plan'][int(stem):int(stem)+3]
            self.assertEqual(wide['layout'], 'legacy')
            self.assertEqual(a['retain_hwc_until'], wide['layer'])
            self.assertEqual(a['retain_until'], b['layer'])
            self.assertEqual(a['a_l1m'], b['a_l1m'])
            self.assertNotEqual(a['raw_l1m'], a['a_l1m'])
            self.assertEqual(sum(op['op'] == 'TRANS' for op in forced['listing']), 1+int(stem))

    def test_pe4_partial_and_padded(self):
        # Two 32 KiB activation views plus B exceed L1M. Never reuse the
        # last slice as a complete tensor on the other branch.
        meta = self.check_pe4(self.branch_package(side=32), True)
        self.assertTrue(all(p['tiles'] > 1 and 'retain_until' not in p
                            for p in meta['layout_plan'][:2]))
        self.assertEqual(sum(op['size'] for op in meta['listing'] if op['op'] == 'TRANS'), 65536)
        # Parameter padding leaves a gap in DDR. Keep both weight LOADs.
        meta = self.check_pe4(self.branch_package(alignment=64), True)
        self.assertEqual(meta['merged_loads'], 0)
        self.assertEqual(sum(op['op'] == 'LOAD' for op in meta['listing']), 3)
        self.assertEqual(sum(op['op'] == 'TRANS' for op in meta['listing']), 1)

    def test_pe4_onnx_cli(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp)
            onnx = path/'proj.onnx'
            onnx.write_bytes(model([node('Conv', ['input', 'w'], 'out')],
                                   [initializer('w', [4, 8, 1, 1], [0.1, -0.2]*16)],
                                   [1, 8, 2, 2], [('out', [1, 4, 2, 2])]))
            args = [sys.executable, str(Path(__file__).with_name('compile_onnx.py')),
                    'compile', '--model', str(onnx), '--out', tmp,
                    '--benchmark-only', '--program', '--program-sc-pe4']
            subprocess.check_output(args)
            meta = json.loads((path/'program.json').read_text())
            self.assertEqual(meta['target_isa'], 'systemc-pe4-v1')
            self.assertEqual(meta['input_layout'], 'hwc')
            self.assertEqual([op['size'] for op in meta['listing'] if op['op'] == 'TRANS'], [32])
            ddr = (path/'program.ddr.bin').read_bytes()
            pos = meta['input']['address']
            self.assertEqual(ddr[pos:pos+32], (path/'input.bin').read_bytes())
            subprocess.check_output(args+['--program-queued'])
            queued = json.loads((path/'program.json').read_text())
            self.assertEqual(queued['listing'][0]['op'], 'QUEUE')
            self.assertEqual((path/'program.ddr.bin').read_bytes()[:meta['base']], ddr[:meta['base']])

    def test_invalid_graph_or_capacity(self):
        plan, image, desc = compile_graph(*fixture())
        with self.assertRaisesRegex(ValueError, 'tiles4x4'):
            compile_program(plan, image, desc, 'tiles4x4')
        with self.assertRaisesRegex(ValueError, 'mismatch'):
            compile_program(plan, image, desc[::-1])
        plan['target']['ddr_capacity_bytes'] = len(image)
        with self.assertRaisesRegex(ValueError, 'capacity'):
            compile_program(plan, image, desc)


class WideProgramTests(unittest.TestCase):
    opts = dict(sc_pe4=True, queued=True, events=True, sc_dot_lanes=4, sc_bus_bits=256)

    def test_array_geometries_and_replay(self):
        from reference_numpy import execute as numpy_reference
        package = ProgramTests.conv_package(3, 5, 29, 9, kernel=3, buffered=False)
        expected, _ = numpy_reference(*package[1:])
        # K=261 exercises the last five bytes in a second K block.
        for marker, side, bus, kib, lanes in [(1,4,64,64,1), (2,16,64,64,1), (3,16,256,64,1),
                                             (4,16,256,1024,1), (5,4,256,1024,4)]:
            opts = dict(self.opts, sc_pe_size=side, sc_bus_bits=bus,
                        sc_l1m_kib=kib, sc_dot_lanes=lanes)
            meta, image, code = compile_program(*package, **opts)
            self.assertEqual(meta['listing'][0]['mode'], marker)
            self.assertEqual(meta['matrix_k_steps'], ((15+side-1)//side)*((9+side-1)//side)*
                             ((261+lanes-1)//lanes))
            loop, = (r['loop'] for r in meta['listing'] if r['op'] == 'MATRIX')
            self.assertEqual((loop['kt'], loop['tail_k']), (2, 5))
            cfg = dict(package[0]['target'], pe_rows=side, pe_cols=side, **opts)
            validate_events(code, image, cfg)
            actual = run_serial(image, code, numpy_reference, meta=meta)
            lo = meta['output']['address']
            self.assertEqual(actual[lo:lo+135], expected[lo:lo+135])
        self.assertEqual(package[0]['target']['pe_rows'], 4)

    def test_queue5_hwc_and_pointwise(self):
        package = ProgramTests.conv_package(4, 4, 16, 8)
        meta, image, code = compile_program(*package, **self.opts)
        task, = (r for r in meta['listing'] if r['op'] == 'MATRIX')
        cfg = decode(image[task['src']:task['src']+64])
        self.assertEqual((task['mode'], cfg['opcode'], cfg['words10_12']), (0, 1, [16, 16, 8]))
        self.assertFalse(any(r['op'] == 'TRANS' for r in meta['listing']))
        self.assertEqual((meta['operand_bits'], meta['peak_macs']), (128, 64))
        lo = meta['output']['address']
        self.assertEqual(run_serial(image, code)[lo:lo+128], execute(*package[1:])[0][lo:lo+128])

    def test_queue5_nd_last_local_word(self):
        dst = 2**20-32
        move = dict(nx=2, ny=2, sx=16, sy=32, dx=8, dy=16, pad=0)
        load = dict(op='LOAD', src=0, dst=dst, size=8, move=move)
        records = [dict(op='QUEUE', mode=5), load, dict(op='STORE', src=dst, dst=64, size=32, deps=1),
                   dict(op='END')]
        code = assemble(records, sc_pe4=True)
        payload = bytes(range(96))
        self.assertEqual(assemble(disassemble(code, sc_pe4=True), sc_pe4=True), code)
        self.assertEqual(run_serial(payload, code)[64:], b''.join(payload[i:i+8] for i in range(0,64,16)))
        for mode, address in ((5, dst+8), (1, dst), (3, dst)):
            records[0]['mode'], load['dst'] = mode, address
            with self.assertRaises(ValueError):
                assemble(records, sc_pe4=True)

    def test_queue5_rejects_wrong_geometry_and_packing(self):
        package = ProgramTests.conv_package(2, 2, 16, 8)
        for change in (dict(sc_pe_size=16), dict(sc_bus_bits=64), dict(sc_l1m_kib=64),
                       dict(force_trans=True), dict(events=False)):
            with self.assertRaises(ValueError):
                compile_program(*package, **dict(self.opts, **change))
        with self.assertRaises(ValueError):
            assemble([dict(op='QUEUE', mode=5), dict(op='MATRIX', mode=1), dict(op='END')],
                     sc_pe4=True)

    def test_wide_fc_lowering(self):
        package = compile_graph(*fixture())
        for engine, kind, mode in [('auto', 'GEMV', 1), ('dot8', 'GEMV', 0), ('gemm', 'MATRIX', 0)]:
            meta, image, code = compile_program(*package, fc_engine=engine, **self.opts)
            final = [r for r in meta['listing'] if r['op'] in ('GEMV', 'MATRIX')][-1]
            self.assertEqual((final['op'], final['mode']), (kind, mode))
            addr = meta['output']['address']
            self.assertEqual(run_serial(image, code)[addr:addr+10], execute(*package[1:])[0][addr:addr+10])


if __name__ == '__main__':
    unittest.main()
