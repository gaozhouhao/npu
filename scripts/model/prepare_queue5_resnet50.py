"""Rebuild the seed-8 INT8 ResNet-50 replay with QUEUE 5 and per-task checks.

Use a fresh output directory. The base graph is checked against the archived
descriptor hash by prepare_resnet50_replay. The compiler may split one layer's
channels across tasks. Validate each complete tensor before its SRAM is reused.
"""
import argparse
import csv
import hashlib
import json
import math
from pathlib import Path
import sys

import numpy as np

from prepare_resnet50_replay import prepare

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / 'compiler'))
from check_program import run_serial
from program import validate_events, write_program
from reference_numpy import execute
from target import decode, require


def digest(data):
    return hashlib.sha256(data).hexdigest()


def table(path, rows):
    with path.open('w', newline='') as out:
        writer = csv.DictWriter(out, fieldnames=list(rows[0]))
        writer.writeheader()
        writer.writerows(rows)


def verify(package, out):
    plan = json.loads((package/'manifest.json').read_text())
    meta = json.loads((out/'program.json').read_text())
    code = (out/'program.bin').read_bytes()
    image = (out/'program.ddr.bin').read_bytes()
    geometry = ('pe_rows', 'pe_cols', 'sc_dot_lanes', 'sc_bus_bits', 'sc_l1m_kib')
    require(tuple(meta[k] for k in geometry) == (4, 4, 4, 256, 1024), 'Unexpected geometry')
    require(image[meta['base']:] == code, 'Program/image mismatch')
    require(plan['input_seed'] == plan['weight_seed'] == 8 and plan['weights'] == 'synthetic',
            'Expected seed-8 synthetic benchmark')
    target = dict(plan['target'], **{k: meta[k] for k in geometry})
    validate_events(code, image, target)
    nodes = plan['graph']['nodes']
    require(len(nodes) == 72 and meta['listing'][0]['mode'] == 5, 'Incorrect workload')

    # Reference 1 executes the original unsplit graph in its original DDR arena.
    golden = []
    def keep(trace):
        values = np.asarray(trace['values'], dtype=np.int8).tobytes()
        require(len(values) == math.prod(nodes[len(golden)]['shape']), 'Graph shape mismatch')
        golden.append(values)

    raw = (package/'ddr.bin').read_bytes()
    desc = (package/'descriptors.bin').read_bytes()
    require(digest(raw) == plan['ddr_sha256'] and digest(desc) == plan['descriptors_sha256'],
            'Invalid input package')
    reference, _ = execute(raw, desc, trace_callback=keep, retain_traces=False)
    layers, tasks = [], []
    computes = [(pc, i) for pc, i in enumerate(meta['listing'])
                if i['op'] in ('MATRIX', 'ADD', 'GEMV', 'POOL')]

    # Reference 2 runs the packed program with explicit moves in a separate
    # L1M arena. Save dense task outputs before merging channel stripes.
    def compute(memory, command):
        data, traces = execute(memory, command)
        task = len(tasks)
        layer = meta['config_layers'][task]
        pc, inst = computes[task]
        cfg = decode(image[inst['src']:inst['src']+64])
        output = np.asarray(traces[0]['values'], dtype=np.int8).tobytes()
        m, n, k = (cfg[key] for key in ('m', 'n', 'k'))
        macs = m*n*k if cfg['opcode'] in (1, 2) else 0
        stride = cfg['words10_12'][2] if cfg['opcode'] == 1 else n if cfg['opcode'] == 2 else len(output)
        path = out/f'task{task}.bin'
        path.write_bytes(output)
        tasks.append(dict(task=task, layer=layer, pc=pc, engine=inst['op'], mode=inst['mode'],
                          opcode=cfg['opcode'], flags=cfg['flags'], m=m, n=n, k=k,
                          a=cfg['a'], b=cfg['b'], c=cfg['c'], param=cfg['param'],
                          stride=stride, output_bytes=len(output), macs=macs,
                          file=path.name, sha256=digest(output)))
        return data, traces

    def compare(trace):
        layer = len(layers)
        payload = np.asarray(trace['values'], dtype=np.int8).tobytes()
        require(trace['index'] == layer and payload == golden[layer], f'Layer {layer} mismatch')
        ids = [t['task'] for t in tasks if t['layer'] == layer]
        path = out/f'golden{layer}.bin'
        path.write_bytes(payload)
        node = nodes[layer]
        layers.append(dict(layer=layer, op=node['op'], tensor=node['output'],
                           shape='x'.join(map(str, node['shape'])), first_task=min(ids),
                           last_task=max(ids), c=meta['layer_outputs'][layer],
                           output_bytes=len(payload), macs=sum(tasks[t]['macs'] for t in ids),
                           file=path.name, sha256=digest(payload)))

    expected = run_serial(image, code, compute, compare, meta=meta)
    require(len(layers) == len(golden) == len(nodes) and len(tasks) == len(computes),
            'Incomplete trace')
    pos, size = (meta['output'][key] for key in ('address', 'logical_bytes'))
    require(size == 1001 and expected[pos:pos+size] == reference[pos:pos+size] == golden[-1],
            'Logit mismatch')
    (out/'expected.ddr.bin').write_bytes(expected)
    table(out/'tasks.csv', tasks)
    table(out/'layers.csv', layers)
    report = dict(synthetic=True, calibrated=False, input_seed=8, weight_seed=8,
                  archived_base_descriptors_sha256=plan['archived_base_descriptors_sha256'],
                  package_ddr_sha256=digest(raw), program_sha256=digest(code),
                  image_sha256=digest(image), expected_ddr_sha256=digest(expected),
                  logits_sha256=digest(golden[-1]), logits_bytes=size,
                  argmax=int(np.frombuffer(golden[-1], dtype=np.int8).argmax()),
                  layers_checked=len(layers), tasks=len(tasks), instructions=len(meta['listing']),
                  matrix_macs=sum(t['macs'] for t in tasks if t['engine']=='MATRIX'),
                  gemv_macs=sum(t['macs'] for t in tasks if t['engine']=='GEMV'),
                  matrix_k_steps=meta['matrix_k_steps'])
    (out/'reference.json').write_text(json.dumps(report, indent=2)+'\n')
    print(json.dumps(report, indent=2))


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('directory', type=Path)
    args = parser.parse_args()
    package = args.directory/'package'
    queue = args.directory/'queue5'
    prepare(package, 8, package=True)
    write_program(queue, json.loads((package/'manifest.json').read_text()),
                  (package/'ddr.bin').read_bytes(), (package/'descriptors.bin').read_bytes(),
                  sc_pe4=True, sc_bus_bits=256, sc_l1m_kib=1024, sc_dot_lanes=4,
                  queued=True, events=True, nd_moves=True)
    verify(package, queue)
