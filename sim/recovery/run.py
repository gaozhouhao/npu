"""Check every DDR byte, require traffic on the expected ports, compare SC/RTL."""
import argparse
import csv
import re
import subprocess
from pathlib import Path

FIELDS = ('bytes', 'cycles', 'tasks', 'P1', 'P2', 'P3', 'P5', 'L1R', 'L1W', 'moves', 'overlap')
# The mover counts individual contiguous transfers. Queue entries are expanded
# into 16 LOADs and 4 TRANS copies, followed by a STORE, for the ND program.
GRAPH = {
    'graph_stem': (2, 3, ['P1', 'P2']),
    'graph_gap': (1, 2, ['P2']),
    'graph_dot16': (1, 1, ['P1']),
    'graph_point': (2, 4, ['P1']),
    'graph_parallel': (2, 3, ['P1', 'P3', 'overlap']),
    'graph_sigmoid': (4, 2, ['P3']),
    'graph_nd': (0, 21, ['P5']),
}


def parse(log, names):
    parts = re.split(r'^CASE (\w+)\s*$', log, flags=re.M)
    if parts[1::2] != names:
        raise ValueError('Case names or sequence differ from the test manifest')
    rows = {}
    for name, result in zip(names, parts[2::2]):
        lines = re.findall(r'^PASS DDR256 XBAR256 L1M256 (.*)$', result, flags=re.M)
        if len(lines) != 1:
            raise ValueError(f'Missing DDR comparison: {name}')
        row = {k: int(v) for k, v in re.findall(r'(\w+)=(\d+)', lines[0])}
        if not row['cycles'] or not (row['tasks'] or row['moves']):
            raise ValueError(f'{name} did not execute')
        if name in GRAPH:
            tasks, moves, ports = GRAPH[name]
            if (row['tasks'], row['moves']) != (tasks, moves):
                raise ValueError(f'{name} incorrect task or transfer count: {row}')
            ports = [*ports, 'L1R', 'L1W']
        elif name in ('vae_softmax', 'vae_imagenet_softmax', 'vae_resnet50_softmax'):
            local = name == 'vae_resnet50_softmax'
            if row['tasks'] != (8 if local else 6):
                raise ValueError(f'{name} incorrect Softmax task count: {row}')
            ports = ['P3', 'L1R', 'L1W'] if local else ['P3']
        else:
            ports = ['P3'] if name.startswith('vae_') else ['P1']
            if name == 'vae_matrix':
                ports.append('P1')
            if name in ('vae_local', 'vae_high', 'vae_matrix'):
                ports.extend(['L1R', 'L1W'])
        for port in ports:
            if not row[port]:
                raise ValueError(f'{name} missing {port} activity')
        rows[name] = row
    return rows


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('cases', type=Path)
    parser.add_argument('models', type=Path, nargs=2, help='SC then RTL executables, or their saved logs')
    parser.add_argument('--csv', type=Path, required=True)
    args = parser.parse_args()
    cases = sorted(args.cases.glob('*/args'))
    if not cases:
        raise ValueError('No test cases')
    names = [p.parent.name for p in cases]
    with (args.cases/'batch.txt').open('w') as manifest:
        for name, path in zip(names, cases):
            values = dict(line.split('=') for line in path.read_text().splitlines())
            print(name, values['+BASE'], values['+COUNT'], values['+WORDS'], file=manifest)
    runs = []
    for model, path in zip(('sc', 'rtl'), args.models):
        if path.suffix == '.log':
            log = path
        else:
            log = args.cases/(model+'.log')
            with log.open('w') as out:
                subprocess.run([str(path.resolve()), '+BATCH'], cwd=args.cases, stdout=out,
                               stderr=subprocess.STDOUT, check=True, timeout=600)
        runs.append(parse(log.read_text(), names))
    with args.csv.open('w', newline='') as out:
        table = csv.DictWriter(out, fieldnames=('case', 'model', *FIELDS))
        table.writeheader()
        for name, path in zip(names, cases):
            sc, rtl = [model[name] for model in runs]
            if sc != rtl or sc['bytes'] != 32*len((path.parent/'expected.hex').read_text().splitlines()):
                raise ValueError(f'{name} size or SC/RTL mismatch {sc} vs {rtl}')
            for model in ('sc', 'rtl'):
                table.writerow(dict(case=name, model=model, **sc))
            print('PASS', name, sc)


if __name__ == '__main__':
    main()
