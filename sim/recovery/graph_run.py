"""Run the seed-8 graph in the clocked SC hybrid with stream-level DDR."""
import argparse
import csv
import hashlib
import json
from pathlib import Path
import re
import subprocess


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('image', type=Path)
    parser.add_argument('model', type=Path)
    parser.add_argument('out', type=Path)
    parser.add_argument('--stall', action='store_true')
    args = parser.parse_args()
    src, out = args.image, args.out
    out.mkdir(parents=True, exist_ok=True)
    manifest = check_image(src)
    command = [str(args.model.resolve()), str(src), str(manifest['base']),
               str(manifest['count']), str(out/'graph.csv')]
    if args.stall:
        command.append('+GRAPH_STALL')
    with (out/'graph.log').open('w') as log:
        with subprocess.Popen(command, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                              text=True) as proc:
            for line in proc.stdout:
                print(line, end='', flush=True)
                log.write(line)
                log.flush()
        if proc.returncode:
            raise subprocess.CalledProcessError(proc.returncode, command)
    summarize(src, out, args.stall)


def check_image(src):
    manifest = json.loads((src/'program.json').read_text())
    ref = json.loads((src/'reference.json').read_text())
    for path, key in [('program.ddr.bin', 'image'), ('expected.ddr.bin', 'expected_ddr'),
                      ('program.bin', 'program'), ('golden71.bin', 'logits')]:
        if hashlib.sha256((src/path).read_bytes()).hexdigest() != ref[key+'_sha256']:
            raise ValueError(f'{path} checksum mismatch')
    with (src/'tasks.csv').open() as stream:
        tasks = list(csv.DictReader(stream))
    if len(tasks) != ref['tasks'] or len(tasks) != manifest['config_count']:
        raise ValueError('Incomplete task table')
    for i, task in enumerate(tasks):
        if (int(task['task']) != i or int(task['layer']) != manifest['config_layers'][i] or
                hashlib.sha256((src/task['file']).read_bytes()).hexdigest() != task['sha256']):
            raise ValueError(f'Bad expected output for task {i}')
    return manifest


def summarize(src, out, stall=False):
    ref = json.loads((src/'reference.json').read_text())
    log = (out/'graph.log').read_text()
    records = re.findall(r'^PASS GRAPH (.+)$', log, re.MULTILINE)
    if len(records) != 1:
        raise ValueError('Missing unique completion')
    metrics = {k: json.loads(v) for k, v in (pair.split('=') for pair in records[0].split())}
    with (out/'graph.csv').open() as stream:
        rows = list(csv.DictReader(stream))
    if (metrics['tasks'] != ref['tasks'] or sorted(int(r['task']) for r in rows) != list(range(ref['tasks']))
            or metrics['matrix_macs'] != ref['matrix_macs']
            or metrics['ddr_checked'] != (src/'expected.ddr.bin').stat().st_size
            or metrics['feeds'] != ref['matrix_k_steps']):
        raise ValueError('Execution counters differ from the compiled graph')
    if {int(r['layer']) for r in rows} != set(range(ref['layers_checked'])):
        raise ValueError('Missing layers')
    with (src/'layers.csv').open() as stream:
        layers = list(csv.DictReader(stream))
    for layer in layers:
        parts = [r for r in rows if r['layer'] == layer['layer']]
        if (sum(int(r['bytes_checked']) for r in parts) != int(layer['output_bytes'])
                or sum(int(r['macs']) for r in parts) != int(layer['macs'])):
            raise ValueError(f'Incomplete output for {layer["tensor"]}')
        begin, end = min(int(r['begin']) for r in parts), max(int(r['end']) for r in parts)
        useful = int(layer['macs'])*100/64/(end-begin) if parts[0]['engine'] == 'MATRIX' else None
        layer.update(begin=begin, end=end, span_cycles=end-begin,
                     task_cycles=sum(int(r['cycles']) for r in parts),
                     matrix_useful_pct=round(useful, 5) if useful is not None else '')
        del layer['file']
    with (out/'layers.csv').open('w', newline='') as stream:
        writer = csv.DictWriter(stream, fieldnames=list(layers[0]))
        writer.writeheader()
        writer.writerows(layers)
    report = {**ref, **metrics, 'injected_stalls': stall,
              'model': 'SC+RTL, 256-bit stream DDR, no AXI/iDMA/LiteDRAM timing'}
    (out/'summary.json').write_text(json.dumps(report, indent=2)+'\n')


if __name__ == '__main__':
    main()
