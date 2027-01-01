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

    # Force cancellation across banks, exact zero signs, NaN propagation
    # and large intermediate sums that overflow binary16 but later cancel.
    for op in ('reduce_sum', 'reduce_min', 'reduce_max'):
        for raw in ([0, 0x8000]*2, [0x8000]*4, [0x7c00, 0xfc00, 0x8000, 0],
                    [0x7c00, 0x7d12, 0, 1], [0xfc00, 0xb400, 0x8001, 0xa000],
                    [0x7bff]*64 + [0xfbff]*64 + [1, 0, 0, 0],
                    [0x3c00, 0x1000, 0, 0], [0x3c01, 0x1000, 0, 0]):
            cmd, image = example(op, len(raw))
            struct.pack_into(f'<{len(raw)}H', image, cmd['a'], *raw)
            emit(cmd, image)
    n = 65504
    raw = [0x7bff]*(n//2-1) + [0xfbff]*(n//2-1) + [0x8001,0]
    emit(descriptor('reduce_sum', n, 8, 0), bytearray(8)+struct.pack(f'<{n}H', *raw))

    # A broadcast reads B once, independently of the number of A blocks.
    for op in ('fadd_scalar', 'fsub_scalar', 'fmul_scalar'):
        cmd, image = example(op, 132)
        struct.pack_into('<4H', image, cmd['b'], 0x3c00, 0x7d00, 0xfc00, 0x7c00)
        emit(cmd, image)

    # Walk every binary16 bit pattern through each pipelined SFU and the
    # bank handoff. The odd multiplier permutes adjacent exponents/signs.
    for op in ('exp', 'recip'):
        for start in range(0, 65536, 2048):
            cmd = descriptor(op, 2048, 4, 4100)
            image = bytearray(8196)
            struct.pack_into('<2048H', image, 4, *(
                (i*4663+0x4234) & 65535 for i in range(start, start+2048)))
            emit(cmd, image)

    # 1 = reject at issue, 2 = reject after reading parameters only.
    for change in (dict(m=0), dict(m=19), dict(flags=2*len(OPS)), dict(a=2),
                   dict(b=2), dict(c=2), dict(param=2), dict(c=2**64-4)):
        emit(*example('add', 388), fault=1, bad=lambda cmd, mem: cmd.update(change))
    for change in (dict(b=4), dict(param=4), dict(flags=33), dict(flags=35),
                   dict(flags=2*len(OPS)), dict(a=2**64-400)):
        emit(*example('exp', 388), fault=1, bad=lambda cmd, mem: cmd.update(change))
    for change in (dict(m=65508), dict(c=2**64-4), dict(b=4), dict(flags=41)):
        emit(*example('reduce_sum', 4), fault=1, bad=lambda cmd, mem: cmd.update(change))
    emit(*example('fmul_scalar', 4), fault=1,
         bad=lambda cmd, mem: cmd.update(b=2**64-4))
    for index, value in ((3, 2**31), (4, 2**31), (5, 63)):
        emit(*example('add', 388), fault=2,
             bad=lambda cmd, mem: struct.pack_into('<I', mem, cmd['param']+4*index, value))
    emit(*example('clamp', 388), fault=2,
         bad=lambda cmd, mem: struct.pack_into('<i', mem, cmd['param'], 40))

    # 3,4,5,6 fail the final beat of the parameter/A/B/next-A transfer.
    # 7 fails a delayed write response while the reader is still active.
    for fault in range(3, 8):
        emit(*example('add', 1028), fault=fault)
    # Second-bank read fails with results in flight. A write fault can
    # also interrupt the next bank. Never retire stale pipeline contents.
    for fault in (3, 4, 7):
        emit(*example('exp', 260), fault=fault)
        emit(*example('recip', 4))
    for op in ('reduce_sum', 'fmul_scalar'):
        for fault in (3, 4, 7):
            emit(*example(op, 260), fault=fault)
            emit(*example('reduce_max', 4))
    emit(*example('fadd', 132))  # A fresh command after an error must succeed.
