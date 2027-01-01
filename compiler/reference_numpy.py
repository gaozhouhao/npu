"""NumPy descriptor interpreter for INT8 graphs and QUEUE 5 FP16 matrices.

This reads only serialized DDR/descriptor bytes and shares no numerical helpers
with the compiler. Integer products use INT64, then wrap to the hardware's INT32
accumulator before its signed 33-bit bias addition. Im2col and products are
chunked. FP16 dots use exact integers and round at each K block boundary.
The optional callback permits streaming layer checks without retaining traces.
"""
from __future__ import print_function

import struct

import numpy as np


def _require(condition, message):
    if not condition:
        raise ValueError(message)


def _round_shift(values, shifts):
    """Signed magnitude rounding, including negative half ties, without overflow."""
    values = np.asarray(values, dtype=np.int64)
    shifts = np.asarray(shifts, dtype=np.int64)
    _require(bool(np.all((shifts >= 0) & (shifts <= 62))),
             'Invalid requantization shift')
    bits = values.astype(np.uint64)
    magnitudes = np.where(values < 0, ~bits + np.uint64(1), bits)
    amounts = shifts.astype(np.uint64)
    halves = np.left_shift(np.uint64(1), np.maximum(shifts-1, 0).astype(np.uint64))
    halves = np.where(shifts > 0, halves, np.uint64(0))
    rounded = np.right_shift(magnitudes + halves, amounts).astype(np.int64)
    return np.where(values < 0, -rounded, rounded)


def _half_integer(x):
    # Every finite binary16 value is an exact multiple of 2**-24.
    return int(x * (1 << 24)) if np.isfinite(x) else x


def _round_block(x):
    """Round the exact 2**-48 dot to 24 significant bits before any FP cast."""
    if not isinstance(x, int):  # Inf or NaN
        return x
    shift = max(0, x.bit_length() - 24)
    whole, rest = divmod(abs(x), 1 << shift)
    if 2 * rest > (1 << shift) or (2 * rest == (1 << shift) and whole & 1):
        whole += 1
    return (-whole if x < 0 else whole) * 2.0**(shift - 48)


def fp16_dot(a, b):
    """A[M,K], B[N,K] in FP16. One exact dot per block, then ordered FP32 adds."""
    result = np.zeros((len(a), len(b)), dtype='<f4')
    fixed = np.frompyfunc(_half_integer, 1, 1)
    rounded = np.frompyfunc(_round_block, 1, 1)
    with np.errstate(invalid='ignore'):
        for k in range(0, a.shape[1], 128):
            x, y = a[:, k:k+128], b[:, k:k+128]
            # Binary16 values are integer multiples of 2^-24. Bound every
            # partial sum using Python integers before selecting INT64.
            if np.isfinite(x).all() and np.isfinite(y).all():
                mx = int(float(np.abs(x).max(initial=0)) * 2.**24)
                my = int(float(np.abs(y).max(initial=0)) * 2.**24)
                if mx * my * x.shape[1] < 2**63:
                    left = (x.astype(np.float64) * 2.**24).astype(np.int64)
                    right = (y.astype(np.float64) * 2.**24).astype(np.int64)
                    # Round directly from the exact sum to FP32. Restoring
                    # the power of two is exact for the full product range.
                    result += (left @ right.T).astype('<f4') * np.float32(2.**-48)
                    continue
            # Keep unbounded integers for large products, and propagate
            # float specials including invalid 0*Inf and Inf-Inf.
            products = fixed(x) @ fixed(y).T
            result += rounded(products).astype('<f4')
    result.view('<u4')[np.isnan(result)] = 0x7fc00000
    return result


def execute(image, commands, max_workspace_bytes=16*1024*1024,
            trace_callback=None, retain_traces=True):
    """Return (final DDR bytearray, traces), like reference_int8.execute.

    Each trace has index/opcode/output_address/shape/flat values. FP16 MATRIX
    emits FP32 elements. VAE half outputs use little-endian signed bytes. Set
    retain_traces=False and provide trace_callback(trace) to consume one layer
    at a time. max_workspace_bytes bounds im2col/product work chunks (one row
    is the minimum), excluding DDR, weights, logical inputs and output traces.
    Fused pooling commands are deliberately rejected; ResNet50 uses independent
    layer commands and stores every boundary in DDR.
    """
    memory, traces = bytearray(image), []
    _require(len(commands) > 0 and len(commands) % 64 == 0,
             'Descriptor bytes must be a positive multiple of 64')
    _require(isinstance(max_workspace_bytes, int) and max_workspace_bytes > 0,
             'Workspace size must be a positive integer')

    def check(address, count):
        _require(0 <= address <= len(memory) and 0 <= count <= len(memory)-address,
                 'Descriptor memory access outside DDR image')

    def read32(address, signed=False):
        check(address, 4)
        return struct.unpack_from('<i' if signed else '<I', memory, address)[0]

    def read_values(address, count):
        check(address, count)
        return np.frombuffer(memory, dtype=np.int8, count=count, offset=address).copy()

    def read_rows(address, rows, count, stride):
        check(address, (rows-1)*stride+count)
        return np.ndarray((rows, count), dtype=np.int8, buffer=memory,
                          offset=address, strides=(stride, 1)).astype(np.int64)

    def write_values(address, values, int8=True):
        payload = np.asarray(values).astype(np.int8 if int8 else np.dtype('<i4')).tobytes()
        check(address, len(payload))
        memory[address:address+len(payload)] = payload

    for index in range(len(commands)//64):
        words = struct.unpack_from('<16I', commands, index*64)
        opcode, flags = words[0] & 255, words[0] >> 8
        m, n, k = words[1:4]
        a, b, c = [words[offset] | words[offset+1] << 32 for offset in (4, 6, 8)]
        geometry, kernel, spatial = words[10:13]
        param = words[13] | words[14] << 32
        pool_config = words[15]
        if flags >> 16 == 0xa5:
            # Scheduling changes neither the logical shape nor the arithmetic.
            from target import decode
            logical = decode(struct.pack('<16I', *words))
            flags = logical['flags']
            pool_config = logical.get('pool_config', 0)
        _require(opcode in (1, 2, 3, 4, 5), 'Unsupported descriptor opcode')
        if opcode == 1 and flags & 0x100:
            _require(flags in (0x100, 0x120, 0x140) and min(m, n, k) and not k % 2
                     and not param and not pool_config, 'Invalid FP16 GEMM descriptor')
            def read_halves(address, rows, pitch):
                check(address, (rows-1)*pitch + k)
                return np.ndarray((rows, k//2), dtype='<f2', buffer=memory,
                                  offset=address, strides=(pitch, 2))
            check(c, (m-1)*spatial + 4*n)
            matrix = fp16_dot(read_halves(a, m, geometry), read_halves(b, n, kernel))
            for row in range(m):
                offset = c + row*spatial
                memory[offset:offset+4*n] = matrix[row].tobytes()
            outputs, shape = matrix.ravel(), [m, n]
        elif opcode in (1, 2):
            _require(m > 0 and n > 0 and k > 0, 'Empty GEMM/Conv dimension')
            bias_en, requant, relu, per_channel = [bool(flags & bit) for bit in (1, 2, 4, 8)]
            _require(not flags & 128, 'Fused pooling is not supported by the NumPy reference')
            _require(not (relu or per_channel) or requant,
                     'Postprocessing requires requantization')
            multiplier, shift, input_zp, output_zp = 0, 0, 0, 0
            if requant:
                multiplier, shift = read32(param), read32(param+4)
                _require(multiplier < 2**31 and shift <= 62, 'Invalid global requantization')
                if per_channel:
                    input_zp, output_zp = read32(param+8, True), read32(param+12, True)
                    _require(-128 <= input_zp <= 127 and -128 <= output_zp <= 127,
                             'Invalid signed INT8 zero point')
            biases = np.zeros(n, dtype=np.int64)
            multipliers = np.full(n, multiplier, dtype=np.int64)
            shifts = np.full(n, shift, dtype=np.int64)
            for channel in range(n):
                if per_channel:
                    offset = param+16+12*channel
                    biases[channel] = read32(offset, True) if bias_en else 0
                    mult, amount = read32(offset+4), read32(offset+8)
                    _require(mult < 2**31 and amount <= 62, 'Invalid per-channel requantization')
                    multipliers[channel], shifts[channel] = mult, amount
                elif bias_en:
                    biases[channel] = read32(param+16+4*channel, True)
            if opcode == 2:
                height, width = geometry & 65535, geometry >> 16
                channels, kh, kw = kernel & 65535, kernel >> 16 & 255, kernel >> 24
                sh, sw, pt, pl = [(spatial >> (8*i)) & 255 for i in range(4)]
                _require(min(height, width, channels, kh, kw) > 0 and
                         sh in (1, 2) and sw in (1, 2), 'Invalid Conv geometry')
                if flags & 16:
                    oh, ow = (height+sh-1)//sh, (width+sw-1)//sw
                else:
                    _require(height+2*pt >= kh and width+2*pl >= kw,
                             'Conv kernel exceeds padded input')
                    oh, ow = (height+2*pt-kh)//sh+1, (width+2*pl-kw)//sw+1
                _require(m == oh*ow and k == kh*kw*channels, 'Conv M/K geometry mismatch')
                b_stride, c_stride = (k+7)//8*8, n*(1 if requant else 4)
                shape = [oh, ow, n]
                source = read_values(a, height*width*channels).reshape(height, width, channels)
                pb = max(0, (oh-1)*sh+kh-height-pt)
                pr = max(0, (ow-1)*sw+kw-width-pl)
                padded = np.full((height+pt+pb, width+pl+pr, channels),
                                 input_zp if requant else 0, dtype=np.int64)
                padded[pt:pt+height, pl:pl+width] = source
            else:
                a_stride, b_stride, c_stride = geometry, kernel, spatial
                shape = [m, n]
                source = read_rows(a, m, k, a_stride)
            weights = read_rows(b, n, k, b_stride)
            outputs = np.empty((m, n), dtype=np.int64)
            chunk_rows = max(1, max_workspace_bytes//(8*(k+4*n)))
            for start in range(0, m, chunk_rows):
                end = min(m, start+chunk_rows)
                if opcode == 2:
                    positions = np.arange(start, end)
                    yy, xx = positions//ow*sh, positions % ow*sw
                    inputs = np.empty((end-start, k), dtype=np.int64)
                    for ky in range(kh):
                        for kx in range(kw):
                            offset = (ky*kw+kx)*channels
                            inputs[:, offset:offset+channels] = padded[yy+ky, xx+kx]
                else:
                    inputs = source[start:end]
                raw = (inputs @ weights.T).astype(np.int32).astype(np.int64)
                biased = raw+biases
                if requant:
                    values = _round_shift(biased*multipliers, shifts)+output_zp
                    if relu:
                        values = np.maximum(values, output_zp)
                    outputs[start:end] = np.clip(values, -128, 127)
                else:
                    outputs[start:end] = biased.astype(np.int32).astype(np.int64)
            for row in range(m):
                write_values(c+row*c_stride, outputs[row], requant)
            outputs = outputs.reshape(-1)
        elif opcode == 3:
            _require(m > 0 and n > 0 and k > 0 and k % 4 == 0, 'Invalid MaxPool dimensions')
            kh, kw, sh, sw = ((2, 2, 2, 2) if not pool_config else
                             tuple(pool_config >> (8*i) & 255 for i in range(4)))
            _require(min(kh, kw, sh, sw) > 0, 'Zero MaxPool kernel/stride')
            pt, pl, pb, pr = tuple(geometry >> (8*i) & 255 for i in range(4))
            _require(pt < kh and pb < kh and pl < kw and pr < kw,
                     'MaxPool padding exceeds kernel')
            _require(m+pt+pb >= kh and n+pl+pr >= kw, 'MaxPool kernel exceeds padded input')
            oh, ow = (m+pt+pb-kh)//sh+1, (n+pl+pr-kw)//sw+1
            _require(all(max(0, y*sh-pt) < min(m, y*sh-pt+kh) for y in range(oh)) and
                     all(max(0, x*sw-pl) < min(n, x*sw-pl+kw) for x in range(ow)),
                     'MaxPool window contains no real input')
            source = read_values(a, m*n*k).reshape(m, n, k)
            padded = np.full((m+pt+pb, n+pl+pr, k), -128, dtype=np.int8)
            padded[pt:pt+m, pl:pl+n] = source
            pooled = np.full((oh, ow, k), -128, dtype=np.int8)
            for ky in range(kh):
                for kx in range(kw):
                    np.maximum(pooled, padded[ky:ky+oh*sh:sh, kx:kx+ow*sw:sw], out=pooled)
            outputs, shape = pooled.reshape(-1), [oh, ow, k]
            write_values(c, outputs)
        elif opcode == 4:
            _require(m > 0 and n > 0 and k > 0 and k % 4 == 0, 'Invalid GAP dimensions')
            _require(m*n <= 16777215, 'GAP sum would exceed hardware capacity')
            source = read_values(a, m*n*k).reshape(m*n, k)
            total = source.sum(axis=0, dtype=np.int64).astype(np.int32).astype(np.int64)
            magnitude = (np.abs(total)+(m*n)//2)//(m*n)
            outputs = np.clip(np.where(total < 0, -magnitude, magnitude), -128, 127)
            shape = [1, 1, k]
            write_values(c, outputs)
        elif flags >= 2:
            from target import decode
            from vae import BROADCAST, FP_OUTPUT, OPS, REDUCTIONS, spans
            sizes = spans(decode(struct.pack('<16I', *words)))
            for key, addr in (('a', a), ('b', b), ('param', param), ('c', c)):
                check(addr, sizes.get(key, 0))
            op = flags >> 1
            is_half = sizes['a'] == 2*m

            def vector(addr, count=m):
                return np.frombuffer(memory, dtype='<f2' if is_half else 'i1',
                                     offset=addr, count=count).astype(np.float64 if is_half else np.int64)

            av = vector(a)
            if 'b' in sizes:
                bv = vector(b, 1 if OPS[op] in BROADCAST else m)
            if 'param' in sizes:
                za, zb, zc, ma, mb, shift = struct.unpack_from('<iiiIII', memory, param)
                _require(all(-128 <= zp <= 127 for zp in (za, zb, zc)) and shift <= 62 and
                         ma < 2**31 and mb < 2**31 and (op != 6 or za <= zb), 'Invalid VAE params')
            with np.errstate(invalid='ignore', over='ignore', under='ignore', divide='ignore'):
                if op in (1, 2, 8):
                    v = (av-za)*ma
                    if op == 1:
                        v -= (bv-zb)*mb
                    elif op == 2:
                        v *= bv-zb
                    v = _round_shift(v, shift)+zc
                    if flags & 1:
                        v = np.maximum(v, zc)
                elif op in (3, 4):
                    v = (np.maximum if op == 3 else np.minimum)(av, bv)
                elif op == 5:
                    v = np.maximum(av, 0)
                elif op == 6:
                    v = np.clip(av, za, zb)
                elif op == 7:
                    v = np.abs(av)
                elif op in (9, 10, 11):
                    v = (np.add, np.subtract, np.multiply)[op-9](av, bv)
                elif op in (16, 17):
                    v = np.exp(av) if op == 16 else np.reciprocal(av)
                elif op in (18, 19):
                    value = av.max() if op == 18 else av.min()
                    if value == 0:
                        negative = np.signbit(av[av == 0])
                        value = -0.0 if (negative.all() if op == 18 else negative.any()) else 0.0
                    v = np.full(4, value)
                elif op == 20:
                    if np.isfinite(av).all():
                        # 65504 * 65504 * 2^24 fits in signed int64.
                        fixed = np.ldexp(av, 24).astype(np.int64)
                        value = np.ldexp(float(fixed.sum()), -24)
                    else:
                        value = av.sum()
                    v = np.full(4, value)
                elif op in (21, 22, 23):
                    v = (np.subtract, np.multiply, np.add)[op-21](av, bv)
                elif op in (12, 14):
                    v = np.trunc(av) if op == 12 else np.rint(np.ldexp(av*ma, -shift))+zc
                    v = np.where(np.isnan(av), 0 if op == 12 else zc, v)
                    v = np.where(np.isinf(av), av, v)
                else:
                    v = av if op == 13 else np.ldexp((av-za)*ma, -shift)
                if OPS[op] not in FP_OUTPUT:
                    outputs = np.clip(v, -128, 127).astype(np.int8)
                else:
                    bits = v.astype('<f2').view('<u2')
                    bits[np.isnan(v)] = 0x7e00
                    outputs = bits.view(np.int8)
            shape = [4 if OPS[op] in REDUCTIONS else m]
            write_values(c, outputs)
        else:
            _require(m > 0 and m % 4 == 0 and n == 0 and k == 0, 'Invalid Add dimensions')
            za, zb, zc = [read32(param+offset, True) for offset in (0, 4, 8)]
            ma, mb, shift = [read32(param+offset) for offset in (12, 16, 20)]
            _require(all(-128 <= zp <= 127 for zp in (za, zb, zc)) and shift <= 62 and
                     ma < 2**31 and mb < 2**31, 'Invalid Add zero points/shift')
            av = read_values(a, m).astype(np.int64)
            bv = read_values(b, m).astype(np.int64)
            outputs = _round_shift((av-za)*ma+(bv-zb)*mb, shift)+zc
            if flags & 1:
                outputs = np.maximum(outputs, zc)
            outputs, shape = np.clip(outputs, -128, 127), [m]
            write_values(c, outputs)
        if retain_traces or trace_callback is not None:
            trace = dict(index=index, opcode=opcode, output_address=c,
                         shape=shape, values=outputs.tolist())
            if trace_callback is not None:
                trace_callback(trace)
            if retain_traces:
                traces.append(trace)
    return memory, traces
