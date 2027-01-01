"""Golden arithmetic, format checks and reproducible QUEUE 5 RTL fixtures."""
import sys
import tempfile
import unittest
from pathlib import Path

import numpy as np

from check_program import run_serial
from fp16_matrix import (TARGET, compile_matrix, matrix_program, operands_from_onnx,
                         pack_matrix, write_matrix, write_program)
from reference_numpy import fp16_dot, _half_integer, _round_block
from target import decode, validate_descriptor
from test_onnx_frontend import initializer, model, node


def fixture_matrices():
    yield 'demo', [[1.5, -.5, 1]], [[2, 1.5, -4]]
    tiny, big = 2.**-24, 65504.
    yield 'cancel', [[big, big, tiny], [1, 1, -1], [-big, big, -tiny]], [
        [big, -big, tiny], [1, 2.**-14, 1], [-big, -big, tiny], [1, -2, 3], [0, 1, -1]]
    yield 'special', [[np.inf, 1], [-np.inf, 1], [0, -0.], [1, np.inf]], [
        [1, -np.inf], [0, 1], [np.nan, 1], [-2, 1]]
    yield 'limit', np.full((4, 128), big), np.array([[v]*128 for v in [big, -big, tiny, -tiny]])
    # Parallel products immediately above and below a rounding midpoint.
    yield 'round', [[1, 2.**-12, tiny], [1, 2.**-12, -tiny]], [
        [1, 2.**-12, 0], [1, 2.**-12, tiny], [1, 3.*2.**-12, 0]]
    rng = np.random.default_rng(516)
    for name, m, n, k in [('tail', 5, 7, 127), ('cross', 1, 3, 129),
                          ('reuse_a', 4, 17, 257), ('reuse_b', 17, 4, 383)]:
        yield name, rng.normal(size=(m, k)), rng.normal(size=(n, k))


def mixed_fixture():
    """Switch from DOT4 to DOT2 and back without WAIT or overlapping tensors."""
    rng = np.random.default_rng(85)
    meta, image, half = pack_matrix(rng.normal(size=(4, 129)), rng.normal(size=(4, 129)))
    integers = []
    for shift in [2, 4]:
        start = len(image)
        image.extend(rng.integers(-8, 8, size=(8, 16), dtype=np.int8).tobytes())
        image.extend(np.array([1, shift, 0, 0], dtype='<u4').tobytes())
        image.extend(bytes(48))  # 16 output bytes and alignment
        integers.append(dict(opcode=1, flags=2, m=4, n=4, k=16, a=start, b=start+64,
                             c=start+144, param=start+128, words10_12=[16, 16, 4]))
    return matrix_program(meta, image, [integers[0], half, integers[1]])


class MatrixTests(unittest.TestCase):
    def test_mixed(self):
        meta, image, code = mixed_fixture()
        self.assertEqual((meta['matrix_k_steps'], meta['fp16_k_steps']), (73, 65))
        self.assertEqual(meta['layer_output_bytes'], [16, 64, 16])
        traces = []
        result = run_serial(image, code, observe=traces.append, meta=meta)
        self.assertEqual([trace['index'] for trace in traces], [0, 1, 2])
        with tempfile.TemporaryDirectory() as tmp:
            write_program(tmp, meta, image, code)
            self.assertEqual((Path(tmp)/'expected.ddr.bin').read_bytes(), result)

    def test_program(self):
        for name, a, b in fixture_matrices():
            with self.subTest(name=name):
                meta, image, code = compile_matrix(a, b)
                out = meta['output']
                a, b = np.asarray(a, '<f2'), np.asarray(b, '<f2')
                result = run_serial(image, code, meta=meta)
                lo = out['address']
                self.assertEqual(result[lo:lo+out['logical_bytes']], fp16_dot(a, b).tobytes())
                self.assertEqual(meta['matrix_k_steps'],
                                 ((len(a)+3)//4)*((len(b)+3)//4)*((a.shape[1]+1)//2))
                if name.startswith('reuse'):
                    self.assertEqual(meta['listing'][1]['loop']['resident'], name[-1].upper())

    def test_numeric_edges(self):
        cases = {name: fp16_dot(np.array(a, '<f2'), np.array(b, '<f2'))
                 for name, a, b in fixture_matrices()}
        self.assertEqual(cases['demo'][0, 0], -1.75)
        self.assertEqual(cases['cancel'][0, 0], 2.**-48)
        self.assertEqual(cases['limit'][0, 1], -(65504.**2)*128)
        np.testing.assert_array_equal(cases['round'].view('<u4') - 0x3f800000,
                                      [[0, 1, 2], [0, 0, 2]])
        np.testing.assert_array_equal(cases['special'][0].view('<u4'),
                                      [0x7fc00000, 0x7fc00000, 0x7fc00000, 0xff800000])
        a = np.zeros((1, 129), '<f2')
        a[0, [0, 1, 128]] = [1, 2.**-12, 1]
        b = a.copy()
        b[0, -1] = -1
        self.assertEqual(fp16_dot(a, b)[0, 0], 0)  # first block midpoint rounds to 1

    def test_integer_dot_matches_unbounded_oracle(self):
        # Cover a midpoint perturbed below binary64 resolution and both
        # sides of the 128-term signed accumulator capacity bound.
        tiny = 2.**-24
        left = np.array([[8, 2.**-9, tiny]], dtype='<f2')
        right = np.array([[8, 2.**-9, sign*tiny] for sign in (-1, 0, 1)], dtype='<f2')
        np.testing.assert_array_equal(fp16_dot(left, right).view('<u4') - 0x42800000, [[0, 0, 1]])
        rng = np.random.default_rng(165)
        for scale in (2.**-12, 1., 15.99, 16., 65504.):
            a = rng.uniform(-scale, scale, size=(9, 281)).astype('<f2')
            b = rng.uniform(-scale, scale, size=(7, 281)).astype('<f2')
            a[0, :128] = b[0, :128] = scale
            reference = np.zeros((len(a), len(b)), dtype='<f4')
            fixed = np.frompyfunc(_half_integer, 1, 1)
            for k in range(0, a.shape[1], 128):
                dots = fixed(a[:, k:k+128]) @ fixed(b[:, k:k+128]).T
                reference += np.frompyfunc(_round_block, 1, 1)(dots).astype('<f4')
            np.testing.assert_array_equal(fp16_dot(a, b).view('<u4'), reference.view('<u4'))

    def test_reject_malformed(self):
        meta, image, _ = compile_matrix([[1]], [[2]])
        desc = decode(image[meta['config_base']:meta['base']])
        for change in (dict(opcode=2), dict(flags=0x101), dict(flags=0x102), dict(k=1)):
            with self.assertRaises(ValueError):
                validate_descriptor(dict(desc, **change), TARGET)
        with self.assertRaises(ValueError):
            validate_descriptor(desc, dict(TARGET, sc_dot_lanes=1))

    def test_onnx(self):
        x = np.array([[[[3]], [[4]]]])
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp)/'fc.onnx'
            path.write_bytes(model([node('Flatten', ['input'], 'flat'),
                                    node('Gemm', ['flat', 'w', 'bias'], 'y', dict(transB=1))],
                                   [initializer('w', [1, 2], [2, -2]), initializer('bias', [1], [.25])],
                                   input_shape=list(x.shape), outputs=[('y', [1, 1])]))
            meta, image, code = compile_matrix(*operands_from_onnx(path, x))
            self.assertEqual(meta['k_bytes'], 6)
            result = run_serial(image, code)
            self.assertEqual(np.frombuffer(result, '<f4', 1, meta['output']['address'])[0], -1.75)
            path.write_bytes(model([node('Conv', ['input', 'w'], 'y', dict(strides=[2, 2]))],
                                   [initializer('w', [1, 2, 1, 1], [1, -1])],
                                   outputs=[('y', [1, 1, 2, 2])]))
            x = np.arange(18).reshape(1, 2, 3, 3)
            a, b, bias = operands_from_onnx(path, x)
            np.testing.assert_array_equal(a, [[0, 9], [2, 11], [6, 15], [8, 17]])
            np.testing.assert_array_equal(b, [[1, -1]])
            self.assertIsNone(bias)


if __name__ == '__main__':
    if len(sys.argv) == 3 and sys.argv[1] == '--fixtures':
        for name, a, b in fixture_matrices():
            meta = write_matrix(Path(sys.argv[2])/name, a, b)
            print(name, meta['image_bytes'], meta['listing'][1]['loop'])
    elif len(sys.argv) == 3 and sys.argv[1] == '--mixed':
        meta = write_program(Path(sys.argv[2])/'mixed', *mixed_fixture())
        print('mixed', meta['image_bytes'], meta['fp16_k_steps'], 'DOT2 groups')
    else:
        unittest.main()
