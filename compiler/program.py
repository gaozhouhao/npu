"""AXI64 FlexCross program assembler and graph lowering (Python 3)."""
import argparse
import hashlib
import json
from pathlib import Path
import struct

from flexcross_tasks import plan_tasks
from target import align, decode, encode, require, validate_descriptor


LOCAL = 1 << 63
L1M_BYTES = 64 * 1024
MAGIC = 0x4e500100
WORD = struct.Struct('<IIQQII')
OPCODES = dict(LOAD=1, STORE=2, TRANS=3, WAIT=4, MATRIX=0x10,
               ADD=0x11, POOL=0x12, GEMV=0x13, END=0xff)
NAMES = {number: name for name, number in OPCODES.items()}
WAIT_LOAD, WAIT_STORE, WAIT_TRANS, WAIT_COMPUTE = 1, 2, 4, 8
INPUT_LAYOUTS = ('hwc', 'tiles4x4')


def instruction(op, src=0, dst=0, size=0, mode=0):
    """Encode one checked instruction. Movement addresses are untagged."""
    require(op in OPCODES, 'Unknown opcode: %s' % op)
    require(all(type(value) is int and value >= 0 for value in (src, dst, size, mode)),
            'Expected unsigned integer instruction fields')
    require((src | dst) % 8 == 0, 'Addresses must be 8-byte aligned')
    if op in ('LOAD', 'STORE', 'TRANS'):
        require(0 < size <= L1M_BYTES and size % 8 == 0, 'Invalid transfer size')
        require(src + size <= (LOCAL if op == 'LOAD' else L1M_BYTES) and
                dst + size <= (LOCAL if op == 'STORE' else L1M_BYTES),
                'Transfer outside address space')
        if op == 'TRANS':
            require(mode in (1, 2, 3) and size % (64 if mode == 1 else 32) == 0,
                    'Invalid TRANS mode or incomplete block')
            require(abs(src - dst) >= size, 'Overlapping TRANS regions')
        else:
            require(mode == 0, 'Reserved DMA mode')
    elif op in ('WAIT', 'END'):
        require(src == dst == size == 0 and (1 <= mode <= 15 if op == 'WAIT' else mode == 0),
                'Invalid %s operands' % op)
    else:
        require(src + 64 <= LOCAL and dst == size == mode == 0,
                'Expected one DDR config pointer for %s' % op)
    return WORD.pack(MAGIC | OPCODES[op], mode, src, dst, size, 0)


def disassemble(code):
    """Validate the complete stream and return JSON-ready assembly records."""
    require(len(code) % WORD.size == 0 and 0 < len(code) // WORD.size < 65536,
            'Expected 1..65535 complete instructions')
    listing = []
    for header, mode, src, dst, size, reserved in WORD.iter_unpack(code):
        op = NAMES.get(header & 255)
        require(op and header & ~255 == MAGIC and not reserved, 'Invalid instruction header or reserved word')
        item = dict(op=op, src=src, dst=dst, size=size, mode=mode)
        instruction(**item)
        listing.append(item)
    require([i for i, item in enumerate(listing) if item['op'] == 'END'] == [len(listing)-1],
            'Expected one END at the end of the program')
    return listing


def assemble(records):
    """Accept instruction() bytes or dictionaries with its keyword arguments."""
    code = b''.join(instruction(**item) if isinstance(item, dict) else item for item in records)
    disassemble(code)
    return code


def _engine(d):
    """Mirror npu_command_pkg.gemv_eligible after validating the buffers."""
    if d['opcode'] != 1:
        return {2: 'MATRIX', 3: 'POOL', 4: 'POOL', 5: 'ADD'}[d['opcode']]
    a_stride, b_stride, c_stride = d['words10_12']
    n, k, c = d['n'], d['k'], d['c']
    reads = [(d['a'], k), (d['b'], n*k), (d['param'], 16+12*n)]
    if (d['m'] == 1 and not d.get('pool_config') and d['flags'] & ~0x24 == 0x0b
            and 0 < n <= 1024 and 0 < k <= 2048 and k % 8 == 0
            and b_stride == k and a_stride % 8 == 0 and c_stride >= n
            and c % 8 == 0 and all(addr % 8 == 0 and (c+n <= addr or c >= addr+size)
                                   for addr, size in reads)):
        return 'GEMV'
    return 'MATRIX'


def _slot(live, size):
    """First fit in the gaps between live tensors. None keeps an operand in DDR."""
    cursor = 0
    for offset, length in sorted(live.values()):
        if cursor + size <= offset:
            return cursor
        cursor = offset + length
    return cursor if cursor + size <= L1M_BYTES else None


def _config(plan, index, node, raw):
    d = decode(raw)
    # decode() already consumed the A5 scheduling bits and non-fused word 15.
    d.pop('conv_buf', None)
    spans = validate_descriptor(d, plan['target'])
    require(all(d[key] < LOCAL for key in ('a', 'b', 'c', 'param')),
            'Original graph operands must be DDR addresses')
    output = node['output']
    constants = plan['constants'].get(output, {})
    regions = dict(c=plan['regions'][output], param=constants.get('params'))
    regions.update({key: plan['regions'][name] for key, name in zip('ab', node['inputs'])})
    if d['opcode'] in (1, 2):
        regions['b'] = constants.get('weights')
    for key, size in spans.items():
        region = regions[key]
        require(region and region['address'] == d[key] and 0 < size <= region['bytes']
                and region['address'] + region['bytes'] <= plan['image_bytes'],
                'Unsafe %s allocation at task %d' % (key, index))
        if 'logical_bytes' in region:
            # Only a GEMM input may reserve a padded K row for the final DMA beat.
            logical = region['logical_bytes']
            expected = align(logical, 8) if key == 'a' and d['opcode'] == 1 else logical
            require(region['address'] >= plan['activation_base'] and size == expected
                    and align(size, 8) <= region['bytes'],
                    'Inconsistent tensor size at task %d' % index)
        else:
            require(region['address'] + region['bytes'] <= plan['activation_base'],
                    'Constant overlaps writable activation storage')
    return d


def _tiles_input(region, ddr):
    """Pack rows of eight INT8 values as adjacent 4x4 tiles for TRANS mode 2."""
    shape = region['shape']
    size, base = region['logical_bytes'], region['address']
    require(len(shape) == 3 and shape[1]*shape[2] == 8 and shape[0] % 4 == 0
            and shape[0]*8 == size and 2*size <= L1M_BYTES,
            'tiles4x4 requires HWC with H divisible by 4, W*C=8 and at most 32 KiB')
    for pos in range(base, base + size, 32):
        ddr[pos:pos+32] = b''.join(ddr[pos+i:pos+i+4] for i in (0, 8, 16, 24, 4, 12, 20, 28))
    return [instruction('LOAD', base, size, size), instruction('WAIT', mode=WAIT_LOAD),
            instruction('TRANS', size, 0, size, 2), instruction('WAIT', mode=WAIT_TRANS)]


def compile_program(plan, image, descriptors, input_layout='hwc'):
    """Return (metadata, DDR image, stream). All legacy package inputs stay intact."""
    require(input_layout in INPUT_LAYOUTS, 'Unknown input layout')
    require(plan['image_bytes'] == len(image) <= LOCAL, 'Incorrect graph image size')
    base = plan['descriptor_base']
    require(image[base:base+len(descriptors)] == descriptors, 'DDR descriptor table mismatch')
    if 'ddr_sha256' in plan:
        require(hashlib.sha256(image).hexdigest() == plan['ddr_sha256'], 'DDR image digest mismatch')
    plan_tasks(plan, descriptors)  # Check table, topological order and tensor addresses.
    nodes, regions, output = plan['graph']['nodes'], plan['regions'], plan['output']
    source = plan['graph']['input']['name']
    require(output == plan['graph']['output'] and any(node['output'] == output for node in nodes),
            'Missing graph output producer')
    last_use = {name: i for i, node in enumerate(nodes) for name in node['inputs']}
    last_use[output] = len(nodes)
    configs = [_config(plan, i, node, descriptors[i*64:(i+1)*64]) for i, node in enumerate(nodes)]
    # Check the backing allocations before choosing any local replacements.
    # A residual input can be live long after its immediately following task.
    backing = {}
    for index, name in enumerate([source]+[node['output'] for node in nodes], start=-1):
        region = regions[name]
        lo, hi = region['address'], region['address']+region['bytes']
        require(lo % 8 == 0 and all(hi <= a or lo >= b for a, b in backing.values()),
                'Unaligned or overlapping live DDR allocation for '+name)
        backing[name] = lo, hi
        backing = {k: v for k, v in backing.items() if last_use.get(k, index) > index}
    # For fused pooling the hardware checks the larger pre-pool C span.
    # Reserve that bound both at the DDR code boundary and in L1M.
    footprints = [d['m']*d['n'] if d['flags'] & 128 else 0 for d in configs]
    data_end = max([len(image)] + [d['c']+n for d, n in zip(configs, footprints)])
    config_base = align(data_end, 64)
    capacity = min(plan['target']['ddr_capacity_bytes'], LOCAL)
    require(config_base + 64*len(configs) <= capacity, 'Configs exceed DDR capacity')
    ddr = bytearray(image)
    ddr.extend(bytes(config_base - len(image)))
    records, live = [], {}
    previous_reads = None
    if input_layout == 'tiles4x4':
        records.extend(_tiles_input(regions[source], ddr))
        live[source] = (0, regions[source]['logical_bytes'])

    for i, (node, d) in enumerate(zip(nodes, configs)):
        out = node['output']
        # Pin the result through its last consumer, including residual edges.
        # DDR outputs with a partial beat use the engine's masked writeback.
        size = regions[out]['logical_bytes']
        reserved = align(max(size, footprints[i]), 8)
        offset = _slot(live, reserved)
        if offset is not None and (out != output or size % 8 == 0):
            live[out] = (offset, reserved)
            d['c'] = LOCAL | offset

        for key, name in zip('ab', node['inputs']):
            if name not in live:
                length = align(regions[name]['logical_bytes'], 8)
                addr = _slot(live, length)
                if addr is not None:
                    records.extend([instruction('LOAD', d[key], addr, length),
                                    instruction('WAIT', mode=WAIT_LOAD)])
                    previous_reads = None
                    live[name] = (addr, length)
            if name in live:
                d[key] = LOCAL | live[name][0]

        if d['opcode'] in (1, 2):
            length = plan['constants'][out]['weights']['bytes']
            addr = _slot(live, length)
            if addr is not None:
                # Move this immutable weight LOAD before the preceding WAIT
                # only if no prior L1M reader still needs the destination.
                mask = WAIT_LOAD
                if previous_reads and all(addr+length <= pos or pos+count <= addr
                                          for pos, count in previous_reads):
                    records.pop()
                    mask |= WAIT_COMPUTE
                records.extend([instruction('LOAD', d['b'], addr, length),
                                instruction('WAIT', mode=mask)])
                d['b'] = LOCAL | addr
                live[None] = (addr, length)  # Weights expire after this compute.

        # Mirror the dispatcher's conservative bound for fused output.
        spans = validate_descriptor(d, plan['target'])
        end = d['c'] + max(spans['c'], footprints[i])
        require(all(not count or end <= d[key] or d[key]+count <= d['c']
                    for key, count in spans.items() if key != 'c'),
                'Output aliases an active operand at task %d' % i)
        engine = _engine(d)
        records.extend([instruction(engine, len(ddr)), instruction('WAIT', mode=WAIT_COMPUTE)])
        ddr.extend(encode(d))
        if out == output and out in live:
            records.extend([instruction('STORE', live[out][0], regions[out]['address'], size),
                            instruction('WAIT', mode=WAIT_STORE)])
        previous_reads = None
        if (d['c'] < LOCAL and d['a'] >= LOCAL
                and (engine == 'POOL' or (engine == 'MATRIX' and d['b'] >= LOCAL))):
            previous_reads = tuple(live.values())
        live = {name: loc for name, loc in live.items() if last_use.get(name, i) > i}

    # Configs and instructions are appended after all possible graph writes.
    base = len(ddr)
    records.append(instruction('END'))
    code = b''.join(records)
    listing = disassemble(code)
    ddr.extend(code)
    require(len(ddr) <= capacity, 'Program and configs exceed DDR capacity')
    meta = dict(schema_version=1, base=base, count=len(listing), config_base=config_base,
                config_count=len(nodes), image_bytes=len(ddr), listing=listing,
                input_layout=input_layout, input=regions[source], output=regions[output])
    return meta, bytes(ddr), code


def write_program(directory, plan, image, descriptors, input_layout='hwc'):
    meta, ddr, code = compile_program(plan, image, descriptors, input_layout)
    path = Path(directory)
    path.mkdir(parents=True, exist_ok=True)
    (path / 'program.bin').write_bytes(code)
    (path / 'program.ddr.bin').write_bytes(ddr)
    (path / 'program.json').write_text(json.dumps(meta, indent=2) + '\n')
    print('PROGRAM base=0x%x count=%d DDR=%d bytes' % (meta['base'], meta['count'], len(ddr)))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    actions = parser.add_subparsers(dest='action', required=True)
    compile_cmd = actions.add_parser('compile', help='Lower a graph compiler package')
    compile_cmd.add_argument('package', type=Path)
    compile_cmd.add_argument('--out', required=True)
    compile_cmd.add_argument('--input-layout', choices=INPUT_LAYOUTS, default='hwc')
    assembler = actions.add_parser('asm', help='Assemble a JSON instruction list')
    assembler.add_argument('listing', type=Path)
    assembler.add_argument('--out', required=True, type=Path)
    actions.add_parser('disasm').add_argument('program', type=Path)
    args = parser.parse_args()
    try:
        if args.action == 'compile':
            package = args.package
            write_program(args.out, json.loads((package / 'manifest.json').read_text()),
                          (package / 'ddr.bin').read_bytes(), (package / 'descriptors.bin').read_bytes(),
                          args.input_layout)
        elif args.action == 'asm':
            args.out.write_bytes(assemble(json.loads(args.listing.read_text())))
        else:
            print(json.dumps(disassemble(args.program.read_bytes()), indent=2))
    except (ValueError, OSError, KeyError, TypeError) as error:
        parser.error(str(error))


if __name__ == '__main__':
    main()
