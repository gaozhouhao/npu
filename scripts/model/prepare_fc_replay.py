#!/usr/bin/env python3
"""Extract the final GAP-fed INT8 classifier for benchmark_memory.py --package.

The input is a full benchmark run directory containing package/ and reference/.
Keep the FC descriptor, its DDR address and the data addresses unchanged. Only
the classifier runs; DDR state and timing before its launch differ from a full
network run. The graph testbench checks logits and the entire replay image.
"""
import argparse
import json
from pathlib import Path

from run_graph_model import load_package, read_dump, require, sha256
from graph_compiler import write_package
from reference_numpy import execute
from target import decode


def prepare_fc(run, out):
    plan, original, descriptors, hashes = load_package(run / 'package')
    ref = json.loads((run / 'reference/reference.json').read_text())
    require(ref['status'] == 'PASS' and ref['package_sha256'] == hashes and
            len(ref['layers']) == plan['descriptor_count'] >= 2,
            'Need a matching full graph reference')
    gap, fc = ref['layers'][-2:]
    node = plan['graph']['nodes'][-1]
    descriptor = descriptors[-64:]
    cmd = decode(descriptor)
    require(gap['opcode'] == 4 and fc['opcode'] == cmd['opcode'] == 1 and cmd['m'] == 1
            and node['inputs'] == [gap['tensor']] and node['output'] == fc['tensor']
            and gap['address'] == cmd['a'] and fc['address'] == cmd['c']
            and gap['logical_bytes'] == cmd['k'] and fc['logical_bytes'] == cmd['n'],
            'Expected a final batch-one FC fed by global average pooling')

    def activation(layer):
        path = run / 'reference/layers' / ('%03d.hex' % layer['index'])
        data = read_dump(path)[:layer['logical_bytes']]
        require(sha256(data) == layer['sha256'], 'Archived layer data differs from reference')
        return data

    base = plan['descriptor_base'] + len(descriptors) - 64
    name, output = gap['tensor'], fc['tensor']
    constants = plan['constants'][output]
    regions = {name: dict(plan['regions'][name], born=-1, last_use=0),
               output: dict(plan['regions'][output], born=0, last_use=1)}
    logits = activation(fc)
    # Make every missing store visible and catch writes beyond the logical tail.
    guard = bytes([0xa5]) * (regions[output]['bytes'] - len(logits))
    spans = [(base, descriptor), (cmd['a'], activation(gap)),
             (cmd['c'], bytes(x ^ 255 for x in logits) + guard)]
    for region in constants.values():
        addr, size = region['address'], region['bytes']
        spans.append((addr, original[addr:addr+size]))
    image = bytearray(len(original))
    end = 0
    for addr, data in sorted(spans):
        require(end <= addr and addr + len(data) <= len(image), 'Invalid replay memory layout')
        end = addr + len(data)
        image[addr:end] = data
    expected, _ = execute(image, descriptor, retain_traces=False)
    require(expected[cmd['c']:cmd['c']+regions[output]['bytes']] == logits + guard,
            'Isolated classifier does not reproduce archived logits and tail')

    graph = dict(input=dict(name=name, shape=gap['shape']), nodes=[node], output=output)
    package = dict(schema_version=1, target=plan['target'], graph=graph, output=output,
                   constants={output: constants}, regions=regions, commands=[cmd],
                   descriptor_count=1, descriptor_base=base, image_bytes=len(image),
                   ddr_sha256=sha256(image), descriptors_sha256=sha256(descriptor),
                   source_package_sha256=hashes, logits_sha256=fc['sha256'],
                   purpose='isolated_fc_replay', dataset_accuracy_measured=False)
    out.mkdir(parents=True, exist_ok=False)
    # Sparse file: no copy of the preceding layers' weights or unused scratch.
    with (out / 'ddr.bin').open('wb') as f:
        f.truncate(len(image))
        for addr, data in spans:
            f.seek(addr)
            f.write(data)
    (out / 'descriptors.bin').write_bytes(descriptor)
    write_package(str(out), package, descriptors=descriptor)
    print(f"FC replay prepared: K={cmd['k']} N={cmd['n']} logits_sha256={fc['sha256']}")


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('run', type=Path, help='Original full benchmark directory')
    parser.add_argument('out', type=Path, help='New directory for the single-descriptor package')
    args = parser.parse_args()
    prepare_fc(args.run, args.out)
