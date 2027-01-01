"""Exercise the compiler and native program RTL with the same INT8 graphs."""
import argparse
import json
from pathlib import Path
from struct import iter_unpack
import subprocess
import tempfile

from check_graph_compiler import FixtureGraph, fixture
from graph_compiler import benchmark_quantization, compile_graph
from program import (FC_ENGINES, GEMM_PREFETCH, LOCAL, local_capacity, L1M_BUFFERING, assemble, compile_program, disassemble,
                     add_geometry_options, instruction, validate_events)
from reference_int8 import execute
from target import FP16_MATRIX, align, decode, encode, require


def _layer_trace(meta, index, cfg, trace, spans, last, mem, base):
    """Check exact byte coverage, then sample the dense INT8 result before reuse."""
    layer = meta['config_layers'][index]
    tiled = bool(spans)
    start = trace['output_address']
    # A GEMM over a subset of output channels writes a slice of each HWC
    # pixel. Conv height tiles and the other engines write packed outputs.
    width = cfg['n'] * (1 if cfg['flags'] & 2 else 4)
    if cfg['opcode'] == 1 and cfg['words10_12'][2] != width:
        stride = cfg['words10_12'][2]
        spans.extend((start+row*stride, start+row*stride+width) for row in range(cfg['m']))
    else:
        size = cfg['m']*width if cfg['opcode'] == 1 else len(trace['values'])
        spans.append((start, start+size))
    if index != last:
        return None

    addr = meta['layer_outputs'][layer]
    first = base+(addr-LOCAL) if addr & LOCAL else addr
    cursor = first
    for lo, hi in sorted(spans):
        require(lo == cursor, f'Overlapping or missing output at layer {layer}, byte {cursor-first}')
        cursor = hi
    require(cursor <= (len(mem) if addr & LOCAL else base), f'Layer {layer} exceeds output memory')
    spans.clear()
    if tiled:
        # Read the actual arena, including any stores that intervened between
        # tiles. Concatenating compute traces would miss address/order errors.
        trace = dict(trace, output_address=first, shape=[cursor-first],
                     values=memoryview(mem)[first:cursor].cast('b').tolist())
    return dict(trace, index=layer)


def _packed_inputs(cfg, mode, mem, base):
    """Decode packed streams independently of the compiler's row packer."""
    m, n, k = cfg['m'], cfg['n'], cfg['k']
    a, b, c = cfg['words10_12']
    require(cfg['opcode'] == 1 and cfg['flags'] & 2 and not cfg['flags'] & 128 and
            m and n and not (m%4 or n%4 or k%8) and 8 <= k <= 256 and
            a == b == k and c >= n and c % 4 == 0, 'Invalid PE4 MATRIX config')
    require(cfg['a']+m*k <= cfg['b'] or cfg['b']+n*k <= cfg['a'], 'Aliasing PE4 inputs')
    saved = {}
    for key, rows in (('a', m), ('b', n)):
        address = cfg[key]
        start = base + address - LOCAL if address & LOCAL else address
        size = rows*k
        require(address % 8 == 0 and start+size <= (len(mem) if address & LOCAL else base),
                'Invalid PE4 operand')
        if key == 'b' or mode == 1:
            saved[start] = mem[start:start+size]
    for start, packed in saved.items():
        mem[start:start+len(packed)] = bytes(
            packed[(r//4)*4*k + col*4 + r%4]
            for r in range(len(packed)//k) for col in range(k))
    return saved


def _expand_moves(listing, base):
    """Scalar reference for strided tasks, independent of the packed SC cursor."""
    for inst in listing:
        p = inst.get('move')
        if not p:
            yield inst
            continue
        for y in range(p['ny']):
            for x in range(p['nx']):
                src = inst['src'] + y*p['sy'] + x*p['sx']
                dst = inst['dst'] + y*p['dy'] + x*p['dx']
                if inst['op']=='LOAD':
                    require(src+inst['size']<=base, 'LOAD outside image')
                if inst['op']=='STORE':
                    require(dst+inst['size']<=base, 'STORE outside image')
                yield dict(inst, src=src, dst=dst)


def run_serial(ddr, code, compute=execute, observe=None, meta=None):
    """Map L1M to a separate arena. With metadata, observe one trace per layer."""
    base = len(ddr)
    listing = disassemble(code, sc_pe4=True)
    queue = listing[0]['mode'] if listing[0]['op'] == 'QUEUE' else 0
    mem = bytearray(ddr) + bytearray(local_capacity(queue))
    index = 0
    if meta is not None:
        layers = meta['config_layers']
        require(len(layers) == meta['config_count'] == sum(
            i['op'] in ('MATRIX', 'POOL', 'GEMV', 'ADD') for i in listing),
            'Incorrect program configuration count')
        # A producer and its ADD consumer may alternate tiles. Track coverage
        # separately and emit a full tensor only at that layer's last tile.
        last = {layer: i for i, layer in enumerate(layers)}
        order = list(range(len(meta['layer_outputs'])))
        events = bool(queue)
        require(list(last) == order and sorted(last, key=last.get) == order and
                (events or layers == sorted(layers)),
                'Missing or unordered program layers')
        spans = [[] for _ in order]
    for inst in _expand_moves(listing, base):
        op, src, dst, n = (inst[k] for k in ('op', 'src', 'dst', 'size'))
        if op == 'LOAD':
            mem[base+dst:base+dst+n] = mem[src:src+n]
        elif op == 'STORE':
            mem[dst:dst+n] = mem[base+src:base+src+n]
        elif op == 'TRANS':
            mode = inst['mode']
            for i in range(n):
                if not mode:
                    j = i
                elif mode == 1:
                    j = i//64*64 + i%8*8 + i%64//8
                elif mode == 2:
                    j = i//32*32 + i//4%2*16 + i%32//8*4 + i%4
                elif mode == 3:
                    j = i//32*32 + i//4%4*8 + i//16%2*4 + i%4
                else:
                    k = (mode-3)*8
                    block, pos = divmod(i, 4*k)
                    j = (block*4+pos%4)*k + pos//4
                mem[base+dst+i] = mem[base+src+j]
            if 'move' in inst:
                pad = inst['move']['pad']
                mem[base+dst+n:base+dst+n+pad] = bytes(pad)
        elif op not in ('QUEUE', 'WAIT', 'END'):
            cfg = decode(mem[src:src+64])
            packed = op == 'MATRIX' and inst['mode']
            saved = _packed_inputs(cfg, inst['mode'], mem, base) if packed else {}
            for key in 'abc':
                if cfg[key] & LOCAL:
                    cfg[key] = base + (cfg[key] - LOCAL)
            if cfg['opcode'] == 5 and cfg['flags'] >= 2:
                require(queue == 5 and op == 'ADD', 'Invalid VAE target')
            kernel = compute
            if cfg['opcode'] == 1 and cfg['flags'] & FP16_MATRIX:
                require(queue == 5 and op == 'MATRIX' and not packed, 'Invalid FP16 target')
                if kernel is execute:
                    from reference_numpy import execute as kernel
            mem, traces = kernel(mem, encode(cfg))
            for start, data in saved.items():
                mem[start:start+len(data)] = data
            if observe:
                trace = traces[0]
                if meta is not None:
                    layer = layers[index]
                    trace = _layer_trace(meta, index, cfg, trace, spans[layer], last[layer], mem, base)
                if trace is not None:
                    observe(trace)
            index += 1
    return mem[:base]


def check_package(path, *, sc_pe4=False, force_trans=False, queued=False, events=False, event_tiles=2,
                  fc_engine='auto', l1m_buffering='auto', gemm_prefetch='auto', gemm_group=4, nd_moves=False,
                  sc_pe_size=None, sc_bus_bits=64, sc_l1m_kib=None, sc_dot_lanes=1):
    """Validate scheduling on large graph packages without cycle simulation."""
    from reference_numpy import execute as evaluate
    import numpy as np

    plan = json.loads((path/'manifest.json').read_text())
    image = (path/'ddr.bin').read_bytes()
    commands = (path/'descriptors.bin').read_bytes()
    meta, ddr, code = compile_program(plan, image, commands, sc_pe4=sc_pe4,
                                      force_trans=force_trans, queued=queued,
                                      events=events, event_tiles=event_tiles, fc_engine=fc_engine,
                                      l1m_buffering=l1m_buffering, gemm_prefetch=gemm_prefetch,
                                      gemm_group=gemm_group, nd_moves=nd_moves, sc_pe_size=sc_pe_size,
                                      sc_bus_bits=sc_bus_bits, sc_l1m_kib=sc_l1m_kib,
                                      sc_dot_lanes=sc_dot_lanes)
    if events:
        side = meta.get('pe_rows', 4)
        target = dict(plan['target'], pe_rows=side, pe_cols=side, sc_bus_bits=sc_bus_bits,
                      sc_l1m_kib=sc_l1m_kib, sc_dot_lanes=sc_dot_lanes)
        validate_events(code, ddr, target)
    golden = []
    def save(trace):
        golden.append(np.asarray(trace['values'], dtype=np.int8))

    expected, _ = evaluate(image, commands, trace_callback=save, retain_traces=False)
    layer = 0
    def compare(trace):
        nonlocal layer
        if not np.array_equal(golden[layer], trace['values']):
            raise ValueError(f'Program mismatch at layer {layer}')
        layer += 1

    actual = run_serial(ddr, code, evaluate, compare, meta=meta)
    out = meta['output']
    start = out['address']
    end = start + out['logical_bytes']
    if layer != len(golden) or actual[start:end] != expected[start:end]:
        raise ValueError('Program output mismatch')
    print(f"Software check passed for {layer} layers, {meta['config_count']} computes, "
          f"{meta['count']} instructions, "
          f"{end-start} output bytes")


def words(path, data):
    path.write_text(''.join('%08x\n' % word for word, in iter_unpack('<I', data)))


def run(exe, name, image, base, start, expected):
    with tempfile.TemporaryDirectory() as directory:
        # The reference is evaluated on the original DDR layout, before
        # placement, input packing or instruction selection.
        src, ref = (Path(directory)/x for x in ('program.hex', 'expected.hex'))
        golden = bytearray(len(image))
        golden[start:start+len(expected)] = expected
        words(src, image)
        words(ref, golden)
        print('Checking', name, flush=True)
        subprocess.run([exe, f'+IMAGE={src}', f'+EXPECTED={ref}', f'+BASE={base:x}',
                        f'+COUNT={(len(image)-base)//32}', f'+WORDS={len(image)//4}',
                        f'+OUT={start}', f'+BYTES={len(expected)}'], check=True)


def check(exe, name, package, layout='hwc', layers=False):
    meta, image, _ = compile_program(*package, input_layout=layout)
    expected, traces = execute(*package[1:])
    out, base = meta['output'], meta['base']
    start = out['address']
    run(exe, name, image, base, start, expected[start:start+out['logical_bytes']])
    if not layers:
        return
    # Replay prefixes with a diagnostic STORE. The full run above has no
    # probes or intermediate spills. Each prefix can reuse its DDR output.
    prefix = []
    layers = meta['config_layers']
    index = checked = 0
    for op in meta['listing']:
        prefix.append(instruction(**op))
        if op['op'] not in ('ADD', 'POOL', 'MATRIX', 'GEMV'):
            continue
        i = layers[index]
        index += 1
        if index < len(layers) and layers[index] == i:
            continue
        if i == len(traces)-1:
            break
        c = meta['layer_outputs'][i]
        trace = traces[i]
        result = bytes(v & 255 for v in trace['values'])
        address = trace['output_address']
        probe = [instruction('WAIT', mode=8)]
        if c >= LOCAL:
            probe.append(instruction('STORE', c-LOCAL, address, align(len(result), 8)))
        else:
            assert c == address, 'unexpected DDR intermediate address'
        probe.append(instruction('END'))
        run(exe, f'{name} layer {i} {op["op"]}', image[:base]+assemble(prefix+probe),
            base, address, result)
        checked += 1
    assert checked == len(traces)-1


def main(exe):
    check(exe, 'residual graph', compile_graph(*fixture()), layers=True)
    # Nonuniform signed bytes expose swaps in the two pairs of 4x4 tiles.
    graph = FixtureGraph(input=dict(name='x', shape=[8, 1, 8]), output='y',
                         nodes=[dict(name='gap', op='GlobalAveragePool', inputs=['x'],
                                     output='y', shape=[1, 1, 8])])
    data = bytes((i*37 + i//3) % 256 for i in range(64))
    package = compile_graph(graph, fixture()[1], benchmark_quantization(graph),
                            data, benchmark_only=True)
    check(exe, 'tiles4x4 to HWC, GAP and STORE', package, 'tiles4x4')

    # The 80 KiB input needs windows. Nonzero padding and an odd final
    # output height exercise both edges and the last short MATRIX.
    graph = FixtureGraph(input=dict(name='x', shape=[65, 64, 20]), output='y',
                         nodes=[dict(name='stride', op='Conv', inputs=['x'], output='y',
                                     attrs=dict(kernel=[3, 3], strides=[2, 2], pads=[1]*4),
                                     shape=[33, 32, 16], weights=dict(name='w', shape=[16, 180]))])
    profile = benchmark_quantization(graph)
    profile['tensors']['x']['zero_point'] = -11
    package = compile_graph(graph, fixture()[1], profile, data*(65*20), benchmark_only=True)
    require(compile_program(*package)[0]['config_count'] > 1, 'Expected tiled Conv')
    check(exe, 'tiled 3x3 stride 2, signed padding and L1M output', package)

    # A fits on-chip while B is 66 KiB. GEMV must stream B from DDR.
    graph = FixtureGraph(input=dict(name='x', shape=[1, 1, 2048]), output='y',
                         nodes=[dict(name='fc', op='FullyConnected', inputs=['x'], output='y',
                                     shape=[33], weights=dict(name='w', shape=[33, 2048]))])
    package = compile_graph(graph, fixture()[1], benchmark_quantization(graph),
                            data*32, benchmark_only=True)
    check(exe, 'mixed L1M and DDR, 33-byte GEMV output', package)


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    action = parser.add_mutually_exclusive_group(required=True)
    action.add_argument('--package', type=Path, help='Compare a graph package in software with NumPy')
    action.add_argument('--rtl', help='Path to the compiled program_image_tb executable')
    add_geometry_options(parser)
    parser.add_argument('--sc-pe4', action='store_true', help='Check the SystemC layout extension')
    parser.add_argument('--fc-engine', choices=FC_ENGINES, default='auto',
                        help='FC lowering to check in software')
    parser.add_argument('--force-trans', action='store_true', help='Check explicit P5 staging')
    parser.add_argument('--queued', action='store_true', help='Check the queued SystemC program')
    parser.add_argument('--events', action='store_true', help='Check compiler-generated event dependencies')
    parser.add_argument('--nd-moves', action='store_true', help='Check multidimensional event moves')
    parser.add_argument('--event-tiles', type=int, default=2, help='Requested residual tiles (1 disables splitting)')
    parser.add_argument('--l1m-buffering', choices=L1M_BUFFERING, default='auto',
                        help='Check packed A window placement in event mode')
    parser.add_argument('--gemm-prefetch', choices=GEMM_PREFETCH, default='auto')
    parser.add_argument('--gemm-group', type=int, choices=range(1, 5), default=4)
    args = parser.parse_args()
    if args.fc_engine != 'auto' and not args.package:
        parser.error('--fc-engine requires --package')
    if args.fc_engine == 'dot4' and not args.sc_pe4:
        parser.error('DOT4 requires --sc-pe4')
    if (args.sc_pe4 and not args.package) or ((args.force_trans or args.queued) and not args.sc_pe4):
        parser.error('PE4 checks need --package --sc-pe4')
    if args.events and not args.queued:
        parser.error('--events requires --sc-pe4 --queued')
    if args.event_tiles != 2 and not args.events:
        parser.error('--event-tiles requires --events')
    if args.l1m_buffering != 'auto' and not args.events:
        parser.error('--l1m-buffering requires --events')
    if (args.gemm_prefetch != 'auto' or args.gemm_group != 4) and not args.events:
        parser.error('GEMM loop controls require --events')
    if args.package:
        check_package(args.package, sc_pe4=args.sc_pe4, force_trans=args.force_trans, queued=args.queued,
                      events=args.events, event_tiles=args.event_tiles, fc_engine=args.fc_engine,
                      l1m_buffering=args.l1m_buffering, gemm_prefetch=args.gemm_prefetch,
                      gemm_group=args.gemm_group, nd_moves=args.nd_moves,
                      sc_pe_size=args.sc_pe_size, sc_bus_bits=args.sc_bus_bits,
                      sc_l1m_kib=args.sc_l1m_kib, sc_dot_lanes=args.sc_dot_lanes)
    else:
        main(args.rtl)
