"""Check event MATRIX schedules against the original datapath and golden tensors."""
import argparse
from hashlib import sha256
import json
from pathlib import Path
import re
import tempfile

from events import measure, table
from pe4 import counters, read_dump
from check_program import run_serial
from program import LOCAL, assemble, compile_program, disassemble, validate_events
from reference_numpy import execute
from target import decode, require
from test_program import ProgramTests


def config(meta, image):
    task, = [op for op in meta['listing'] if op['op'] == 'MATRIX']
    return task, decode(image[task['src']:task['src']+64])


def replay33(src, policy):
    """Keep the original addresses, L1M destination and DDR contents of the six-port graph."""
    package = src/'package'
    plan = json.loads((package/'manifest.json').read_text())
    meta, image, _ = compile_program(plan, (package/'ddr.bin').read_bytes(),
                                     (package/'descriptors.bin').read_bytes(), sc_pe4=True,
                                     queued=True, events=True, gemm_prefetch=policy)
    layers = json.loads((src/'reference/reference.json').read_text())['layers']

    def golden(i):
        row = layers[i]
        data = bytes(read_dump(src/'reference/layers'/Path(row['expected_hex']).name)[:row['logical_bytes']])
        require(sha256(data).hexdigest() == row['sha256'], 'Bad layer reference')
        return data

    tasks = [op for op in meta['listing'] if op['op'] in ('MATRIX', 'ADD', 'POOL', 'GEMV')]
    op, = [x for i, x in zip(meta['config_layers'], tasks) if i == 33]
    cmd = plan['commands'][33]
    cfg = decode(image[op['src']:op['src']+64])
    require(op['op'] == 'MATRIX' and cfg['a'] == cmd['a'] < LOCAL and cfg['b'] == cmd['b'] < LOCAL
            and cfg['c'] == LOCAL and (cfg['m'], cfg['n'], cfg['k']) == (196, 256, 2304),
            'Expected the six-port ResNet-50 layer 33 schedule')
    src_data, result = golden(32), golden(33)
    code = assemble([dict(op='QUEUE', mode=1), dict(op, deps=0),
                     dict(op='STORE', src=0, dst=cmd['c'], size=len(result), deps=1),
                     dict(op='END')], sc_pe4=True)
    image = bytearray(image[:meta['base']] + code)
    image[cmd['a']:cmd['a']+len(src_data)] = src_data
    validate_events(code, image, plan['target'])
    expected = image.copy()
    expected[cmd['c']:cmd['c']+len(result)] = result
    single = dict(base=meta['base'], count=4, listing=disassemble(code, sc_pe4=True),
                  layer_outputs=[LOCAL], config_layers=[0], config_count=1, event_tiles=1,
                  output=dict(address=cmd['c'], logical_bytes=len(result)))
    return single, image, [dict(values=result)], expected


def run(exe, path, meta, image, traces, expected):
    task, d = config(meta, image)
    side = meta.get('pe_rows', 4)
    mt, nt = ((d[key]+side-1)//side for key in ('m', 'n'))
    kt = (d['k']+255)//256
    starts = mt*nt*kt
    cycles, stats = measure(exe, path, meta, image, traces, expected, mt*nt*d['k']*side*side,
                            False, max_cycles=25000000)
    log = (path/'simulation.log').read_text()
    events, = re.findall(r'^NPU_OPERAND_EVENTS (.+)$', log, re.M)
    loads = {k: int(v) for k, v in re.findall(r'(\w+)=(\d+)', events)}
    require(loads['matrix_start'] == starts, 'Incorrect tile count')
    plan = task.get('loop')
    if plan:
        record = counters(log, 'SC_LOOP')
        require(record['starts'] == starts and all(record[k] == plan[k] for k in
                ('mt', 'nt', 'kt', 'group', 'lead')), 'SC schedule differs from instruction')
        g = plan['group']
        a = mt*((nt+g-1)//g)*kt if plan['resident'] == 'A' else starts
        b = nt*((mt+g-1)//g)*kt if plan['resident'] == 'B' else starts
        require(loads['a_accept'] == loads['a_done'] == a and
                loads['b_accept'] == loads['b_done'] == b, 'Missing or redundant operand load')
        require(bool(record['early']) == (plan['lead'] > 1 and min(a, b) > 1),
                'Unexpected prefetch activity')
    else:
        require('SC_LOOP,' not in log, 'Legacy control took the planned path')
    return dict(case=path.parent.name, variant=path.name, cycles=cycles, matrix=stats['matrix_busy'],
                a_loads=loads['a_done'], b_loads=loads['b_done'], starts=starts)


CASES = [('B', (7, 7, 64, 20, 3)), ('A', (8, 8, 256, 16, 3)),
         ('tail', (5, 5, 40, 23, 3)), ('single', (5, 5, 32, 28, 1)),
         ('A_tail_k', (7, 7, 128, 32, 3)), ('none', (2, 2, 64, 4, 3))]


def sweep(exe, root, cases=CASES):
    for name, shape in cases:
        package = ProgramTests.conv_package(*shape, buffered=False)
        _, traces = execute(*package[1:])
        for policy, group in [('legacy', 4), ('1', 4), ('2', 4), ('3', 4), ('4', 4),
                              ('2', 3), ('1', 1), ('auto', 4)]:
            meta, image, code = compile_program(*package, sc_pe4=True, queued=True, events=True,
                                                gemm_prefetch=policy, gemm_group=group)
            validate_events(code, image, package[0]['target'])
            expected = run_serial(image, code, execute, meta=meta)
            row = run(exe, root/name/f'{policy}g{group}', meta, image, traces, expected)
            if policy == 'legacy':
                baseline = row['cycles']
            if policy == '1' and group == 4:
                require(row['cycles'] == baseline, 'Loop-only change affected timing')
            if policy == 'auto' and name in ('A', 'B'):
                require(row['cycles'] < baseline, 'No prefetch gain')
            yield row


if __name__ == '__main__':
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument('executable', type=Path)
    cli.add_argument('--out', type=Path)
    cli.add_argument('--resnet50', type=Path, help='Replay only layer 33 from a package + reference directory')
    args = cli.parse_args()
    with tempfile.TemporaryDirectory() as tmp:
        root = args.out or Path(tmp)
        if args.resnet50:
            rows = [run(args.executable, root/'layer33'/p, *replay33(args.resnet50, p))
                    for p in ('legacy', 'auto')]
        else:
            rows = list(sweep(args.executable, root))
        table(root/'cycles.csv', rows)
