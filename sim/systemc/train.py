"""Collect GCC execution counts on two short, self-checking programs."""
import argparse
from pathlib import Path
import subprocess
import sys
import tempfile

import numpy as np

ROOT = Path(__file__).resolve().parents[2]
sys.path[:0] = [str(ROOT / 'scripts/model'), str(ROOT / 'compiler')]
from conv_buf import B_STATIONARY, MULTI_K_A_REUSE
from program import LOCAL, WAIT_COMPUTE, WAIT_LOAD, assemble, instruction as insn
from run_graph_model import read_dump, write_hex
from target import encode


def prepare(work, conv, holdout=False):
    a, b, c = 4096, 40960, 98304
    image = bytearray(163840)
    n = 48 if holdout else 64
    flags = B_STATIONARY if holdout else MULTI_K_A_REUSE

    def tensor(count):
        peak = 13 if holdout else 9
        return (np.arange(count) % (2*peak+1) - peak).astype('i1')

    if conv:
        # One HWC image in L1M, DDR weights, 3x3 stride one, no padding.
        h = 14 if holdout else 12
        op, m, k = 2, (h-2)**2, 576
        pixels = tensor(h*h*64).reshape(h, h, 64)
        rows = np.vstack([pixels[i:i+3, j:j+3].ravel() for i in range(h-2) for j in range(h-2)])
        shape = [h << 16 | h, 0x03030040, 0x101]
    else:
        op = 1
        m, k = (96, 320) if holdout else (112, 256)
        rows = pixels = tensor(m*k).reshape(m, k)
        shape = [k, k, 4*n]

    weights = tensor(n*k).reshape(n, k)
    instructions = [insn('LOAD', a, 0, pixels.size)]
    if not conv:
        instructions.append(insn('LOAD', b, 32768, weights.size))
    instructions.extend([insn('WAIT', mode=WAIT_LOAD), insn('MATRIX', 512)])
    if not conv:
        instructions.append(insn('LOAD', a, 49152, 8192))  # Independent prefetch.
    wait = WAIT_COMPUTE if conv else WAIT_COMPUTE | WAIT_LOAD
    instructions.extend([insn('WAIT', mode=wait), insn('END')])
    code = assemble(instructions)
    image[:len(code)] = code
    image[512:576] = encode(dict(opcode=op, flags=flags, m=m, n=n, k=k, a=LOCAL,
                                 b=b if conv else LOCAL+32768, c=c, param=0, words10_12=shape))
    image[a:a+pixels.size] = pixels.tobytes()
    image[b:b+weights.size] = weights.tobytes()
    write_hex(work/'in.hex', image)
    expected = (rows.astype('<i4') @ weights.T).astype('<i4').tobytes()
    image[c:c+len(expected)] = expected
    write_hex(work/'out.hex', expected)
    (work/'layers').write_text(f'0 0 {op} {c:x} 1\n0 {op} {c:x} {len(expected)} out.hex\n')
    args = ['+DDR_HEX=in.hex', f'+IMAGE_WORDS={len(image)//4}', '+DESC_BASE=0',
            f'+DESC_COUNT={len(instructions)}', '+LAYER_COUNT=1', '+CONFIG_COUNT=1',
            f'+LOGITS_BASE={c:x}', '+LOGITS_COUNT=1', '+LAYER_CHECKS=layers',
            '+DDR_DUMP=ddr.hex', '+MAX_CYCLES=3000000']
    return args, image


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('executable', type=Path)
    parser.add_argument('--holdout', action='store_true',
                        help='Test different shapes, inputs and B residency after building.')
    options = parser.parse_args()
    for conv in (False, True):
        with tempfile.TemporaryDirectory() as folder:
            work = Path(folder)
            args, expected = prepare(work, conv, options.holdout)
            subprocess.run([options.executable.resolve(), *args], cwd=work, check=True)
            if read_dump(work/'ddr.hex') != expected:
                raise ValueError('SystemC profile test DDR mismatch')
