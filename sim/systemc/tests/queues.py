"""Short paired LiteDRAM runs for queued issue. No model downloads."""
import argparse
import csv
from pathlib import Path
import re
import tempfile

from pe4 import counters, simulate
from check_graph_compiler import fixture
from check_program import run_serial
from graph_compiler import compile_graph
from program import assemble, compile_program
from reference_numpy import execute
from target import decode, encode, require
from test_program import ProgramTests


def trans_probe(plan, meta, image):
    """Directed route test only. Left uses DDR, P5 prepares right in L1M."""
    ops = meta['listing']
    left, right = meta['layout_plan'][:2]
    load = next(i for i in ops if i['op'] == 'LOAD')
    # Keep only the right branch's packed weights in L1M.
    load.update(src=right['weights_ddr'], dst=right['b_l1m'], size=right['n']*right['k'])
    m, second = [i for i, inst in enumerate(ops) if inst['op'] == 'MATRIX']
    first = ops[m]
    first['mode'] = 2
    dest = plan['regions'][left['output']]['address']
    data = bytearray(image[:meta['base']])
    for inst in (first, next(i for i in ops if i['op'] == 'ADD')):
        pos = inst['src']
        cfg = decode(data[pos:pos+64])
        if inst is first:
            cfg.update(a=meta['input']['address'], b=left['weights_ddr'], c=dest)
        else:
            cfg.update(a=dest)
        data[pos:pos+64] = encode(cfg)
    meta['layer_outputs'][0] = dest
    # Move the compute and its optional fence together, before TRANS.
    t = next(i for i, inst in enumerate(ops) if inst['op'] == 'TRANS')
    ops[t:second] = ops[m:second] + ops[t:m]
    code = assemble(ops, sc_pe4=True)
    meta.pop('layout_plan')
    return bytes(data)+code, code


def run(exe, root, name, package, force=False):
    golden, traces = execute(*package[1:])
    rows = []
    for queued in (False, True):
        meta, image, code = compile_program(*package, sc_pe4=True, force_trans=force, queued=queued)
        if name == 'trans_probe':
            image, code = trans_probe(package[0], meta, image)
        expected = run_serial(image, code, execute, meta=meta)
        start = meta['output']['address']
        end = start + meta['output']['logical_bytes']
        require(golden[start:end] == expected[start:end], 'INT8 output mismatch')
        # Everything except control instructions must match the prior program.
        work = [op for op in meta['listing'] if op['op'] not in ('WAIT', 'QUEUE')]
        if queued:
            require(image[:meta['base']] == payload and work == original, 'Work changed')
        else:
            payload, original = image[:meta['base']], work
        path = root/name/('queued' if queued else 'legacy')
        cycles, log, _, _ = simulate(exe, path, meta, image, traces, expected)
        macs = counters(log, 'SC_ARRAY')['executed_macs']
        pipeline = counters(log, 'SC_PIPELINE')
        if not queued:
            previous = {'old_'+key: value for key, value in pipeline.items()}
        loads = int(re.search(r'concurrent_loads=(\d+)', log)[1])
        rows.append((cycles, meta['count'], macs, loads))
    stats = counters(log, 'SC_QUEUES')
    stats.update(pipeline)
    (before, old_count, old_macs, old_loads), (after, count, macs, loads) = rows
    require(macs == old_macs and stats['config_overlap'] and stats['peak'] > 1,
            'Expected identical work and real config fetch overlap')
    require(all(stats[i['op'].lower()] for i in original if i['op'] != 'END'), 'Missing queue')
    if name == 'tiled':
        require(loads > 0 and stats['move_compute'] > 0, 'Failed to overlap LOAD and MATRIX')
    if name == 'trans_probe':
        require(loads == 0 and previous['old_move_compute'] == 0 and stats['move_compute'] > 0
                and after < before, 'Failed to overlap independent TRANS and MATRIX')
    if name.startswith('shared'):
        require(stats['move_compute'] == 0 and after < before, 'Unexpected small-graph schedule')
    print(f'{name} PASS {before} -> {after} cycles, saved {before-after}', flush=True)
    return dict(case=name, baseline=before, queued=after, saved=before-after,
                saved_pct=round((before-after)*100/before, 4), macs=macs,
                old_pe_pct=round(macs*100/(16*before), 4), pe_pct=round(macs*100/(16*after), 4),
                old_count=old_count, count=count, old_concurrent_loads=old_loads,
                concurrent_loads=loads, **previous, **stats)


def main(exe, root):
    rows = []
    for stem in (False, True):
        package = ProgramTests.branch_package(stem=stem)
        for force in (False, True):
            name = ('stem' if stem else 'shared') + ('_force' if force else '_auto')
            rows.append(run(exe, root, name, package, force))
    rows.append(run(exe, root, 'tiled', ProgramTests.branch_package(side=66)))
    rows.append(run(exe, root, 'trans_probe', ProgramTests.branch_package(), force=True))
    graph, cfg, quant, data = fixture()
    cfg['conv_buf_enable'] = True
    rows.append(run(exe, root, 'mixed', compile_graph(graph, cfg, quant, data)))
    with (root/'cycles.csv').open('w', newline='') as stream:
        writer = csv.DictWriter(stream, fieldnames=rows[0].keys())
        writer.writeheader()
        writer.writerows(rows)


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('executable', type=Path)
    parser.add_argument('--out', type=Path)
    args = parser.parse_args()
    with tempfile.TemporaryDirectory() as tmp:
        main(args.executable, args.out or Path(tmp))
