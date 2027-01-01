"""Make independent VAE engine requests with compiler-encoded descriptor bytes."""
import random
import struct
import sys

from target import encode
from vae import BINARY, FUSED, OPS, PARAMETRIC, descriptor, parameters, reference, spans


def emit(cmd, image, fault=0, bad=None):
    sizes = spans(cmd)
    out = reference(cmd, image)
    if bad:
        bad(cmd, image)
    # Host buffer offsets are small. Map all live addresses above 4 GiB
    # to catch address truncation in a request or in the ping-pong state.
    for name in sizes:
        if cmd[name] < 2**32:
            cmd[name] += 2**32
    sys.stdout.buffer.write(struct.pack('<6I', fault, len(image),
                                        *(sizes.get(k, 0) for k in ('a', 'b', 'param', 'c'))))
    sys.stdout.buffer.write(encode(cmd) + image + out)


def example(op, n, relu=False):
    # Include page crossings, each four-byte offset and nonzero masked bytes.
    a, b, c, p = [k*4096 - rng.randrange(1, 9)*4 for k in range(1, 5)]
    cmd = descriptor(op, n, a, c, b=b if op in BINARY else 0,
                     param=p if op in PARAMETRIC else 0, relu=relu)
    image = bytearray(rng.randbytes(p+32))
    image[p:p+24] = parameters(-11, 23, -7, 5, 3, 3)
    return cmd, image


if __name__ == '__main__':
    rng = random.Random(0x256)
    for op in OPS:
        for n in (4, 8, 12, 16, 20, 24, 28, 32, 60, 64, 68, 124, 128, 132, 260, 1028):
            emit(*example(op, n, op in FUSED and rng.choice((True, False))))

    # 1 = reject at issue, 2 = reject after reading parameters only.
    for change in (dict(m=0), dict(m=19), dict(flags=32), dict(a=2),
                   dict(b=2), dict(c=2), dict(param=2), dict(c=2**64-4)):
        emit(*example('add', 388), fault=1, bad=lambda cmd, mem: cmd.update(change))
    for index, value in ((3, 2**31), (4, 2**31), (5, 63)):
        emit(*example('add', 388), fault=2,
             bad=lambda cmd, mem: struct.pack_into('<I', mem, cmd['param']+4*index, value))
    emit(*example('clamp', 388), fault=2,
         bad=lambda cmd, mem: struct.pack_into('<i', mem, cmd['param'], 40))

    # 3,4,5,6 fail the final beat of the parameter/A/B/next-A transfer.
    # 7 fails a delayed write response while the reader is still active.
    for fault in range(3, 8):
        emit(*example('add', 1028), fault=fault)
    emit(*example('fadd', 132))  # A fresh command after an error must succeed.
