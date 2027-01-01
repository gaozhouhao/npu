"""FlexCross program assembler and graph lowering (Python 3)."""
import argparse
from collections import defaultdict
from functools import partial
import hashlib
import json
from pathlib import Path
import struct

import conv_buf
import program_conv
import program_events
from flexcross_tasks import plan_tasks
from target import QUEUE5_TARGET, align, decode, encode, require, validate_descriptor


LOCAL = program_conv.LOCAL
L1M_BYTES = program_events.L1M_BYTES
EVENT_MODES = program_events.EVENT_MODES
local_capacity = program_events.local_capacity
MAGIC = 0x4e500100
WORD = struct.Struct('<IIQQII')
OPCODES = dict(LOAD=1, STORE=2, TRANS=3, WAIT=4, QUEUE=5, MATRIX=0x10,
               ADD=0x11, POOL=0x12, GEMV=0x13, END=0xff)
NAMES = {number: name for name, number in OPCODES.items()}
WAIT_LOAD, WAIT_STORE, WAIT_TRANS, WAIT_COMPUTE = 1, 2, 4, 8
INPUT_LAYOUTS = ('hwc', 'tiles4x4')
FC_ENGINES = ('auto', 'dot4', 'dot8', 'dot16', 'gemm')
L1M_BUFFERING = ('auto', 'single', 'double')
GEMM_PREFETCH = ('auto', 'legacy', '1', '2', '3', '4')


def instruction(op, src=0, dst=0, size=0, mode=0, *, sc_pe4=False, deps=0, loop=None, move=None,
                l1m_bytes=L1M_BYTES):
    """Encode one checked instruction. Movement addresses are untagged."""
    require(op in OPCODES, 'Unknown opcode: %s' % op)
    require(all(type(value) is int and value >= 0 for value in (src, dst, size, mode)),
            'Expected unsigned integer instruction fields')
    require(type(deps) is int and 0 <= deps < 2**32 and
            (not deps or (sc_pe4 and op not in ('WAIT', 'QUEUE', 'END'))),
            'Invalid event dependency mask')
    require((src | dst) % 8 == 0, 'Addresses must be 8-byte aligned')
    if move is not None:
        require(sc_pe4 and op in ('LOAD', 'STORE', 'TRANS'), 'SC move plan requires a mover')
    if op in ('LOAD', 'STORE', 'TRANS'):
        require(0 < size <= l1m_bytes and size % 8 == 0, 'Invalid transfer size')
        require(src + size <= (LOCAL if op == 'LOAD' else l1m_bytes) and
                dst + size <= (LOCAL if op == 'STORE' else l1m_bytes),
                'Transfer outside address space')
        if op == 'TRANS':
            block = {1: 64, 2: 32, 3: 32}.get(mode)
            if move is not None and mode == 0:
                block = 8  # Strided copy without a byte permutation.
            if sc_pe4 and 4 <= mode <= 35:
                block = 32*(mode-3)  # Four complete K rows.
            require(block and size % block == 0,
                    'Invalid TRANS mode or incomplete block')
            require(abs(src - dst) >= size, 'Overlapping TRANS regions')
        else:
            require(mode == 0, 'Reserved DMA mode')
    elif op in ('WAIT', 'QUEUE', 'END'):
        require(op != 'QUEUE' or sc_pe4, 'QUEUE requires the SystemC PE4 target')
        if op == 'WAIT':
            valid_mode = 1 <= mode <= 15
        else:
            valid_mode = mode == 0 or (op == 'QUEUE' and mode in EVENT_MODES.values())
        require(src == dst == size == 0 and valid_mode,
                'Invalid %s operands' % op)
    else:
        require(src + 64 <= LOCAL and dst == size == 0 and
                (mode == 0 or (sc_pe4 and op == 'MATRIX' and mode in (1, 2))
                 or (sc_pe4 and op == 'GEMV' and mode == 1)),
                'Expected one DDR config pointer for %s' % op)
    if move is not None:
        mode, src, dst, size = program_events.pack_move(op, src, dst, size, mode, move, l1m_bytes)
    if loop is not None:
        require(sc_pe4 and op == 'MATRIX', 'Only SC MATRIX accepts a loop plan')
        dst, size = program_events.pack_loop(loop)
    return WORD.pack(MAGIC | OPCODES[op], mode, src, dst, size, deps)


def disassemble(code, *, sc_pe4=False):
    """Validate the complete stream and return JSON-ready assembly records."""
    require(len(code) % WORD.size == 0 and 0 < len(code) // WORD.size < 65536,
            'Expected 1..65535 complete instructions')
    listing = []
    events, issued, l1m_bytes = False, 0, L1M_BYTES
    for header, mode, src, dst, size, deps in WORD.iter_unpack(code):
        op = NAMES.get(header & 255)
        require(op and header & ~255 == MAGIC, 'Invalid instruction header')
        require(op != 'QUEUE' or not listing, 'QUEUE must be the first instruction')
        item = dict(op=op, src=src, dst=dst, size=size, mode=mode)
        if op in ('LOAD', 'STORE', 'TRANS') and mode & 128:
            require(events, 'Move plans require event mode')
            item.update(program_events.unpack_move(op, mode, src, dst, size, l1m_bytes))
        if events and op not in ('WAIT', 'END'):
            if listing[0]['mode'] == 5 and op == 'MATRIX':
                require(mode == 0, 'DOT4 MATRIX requires contiguous K operands')
            if op == 'MATRIX' and (dst or size):
                item.update(dst=0, size=0, loop=program_events.unpack_loop(dst, size))
            require(issued < 32, 'Event group exceeds 32 tasks')
            require(deps < 1 << issued, 'Event dependency refers to self or a future task')
            item['deps'] = deps
            issued += 1
        else:
            require(not deps, 'Invalid reserved instruction word')
            if op == 'QUEUE':
                events = mode in EVENT_MODES.values()
                l1m_bytes = local_capacity(mode)
            elif events and op == 'WAIT':
                require(mode == 15, 'Event reuse requires WAIT 15')
                issued = 0
        instruction(**item, sc_pe4=sc_pe4, l1m_bytes=l1m_bytes)
        listing.append(item)
    require([i for i, item in enumerate(listing) if item['op'] == 'END'] == [len(listing)-1],
            'Expected one END at the end of the program')
    return listing


def assemble(records, *, sc_pe4=False):
    """Accept instruction() bytes or dictionaries with its keyword arguments."""
    code = bytearray()
    l1m_bytes = L1M_BYTES
    for item in records:
        if isinstance(item, dict):
            item = instruction(**item, sc_pe4=sc_pe4, l1m_bytes=l1m_bytes)
        code.extend(item)
        if len(code) == WORD.size:
            header, mode, *_ = WORD.unpack(code)
            if header == (MAGIC | OPCODES['QUEUE']):
                l1m_bytes = local_capacity(mode)
    disassemble(code, sc_pe4=sc_pe4)
    return bytes(code)


def event_mode(side, bits, kib=None, dot_lanes=1):
    if kib is None:
        kib = 1024 if bits == 256 else 64
    require(type(bits) is int and type(dot_lanes) is int and type(kib) is int
            and (side, bits, kib, dot_lanes) in EVENT_MODES,
            'Unsupported SC array, bus or L1M geometry')
    return EVENT_MODES[side, bits, kib, dot_lanes]


def validate_events(code, image, target):
    """Verify compiler-generated event edges independently of the SC runtime."""
    listing = disassemble(code, sc_pe4=True)
    if target.get('vae256'):
        target = dict(QUEUE5_TARGET, **target)
    mode = event_mode(target['pe_rows'], target.get('sc_bus_bits', 64), target.get('sc_l1m_kib'),
                      target.get('sc_dot_lanes', 1))
    require(not target.get('vae256') or mode == 5, 'VAE requires QUEUE 5')
    require(listing[0]['op'] == 'QUEUE' and listing[0]['mode'] == mode,
            'Expected event-mode QUEUE matching target geometry')
    # A program image ends with its instruction stream. Exclude it from
    # writable storage while still accepting a separate data-only image.
    payload = memoryview(image)[:-len(code)] if image[-len(code):] == code else image
    program_events.dependencies(listing, payload, target, verify=True)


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


def _fc_layout(d, cfg, engine):
    # FC already has two consecutive four-lane K vectors per 64-bit word.
    # MATRIX's pack4 would mix channels.
    layout = dict(layout='fc', engine=engine, mode=int(engine in ('dot4', 'dot16')), trans_bytes=0,
                  a_layout='k', b_layout='nk', n=d['n'], k=d['k'])
    if engine == 'dot16':
        # Wide GEMV reads 16 adjacent bytes from one 4 KiB operand slot.
        layout.update(shared_operands=True, a_resident_bytes=d['k'], b_buffer_bytes=4096,
                      b_buffers=2, k_tile=min(4096, d['k']))
    if engine == 'dot4':
        require((cfg['pe_rows'], cfg['pe_cols'], cfg['data_width'], cfg['k_tile_size'],
                 cfg['a_buffer_count'], cfg['b_buffer_count']) == (4, 4, 8, 256, 2, 2),
                'DOT4 requires double-buffered 4x256 INT8 A/B SRAM')
        layout.update(shared_operands=True, a_resident_bytes=d['k'], b_buffer_bytes=1024,
                      b_buffers=2, k_tile=min(1024, d['k']))
    return layout


def _slot(live, size, l1m_bytes=L1M_BYTES):
    """First fit in the gaps between live tensors. None keeps an operand in DDR."""
    cursor = 0
    for offset, length in sorted(live.values()):
        if cursor + size <= offset:
            return cursor
        cursor = offset + length
    return cursor if cursor + size <= l1m_bytes else None


def _config(plan, index, node, raw):
    d = decode(raw)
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


def _scratch(live, l1m_bytes=L1M_BYTES):
    """Largest contiguous free L1M interval, excluding all pinned tensors."""
    begin = 0
    best = (0, 0)
    for offset, length in sorted(live.values()) + [(l1m_bytes, 0)]:
        if offset-begin > best[1]:
            best = begin, offset-begin
        begin = offset+length
    return best


def _pe4_edges(nodes, configs, target):
    """A DDR address may be recycled. Identify views by tensor and geometry."""
    users, views, keys = defaultdict(set), defaultdict(set), {}
    for i, (node, cmd) in enumerate(zip(nodes, configs)):
        for tensor in node['inputs']:
            users[tensor].add(i)
        if not program_conv.pe4_ineligible(cmd, target):
            key = ('pe4', node['inputs'][0], cmd['m'], cmd['k'])
            views[key].add(i)
            keys[i] = key
    # HWC-only readers set the minimum lifetime of the unconverted copy.
    raw_until = {key: max(users[key[1]] - readers, default=-1) for key, readers in views.items()}
    return keys, raw_until, {key: max(readers) for key, readers in views.items()}


def _stripe_final_add(records, nodes, layers, outputs, layouts, count):
    """Turn the final packed projection + residual sum into alternating stripes."""
    if count == 1 or len(records) < 3 or not all(isinstance(r, tuple) for r in records[-3:-1]):
        return 1
    (mat, mode), (add, _), store = records[-3:]
    if (not mode or mat['opcode'] != 1 or add['opcode'] != 5 or isinstance(store, tuple)
            or layers[-2:] != [len(nodes)-2, len(nodes)-1]
            or (len(layers) > 2 and layers[-3] == layers[-2])):
        return 1
    header, _, src, dst, size, _ = WORD.unpack(store)
    m, n, k = mat['m'], mat['n'], mat['k']
    if (header != (MAGIC | OPCODES['STORE']) or LOCAL+src != add['c'] or size != m*n
            or size != add['m'] or mat['words10_12'] != [k, k, n] or m < 4*count or m % 4
            or mat['c'] not in (add['a'], add['b'])
            or min(cmd[key] for cmd in (mat, add) for key in 'abc') < LOCAL):
        return 1

    # PE4 A packs four consecutive pixels per group. Mode 2 A is HWC.
    # Both use a row offset of row*k bytes at a complete group boundary.
    if count == 2:
        # Balance the first ADD's two reads + one write (8 bytes/beat)
        # against the tail GEMM (16 MAC/cycle). Equate 3*(m-t)*n/8 to
        # t*n*k/16. Round the tail down to a PE group: GEMM also incurs
        # startup and supply stalls, and the last ADD is fully exposed.
        tail = max(4, 4*((6*m)//(4*(k+6))))
        cuts = [0, m-tail, m]
    else:
        cuts = [4*(m//4*i//count) for i in range(count+1)]
    weights = (mat['b'], mat['b']+n*k)
    out = add['c']
    for row in cuts[1:-1]:
        written = (out, out+row*n)
        remaining = (mat['a']+row*k, mat['a']+m*k)
        # The previous allocator could use *all* dead weights or inputs.
        # Keep its address only when no early stripe destroys a later read.
        if program_events.overlap(written, weights) or program_events.overlap(written, remaining):
            out = align(max(weights[1], remaining[1], add['a']+size, add['b']+size), 8)
            if out+size > LOCAL+L1M_BYTES:
                return 1
            break

    stripes = []
    for row, end in zip(cuts, cuts[1:]):
        rows, off = end-row, row*n
        stripes.append((dict(mat, m=rows, a=mat['a']+row*k, c=mat['c']+off), mode))
        stripes.append((dict(add, m=rows*n, a=add['a']+off, b=add['b']+off, c=out+off), 0))
    records[-3:] = stripes + [instruction('STORE', out-LOCAL, dst, size)]
    layers[-2:] = layers[-2:]*count
    outputs[-1] = out
    layouts[-2]['tiles'] = layouts[-1]['tiles'] = count
    return count


def compile_program(plan, image, descriptors, input_layout='hwc', *, whole_tensors=False,
                    sc_pe4=False, force_trans=False, queued=False, events=False, event_tiles=2,
                    fc_engine='auto', l1m_buffering='auto', gemm_prefetch='auto', gemm_group=4, nd_moves=False,
                    sc_pe_size=None, sc_bus_bits=64, sc_l1m_kib=None, sc_dot_lanes=1):
    """Return (metadata, DDR image, stream). All legacy package inputs stay intact."""
    require(input_layout in INPUT_LAYOUTS, 'Unknown input layout')
    require(fc_engine in FC_ENGINES, 'Unknown FC engine')
    require(fc_engine != 'dot4' or sc_pe4, 'DOT4 requires the SC PE4 target')
    side = 4 if sc_pe_size is None else sc_pe_size
    marker = event_mode(side, sc_bus_bits, sc_l1m_kib, sc_dot_lanes)
    wide = marker != 1
    l1m_bytes = local_capacity(marker)
    require(not wide or events, 'Wide geometry requires --sc-pe4 --queued --events')
    require(not wide or not force_trans, 'Wide MATRIX requires contiguous K operands')
    require(fc_engine != 'dot16' or wide, 'DOT16 requires wide geometry')
    require(fc_engine != 'dot4' or not wide, 'DOT4 GEMV requires the original 4x4 geometry')
    default_fc = 'dot16' if wide else 'dot4' if sc_pe4 else 'dot8'
    fc = default_fc if fc_engine == 'auto' else fc_engine
    require(not force_trans or sc_pe4, 'Forced TRANS requires the SC PE4 target')
    require(not queued or sc_pe4, 'Queued issue requires the SC PE4 target')
    require(not events or queued, 'Events require queued issue')
    require(not nd_moves or events, 'Multidimensional moves require event mode')
    require(str(gemm_prefetch) in GEMM_PREFETCH and type(gemm_group) is int and 1 <= gemm_group <= 4
            and (events or (gemm_prefetch == 'auto' and gemm_group == 4))
            and (gemm_prefetch != 'legacy' or gemm_group == 4), 'Invalid event GEMM loop policy')
    require(l1m_buffering in L1M_BUFFERING and (events or l1m_buffering == 'auto'),
            'L1M buffering requires event mode and auto, single or double')
    require(type(event_tiles) is int and 1 <= event_tiles <= 65535 and (events or event_tiles == 2),
            'Event tile count must be in 1..65535 and requires events')
    require(not sc_pe4 or (not whole_tensors and input_layout == 'hwc'),
            'SC PE4 selects its own layout and requires tiled lowering from HWC')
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
    # First validate the original DDR layout under its graph target. Geometry
    # overrides apply only to the private program, including final loop plans.
    if wide:
        require(not any(d['flags'] & 128 for d in configs), 'Wide targets require separate pooling')
        target = dict(plan['target'], pe_rows=side, pe_cols=side, sc_bus_bits=sc_bus_bits,
                      sc_l1m_kib=l1m_bytes//1024, sc_dot_lanes=sc_dot_lanes)
        plan = dict(plan, target=target)
    transfer = partial(instruction, sc_pe4=sc_pe4, l1m_bytes=l1m_bytes)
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
    records, live, layouts = [], {}, []
    config_layers, layer_outputs, literals = [], [], {}
    merged_loads = 0
    if sc_pe4:
        keys, raw_until, packed_until = _pe4_edges(nodes, configs, plan['target'])
        last_use.update(packed_until)

    def literal(payload):
        if payload not in literals:
            literals[payload] = len(ddr)
            ddr.extend(payload)
            ddr.extend(bytes(-len(ddr) % 8))
        return literals[payload]

    def load(src, dst, count, reads=()):
        nonlocal merged_loads
        # Only immutable weights or independent windows in the same layer
        # may pass a preceding compute fence. Never evict a pending reader.
        mask = WAIT_LOAD
        if reads and all(dst+count <= pos or pos+length <= dst for pos, length in reads):
            records.pop()
            mask |= WAIT_COMPUTE
        elif (sc_pe4 and len(records) >= 2 and
              records[-1] == instruction('WAIT', mode=WAIT_LOAD)):
            # A plain LOAD fence has no outstanding compute dependency.
            # Never widen a speculative LOAD guarded by WAIT 9.
            header, _, a, b, size, _ = WORD.unpack(records[-2])
            if header == (MAGIC | OPCODES['LOAD']) and a+size == src and b+size == dst:
                records[-2] = transfer('LOAD', a, b, size+count)
                merged_loads += 1
                return
        records.extend([transfer('LOAD', src, dst, count), instruction('WAIT', mode=mask)])

    def preload_siblings(first, key):
        # Reserve space for the shared input, all weights and subsequent
        # outputs. No speculative eviction or crossing unrelated compute.
        start, available = _scratch(live, l1m_bytes)
        _, name, m, k = key
        copies = int(name not in live) + int((name == source or force_trans) and key not in live)
        available -= m*k*copies
        siblings = []
        i = first
        while keys.get(i) == key:
            d = configs[i]
            available -= d['n']*k + (m*d['n'] if i != first else 0)
            if available < 0:
                break
            siblings.append(i)
            i += 1
        if len(siblings) < 2 or not program_conv.pack_sibling_weights(
                plan, configs, siblings, image, ddr):
            return
        for i in siblings:
            cmd = configs[i]
            size = cmd['n']*k
            live['weights', i] = (start, size)
            last_use['weights', i] = i
            load(cmd['b'], start, size)
            start += size

    def pin_weights(cmd, size, reads):
        addr = _slot(live, size, l1m_bytes)
        if addr is not None:
            load(cmd['b'], addr, size, reads)
            cmd['b'] = LOCAL | addr
            live[None] = (addr, size)  # Weights expire after this layer.

    def emit(index, cmd, mode=0):
        # Aligned unit-stride pointwise tensors have native GEMM pitch.
        _, kernel, spatial = cmd['words10_12']
        dense = (wide and cmd['m'] > 1 and cmd['k'] % 8 == cmd['n'] % 4 == 0
                 and kernel >> 16 == 0x101 and spatial == 0x101)
        if cmd['opcode'] == 2 and (mode or dense):
            cmd = dict(cmd, opcode=1, flags=cmd['flags'] & ~16,
                       words10_12=[cmd['k'], cmd['k'], cmd['n']])
        if wide and _engine(cmd) == 'MATRIX':
            cmd = program_conv.wide_flow(cmd, side, gemm_group)
        spans = validate_descriptor(cmd, plan['target'])
        spans['c'] = max(spans['c'], footprints[index])
        for key, count in spans.items():
            base = cmd[key]
            limit = LOCAL + l1m_bytes if base & LOCAL else len(ddr)
            require(base+count <= limit, 'Tile exceeds operand memory')
            if key != 'c':
                require(not count or cmd['c']+spans['c'] <= base or base+count <= cmd['c'],
                        'Output aliases an active operand at task %d' % index)
        # Bind the instruction's DDR pointer after all tile constants are known.
        records.extend([(cmd, mode), instruction('WAIT', mode=WAIT_COMPUTE)])
        config_layers.append(index)
        if cmd['c'] < LOCAL and _engine(cmd) == 'MATRIX' and min(cmd['a'], cmd['b']) >= LOCAL:
            return [(cmd[key]-LOCAL, spans[key]) for key in 'ab']
        return []

    def pack_weights(d, layout):
        # Reuse the weight allocation in the private program image unless
        # another constant or the descriptor table also occupies those bytes.
        n, k = d['n'], d['k']
        if d['b'] >= LOCAL:
            return  # Already packed and loaded as part of a weight group.
        pos, end = d['b'], d['b'] + n*k
        weights = program_conv.pack4(image[pos:end], k)
        shared = any(region['address'] < end and region['address']+region['bytes'] > pos
                     for name, constants in plan['constants'].items()
                     for key, region in constants.items()
                     if (name, key) != (layout['output'], 'weights'))
        if shared or pos < plan['descriptor_base']+len(descriptors):
            d['b'] = literal(weights)
        else:
            ddr[pos:end] = weights
        layout['weights_ddr'] = d['b']

    def emit_staged(index, d, layout):
        n, k, b = d['n'], d['k'], layout['b_l1m']
        if d['b'] < LOCAL:
            load(d['b'], b, n*k)
        tile_reads = []
        for window in program_conv.pe4_windows(layout):
            row, rows = window['row'], window['rows']
            raw, a = window['raw_l1m'], window['a_l1m']
            count = rows*k
            if layout['source'] == 'hwc_ddr':
                load(d['a']+row*k, raw, count, tile_reads)
            records.extend([instruction('TRANS', raw, a, count, 3+k//8, sc_pe4=True),
                            instruction('WAIT', mode=WAIT_TRANS)])
            cmd = dict(d, m=rows, a=LOCAL|a, b=LOCAL|b, c=d['c']+row*n)
            tile_reads = emit(index, cmd, mode=1)

    prefer_traffic = nd_moves and plan['target'].get('conv_buf_policy') == 'traffic'

    def emit_projection(i, d, layout, name):
        resident = live.get(name)
        space = _scratch(live, l1m_bytes)
        split = d['m']*d['k'] > space[1]
        # A single-K, A-stationary projection already reads each pixel once.
        # Do not introduce extra LOADs just to split it across L1M windows.
        if (split and not prefer_traffic and d['k'] <= plan['target']['k_tile_size']
                and not d['flags'] & conv_buf.B_STATIONARY):
            return False
        windows = []
        for task, cmd in program_conv.sampled_windows(d, space, resident, l1m_bytes):
            if split and prefer_traffic and d['b'] < LOCAL and cmd['m'] > 4:
                # Once A is local, stationary B minimizes repeated DDR reads.
                cmd['flags'] = (cmd['flags'] & ~conv_buf.FLOW_MASK) | conv_buf.B_STATIONARY
                # A compact single-K window has the native dense row pitch.
                # Keep multi-K windows on the original patch reader.
                if cmd['k'] <= plan['target']['k_tile_size'] and cmd['n'] % 4 == 0:
                    cmd.update(opcode=1, flags=cmd['flags'] & ~16,
                               words10_12=[cmd['k'], cmd['k'], cmd['n']])
            records.append(transfer(**task))
            emit(i, cmd)
            windows.append(task)
        if not windows:
            return False
        first = windows[0]
        size = d['m']*d['k']
        layout.pop('reason', None)
        layout.update(layout='sampled_hwc', source='hwc_l1m' if resident else 'hwc_ddr',
                      a_l1m=first['dst'], mover=first['op'], sampled_bytes=size,
                      tiles=len(windows), trans_bytes=size if resident else 0)
        if len(windows) == 1:
            layout['move'] = first['move']
        else:
            layout['windows'] = windows
        return True

    def emit_resident(i, node, d, hint, mode, previous_reads):
        for key, name in zip('ab', node['inputs']):
            if name not in live:
                length = align(regions[name]['logical_bytes'], 8)
                addr = _slot(live, length, l1m_bytes)
                if addr is not None:
                    load(d[key], addr, length)
                    previous_reads = None
                    live[name] = (addr, length)
            if name in live:
                d[key] = LOCAL | live[name][0]

        split = not whole_tensors and d['b'] < LOCAL and program_conv.split_weights(d, hint)
        if d['opcode'] in (1, 2) and d['b'] < LOCAL:
            weight_bytes = (d['n']*d['k'] if mode else
                            plan['constants'][node['output']]['weights']['bytes'])
            if not split:
                pin_weights(d, weight_bytes, previous_reads)

        tiled = False
        if not whole_tensors and hint:
            tile_reads = []
            for moves, cmd in program_conv.tiles(d, hint, _scratch(live, l1m_bytes), ddr, literal,
                                                 plan['target'], grouped=bool(mode),
                                                 reuse_halo=prefer_traffic):
                tiled = True
                for move in moves:
                    if isinstance(move, dict):
                        records.append(transfer(**move))
                        size = move['size']*move['move']['ny']
                        info = layouts[i]
                        info['halo_bytes'] = info.get('halo_bytes', 0) + size
                        info['trans_bytes'] = info.get('trans_bytes', 0) + size
                    else:
                        load(*move, reads=tile_reads)
                    tile_reads = []
                tile_reads = emit(i, cmd, mode)
        if not tiled:
            if split:  # The available scratch gap did not justify splitting.
                pin_weights(d, weight_bytes, previous_reads)
            emit(i, d, mode)
        return tiled

    previous_reads = None
    if input_layout == 'tiles4x4':
        records.extend(_tiles_input(regions[source], ddr))
        live[source] = (0, regions[source]['logical_bytes'])

    for i, (node, d) in enumerate(zip(nodes, configs)):
        out = node['output']
        # A5 is a planning hint only. Program-mode MATRIX rejects its hardware bits.
        hint = d.pop('conv_buf', None)
        if (not whole_tensors and d['opcode'] == 2 and hint is None
                and 'conv_schedule' not in plan):
            hint = conv_buf.plan(d, dict(plan['target'], flexcross_p4=True))
        # Pin the result through its last consumer, including residual edges.
        # DDR outputs with a partial beat use the engine's masked writeback.
        size = regions[out]['logical_bytes']
        reserved = align(max(size, footprints[i]), 8)
        offset = _slot(live, reserved, l1m_bytes)
        if offset is not None and (out != output or size % 8 == 0):
            live[out] = (offset, reserved)
            d['c'] = LOCAL | offset

        layer_outputs.append(d['c'])
        first_config = len(config_layers)
        mode = 0
        if sc_pe4:
            name = node['inputs'][0]
            key = keys.get(i)
            # Frames arrive in HWC. Only the NPU can create a packed A view.
            if key and ('weights', i) not in live and keys.get(i+1) == key:
                preload_siblings(i, key)
            weights = live.get(('weights', i))
            if weights:
                weights_ddr = d['b']
                d['b'] = LOCAL | weights[0]
            cached = live.get(key) if key else None
            layout = program_conv.pe4_plan(d, plan['target'], _scratch(live, l1m_bytes), live.get(name),
                                           name == source, force_trans, cached,
                                           buffering=l1m_buffering if events else 'single')
            if wide and d['opcode'] in (1, 2):
                layout = dict(layout='hwc', a_layout='hwc', b_layout='nk',
                              output_layout='hwc', trans_bytes=0, mode=0)
            layout.update(layer=i, output=out)
            layouts.append(layout)
            mode = layout.get('mode', 0)
            if mode:
                layout.update(input=name, a_layout='pe4' if mode == 1 else 'hwc',
                              b_layout='pe4', output_layout='hwc')
                if weights:
                    layout.update(weights_ddr=weights_ddr, b_l1m=weights[0], merged_weights=True)
                pack_weights(d, layout)

        if nd_moves and emit_projection(i, d, layout, name):
            tiled = True
        elif mode and layout['source'] == 'pe4_l1m':
            # Reload only this task's weights. The whole input view remains
            # pinned through the final reader, including intervening layers.
            if d['b'] < LOCAL:
                pin_weights(d, d['n']*d['k'], ())
            emit(i, dict(d, a=LOCAL | layout['a_l1m']), mode)
            tiled = True
        elif mode == 1:
            emit_staged(i, d, layout)
            tiled = True
            if len(config_layers) == first_config + 1:
                # Publish complete views only. A later HWC-only consumer can
                # reuse the original TRANS input even if it came from DDR.
                if i < last_use[key]:
                    live[key] = (layout['a_l1m'], layout['trans_bytes'])
                    layout['retain_until'] = last_use[key]
                if name != output:
                    last_use[name] = raw_until[key]
                    if i < raw_until[key]:
                        live[name] = (layout['raw_l1m'], layout['trans_bytes'])
                        layout['retain_hwc_until'] = raw_until[key]
        else:
            tiled = emit_resident(i, node, d, hint, mode, previous_reads)
        if mode:
            layout['tiles'] = len(config_layers) - first_config
        if out == output and out in live:
            records.extend([transfer('STORE', live[out][0], regions[out]['address'], size),
                            instruction('WAIT', mode=WAIT_STORE)])
        previous_reads = None
        engine = _engine(d)
        if sc_pe4 and engine == 'GEMV':
            layouts[i] = dict(_fc_layout(d, plan['target'], fc), layer=i, output=out)
        if (not tiled and d['c'] < LOCAL and d['a'] >= LOCAL
                and (engine == 'POOL' or (engine == 'MATRIX' and d['b'] >= LOCAL))):
            previous_reads = tuple(live.values())
        live = {name: loc for name, loc in live.items() if last_use.get(name, i) > i}

    if queued:
        # Finish layout selection, LOAD merging and prefetch planning with
        # their original fences. The queue then relies on SC address checks
        # or compiler-generated events. END drains all queues.
        original_count = len(records)
        records = [r for r in records if isinstance(r, tuple) or
                   WORD.unpack(r)[0] != (MAGIC | OPCODES['WAIT'])]
        removed_waits = original_count - len(records)
        if events:
            # Reorder only complete, verified stripes. A full fence bounds
            # the lifetime of event IDs even if an engine is backpressured.
            tiles = _stripe_final_add(records, nodes, config_layers, layer_outputs, layouts,
                                      event_tiles)
            tasks, records = records, []
            for pos, task in enumerate(tasks):
                if pos and pos % 32 == 0:
                    records.append(instruction('WAIT', mode=15))
                records.append(task)
        records.insert(0, instruction('QUEUE', mode=marker if events else 0, sc_pe4=True))

    # Configs and instructions are appended after all possible graph writes.
    config_base = align(len(ddr), 64)
    ddr.extend(bytes(config_base-len(ddr)))
    # If the expanded schedule cannot fit, retain V1's valid whole-tensor program.
    if not whole_tensors and (len(records) >= 65535 or
            config_base+64*len(config_layers)+WORD.size*(len(records)+1) > capacity):
        require(not queued, 'Queued program exceeds instruction or DDR capacity')
        if sc_pe4:
            require(fc_engine != 'dot4', 'DOT4 program exceeds instruction or DDR capacity')
            meta, ddr, code = compile_program(plan, image, descriptors, fc_engine=fc_engine)
            meta['pe4_fallback'] = 'program_capacity'
            return meta, ddr, code
        return compile_program(plan, image, descriptors, input_layout, whole_tensors=True,
                               fc_engine=fc_engine)
    k_steps = 0
    for pos, record in enumerate(records):
        if isinstance(record, tuple):
            cmd, mode = record
            # Keep the same allocation, descriptors and LOAD schedule for
            # all three FC paths. Only the final instruction changes.
            op = _engine(cmd)
            if op == 'GEMV':
                op = 'MATRIX' if fc == 'gemm' else 'GEMV'
                mode = int(fc in ('dot4', 'dot16'))
            loop = None
            if events and op == 'MATRIX':
                loop = program_events.matrix_loop(cmd, plan['target'], gemm_prefetch, gemm_group)
                k_steps += ((cmd['m']+side-1)//side)*((cmd['n']+side-1)//side)*(
                    (cmd['k']+sc_dot_lanes-1)//sc_dot_lanes)
            records[pos] = instruction(op, len(ddr), mode=mode, sc_pe4=sc_pe4, loop=loop)
            ddr.extend(encode(cmd))
    base = len(ddr)
    records.append(instruction('END'))
    code = b''.join(records)
    listing = disassemble(code, sc_pe4=sc_pe4)
    if events:
        program_events.dependencies(listing, ddr, plan['target'])
        code = assemble(listing, sc_pe4=True)
    ddr.extend(code)
    require(len(ddr) <= capacity, 'Program and configs exceed DDR capacity')
    meta = dict(schema_version=1, base=base, count=len(listing), config_base=config_base,
                config_count=len(config_layers), config_layers=config_layers,
                layer_outputs=layer_outputs, whole_tensors=whole_tensors,
                image_bytes=len(ddr), listing=listing,
                input_layout=input_layout, input=regions[source], output=regions[output])
    if sc_pe4:
        meta.update(target_isa='systemc-pe4-v1', layout_plan=layouts,
                    pe4_policy='force' if force_trans else 'auto', merged_loads=merged_loads)
    if queued:
        meta.update(target_isa='systemc-pe4-queued-v1', queued=True, removed_waits=removed_waits)
    if events:
        isa = 'systemc-pe4-events-v2' if any('loop' in r for r in listing) else 'systemc-pe4-events-v1'
        if any('move' in r for r in listing):
            isa = 'systemc-pe4-events-v3'
        meta.update(pe_rows=side, pe_cols=side, sc_dot_lanes=sc_dot_lanes,
                    sc_bus_bits=sc_bus_bits, sc_l1m_kib=l1m_bytes//1024,
                    operand_bits=side*sc_dot_lanes*8, peak_macs=side*side*sc_dot_lanes,
                    matrix_k_steps=k_steps)
        meta.update(target_isa=isa, events=True, event_tiles=tiles,
                    l1m_buffering=l1m_buffering, gemm_group=gemm_group, gemm_prefetch=gemm_prefetch)
    return meta, bytes(ddr), code


def write_program(directory, plan, image, descriptors, input_layout='hwc', *, whole_tensors=False,
                  sc_pe4=False, force_trans=False, queued=False, events=False, event_tiles=2,
                  fc_engine='auto', l1m_buffering='auto', gemm_prefetch='auto', gemm_group=4, nd_moves=False,
                  sc_pe_size=None, sc_bus_bits=64, sc_l1m_kib=None, sc_dot_lanes=1):
    meta, ddr, code = compile_program(plan, image, descriptors, input_layout,
                                     whole_tensors=whole_tensors, sc_pe4=sc_pe4,
                                     force_trans=force_trans, queued=queued,
                                     events=events, event_tiles=event_tiles, fc_engine=fc_engine,
                                     l1m_buffering=l1m_buffering, gemm_prefetch=gemm_prefetch,
                                     gemm_group=gemm_group, nd_moves=nd_moves,
                                     sc_pe_size=sc_pe_size, sc_bus_bits=sc_bus_bits,
                                     sc_l1m_kib=sc_l1m_kib, sc_dot_lanes=sc_dot_lanes)
    path = Path(directory)
    path.mkdir(parents=True, exist_ok=True)
    (path / 'program.bin').write_bytes(code)
    (path / 'program.ddr.bin').write_bytes(ddr)
    (path / 'program.json').write_text(json.dumps(meta, indent=2) + '\n')
    print('PROGRAM base=0x%x count=%d DDR=%d bytes' % (meta['base'], meta['count'], len(ddr)))
    if sc_pe4:
        layouts = meta.get('layout_plan', [])
        packed = sum(layer['layout'] == 'pe4' for layer in layouts)
        dot4 = sum(layer.get('engine') == 'dot4' for layer in layouts)
        print('SC-only PE4 layers=%d DOT4 layers=%d input=%s' % (packed, dot4, meta['input_layout']))


def add_geometry_options(parser):
    parser.add_argument('--sc-pe-size', type=int, choices=(4, 16))
    parser.add_argument('--sc-dot-lanes', type=int, choices=(1, 4), default=1)
    parser.add_argument('--sc-bus-bits', type=int, choices=(64, 256), default=64)
    parser.add_argument('--sc-l1m-kib', type=int, choices=(64, 1024))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    actions = parser.add_subparsers(dest='action', required=True)
    compile_cmd = actions.add_parser('compile', help='Lower a graph compiler package')
    add_geometry_options(compile_cmd)
    compile_cmd.add_argument('package', type=Path)
    compile_cmd.add_argument('--out', required=True)
    compile_cmd.add_argument('--input-layout', choices=INPUT_LAYOUTS, default='hwc')
    compile_cmd.add_argument('--fc-engine', choices=FC_ENGINES, default='auto',
                             help='Eligible FCs only. Auto selects DOT16 on wide targets, DOT4 on SC PE4, else DOT8')
    compile_cmd.add_argument('--whole-tensors', action='store_true',
                             help='Reproduce the original program without L1M subtiles')
    compile_cmd.add_argument('--force-trans', action='store_true',
                             help='With --sc-pe4, stage both operands and repack dynamic A in P5')
    compile_cmd.add_argument('--queued', action='store_true',
                             help='With --sc-pe4, use SystemC engine queues and data dependencies')
    compile_cmd.add_argument('--events', action='store_true',
                             help='With --queued, generate SC completion masks for each task')
    compile_cmd.add_argument('--nd-moves', action='store_true',
                             help='Tile strided 1x1 inputs and reuse halo rows with the traffic policy')
    compile_cmd.add_argument('--event-tiles', type=int, default=2,
                             help='Requested final MATRIX / ADD stripes in event mode (1 disables)')
    compile_cmd.add_argument('--l1m-buffering', choices=L1M_BUFFERING, default='auto',
                             help='Plan packed A windows for tiled TRANS in event mode')
    compile_cmd.add_argument('--gemm-prefetch', choices=GEMM_PREFETCH, default='auto',
                             help='Resident prefetch distance in tile launches, or legacy for no plan')
    compile_cmd.add_argument('--gemm-group', type=int, choices=range(1, 5), default=4,
                             help='Maximum resident reuse group in multi-K event programs')
    assembler = actions.add_parser('asm', help='Assemble a JSON instruction list')
    assembler.add_argument('listing', type=Path)
    assembler.add_argument('--out', required=True, type=Path)
    disassembler = actions.add_parser('disasm')
    disassembler.add_argument('program', type=Path)
    for action in (compile_cmd, assembler, disassembler):
        action.add_argument('--sc-pe4', action='store_true',
                            help='Enable SystemC-only packed MATRIX, TRANS and DOT4 GEMV modes')
    args = parser.parse_args()
    try:
        if args.action == 'compile':
            package = args.package
            write_program(args.out, json.loads((package / 'manifest.json').read_text()),
                          (package / 'ddr.bin').read_bytes(), (package / 'descriptors.bin').read_bytes(),
                          args.input_layout, whole_tensors=args.whole_tensors, sc_pe4=args.sc_pe4,
                          force_trans=args.force_trans, queued=args.queued, events=args.events,
                          event_tiles=args.event_tiles, fc_engine=args.fc_engine,
                          l1m_buffering=args.l1m_buffering, gemm_prefetch=args.gemm_prefetch,
                          gemm_group=args.gemm_group, nd_moves=args.nd_moves,
                          sc_pe_size=args.sc_pe_size, sc_bus_bits=args.sc_bus_bits,
                          sc_l1m_kib=args.sc_l1m_kib, sc_dot_lanes=args.sc_dot_lanes)
        elif args.action == 'asm':
            args.out.write_bytes(assemble(json.loads(args.listing.read_text()), sc_pe4=args.sc_pe4))
        else:
            print(json.dumps(disassemble(args.program.read_bytes(), sc_pe4=args.sc_pe4), indent=2))
    except (ValueError, OSError, KeyError, TypeError) as error:
        parser.error(str(error))


if __name__ == '__main__':
    main()
