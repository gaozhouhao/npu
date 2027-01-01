"""Replay identical SC event images with and without P4 port sharing."""
import argparse
import csv
from pathlib import Path
import tempfile

from events import (OPCODES, ProgramTests, compile_program, counters, execute, measure,
                    require, run_serial, table, validate_events)
from pe4 import chain


def overlap(path):
    with (path/'timeline.csv').open() as stream:
        tasks = [{k: int(v) for k, v in row.items()} for row in csv.DictReader(stream)]
    def intervals(name):
        return [(i['start'], i['end']) for i in tasks if i['op'] == OPCODES[name]]
    def shared(name):
        return sum(max(0, min(b, d)-max(a, c)) for a, b in intervals('MATRIX')
                   for c, d in intervals(name))
    return shared('LOAD'), shared('TRANS')


def compare(exe, baseline, root, name, package, policy):
    plan, initial, desc = package
    meta, image, code = compile_program(*package, sc_pe4=True, queued=True, events=True,
                                        l1m_buffering=policy, gemm_prefetch='legacy' if baseline else 'auto')
    validate_events(code, image, plan['target'])
    macs = sum(d['m']*d['k']*d['n'] for d in plan['commands'] if d['opcode'] == 2)
    golden, traces = execute(initial, desc)
    expected = run_serial(image, code, meta=meta)
    start = meta['output']['address']
    end = start + meta['output']['logical_bytes']
    require(expected[start:end] == golden[start:end], 'Bad reference output')
    size = sum(op['size'] for op in meta['listing'] if op['op'] == 'TRANS')
    cases = [('serial', ['+SC_SERIAL_P4']), ('load', ['+SC_SERIAL_TRANS']), ('shared', [])]
    if baseline:
        cases.insert(0, ('original', []))
    rows = {}
    for label, switches in cases:
        path = root/name/label
        sim = baseline if label == 'original' else exe
        cycles, _ = measure(sim, path, meta, image, traces, expected, macs, False, switches=switches)
        log = (path/'simulation.log').read_text()
        load, trans = overlap(path)
        total = counters(log, 'PERF_TOTAL')
        p5 = counters(log, 'SC_TRANS')
        require(p5['read_beats'] == p5['write_beats'] == size//8, 'P5 volume mismatch')
        if rows:
            ref = next(iter(rows.values()))
            require(all(total[k] == ref[k] for k in ('read_beats', 'write_beats')),
                    f'{name}/{label} changed DDR traffic')
        require(load+trans == counters(log, 'SC_PIPELINE')['move_compute'], 'Overlap mismatch')
        if label != 'original':
            port = counters(log, 'SC_P4')
            require(port['trans_io'] == size//4 and
                    port.get('trans_duplex', 0) == p5.get('duplex_cycles', 0) and
                    0 <= port['trans_mac'] <= port['trans_busy'] <= trans, 'P5 handshake mismatch')
        else:
            port = dict(trans_mac=0, trans_busy=0)
        if label != 'shared':
            require(not trans, 'Serialized P4 control overlapped a local TRANS')
            if label == 'load' and name != 'fork8_auto':
                require(load > 0, 'LOAD could not run beside a local MATRIX')
        elif name in ('64k_auto', 'fork32_auto', 'fork32_double'):
            require(port['trans_mac'] > 0, 'No physical TRANS and PE overlap')
            require(cycles < rows['load']['cycles'], 'No gain beyond LOAD prefetch')
        else:
            require(not trans, 'Single live A slot was overwritten')
        rows[label] = dict(case=name, variant=label, cycles=cycles, macs=macs,
                           pe_pct=round(100*macs/(16*cycles), 4), read_beats=total['read_beats'],
                           write_beats=total['write_beats'], load_overlap=load, trans_overlap=trans,
                           trans_busy=port['trans_busy'], trans_mac=port['trans_mac'])
    if baseline:
        require(rows['original']['cycles'] == rows['serial']['cycles'], 'Control changed timing')
    if name == 'fork8_auto':
        require(rows['shared']['cycles'] == rows['serial']['cycles'], 'Single tile changed timing')
    print(f"{name} PASS cycles " + ' / '.join(str(row['cycles']) for row in rows.values()))
    return list(rows.values())


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('executable', type=Path)
    parser.add_argument('--baseline-exe', type=Path, help='Previous SC_EVENTS executable')
    parser.add_argument('--out', type=Path, help='Keep logs, per-task timelines and cycle comparisons')
    args = parser.parse_args()
    with tempfile.TemporaryDirectory() as tmp:
        root = args.out or Path(tmp)
        conv = chain(16, [256, 8])
        fork = ProgramTests.branch_package(side=32)
        cases = [('64k_auto', conv, 'auto'), ('64k_single', conv, 'single'),
                 ('fork8_auto', ProgramTests.branch_package(), 'auto'),
                 ('fork32_auto', fork, 'auto'), ('fork32_double', fork, 'double')]
        rows = [row for case in cases for row in compare(args.executable, args.baseline_exe, root, *case)]
        table(root/'cycles.csv', rows)
