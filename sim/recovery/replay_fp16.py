"""Time the independent programs emitted by resnet50_fp16_reference.py.

Runs are independent and may be verified concurrently. Each program starts
from reset. Sum cycles only for the offloaded part, excluding all host steps.
"""
import argparse
from concurrent.futures import ThreadPoolExecutor
import csv
import json
from pathlib import Path
import subprocess


def run_model(model, folder, out):
    meta = json.loads((folder/'meta.json').read_text())
    cmd = [str(model), str(folder), str(meta['base']), str(meta['count']),
           str(out/(folder.name+'.csv'))]
    log = out/(folder.name+'.log')
    with log.open('w') as stream:
        proc = subprocess.run(cmd, stdout=stream, stderr=subprocess.STDOUT)
    passes = [line for line in log.read_text().splitlines() if line.startswith('PASS GRAPH ')]
    if proc.returncode or len(passes) != 1:
        raise RuntimeError(f'{folder.name} failed, see {log}')
    stats = {k: json.loads(v) for k, v in (term.split('=') for term in passes[0].split()[2:])}
    if (stats['tasks'] != meta['config_count'] or stats['feeds'] != meta.get('fp16_k_steps', 0)
            or stats['ddr_checked'] != meta['image_bytes']):
        raise ValueError(f'Execution counters differ for {folder.name}')
    print(f"{folder.name} PASS {stats['cycles']} cycles", flush=True)
    return dict(name=folder.name, **stats)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('images', type=Path)
    parser.add_argument('model', type=Path)
    parser.add_argument('out', type=Path)
    parser.add_argument('--jobs', type=int, default=1)
    args = parser.parse_args()
    args.out.mkdir(parents=True, exist_ok=True)
    names = json.loads((args.images/'order.json').read_text())
    if len(set(names)) != 71 or len(names) != 71 or names[-1] != 'softmax':
        raise ValueError('Expected 54 MATRIX, 16 residuals and Softmax')
    with ThreadPoolExecutor(max_workers=args.jobs) as workers:
        futures = [workers.submit(run_model, args.model.resolve(), args.images/name, args.out)
                   for name in names]
        rows = [future.result() for future in futures]
    with (args.out/'cycles.csv').open('w', newline='') as stream:
        writer = csv.DictWriter(stream, fieldnames=rows[0], lineterminator='\n')
        writer.writeheader()
        writer.writerows(rows)
    total = sum(row['cycles'] for row in rows)
    macs = sum(row['matrix_macs'] for row in rows)
    print(f'PASS host-assisted replay, summed SC cycles={total}, MATRIX MACs={macs}, '
          f'PE utilization on offloaded work={100*macs/(32*total):.5f}%')


if __name__ == '__main__':
    main()
