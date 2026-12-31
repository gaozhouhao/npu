#!/usr/bin/env python3
"""Compare completed six-port LiteDRAM logs, never used as simulator input.

PROGRAM_COMPUTE timestamps are issue cycles. PROGRAM_MOVE timestamps are
completion cycles. PERF_LAYER excludes time outside the compute commands.
The run harness separately checks the contents of the final DDR snapshot.
"""

import argparse
import csv
import json
from pathlib import Path
import re


MONITORS = ('NPU_DECOUPLED_PERF', 'NPU_OPERAND_PERF', 'NPU_OPERAND_STALL',
            'NPU_OPERAND_EVENTS', 'NPU_LOAD_LATENCY', 'NPU_MATRIX_GAP')
SINGLE = ('PROGRAM_CONFIG', 'MODEL_CONFIG', 'PROGRAM_FETCH PASS',
          'LITEDRAM_PRELOAD PASS', 'LITEDRAM_READBACK PASS', 'PERF_IDMA_READ',
          'PERF_OUTSTANDING', 'PERF_TOTAL', 'PERF_WAIT', 'MODEL_NPU FINISHED:')
SERIES = ('PROGRAM_COMPUTE', 'PROGRAM_MOVE', 'LAYER_CHECK PASS', 'PERF_LAYER')


def read_run(path):
    """Keep every reported counter. Ignore filesystem paths and simulator wall time."""
    lines = path.read_text().splitlines()

    def require(ok, message):
        if not ok:
            raise ValueError(f'{path}: {message}')

    for line in ('AXI_WRITE_WIDTH,64', 'DDR_BACKEND,litedram', 'PERF_COUNTER_CHECK,PASS'):
        require(lines.count(line) == 1, f'expected one {line}')

    rows = {tag: [] for tag in SINGLE + SERIES + MONITORS}
    record = re.compile(r'^(' + '|'.join(rows) + r')[, ](.+)$')
    for line in lines:
        match = record.match(line)
        if not match:
            continue
        tag, fields = match.groups()
        row = dict(pair.split('=') for pair in re.split('[, ]', fields))
        if tag == 'PROGRAM_COMPUTE':
            row['layer'] = str(len(rows['PERF_LAYER']))
        rows[tag].append(row)

    for tag in SINGLE:
        require(len(rows[tag]) == 1, f'expected exactly one {tag}')
    program, model, fetch = (rows[key][0] for key in SINGLE[:3])
    total, finish = rows['PERF_TOTAL'][0], rows['MODEL_NPU FINISHED:'][0]
    require(program['ports'] == '6', 'expected six ports')
    require(program['instructions'] == fetch['instructions'] == model['descriptor_count']
            == finish['descriptors'], 'instruction count mismatch')
    for op in ('LITEDRAM_PRELOAD PASS', 'LITEDRAM_READBACK PASS'):
        require(int(rows[op][0]['bytes']) == 4 * int(model['image_words']), f'incomplete {op}')
    require(int(total['cycles']) > 0 and all(finish[k] == total[k] for k in
            ('cycles', 'read_beats', 'write_beats', 'written_bytes')), 'invalid total counters')
    layers, configs = int(program['layers']), int(fetch['configs'])
    require(layers == int(finish['layers']) and configs >= layers > 0, 'invalid layer count')
    for tag, count in [('PROGRAM_COMPUTE', configs), ('LAYER_CHECK PASS', layers),
                       ('PERF_LAYER', layers)]:
        require(len(rows[tag]) == count and all(int(r['index']) == i for i, r in enumerate(rows[tag])),
                f'incomplete or out-of-order {tag}')
    for check, perf in zip(rows['LAYER_CHECK PASS'], rows['PERF_LAYER']):
        require(check['opcode'] == perf['opcode'] and int(check['checked_bytes']) > 0,
                f'invalid tensor check at layer {perf["index"]}')
        perf['checked_bytes'] = check['checked_bytes']
    matrices = sum(r['op'] == '10' for r in rows['PROGRAM_COMPUTE'])
    for tag in MONITORS:
        require(len(rows[tag]) == matrices, f'incomplete {tag}')
    return rows


def compare(reference, model, out, macs=None):
    ref, sim = read_run(reference), read_run(model)
    text = model.read_text()
    if not all(tag in text for tag in ('SYSTEMC_FRONTEND ', 'SYSTEMC_CROSSBAR ', 'SC_ARRAY,')):
        raise ValueError(f'{model}: missing SystemC completion records')
    if 'SYSTEMC_FRONTEND ' in reference.read_text():
        raise ValueError(f'{reference}: use an independent RTL log as the reference')
    out.mkdir(parents=True, exist_ok=True)
    mismatches = {}
    for tag, expected in ref.items():
        actual = sim[tag]
        if expected != actual:
            first = next((i for i, pair in enumerate(zip(expected, actual)) if pair[0] != pair[1]),
                         min(len(expected), len(actual)))
            mismatches[tag] = dict(index=first, reference=expected[first:first+1],
                                   model=actual[first:first+1])

    summary = dict(match=not mismatches, first_differences=mismatches,
                   instructions=int(ref['PROGRAM_FETCH PASS'][0]['instructions']),
                   matrix_configs=len(ref[MONITORS[0]]),
                   checked_ddr_bytes=int(ref['LITEDRAM_READBACK PASS'][0]['bytes']))
    busy = re.findall(r'^SYSTEMC_FRONTEND cycles=(\d+) ', text, re.M)
    lock = re.findall(r'^SYSTEMC_LOCKSTEP PASS cycles=(\d+)$', text, re.M)
    total = int(sim['PERF_TOTAL'][0]['cycles'])
    if busy != [str(total-1)] or (lock and lock != busy):
        raise ValueError('SystemC busy interval differs from PERF_TOTAL excluding DONE sampling')
    summary.update(frontend_busy_cycles=int(busy[0]), lockstep=bool(lock))
    if macs is not None:
        if macs <= 0:
            raise ValueError('--macs must be positive')
        summary['useful_macs'] = macs
    for name, run in [('reference', ref), ('model', sim)]:
        counters = {k: int(v) for tag in ('PERF_TOTAL', 'PERF_WAIT') for k, v in run[tag][0].items()}
        counters['outside_layer_cycles'] = counters['cycles'] - sum(
            int(r['cycles']) for r in run['PERF_LAYER'])
        if macs is not None:
            counters['equivalent_pe_pct'] = 100 * macs / (16 * counters['cycles'])
        summary[name] = counters
    summary['delta_cycles'] = summary['model']['cycles'] - summary['reference']['cycles']

    for name, tag, timing in [('layers', 'PERF_LAYER', 'cycles'),
                              ('configs', 'PROGRAM_COMPUTE', 'cycle'),
                              ('moves', 'PROGRAM_MOVE', 'cycle')]:
        pairs = list(zip(ref[tag], sim[tag]))
        delta = [int(b[timing]) - int(a[timing]) for a, b in pairs]
        summary[name] = dict(reference=len(ref[tag]), model=len(sim[tag]),
                             matched=sum(a == b for a, b in pairs),
                             max_abs_delta_cycles=max(map(abs, delta), default=0))
        keys = list(ref[tag][0]) if ref[tag] else []
        with (out / (name + '.csv')).open('w', newline='') as stream:
            writer = csv.writer(stream, lineterminator='\n')
            writer.writerow(['record', 'match', 'delta_cycles'] +
                            [f'{s}_{k}' for k in keys for s in ('reference', 'model')])
            for i, ((a, b), diff) in enumerate(zip(pairs, delta)):
                writer.writerow([i, int(a == b), diff] + [r.get(k) for k in keys for r in (a, b)])

    (out / 'summary.json').write_text(json.dumps(summary, indent=2) + '\n')
    return summary


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('reference', type=Path)
    parser.add_argument('model', type=Path)
    parser.add_argument('--out', type=Path, required=True)
    parser.add_argument('--macs', type=int, help='whole-network useful MACs including GEMV')
    args = parser.parse_args()
    try:
        result = compare(**vars(args))
    except (ValueError, KeyError, OSError) as exc:
        parser.error(str(exc))
    print(json.dumps(result, indent=2))
    raise SystemExit(0 if result['match'] else 1)
