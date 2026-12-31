"""Compare serialized and concurrent issue of the same double-branch event program."""
import argparse
import csv
import json
from pathlib import Path
import re
import subprocess
import tempfile

from pe4 import check_systemc_trace, counters, read_dump, simulate, write_hex
from check_program import run_serial
from program import OPCODES, assemble, compile_program, validate_events
from reference_int8 import execute
from target import decode, require
from test_program import ProgramTests


def table(path, rows):
    with path.open('w', newline='') as stream:
        writer = csv.DictWriter(stream, fieldnames=rows[0].keys())
        writer.writeheader()
        writer.writerows(rows)


def write_checks(path, meta, image, traces):
    # Build each tile from the dense original graph reference. Validate it at
    # producer completion before a later consumer can recycle the allocation.
    configs = [op for op in meta['listing'] if op['op'] in ('MATRIX', 'ADD')]
    require(len(configs) == len(meta['config_layers']) == meta['config_count'], 'Unexpected compute')
    gold = [bytes(x & 255 for x in t['values']) for t in traces]
    spans = [[] for _ in gold]
    with (path/'layers').open('w') as stream:
        for index, (op, layer) in enumerate(zip(configs, meta['config_layers'])):
            pos = op['src']
            cfg = decode(image[pos:pos+64])
            addr = cfg['c']
            rows, width, pitch = 1, cfg['m'], cfg['m']
            if op['op'] == 'MATRIX':
                # Native CONV has implicit dense C. Word 12 is its spatial geometry.
                rows, width = cfg['m'], cfg['n']
                pitch = width if cfg['opcode'] == 2 else cfg['words10_12'][2]
                require(cfg['flags'] & 2 and pitch >= width, 'Expected INT8 tiles with valid pitch')
            size = rows * width
            lo = addr - meta['layer_outputs'][layer]
            require(0 <= lo and lo+(rows-1)*pitch+width <= len(gold[layer]), 'Output tile outside golden')
            if pitch == width:
                spans[layer].append((lo, lo+size))
                data = gold[layer][lo:lo+size]
            else:
                intervals = [(lo+r*pitch, lo+r*pitch+width) for r in range(rows)]
                spans[layer].extend(intervals)
                data = b''.join(gold[layer][a:b] for a,b in intervals)
            write_hex(path/f'golden{index}.hex', data)
            print(index, cfg['opcode'], f'{addr:x}', size, f'golden{index}.hex', file=stream)
    for ranges, data in zip(spans, gold):
        cursor = 0
        for lo, hi in sorted(ranges):
            require(lo == cursor, 'Gap or duplicate tile in layer')
            cursor = hi
        require(cursor == len(data), 'Incomplete layer')


def check_events(path, log, meta, cycles):
    # Completion order can differ from program order. Reconstruct the actual
    # issue/retire intervals and independently check what the masks require.
    rows = [dict((k, int(v)) for k, v in (pair.split('=') for pair in line.split(',')))
            for line in re.findall(r'^SC_TASK,(.+)$', log, re.M)]
    require(len(rows) == sum('deps' in op for op in meta['listing']), 'Unexpected task count')
    rows.sort(key=lambda r: r['seq'])
    table(path/'timeline.csv', rows)
    by_engine = {'MATRIX': [], 'ADD': [], 'MOVE': []}
    base = index = drained = 0
    for op in meta['listing']:
        name = op['op']
        if name in ('QUEUE', 'END'):
            continue
        if name == 'WAIT':
            base = index
            drained = max((r['end'] for r in rows[:index]), default=0)
            continue
        row = rows[index]
        require((row['seq'], row['op'], row['deps']) == (index, OPCODES[name], op['deps']),
                f'Task {index} does not match program')
        begin, end = row['start'], row['end']
        require(drained <= begin < end <= cycles, f'Invalid timestamps at {index}')
        for bit, older in enumerate(rows[base:index]):
            if row['deps'] & (1 << bit):
                require(older['end'] <= begin, f'Task {index} did not wait for {base+bit}')
        by_engine[name if name in ('MATRIX', 'ADD') else 'MOVE'].append((begin, end))
        index += 1
    for name, slots in by_engine.items():
        slots.sort()
        require(all(prev[1] <= cur[0] for prev, cur in zip(slots, slots[1:])), f'Conflicting {name} issue')
    stats = counters(log, 'SC_EVENTS')
    observed = counters(log, 'SC_OBSERVED')
    # Frontend intervals include the command handshake. Actual busy outputs
    # rise on the following cycle and are low when done is sampled.
    overlaps = [min(b, d)-max(a, c) for a, b in by_engine['MATRIX']
                for c, d in by_engine['ADD'] if min(b, d) > max(a, c)]
    require(sum(overlaps) == stats['gemm_add'], 'GEMM/ADD overlap counter mismatch')
    require(sum(n-1 for n in overlaps) == observed['both'], 'Engine overlap mismatch')
    for engine in ('MATRIX', 'ADD'):
        intervals = by_engine[engine]
        duration = sum(b-a for a, b in intervals)
        require(duration == stats[engine.lower()+'_busy'], engine+' busy counter mismatch')
        require(duration-len(intervals) == observed[engine.lower()], engine+' busy port mismatch')
    stats['observed_gemm_add'] = observed['both']
    return stats


def measure(exe, path, meta, image, traces, expected, macs, serial, *, fenced=False, switches=(),
            max_cycles=3000000):
    path.mkdir(parents=True, exist_ok=True)
    write_checks(path, meta, image, traces)
    (path/'program.json').write_text(json.dumps(meta, indent=2)+'\n')
    (path/'program.bin').write_bytes(image[meta['base']:])
    write_hex(path/'in.hex', image)
    count, output = meta['config_count'], meta['output']
    args = ['+DDR_HEX=in.hex', f'+IMAGE_WORDS={len(image)//4}', f"+DESC_BASE={meta['base']:x}",
            f"+DESC_COUNT={meta['count']}", f'+LAYER_COUNT={count}', f'+CONFIG_COUNT={count}',
            f"+LOGITS_BASE={output['address']:x}", f"+LOGITS_COUNT={output['logical_bytes']}",
            '+LAYER_CHECKS=layers', '+DDR_DUMP=ddr.hex', f'+MAX_CYCLES={max_cycles}', *switches]
    if serial:
        args.append('+SC_SERIAL_ADD')
    result = subprocess.run([exe.resolve(), *args], cwd=path, stdout=subprocess.PIPE,
                            stderr=subprocess.STDOUT, text=True)
    log = result.stdout
    (path/'simulation.log').write_text(log)
    require(result.returncode == 0, log[-3000:])
    require('AXI_WRITE_WIDTH,64\n' in log and 'DDR_BACKEND,litedram' in log and
            'MODEL_NPU FINISHED:' in log and 'DDR SNAPSHOT FINISHED:' in log and
            'PERF_COUNTER_CHECK,PASS' in log and
            f"PROGRAM_FETCH PASS instructions={meta['count']} configs={count}\n" in log,
            'Incomplete simulation or incorrect fetch counts')
    checks = re.findall(r'^SC_TILE PASS index=(\d+)\b', log, re.M)
    require(sorted(map(int, checks)) == list(range(count)), 'Missing tile comparison')
    require(read_dump(path/'ddr.hex') == expected, 'DDR image differs from golden')
    cycles = counters(log, 'PERF_TOTAL')['cycles']
    require(counters(log, 'SC_ARRAY')['executed_macs'] == macs, 'MAC count mismatch')
    check_systemc_trace(log, meta, cycles, False)
    stats = check_events(path, log, meta, cycles)
    parallel = not serial and not fenced and meta['event_tiles'] > 1
    require(bool(stats['observed_gemm_add']) == parallel, 'Unexpected MATRIX/ADD concurrency')
    print(f'{path.parent.name}/{path.name} PASS cycles={cycles} overlap={stats["observed_gemm_add"]}', flush=True)
    return cycles, stats


def check_next_frame(exe, root, package, meta, code, previous, macs):
    """Use the first run's DDR dump. Replace only the external HWC bytes."""
    _, original, desc = package
    start = meta['input']['address']
    end = start + meta['input']['logical_bytes']
    frame = bytes((i*19 + i//31) & 255 for i in range(end-start))
    require(meta['input_layout'] == 'hwc' and previous[meta['base']:] == code,
            'Expected reusable HWC program')
    image = previous[:start] + frame + previous[end:]
    golden, traces = execute(original[:start] + frame + original[end:], desc)
    lo = meta['output']['address']
    hi = lo + meta['output']['logical_bytes']
    require(previous[lo:hi] != golden[lo:hi], 'Second frame must change the output')
    expected = image[:lo] + golden[lo:hi] + image[hi:]
    measure(exe, root/'next_frame', meta, image, traces, expected, macs, False)


def run(exe, legacy, root, stem, force, tiles):
    name = ('stem' if stem else 'shared') + ('_force' if force else '_auto')
    package = ProgramTests.branch_package(stem=stem)
    golden, traces = execute(*package[1:])
    options = dict(sc_pe4=True, queued=True, force_trans=force)
    macs = 131072 if stem else 65536
    row = dict(case=name, macs=macs, tiles=tiles)
    if legacy:
        meta, image, code = compile_program(*package, **options)
        cycles, log, _, _ = simulate(legacy, root/name/'queued', meta, image, traces,
                                     run_serial(image, code, meta=meta))
        require(counters(log, 'SC_ARRAY')['executed_macs'] == macs, 'Legacy MAC count mismatch')
        row['queued'] = cycles
    for n, label in [(1, 'unsplit'), (tiles, 'split')]:
        meta, image, code = compile_program(*package, events=True, event_tiles=n, **options)
        require(meta['event_tiles'] == n, 'Compiler did not select requested partition')
        validate_events(code, image, package[0]['target'])
        # Only the final STORE should change DDR in this graph.
        expected = bytearray(image)
        lo = meta['output']['address']
        hi = lo + meta['output']['logical_bytes']
        expected[lo:hi] = golden[lo:hi]
        require(run_serial(image, code, meta=meta) == expected, 'Unexpected software result')
        for serial in (True, False):
            key = label + ('_serial' if serial else '_parallel')
            row[key], stats = measure(exe, root/name/key, meta, image, traces, expected, macs, serial)
    row.update(stats)
    if name == 'shared_auto' and tiles == 2:
        previous = read_dump(root/name/'split_parallel'/'ddr.hex')
        check_next_frame(exe, root/name, package, meta, code, previous, macs)
    if tiles == 2:
        # A controlled change of one bit, without +SC_SERIAL_ADD. Even
        # disjoint tiles must wait when explicitly linked by the compiler.
        ops = [dict(op) for op in meta['listing']]
        tasks = [op for op in ops if 'deps' in op]
        first = next(i for i, op in enumerate(tasks) if op['op'] == 'ADD')
        require(first+1 < 32 and tasks[first+1]['op'] == 'MATRIX', 'Missing tail projection')
        tasks[first+1]['deps'] |= 1 << first
        fenced = assemble(ops, sc_pe4=True)
        require(sum((a ^ b).bit_count() for a, b in zip(code, fenced)) == 1, 'Expected one event bit')
        validate_events(fenced, image, package[0]['target'])
        expected[meta['base']:] = fenced
        row['extra_edge'], _ = measure(exe, root/name/'extra_edge', dict(meta, listing=ops),
                                       image[:meta['base']]+fenced, traces, expected, macs, False,
                                       fenced=True)
        require(row['extra_edge'] == row['split_serial'], 'Explicit event did not serialize tasks')
    row['split_parallel_pe_pct'] = round(100*macs/(16*row['split_parallel']), 4)
    row['saved_vs_split_serial'] = row['split_serial'] - row['split_parallel']
    row['saved_vs_unsplit'] = row['unsplit_parallel'] - row['split_parallel']
    if legacy:
        row['saved_vs_queued'] = row['queued'] - row['split_parallel']
    return row


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('executable', type=Path)
    parser.add_argument('--out', type=Path)
    parser.add_argument('--legacy-exe', type=Path, help='Also replay the prior queued baseline')
    parser.add_argument('--quick', action='store_true', help='Only shared input with automatic layout')
    parser.add_argument('--tiles', type=int, default=2)
    args = parser.parse_args()
    with tempfile.TemporaryDirectory() as tmp:
        root = args.out or Path(tmp)
        cases = [(False, False)] if args.quick else [(False, False), (False, True), (True, False), (True, True)]
        rows = [run(args.executable, args.legacy_exe, root, stem, force, args.tiles) for stem, force in cases]
        table(root/'cycles.csv', rows)
        for row in rows:
            print(row)
