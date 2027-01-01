"""Compare ordinary, GEMM-only and PE4 pointwise programs with LiteDRAM."""
import argparse
import json
from pathlib import Path
import re
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[3]
sys.path[:0] = [str(ROOT / 'scripts/model'), str(ROOT / 'compiler')]
from benchmark_memory import check_program_trace, check_systemc_trace
from check_graph_compiler import FixtureGraph
from check_program import run_serial
from graph_compiler import benchmark_quantization, compile_graph
from program import LOCAL, WAIT_TRANS, assemble, compile_program
from reference_int8 import execute
from run_graph_model import read_dump, write_hex
from target import decode, encode, hardware_defaults, require


def chain(side, channels):
    names = ['x', 'mid', 'y'] if len(channels) == 3 else ['x', 'y']
    nodes = [dict(name=dst, op='Conv', inputs=[src], output=dst, shape=[side, side, n],
                  attrs=dict(kernel=[1, 1], strides=[1, 1], pads=[0]*4),
                  weights=dict(name=dst+'.w', shape=[n, k]))
             for src, dst, k, n in zip(names, names[1:], channels, channels[1:])]
    graph = FixtureGraph(input=dict(name='x', shape=[side, side, channels[0]]), output='y', nodes=nodes)
    profile = benchmark_quantization(graph)
    profile['tensors']['x']['zero_point'] = -11
    if 'mid' in names:
        profile['tensors']['mid']['zero_point'] = 3
    data = bytes(((13*i + i//103) % 61 - 31) & 255 for i in range(side*side*channels[0]))
    cfg = dict(hardware_defaults(), ddr_capacity_bytes=1024*1024, ddr_base=0, alignment_bytes=8,
               activation_layout='HWC', conv_buf_enable=False, flexcross_p4=True)
    return compile_graph(graph, cfg, profile, data, benchmark_only=True)


def program_for(package, variant):
    if variant == 'default':
        return compile_program(*package)[:2]
    meta, image, _ = compile_program(*package, sc_pe4=True, force_trans=variant in ('gemm', 'pe4'))
    plan, original, _ = package
    layouts = meta['layout_plan']
    start = meta['input']['address']
    end = start + meta['input']['logical_bytes']
    require(meta['input_layout'] == 'hwc' and image[start:end] == original[start:end] and
            [p['source'] for p in layouts] == ['hwc_ddr', 'hwc_l1m'][:len(layouts)],
            'Expected unchanged HWC input and on-chip intermediate')
    if variant in ('pe4', 'auto'):
        return meta, image

    # Keep the tile sizes and LOAD order. Read the HWC source of each
    # eliminated TRANS and restore row-major weights.
    image = bytearray(image)
    image[:len(original)] = original
    for layer in layouts:
        pos = layer['weights_ddr']
        src = plan['constants'][layer['output']]['weights']['address']
        size = layer['n']*layer['k']
        image[pos:pos+size] = original[src:src+size]
    listing = [op for op in meta['listing'] if op['op'] != 'TRANS' and
               not (op['op'] == 'WAIT' and op['mode'] == WAIT_TRANS)]
    matrices = [op for op in listing if op['op'] == 'MATRIX']
    for i, op in zip(meta['config_layers'], matrices):
        if op['mode'] == 1:
            pos = op['src']
            cfg = decode(image[pos:pos+64])
            image[pos:pos+64] = encode(dict(cfg, a=LOCAL | layouts[i]['raw_l1m']))
        op['mode'] = 0
    image[meta['base']:] = assemble(listing)
    for key in ('layout_plan', 'target_isa', 'pe4_policy'):
        meta.pop(key)
    meta.update(listing=listing, count=len(listing), image_bytes=len(image), input_layout='hwc')
    return meta, image


def counters(log, tag):
    row, = re.findall('^'+tag+',(.+)$', log, re.M)
    print(tag+','+row)
    return {k: int(v) for k, v in (pair.split('=') for pair in row.split(','))}


def check_sc_execution(log, meta, cycles):
    # The network trace checker requires a positive 4x4 MAC count. A standalone
    # GEMV instead must leave the systolic array idle, including on DOT8.
    ops = [i['op'] for i in meta['listing']]
    if 'GEMV' not in ops or 'MATRIX' in ops:
        check_systemc_trace(log, meta, cycles, False)
        return
    expected = (f"SYSTEMC_FRONTEND cycles={cycles-1} fetched={meta['count']} "
                f"compute={meta['config_count']} loads={ops.count('LOAD')} ")
    require(expected in log and 'SC_ARRAY,executed_macs=0\n' in log and 'SYSTEMC_LOCKSTEP' not in log,
            'Incorrect standalone SC GEMV counters or platform')
    require(re.search(r'^SYSTEMC_CROSSBAR accepted=([1-9]\d*) delivered=\1 .* queued=0 busy=0$', log, re.M),
            'Undrained SC switch')


def simulate(exe, work, meta, image, traces, expected=None, limit=3000000):
    # Compare each tensor at its last producing tile, before L1M reuse.
    work.mkdir(parents=True, exist_ok=True)
    indices = meta['config_layers']
    configs = [op for op in meta['listing'] if op['op'] in ('MATRIX', 'GEMV', 'ADD', 'POOL')]
    require(len(indices) == len(configs), 'Incorrect config count')
    (work/'program.json').write_text(json.dumps(meta, indent=2)+'\n')
    (work/'program.bin').write_bytes(image[meta['base']:])

    write_hex(work/'in.hex', image)
    payloads = [bytes(x & 255 for x in trace['values']) for trace in traces]
    checks = []
    with (work/'layers').open('w') as stream:
        for index, (i, op) in enumerate(zip(indices, configs)):
            pos = op['src']
            cfg = decode(image[pos:pos+64])
            last = index+1 == len(indices) or indices[index+1] != i
            print(f"{index} {i} {cfg['opcode']} {cfg['c']:x} {int(last)}", file=stream)
            if not last:
                continue
            trace, payload = traces[i], payloads[i]
            write_hex(work/f'golden{i}.hex', payload)
            print(f"{i} {trace['opcode']} {meta['layer_outputs'][i]:x} {len(payload)} golden{i}.hex",
                  file=stream)
            checks.append(f"LAYER_CHECK PASS index={i} opcode={trace['opcode']} checked_bytes={len(payload)}")
    start = meta['output']['address']
    size = meta['output']['logical_bytes']
    if expected is None:  # Only the final STORE writes DDR in the two built-in examples.
        expected = bytearray(image)
        expected[start:start+size] = payloads[-1]
    args = ['+DDR_HEX=in.hex', f'+IMAGE_WORDS={len(image)//4}', f"+DESC_BASE={meta['base']:x}",
            f"+DESC_COUNT={meta['count']}", f'+LAYER_COUNT={len(traces)}', f'+CONFIG_COUNT={len(indices)}',
            f'+LOGITS_BASE={start:x}', f'+LOGITS_COUNT={size}', '+LAYER_CHECKS=layers',
            '+DDR_DUMP=ddr.hex', f'+MAX_CYCLES={limit}']
    result = subprocess.run([exe.resolve(), *args], cwd=work, stdout=subprocess.PIPE,
                            stderr=subprocess.STDOUT, text=True)
    log = result.stdout
    (work/'simulation.log').write_text(log)
    require(result.returncode == 0, log[-2500:])
    require('DDR_BACKEND,litedram' in log and 'DDR SNAPSHOT FINISHED:' in log,
            'Expected a complete LiteDRAM run')
    require(re.findall(r'^LAYER_CHECK .*$', log, re.M) == checks and 'PERF_COUNTER_CHECK,PASS' in log,
            'Incomplete layer or performance checks')
    require(read_dump(work/'ddr.hex') == expected, 'Unexpected DDR writes')
    cycles = counters(log, 'PERF_TOTAL')['cycles']
    check_program_trace(log, meta)
    check_sc_execution(log, meta, cycles)
    operands = counters(log, 'SC_OPERANDS')
    trans = counters(log, 'SC_TRANS')
    return cycles, log, operands, trans


def run_package(args, work):
    from reference_numpy import execute as evaluate
    path = args.package
    plan = json.loads((path/'manifest.json').read_text())
    original = (path/'ddr.bin').read_bytes()
    desc = (path/'descriptors.bin').read_bytes()
    meta, image, code = compile_program(plan, original, desc, sc_pe4=True,
                                        force_trans=args.force_trans, queued=args.queued)
    _, traces = evaluate(original, desc)
    expected = run_serial(image, code, evaluate, meta=meta)
    cycles, _, _, _ = simulate(args.executable, work, meta, image, traces, expected, args.max_cycles)
    print(f"Package PASS cycles={cycles} layers={len(traces)}")


def run(exe, work, package, traces, variant):
    packed = variant in ('pe4', 'auto')
    meta, image = program_for(package, variant)
    matrices = [op for op in meta['listing'] if op['op'] == 'MATRIX']
    moves = [(op['mode'], op['size']) for op in meta['listing'] if op['op'] == 'TRANS']
    indices = meta['config_layers']
    # The 64 KiB input shares L1M with C, B and disjoint raw/packed windows.
    tiled = variant != 'default' and len(traces) == 1
    modes = [1, 2] if variant == 'auto' and not tiled else [int(packed)]*len(indices)
    expected_moves = []
    if packed:
        expected_moves = ([(35, rows*256) for rows in (120, 120, 16)] if tiled else
                          [(7, 64*32)] * modes.count(1))
    require(indices == ([0]*3 if tiled else list(range(len(traces)))) and
            [op['mode'] for op in matrices] == modes and moves == expected_moves,
            'Unexpected pointwise lowering')

    require(all(addr & LOCAL for addr in meta['layer_outputs']), 'Expected local results')
    cycles, log, operands, trans = simulate(exe, work, meta, image, traces)
    # Two four-lane vectors are consumed per cycle of a full 4x4 array.
    macs = sum(d['m']*d['n']*d['k'] for d in package[0]['commands'])
    require(f'SC_ARRAY,executed_macs={macs}\n' in log, 'Unexpected MAC count')
    vectors = 2*macs//16 if packed else 0
    if variant == 'auto' and len(traces) == 2:
        last = package[0]['commands'][-1]
        vectors -= last['m']*last['n']*last['k']//16  # A uses ordinary lane SRAM.
    require(operands['vectors'] == vectors and operands['read_words']*2 == vectors and
            bool(operands['write_words']) == packed, 'Unexpected PE4 operand traffic')
    blocks = sum(size//(4*8*(mode-3)) for mode, size in expected_moves)
    beats = sum(size//8 for _, size in expected_moves)
    require(trans['packets'] == len(expected_moves) and
            trans['blocks'] == trans['packed_blocks'] == blocks and
            trans['read_beats'] == trans['write_beats'] == beats, 'Unexpected TRANS traffic')
    print(f"{work.name} PASS cycles={cycles} layers={len(traces)}", flush=True)
    return cycles


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('executable', type=Path, help='SystemC graph_model_npu_tb with LiteDRAM')
    parser.add_argument('--out', type=Path, help='Keep simulation logs, inputs and DDR dumps')
    parser.add_argument('--package', type=Path, help='Run one graph compiler package instead of the short cases')
    parser.add_argument('--force-trans', action='store_true', help='Force P5 for eligible dynamic inputs')
    parser.add_argument('--queued', action='store_true', help='Enable independent SC engine queues')
    parser.add_argument('--max-cycles', type=int, default=4000000000, help='Cycle limit for --package')
    args = parser.parse_args()
    if (args.force_trans or args.queued) and not args.package:
        parser.error('--force-trans and --queued require --package')
    with tempfile.TemporaryDirectory() as tmp:
        if args.package:
            run_package(args, args.out or Path(tmp))
            sys.exit(0)
        for name, side, channels in [('chain', 8, [32, 32, 16]), ('tiled', 16, [256, 8])]:
            work = (args.out or Path(tmp))/name
            package = chain(side, channels)
            _, traces = execute(*package[1:])  # Original descriptors, before any program lowering.
            print(f'{name} {side}x{side} channels={channels}', flush=True)
            base, gemm, pe4, plain, auto = [
                run(args.executable, work/v, package, traces, v)
                for v in ('default', 'gemm', 'pe4', 'auto_gemm', 'auto')]
            print(f'Auto vs default cycles={auto-base:+d} ({100*(auto/base-1):+.2f}%)')
            print(f'Auto vs identical schedule with raw GEMM cycles={auto-plain:+d}')
            print(f'PE4 vs default cycles={pe4-base:+d} ({100*(pe4/base-1):+.2f}%) '
                  f'vs GEMM-only cycles={pe4-gemm:+d} ({100*(pe4/gemm-1):+.2f}%)')
