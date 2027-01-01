"""Compile flat INT8/FP16 vector expressions to Queue 5 ADD instructions.

Opcode 5 with flags 0/1 is the original residual ADD. The six-port VAE
extension stores a function in flags[5:1] and counts *elements* in m.
All task buffers are little-endian. Example JSON for the command-line
compiler, with binary files resolved relative to the graph file.

    {"inputs": {"x": {"dtype": "int8", "file": "x.bin"}},
     "tasks": [{"op": "dequant", "inputs": ["x"], "output": "f",
                "params": {"za": -2, "ma": 3, "shift": 5}},
               {"op": "fmul", "inputs": ["f", "f"], "output": "square"}]}
"""
import math
import struct

from target import QUEUE5_TARGET, align, encode, require

# Index = hardware function. Broadcast operations use the first half in an
# 8-byte slot. Replicating each scalar four times lets the existing vector
# reciprocal consume it without any new scalar-only instruction.
OPS = ('add', 'sub', 'mul', 'max', 'min', 'relu', 'clamp', 'abs', 'requant',
       'fadd', 'fsub', 'fmul', 'to_i8', 'to_f16', 'quant', 'dequant',
       'exp', 'recip', 'reduce_max', 'reduce_min', 'reduce_sum',
       'fsub_scalar', 'fmul_scalar', 'fadd_scalar')
REDUCTIONS = frozenset(('reduce_max', 'reduce_min', 'reduce_sum'))
BROADCAST = frozenset(('fsub_scalar', 'fmul_scalar', 'fadd_scalar'))
BINARY = BROADCAST | {'add', 'sub', 'mul', 'max', 'min', 'fadd', 'fsub', 'fmul'}
FUSED = frozenset(('add', 'sub', 'mul', 'requant'))
PARAMETRIC = FUSED | {'clamp', 'quant', 'dequant'}
FP_ARITH = BROADCAST | REDUCTIONS | {'fadd', 'fsub', 'fmul', 'exp', 'recip'}
FP_INPUT = FP_ARITH | {'to_i8', 'quant'}
FP_OUTPUT = FP_ARITH | {'to_f16', 'dequant'}
PARAM = struct.Struct('<iiiIII')


def parameters(za=0, zb=0, zc=0, ma=1, mb=1, shift=0):
    """Encode INT8 zero points, nonnegative multipliers and a common shift."""
    require(all(type(x) is int and -128 <= x <= 127 for x in (za, zb, zc)),
            'Invalid VAE zero point')
    require(all(type(x) is int and 0 <= x < 2**31 for x in (ma, mb)) and
            type(shift) is int and 0 <= shift <= 62, 'Invalid VAE multiplier or shift')
    return PARAM.pack(za, zb, zc, ma, mb, shift)


def spans(cmd):
    """Byte footprints shared by descriptor validation and event generation."""
    from program_events import LOCAL, local_capacity
    flags, m = cmd['flags'], cmd['m']
    require(cmd['opcode'] == 5 and 0 <= flags < 2*len(OPS) and
            0 < m < 2**32 and m % 4 == 0 and cmd['n'] == cmd['k'] == 0 and
            cmd['words10_12'] == [0, 0, 0] and not cmd.get('pool_config', 0),
            'Invalid VAE descriptor')
    op = OPS[flags >> 1]
    require(not flags & 1 or op in FUSED, 'Unsupported VAE ReLU fusion')
    sizes = dict(a=m*(2 if op in FP_INPUT else 1), c=m*(2 if op in FP_OUTPUT else 1))
    if op in REDUCTIONS:
        require(m <= 65504, 'VAE reduction exceeds 65504 elements')
        sizes['c'] = 8
    if op in BINARY:
        sizes['b'] = 8 if op in BROADCAST else sizes['a']
    if op in PARAMETRIC:
        sizes['param'] = PARAM.size
    for key in ('a', 'b', 'c', 'param'):
        addr = cmd[key]
        require(type(addr) is int and 0 <= addr < 2**64 and addr % 4 == 0 and
                (key in sizes or addr == 0) and addr+sizes.get(key, 0) <= 2**64,
                'Invalid VAE %s address or span' % key)
    # Queue 5 uses bit 63 as a tag. Check the entire footprint and
    # reject in-place writes just as the dispatcher does before issue.
    for key, nbytes in sizes.items():
        begin = cmd[key]
        end = begin+nbytes
        limit = LOCAL if begin < LOCAL else LOCAL+local_capacity(5)
        require(end <= limit and (key != 'param' or begin < LOCAL),
                'VAE %s exceeds the addressed memory' % key)
        if key != 'c':
            require(end <= cmd['c'] or cmd['c']+sizes['c'] <= begin,
                    'VAE output overlaps %s' % key)
    return sizes


def descriptor(op, m, a, c, *, b=0, param=0, relu=False):
    """Return a checked vector config suitable for target.encode()."""
    require(op in OPS and type(m) is int and type(relu) is bool, 'Invalid VAE operation')
    cmd = dict(opcode=5, flags=2*OPS.index(op)+int(relu), m=m, n=0, k=0,
               a=a, b=b, c=c, param=param, words10_12=[0, 0, 0])
    spans(cmd)
    return cmd


def compile_vae(inputs, tasks, *, target=None):
    """Compile a named, topologically ordered graph to (metadata, image, code).

    inputs maps names to ('int8' or 'fp16', little-endian bytes). Each task
    specifies op, inputs (one or two names), output, optional relu and an
    optional params dictionary for parameters(). Clamp uses za and zb as
    inclusive bounds. The unary FP16 functions exp and recip take no parameters
    and produce FP16. Reductions emit four identical halves. The *_scalar
    operations read B[0] from a four-half slot. Softmax lowers one flat FP16
    row to six ordinary VAE commands. The last output is the graph result.
    Use descriptor() directly for MATRIX or local-memory transfers.
    """
    from program import assemble, disassemble, validate_events
    from program_events import dependencies

    cfg = dict(QUEUE5_TARGET, vae256=True)
    cfg.update(target or {})
    require(cfg['vae256'] and all(cfg[key] == value for key, value in QUEUE5_TARGET.items()),
            'VAE requires QUEUE 5')
    capacity = min(cfg.get('ddr_capacity_bytes', 2**32), 2**63)
    data, regions, commands = bytearray(), {}, []
    require(inputs and tasks, 'Expected VAE inputs and tasks')

    def reserve(size):
        start = align(len(data), 32)
        end = align(start+size, 32)
        require(end <= capacity, 'VAE activation exceeds DDR capacity')
        data.extend(bytes(end-len(data)))
        return start

    def allocate(name, dtype, size):
        require(name not in regions and dtype in ('int8', 'fp16'), 'Invalid VAE tensor')
        width = 2 if dtype == 'fp16' else 1
        require(size > 0 and size % (4*width) == 0, 'VAE needs complete four-element groups')
        start = reserve(size)
        regions[name] = dict(address=start, logical_bytes=size, bytes=len(data)-start,
                             dtype=dtype, shape=[size//width])
        return start

    for name, (dtype, raw) in inputs.items():
        base = allocate(name, dtype, len(raw))
        data[base:base+len(raw)] = raw

    for node in tasks:
        op, args, out = node['op'], node['inputs'], node['output']
        require(not (set(node)-{'op', 'inputs', 'output', 'params', 'relu'}) and
                isinstance(args, (list, tuple)) and (op in OPS or op == 'softmax') and
                len(args) == (2 if op in BINARY else 1) and all(name in regions for name in args),
                'Unknown VAE function or operand')
        m = regions[args[0]]['shape'][0]
        dtype = 'fp16' if op in FP_INPUT or op == 'softmax' else 'int8'
        require(all(regions[name]['dtype'] == dtype and
                    regions[name]['shape'] == [4 if i and op in BROADCAST else m]
                    for i, name in enumerate(args)), 'VAE input shape or precision mismatch')
        a = regions[args[0]]['address']
        if op == 'softmax':
            require('params' not in node and node.get('relu', False) is False,
                    'Softmax takes no parameters or ReLU')
            # Scratch addresses are private to this lowering. No generated
            # names can shadow graph inputs or become visible to later tasks.
            maximum, shifted, exps = reserve(8), reserve(2*m), reserve(2*m)
            total, inverse = reserve(8), reserve(8)
            c = allocate(out, 'fp16', 2*m)
            commands.extend((
                descriptor('reduce_max', m, a, maximum),
                descriptor('fsub_scalar', m, a, shifted, b=maximum),
                descriptor('exp', m, shifted, exps),
                descriptor('reduce_sum', m, exps, total),
                descriptor('recip', 4, total, inverse),
                descriptor('fmul_scalar', m, exps, c, b=inverse),
            ))
            continue
        b = regions[args[1]]['address'] if op in BINARY else 0
        param = 0
        if op in PARAMETRIC:
            raw = parameters(**node.get('params', {}))
            if op == 'clamp':
                lo, hi = PARAM.unpack(raw)[:2]
                require(lo <= hi, 'Reversed VAE clamp interval')
            param = len(data)
            data.extend(raw)
        else:
            require('params' not in node, 'This VAE function has no parameter block')
        count = 4 if op in REDUCTIONS else m
        c = allocate(out, 'fp16' if op in FP_OUTPUT else 'int8', count*(2 if op in FP_OUTPUT else 1))
        commands.append(descriptor(op, m, a, c, b=b, param=param, relu=node.get('relu', False)))

    config_base = align(len(data), 64)
    data.extend(bytes(config_base-len(data)))
    records = [dict(op='QUEUE', mode=5)]
    for i, cmd in enumerate(commands):
        if i and i % 32 == 0:
            records.append(dict(op='WAIT', mode=15))
        records.append(dict(op='ADD', src=len(data)))
        data.extend(encode(cmd))
    records.append(dict(op='END'))
    listing = disassemble(assemble(records, sc_pe4=True), sc_pe4=True)
    dependencies(listing, data, cfg)
    code = assemble(listing, sc_pe4=True)
    base = len(data)
    require(base+len(code) <= capacity, 'VAE program exceeds DDR capacity')
    data.extend(code)
    validate_events(code, data, cfg)
    meta = dict(schema_version=1, target_isa='queue5-vae256-v1', target=cfg, queued=True, events=True,
                **QUEUE5_TARGET,
                base=base, count=len(listing), listing=listing, image_bytes=len(data),
                config_base=config_base, config_count=len(commands), config_layers=list(range(len(commands))),
                layer_outputs=[d['c'] for d in commands], regions=regions,
                input=next(iter(regions.values())), output=regions[out])
    return meta, bytes(data), code


def _half(value):
    if math.isnan(value):
        return b'\x00\x7e'
    try:
        return struct.pack('<e', value)
    except OverflowError:
        return struct.pack('<e', math.copysign(math.inf, value))


def _reduce(op, values):
    if op == 'reduce_sum':
        # Accumulate finite values as integers in units of 2^-24. Any sum
        # that can round to a finite half fits exactly in binary64 here.
        total = sum(int(x * (1 << 24)) if math.isfinite(x) else x for x in values)
        return math.ldexp(total, -24)
    if any(math.isnan(x) for x in values):
        return math.nan
    select = max if op == 'reduce_max' else min
    return select(values, key=lambda x: (x, math.copysign(1, x)))


def reference(cmd, memory):
    """Scalar golden bytes. Double precision holds every finite binary16 sum,
    product and 11-bit significand times a 31-bit multiplier exactly.
    Evaluate exp and recip in binary64 and round directly to binary16.
    """
    sizes = spans(cmd)
    for key, length in sizes.items():
        require(cmd[key]+length <= len(memory), 'VAE memory access outside image')
    op = OPS[cmd['flags'] >> 1]
    if op in PARAMETRIC:
        za, zb, zc, ma, mb, shift = PARAM.unpack_from(memory, cmd['param'])
        parameters(za, zb, zc, ma, mb, shift)
        require(op != 'clamp' or za <= zb, 'Reversed VAE clamp interval')
    scalar = struct.Struct('<e' if op in FP_INPUT else '<b')
    if op in REDUCTIONS:
        row = memoryview(memory)[cmd['a']:cmd['a']+sizes['a']]
        return _half(_reduce(op, [x for x, in scalar.iter_unpack(row)]))*4
    broadcast = op in BROADCAST
    b = scalar.unpack_from(memory, cmd['b'])[0] if broadcast else 0
    if broadcast:
        op = op.removesuffix('_scalar')
    result = bytearray()
    for pos in range(0, sizes['a'], scalar.size):
        a = scalar.unpack_from(memory, cmd['a']+pos)[0]
        if not broadcast and op in BINARY:
            b = scalar.unpack_from(memory, cmd['b']+pos)[0]
        if op in FUSED:
            if op == 'mul':
                total = (a-za)*(b-zb)*ma
            else:
                total = (a-za)*ma
                if op != 'requant':
                    total += (b-zb)*mb*(1 if op == 'add' else -1)
            mag = (abs(total)+((1 << shift) >> 1)) >> shift
            value = zc+(-mag if total < 0 else mag)
            if cmd['flags'] & 1:
                value = max(zc, value)
        elif op in ('max', 'min'):
            value = max(a, b) if op == 'max' else min(a, b)
        elif op == 'relu':
            value = max(0, a)
        elif op == 'clamp':
            value = min(zb, max(za, a))
        elif op == 'abs':
            value = abs(a)
        elif op in ('fadd', 'fsub', 'fmul'):
            value = a+b if op == 'fadd' else a-b if op == 'fsub' else a*b
        elif op == 'exp':
            try:
                value = math.exp(a)
            except OverflowError:
                value = math.inf
        elif op == 'recip':
            value = 1.0/a if a != 0.0 else math.copysign(math.inf, a)
        elif op in ('to_i8', 'quant'):
            if math.isnan(a):
                value = 0 if op == 'to_i8' else zc
            elif math.isinf(a):
                value = 127 if a > 0 else -128
            else:
                value = int(a) if op == 'to_i8' else round(math.ldexp(a*ma, -shift))+zc
        else:
            value = a if op == 'to_f16' else math.ldexp((a-za)*ma, -shift)
        if op in FP_OUTPUT:
            result.extend(_half(value))
        else:
            result.append(min(127, max(-128, value)) & 255)
    return bytes(result)


if __name__ == '__main__':
    import argparse
    import json
    from pathlib import Path

    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument('graph', type=Path)
    parser.add_argument('--out', type=Path, required=True)
    args = parser.parse_args()
    try:
        spec = json.loads(args.graph.read_text())
        inputs = {name: (item['dtype'], (args.graph.parent/item['file']).read_bytes())
                  for name, item in spec['inputs'].items()}
        meta, image, code = compile_vae(inputs, spec['tasks'], target=spec.get('target'))
        args.out.mkdir(parents=True, exist_ok=True)
        (args.out/'program.json').write_text(json.dumps(meta, indent=2)+'\n')
        (args.out/'program.ddr.bin').write_bytes(image)
        (args.out/'program.bin').write_bytes(code)
    except (ValueError, TypeError, KeyError, OSError) as error:
        parser.error(str(error))
