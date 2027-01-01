"""Check the four INT8 / two FP16 slice against independent NumPy arithmetic.

Run with VERILATOR=verilator python3 sim/tb/unit/compute/vae/check.py [--sc].
The optional --sc also checks the DPI slice with the same 1,048,576 vectors.
"""
import argparse
import itertools
import os
from pathlib import Path
import subprocess
import tempfile

import numpy as np

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[4]
COUNT = 1 << 16
HALF_EDGES = (0, 0x8000, 1, 3, 0x3ff, 0x400, 0x1000, 0x3800, 0x3c00,
              0x4000, 0x7bff, 0x7c00, 0x7c01, 0x7e00, 0x8001, 0x8400,
              0xbc00, 0xfc00, 0xffff)


def vectors(op):
    rng = np.random.default_rng(12471+op)

    def draw(low, high):
        return rng.integers(low, high, size=(COUNT, 1), dtype=np.int64)

    rows = np.zeros((COUNT, 11), dtype=np.uint32)
    rows[:, 0] = op
    pa, pb = draw(0, 2**32).astype(np.uint32), draw(0, 2**32).astype(np.uint32)
    if op in (9, 10, 11):
        pairs = np.array(list(itertools.product(HALF_EDGES, repeat=2)))
        pa[:len(pairs), 0], pb[:len(pairs), 0] = pairs.T
    if op in (12, 14):  # Every half encoding, including both signed zeros.
        pa[:, 0] = np.arange(COUNT)
    rows[:, 2:4] = np.column_stack((pa, pb))
    a, b = pa.view(np.int8).astype(np.int64), pb.view(np.int8).astype(np.int64)
    f, g = pa.view(np.float16).astype(np.float64), pb.view(np.float16).astype(np.float64)
    za, zb, zc = draw(-128, 128), draw(-128, 128), draw(-128, 128)
    if op == 6:
        za, zb = np.minimum(za, zb), np.maximum(za, zb)
    # Mix full-range scales, small coefficients, zero, and limiting values.
    ma, mb, shift = draw(0, 2**31), draw(0, 2**31), draw(0, 63)
    ma[::2] %= 64
    mb[::2] %= 64
    shift[::2] %= 18
    ma[::17] = mb[::13] = 2**31-1
    relu = draw(0, 2) if op in (0, 1, 2, 8) else 0
    rows[:, 1:2] = relu
    rows[:, 4:10] = np.column_stack((za, zb, zc, ma, mb, shift))

    if op in (0, 1, 2, 8):
        value = (a-za)*ma
        if op in (0, 1):
            value += (b-zb)*mb*(1 if op == 0 else -1)
        elif op == 2:
            value *= b-zb
        y = ((np.abs(value)+((1 << shift) >> 1)) >> shift)*np.sign(value)+zc
        y = np.where(relu, np.maximum(y, zc), y)
    elif op == 3:
        y = np.maximum(a, b)
    elif op == 4:
        y = np.minimum(a, b)
    elif op == 5:
        y = np.maximum(a, 0)
    elif op == 6:
        y = np.clip(a, za, zb)
    elif op == 7:
        y = np.abs(a)
    elif op == 9:
        y = f+g
    elif op == 10:
        y = f-g
    elif op == 11:
        y = f*g
    elif op == 12:
        y = np.nan_to_num(np.trunc(f))
    elif op == 13:
        y = a[:, :2]
    elif op == 14:
        scaled = np.where(np.isinf(f), f, np.ldexp(f*ma, -shift))
        y = np.nan_to_num(np.rint(scaled))+zc
    else:
        y = np.ldexp((a[:, :2]-za)*ma, -shift)

    if op in (9, 10, 11, 13, 15):
        bits = np.ascontiguousarray(y, np.float16).view(np.uint16)
        bits[np.isnan(y)] = 0x7e00
        rows[:, 10:] = bits.view(np.uint32)
    else:
        bits = np.clip(y, -128, 127).astype(np.int8)
        rows[:, 10:] = bits.view(np.uint16 if op in (12, 14) else np.uint32)
    return rows.tobytes()


def run(folder, sources):
    with tempfile.TemporaryDirectory(prefix='vae-') as build:
        subprocess.run([os.getenv('VERILATOR', 'verilator'), '--cc', '--exe', '--build',
                        '-j', os.getenv('JOBS', '2'), '--Mdir', build, '--top-module',
                        'vae_slice', *[ROOT/folder/file for file in sources], HERE/'drive.cpp'],
                       check=True)
        with np.errstate(invalid='ignore', over='ignore', under='ignore'):
            for op in range(16):
                subprocess.run([Path(build)/'Vvae_slice'], input=vectors(op), check=True)
        print(f'PASS {folder} VAE slice, 16 operations × {COUNT} vectors', flush=True)


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--sc', action='store_true', help='also run the SystemC DPI variant')
    args = parser.parse_args()
    run('rtl/compute', ['vae_pkg.sv', 'vae_slice.sv'])
    if args.sc:
        run('sim/systemc', ['vae_slice.sv', 'vae_slice.cpp'])
