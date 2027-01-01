"""Small QUEUE 5 event graphs for INT8 ResNet-50 and FP16 VAE paths."""
import struct

import numpy as np

from program import LOCAL
from program_events import matrix_loop
from target import QUEUE5_TARGET, encode, pack_pool_config, pack_pool_padding
from vae import descriptor, parameters


class Graph:
    def __init__(self):
        self.data = bytearray()
        self.tasks = []
        self.rng = np.random.default_rng(8)

    def put(self, raw):
        offset = len(self.data)
        self.data.extend(raw)
        self.data.extend(bytes(-len(self.data) % 32))
        return offset

    def values(self, count, local=None):
        offset = self.put(self.rng.integers(-7, 8, count, dtype=np.int8).tobytes())
        if local is None:
            return offset
        self.tasks.append(dict(op='LOAD', src=offset, dst=local, size=count))
        return LOCAL + local

    def store(self, local, count):
        self.tasks.append(dict(op='STORE', src=local, dst=self.put(bytes(count)), size=count))

    def params(self, n):
        return self.put(bytes(16) + b''.join(struct.pack('<iii', 17*i-55, i%3+1, 5+i%2)
                                             for i in range(n)))

    def issue(self, op, cmd):
        task = dict(op=op, src=self.put(encode(cmd)))
        if op == 'MATRIX':
            task['loop'] = matrix_loop(cmd, QUEUE5_TARGET)
        elif op == 'GEMV':
            task['mode'] = 1
        self.tasks.append(task)


def stem(g):
    # Match the 7x7 stride-2 stem, including the five unused bytes per filter.
    g.issue('MATRIX', dict(opcode=2, flags=0x4f, m=16, n=8, k=147,
                           a=g.values(8*8*3, 4096), b=g.values(8*152, 8192), c=LOCAL,
                           param=g.params(8), words10_12=[8 | 8 << 16, 3 | 7 << 16 | 7 << 24,
                                                        2 | 2 << 8 | 3 << 16 | 3 << 24]))
    # MaxPool reuses the old activation address after the convolution completes.
    g.issue('POOL', dict(opcode=3, flags=0, m=4, n=4, k=8, a=LOCAL, b=0,
                         c=LOCAL+4096, param=0, pool_config=pack_pool_config(3, 3),
                         words10_12=[pack_pool_padding(bottom=1, right=1), 0, 0]))
    g.store(4096, 2*2*8)


def gap(g):
    g.issue('POOL', dict(opcode=4, flags=0, m=7, n=7, k=16, a=g.values(7*7*16, 4096),
                         b=0, c=LOCAL, param=0, words10_12=[0, 0, 0]))
    g.store(0, 16)


def point(g):
    # Two channel slices write interleaved rows, as in split 1x1 convolutions.
    a = g.values(7*64, 0)
    for i in range(2):
        g.issue('MATRIX', dict(opcode=1, flags=0x2b, m=7, n=8, k=64, a=a,
                               b=g.values(8*64, 8192), c=LOCAL+4096+8*i,
                               param=g.params(8), words10_12=[64, 64, 16]))
    g.store(4096, 7*16)


def dot16(g):
    # Unaligned output length and a full-width K as in the final classifier.
    g.issue('GEMV', dict(opcode=1, flags=0x2b, m=1, n=9, k=2048,
                         a=g.values(2048, 0), b=g.values(9*2048), c=g.put(bytes([0xa5])*32),
                         param=g.params(9), words10_12=[0, 2048, 12]))


def parallel(g):
    # One LOAD releases both independent consumers. The VAE reads one local
    # and one external vector while MATRIX consumes a three-block K.
    a = g.values(4*576, 0)
    b = g.values(8*576+512, 4096)
    g.issue('MATRIX', dict(opcode=1, flags=0x2f, m=4, n=8, k=576,
                           a=a, b=b, c=LOCAL+12288, param=g.params(8),
                           words10_12=[576, 576, 8]))
    g.issue('ADD', descriptor('add', 512, b+8*576, g.put(bytes(512)), b=g.values(512),
                              param=g.put(parameters(ma=2, mb=3, shift=1)), relu=True))
    g.store(12288, 4*8)


def sigmoid(g):
    # sigmoid(x) = 1/(1+exp(-x)). Use explicit zero/one vectors, so this
    # also covers two SFU-to-slice handoffs and reuse of a freed L1M slot.
    n = 68
    src = np.stack([np.linspace(-8, 8, n), np.zeros(n), np.ones(n)]).astype('<f2')
    g.tasks.append(dict(op='LOAD', src=g.put(src.tobytes()), dst=0, size=src.nbytes))
    x, zero, one = LOCAL, LOCAL+2*n, LOCAL+4*n
    tmp = LOCAL+512
    g.issue('ADD', descriptor('fsub', n, zero, tmp, b=x))
    g.issue('ADD', descriptor('exp', n, tmp, x))
    g.issue('ADD', descriptor('fadd', n, x, tmp, b=one))
    g.issue('ADD', descriptor('recip', n, tmp, x))
    g.store(0, 2*n)


def nd(g):
    # Two strided gathers with the same 2x spatial ratio as projection layers.
    g.tasks.append(dict(op='LOAD', src=g.values(8*8*64), dst=0, size=64,
                        move=dict(nx=4, ny=4, sx=128, sy=1024, dx=64, dy=256, pad=0)))
    g.tasks.append(dict(op='TRANS', src=0, dst=4096, size=64,
                        move=dict(nx=2, ny=2, sx=128, sy=512, dx=64, dy=128, pad=0)))
    g.store(4096, 4*64)


def graph_programs(program):
    for build in (stem, gap, point, dot16, parallel, sigmoid, nd):
        g = Graph()
        build(g)
        yield 'graph_' + build.__name__, program(g.data, g.tasks)
