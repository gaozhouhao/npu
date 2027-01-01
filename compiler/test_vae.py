"""VAE ABI/rounding/dependency tests and short Queue 5 simulation fixtures."""
import argparse
import json
from pathlib import Path
import struct
import unittest

from program import assemble, validate_events
from target import decode, encode, validate_descriptor
from vae import (BINARY, BROADCAST, FP_INPUT, FP_OUTPUT, OPS, REDUCTIONS, compile_vae, descriptor,
                 parameters, reference, spans)


def vectors(count):
    # Exercise subnormals, signed zeros, cancellation, overflow, ties and NaNs.
    halves = [0, 0x8000, 1, 0x8001, 0x03ff, 0x0400, 0x7bff, 0xfbff,
              0x7c00, 0xfc00, 0x7d55, 0xfe00, 0x3800, 0x3e00, 0xbe00, 0x4100,
              0xbc00, 0x3c00, 0x1000, 0x3555, 0xd800, 0x57f0, 0x57f8, 0x1400]
    def half(i):
        return halves[i] if i < len(halves) else (i*4663+0x4234) & 65535

    return dict(a=('int8', bytes((i*73+128) & 255 for i in range(count))),
                b=('int8', bytes((i*179+127) & 255 for i in range(count))),
                x=('fp16', b''.join(struct.pack('<H', half(i)) for i in range(count))),
                y=('fp16', b''.join(struct.pack('<H', half(i*3+1)) for i in range(count))))


def cases():
    quant = dict(za=-7, zb=9, zc=13, ma=3, mb=5, shift=3)
    params = dict(add=quant, sub=quant, mul=dict(quant, shift=8),
                  clamp=dict(za=-45, zb=37), requant=dict(quant, shift=1),
                  quant=quant, dequant=quant)
    # Each operand crosses at least two 128-byte blocks, then ends in a partial beat.
    tasks = []
    for op in OPS[:18]:  # Preserve the pre-reduction 18-op fixture.
        args = ['x', 'y'] if op in FP_INPUT else ['a', 'b']
        node = dict(op=op, inputs=args[:2 if op in BINARY else 1], output=op)
        if op in params:
            node['params'] = params[op]
        tasks.append(node)
    yield 'vae_all', compile_vae(vectors(260), tasks)
    # Put the maximum in the 4-element tail. The large offset requires
    # subtraction before exp to avoid overflow even for moderate logits.
    x = [100+(i*13 % 31)/4 for i in range(131)] + [108]
    yield 'vae_softmax', compile_vae({'x': ('fp16', struct.pack('<132e', *x))}, [
        dict(op='softmax', inputs=['x'], output='prob')])
    # The second operation must see the rounded FP16 result, including
    # overflow to +Inf and underflow to +0 on extreme finite inputs.
    yield 'vae_exp_recip', compile_vae(vectors(132), [
        dict(op='exp', inputs=['x'], output='e'),
        dict(op='recip', inputs=['e'], output='r')])
    yield 'vae_tail', compile_vae(vectors(4), [
        dict(op='mul', inputs=['a', 'b'], output='p', params=dict(quant, ma=2**31-1, shift=62)),
        dict(op='to_f16', inputs=['p'], output='q'),
        dict(op='fsub', inputs=['q', 'x'], output='r'),
        dict(op='to_i8', inputs=['r'], output='s')])
    yield 'vae_events', compile_vae(vectors(4), [
        dict(op='abs', inputs=[f'z{i-1}' if i else 'a'], output=f'z{i}') for i in range(33)])
    yield 'vae_chain', compile_vae(vectors(132), [
        dict(op='sub', inputs=['a', 'b'], output='d', params=quant, relu=True),
        dict(op='dequant', inputs=['d'], output='h', params=dict(za=13, ma=1, shift=12)),
        dict(op='fmul', inputs=['h', 'x'], output='s'),
        dict(op='fadd', inputs=['s', 'y'], output='f'),
        dict(op='quant', inputs=['f'], output='q', params=dict(zc=-11, ma=7, shift=1)),
        dict(op='add', inputs=['a', 'q'], output='z', params=quant, relu=True)])


def configs(meta, image):
    start = meta['config_base']
    for i in range(meta['config_count']):
        addr = start+64*i
        yield decode(image[addr:addr+64])


def write_hex(path, data):
    path.write_text(''.join('%08x\n' % word for word, in struct.iter_unpack('<I', data)))


def write_cases(root):
    for name, (meta, image, code) in cases():
        path = root/name
        path.mkdir(parents=True, exist_ok=True)
        write_hex(path/'in.hex', image)
        (path/'program.bin').write_bytes(code)
        (path/'program.json').write_text(json.dumps(meta, indent=2)+'\n')
        expected = bytearray(image)
        with (path/'layers').open('w') as layers:
            for i, cmd in enumerate(configs(meta, image)):
                out = reference(cmd, expected)
                addr = cmd['c']
                expected[addr:addr+len(out)] = out
                filename = f'golden{i}.hex'
                write_hex(path/filename, out)
                print(i, 5, f'{addr:x}', len(out), filename, file=layers)
        (path/'expected.bin').write_bytes(expected)
        count, output = meta['config_count'], meta['output']
        args = ['+DDR_HEX=in.hex', f'+IMAGE_WORDS={len(image)//4}', f"+DESC_BASE={meta['base']:x}",
                f"+DESC_COUNT={meta['count']}", f'+LAYER_COUNT={count}', f'+CONFIG_COUNT={count}',
                f"+LOGITS_BASE={output['address']:x}", f"+LOGITS_COUNT={output['logical_bytes']}",
                '+LAYER_CHECKS=layers', '+DDR_DUMP=ddr.hex', '+MAX_CYCLES=3000000']
        (path/'args').write_text('\n'.join(args)+'\n')


class VaeTests(unittest.TestCase):
    def test_abi_and_byte_spans(self):
        cfg = dict(vae256=True)
        for i, op in enumerate(OPS):
            cmd = descriptor(op, 12, 4, 512, b=64 if op in BINARY else 0)
            self.assertEqual(decode(encode(cmd)), cmd)
            self.assertEqual(cmd['flags'], 2*i)
            sizes = validate_descriptor(cmd, cfg)
            self.assertEqual(sizes['a'], 24 if op in FP_INPUT else 12)
            self.assertEqual(sizes['c'], 8 if op in REDUCTIONS else 24 if op in FP_OUTPUT else 12)
            self.assertEqual('b' in sizes, op in BINARY)
            if op in BINARY:
                self.assertEqual(sizes['b'], 8 if op in BROADCAST else sizes['a'])
            self.assertEqual('param' in sizes, i in (0, 1, 2, 6, 8, 14, 15))
        self.assertEqual(encode(descriptor('add', 12, 4, 512, b=64, relu=True))[:4],
                         struct.pack('<I', 5 | 1 << 8))

    def test_invalid_precision_arity_range_and_legacy(self):
        cmd = descriptor('to_f16', 12, 4, 512)
        for changes in (dict(flags=2*len(OPS)), dict(flags=27), dict(m=0), dict(m=6), dict(a=2),
                        dict(c=2**64-16), dict(param=8), dict(b=32), dict(words10_12=[0, 4, 0])):
            with self.assertRaises(ValueError):
                validate_descriptor(dict(cmd, **changes), dict(vae256=True))
        with self.assertRaises(ValueError):
            validate_descriptor(cmd, {})
        for args in (dict(za=-129), dict(ma=2**31), dict(mb=-1), dict(shift=63)):
            with self.assertRaises(ValueError):
                parameters(**args)
        for task in (dict(op='fadd', inputs=['x', 'a']), dict(op='mul', inputs=['a']),
                     dict(op='exp', inputs=['a']), dict(op='recip', inputs=['x', 'y']),
                     dict(op='exp', inputs=['x'], params={}), dict(op='recip', inputs=['x'], relu=True),
                     dict(op='abs', inputs=['missing']), dict(op='relu', inputs=['a'], params={}),
                     dict(op='clamp', inputs=['a'], params=dict(za=2, zb=-3))):
            with self.assertRaises(ValueError):
                compile_vae(vectors(4), [dict(task, output='z')])

    def test_unary_fp16_abi_and_special_values(self):
        # +/-0, +/-Inf, signaling and quiet NaNs, smallest subnormal,
        # largest finite, and normal numbers that require rounding.
        raw = struct.pack('<12H', 0, 0x8000, 0x7c00, 0xfc00, 0x7d55, 0xfe00,
                          1, 0x8001, 0x7bff, 0xfbff, 0x3c00, 0xc200)
        for op, flags, expected in (
                ('exp', 32, (0x3c00, 0x3c00, 0x7c00, 0, 0x7e00, 0x7e00,
                             0x3c00, 0x3c00, 0x7c00, 0, 0x4170, 0x2a5f)),
                ('recip', 34, (0x7c00, 0xfc00, 0, 0x8000, 0x7e00, 0x7e00,
                               0x7c00, 0xfc00, 0x0100, 0x8100, 0x3c00, 0xb555))):
            cmd = descriptor(op, 12, 0, 24)
            self.assertEqual(cmd['flags'], flags)
            self.assertEqual(spans(cmd), dict(a=24, c=24))
            self.assertEqual(reference(cmd, raw+bytes(24)), struct.pack('<12H', *expected))
            for changes in (dict(flags=flags | 1), dict(b=4), dict(param=4)):
                with self.assertRaises(ValueError):
                    validate_descriptor(dict(cmd, **changes), dict(vae256=True))

    def test_unary_fp16_all_encodings(self):
        import numpy as np
        from reference_numpy import execute as numpy_execute
        raw = np.arange(65536, dtype='<u2').tobytes()
        image = raw+bytes(len(raw))
        for op in ('exp', 'recip'):
            cmd = descriptor(op, 65536, 0, len(raw))
            actual, _ = numpy_execute(image, encode(cmd), retain_traces=False)
            self.assertEqual(actual[len(raw):], reference(cmd, image), op)

    def test_reduction_numeric_and_shape(self):
        from reference_int8 import execute
        from reference_numpy import execute as numpy_execute

        def check(op, bits, want):
            raw = struct.pack(f'<{len(bits)}H', *bits)
            cmd = descriptor(op, len(bits), 0, len(raw))
            image = raw + b'\xaa'*12
            for model in (execute, numpy_execute):
                output, traces = model(image, encode(cmd))
                self.assertEqual(output, raw + struct.pack('<H', want)*4 + b'\xaa'*4)
                self.assertEqual(traces[0]['shape'], [4])

        for op in REDUCTIONS:
            check(op, [0xfe25, 0x7c01, 0x7fff, 0x7e00], 0x7e00)
            check(op, [0]*131+[0x7c01], 0x7e00)
            check(op, [0x8000]*8, 0 if op == 'reduce_sum' else 0x8000)
            check(op, [0x8000, 0]*4, 0x8000 if op == 'reduce_min' else 0)
        for op, want in (('reduce_sum', 0x7e00), ('reduce_max', 0x7c00), ('reduce_min', 0xfc00)):
            check(op, [0x7c00]+[0x3c00]*130+[0xfc00], want)
        check('reduce_sum', [0xfc00]+[0]*7, 0xfc00)
        check('reduce_sum', [0x7bff]*4, 0x7c00)
        check('reduce_sum', [0x3c00, 0x1000, 0, 0], 0x3c00)  # even lower tie
        check('reduce_sum', [0x3c01, 0x1000, 0, 0], 0x3c02)  # even upper tie
        # A tiny residual between opposite large sums must survive across banks.
        check('reduce_sum', [0x7bff]*32751+[1, 0]+[0xfbff]*32751, 1)

    def test_broadcast_single_slot(self):
        from reference_int8 import execute
        from reference_numpy import execute as numpy_execute
        a = struct.pack('<68e', *range(68))
        # Only the low half is consumed. The other halves are deliberately
        # different and the slot ends exactly at the end of memory.
        b = struct.pack('<4H', 0x4000, 0x7c01, 0xfc00, 0)
        for op, calc in (('fsub_scalar', lambda x: x-2), ('fmul_scalar', lambda x: x*2),
                         ('fadd_scalar', lambda x: x+2)):
            cmd = descriptor(op, 68, 0, len(a), b=2*len(a))
            expected = a+struct.pack('<68e', *map(calc, range(68)))+b
            for model in (execute, numpy_execute):
                memory, _ = model(a+bytes(len(a))+b, encode(cmd))
                self.assertEqual(memory, expected)

    def test_reduction_range_and_scalar_events(self):
        from program_events import dependencies, LOCAL, local_capacity
        top = LOCAL + local_capacity(5)
        for op in REDUCTIONS:
            with self.assertRaises(ValueError):
                descriptor(op, 65508, 0, 128)
            with self.assertRaises(ValueError):
                descriptor(op, 4, 0, 2**64-4)
            self.assertEqual(spans(descriptor(op, 128, 0, top-8))['c'], 8)
        for op in BROADCAST:
            self.assertEqual(spans(descriptor(op, 128, 0, 256, b=top-8))['b'], 8)
            with self.assertRaises(ValueError):
                descriptor(op, 128, 0, 256, b=2**64-4)
        # A write immediately after a scalar slot must not create a dependency.
        cmds = [descriptor('reduce_min', 68, 0, 160),
                descriptor('fadd_scalar', 68, 0, 320, b=160),
                descriptor('relu', 4, 136, 168)]
        image = bytes(512)+b''.join(map(encode, cmds))
        listing = [dict(op='ADD', src=512+i*64, dst=0, size=0) for i in range(3)]
        dependencies(listing, image, dict(vae256=True))
        self.assertEqual([item['deps'] for item in listing], [0, 1, 0])

    def test_scalar_footprints_match_dispatch(self):
        from program_events import LOCAL, local_capacity
        top = LOCAL + local_capacity(5)
        for b in (LOCAL-4, top-4, 2**64-8, 252, 508):
            with self.assertRaises(ValueError):
                descriptor('fsub_scalar', 128, 0, 256, b=b)
        for c in (LOCAL-4, top-4, 252):
            with self.assertRaises(ValueError):
                descriptor('reduce_sum', 128, 0, c)
        with self.assertRaises(ValueError):
            descriptor('dequant', 4, 0, 4, param=LOCAL)
        # Read-only operands may share an address.
        descriptor('fmul_scalar', 128, 0, 256, b=0)

    def test_softmax_lowering(self):
        import numpy as np
        from check_program import run_serial
        meta, image, code = dict(cases())['vae_softmax']
        cmds = list(configs(meta, image))
        self.assertEqual([c['flags'] for c in cmds], [36, 42, 32, 40, 34, 44])
        self.assertEqual([i['deps'] for i in meta['listing'][1:-1]], [0, 1, 2, 4, 8, 20])
        self.assertEqual([c['m'] for c in cmds], [132, 132, 132, 132, 4, 132])
        x = np.frombuffer(image, '<f2', 132).astype(np.float64)
        ref = np.exp(x - x.max())
        actual = np.frombuffer(run_serial(image, code), '<f2', 132, meta['output']['address'])
        np.testing.assert_allclose(actual, ref/ref.sum(), rtol=0.002, atol=1e-7)
        self.assertAlmostEqual(actual.sum(dtype=np.float64), 1.0, delta=0.001)
        for bad in (dict(op='softmax', inputs=['a']), dict(op='softmax', inputs=['x'], relu=True),
                    dict(op='softmax', inputs=['x'], params={}),
                    dict(op='fsub_scalar', inputs=['x', 'y'])):
            with self.assertRaises(ValueError):
                compile_vae(vectors(8), [dict(bad, output='p')])

    def test_rounding_and_cast(self):
        def result(op, payload, **p):
            cmd = descriptor(op, 4, 0, 48, param=8 if p else 0)
            return reference(cmd, bytearray(payload.ljust(8, b'\0')+parameters(**p)+bytes(32)))
        a = struct.pack('<4b', -3, -1, 1, 3)
        self.assertEqual(result('requant', a, shift=1), struct.pack('<4b', -2, -1, 1, 2))
        self.assertEqual(result('abs', bytes([128, 255, 0, 127])), bytes([127, 1, 0, 127]))
        x = struct.pack('<4e', -1.5, -0.5, 0.5, 1.5)
        self.assertEqual(result('quant', x, zc=3), bytes([1, 3, 3, 5]))
        self.assertEqual(result('to_i8', x), bytes([255, 0, 0, 1]))
        self.assertEqual(result('dequant', a, shift=1), x)
        self.assertEqual(result('quant', struct.pack('<4H', 0xfe01, 0x7c00, 0xfc00, 1), zc=8),
                         bytes([8, 127, 128, 8]))

    def test_reference_and_replay(self):
        from check_program import run_serial
        from reference_int8 import execute
        from reference_numpy import execute as numpy_execute
        for _, (meta, image, code) in cases():
            expected = bytearray(image)
            for cmd in configs(meta, image):
                addr, size = cmd['c'], spans(cmd)['c']
                expected[addr:addr+size] = reference(cmd, expected)
            for model in (execute, numpy_execute):
                self.assertEqual(run_serial(image, code, model, meta=meta), expected)

    def test_fp16_upper_half_and_no_phantom_reads(self):
        from program_events import dependencies
        # Only the upper half of the expanding write overlaps the later reader.
        cmds = [descriptor('to_f16', 16, 256, 320), descriptor('to_i8', 8, 336, 288),
                descriptor('relu', 4, 256, 0)]
        image = bytes(384)+b''.join(map(encode, cmds))
        listing = [dict(op='ADD', src=384+i*64, dst=0, size=0) for i in range(3)]
        dependencies(listing, image, dict(vae256=True))
        self.assertEqual([item['deps'] for item in listing], [0, 1, 0])

    def test_queue5_local_fp16_operand(self):
        from check_program import run_serial
        from program import LOCAL
        from target import FP16_MATRIX, QUEUE5_TARGET
        # Convert signed bytes to one resident half row. MATRIX consumes it
        # directly from the top of L1M, including an address above 64 KiB.
        local = LOCAL + 2**20 - 16
        cast = descriptor('to_f16', 8, 4, local)
        dot = dict(opcode=1, flags=FP16_MATRIX, m=1, n=1, k=16, a=local, b=16, c=32,
                   param=0, words10_12=[16, 16, 4])
        payload = bytearray(64)
        struct.pack_into('<8b', payload, 4, *range(-4, 4))
        struct.pack_into('<8e', payload, 16, *([0.5]*8))
        payload.extend(encode(cast)+encode(dot))
        args = [dict(op='QUEUE', mode=5), dict(op='ADD', src=64),
                dict(op='MATRIX', src=128, deps=1), dict(op='END')]
        code = assemble(args, sc_pe4=True)
        cfg = dict(QUEUE5_TARGET, vae256=True)
        validate_events(code, payload, cfg)
        result = run_serial(payload, code)
        self.assertEqual(struct.unpack_from('<f', result, 32)[0], -2.0)
        args[2]['deps'] = 0
        with self.assertRaisesRegex(ValueError, 'Missing event dependency'):
            validate_events(assemble(args, sc_pe4=True), payload, cfg)
        with self.assertRaises(ValueError):
            compile_vae(vectors(4), [dict(op='abs', inputs=['a'], output='z')],
                        target=dict(sc_bus_bits=64))

    def test_event_masks_and_reuse(self):
        meta, image, _ = compile_vae(vectors(4), [
            dict(op='abs', inputs=['z'+str(i-1) if i else 'a'], output='z'+str(i))
            for i in range(33)])
        listing = meta['listing']
        self.assertEqual(listing[0]['mode'], 5)
        self.assertEqual([item['op'] for item in listing[-3:]], ['WAIT', 'ADD', 'END'])
        self.assertEqual(listing[-2]['deps'], 0)
        self.assertEqual(listing[32]['deps'], 1 << 30)
        listing[2]['deps'] = 0
        with self.assertRaisesRegex(ValueError, 'Missing event dependency'):
            validate_events(assemble(listing, sc_pe4=True), image, dict(vae256=True))


if __name__ == '__main__':
    parser = argparse.ArgumentParser()
    parser.add_argument('--fixtures', type=Path)
    args, remaining = parser.parse_known_args()
    if args.fixtures:
        write_cases(args.fixtures)
    else:
        unittest.main(argv=['test_vae.py', *remaining])
