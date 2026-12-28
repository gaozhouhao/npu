"""Rebuild the archived ResNet-50 command stream for timing, with synthetic INT8 data.

No ONNX or pretrained weights are used. Keep this fixture separate from the
official model package. Require the original descriptor digest before writing.
The default replay is unscheduled for benchmark_conv_buf. Use --package for
a graph-runner package with the cycles convolution schedule.
"""
import argparse
import hashlib
import json
import math
from pathlib import Path
import struct
import sys

import numpy as np

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / 'compiler'))
import target
from compile_onnx import benchmark_input
from graph_compiler import plan_graph, write_package


def graph_from_archive(layers):
    source = dict(name='input_tensor:0', shape=[224, 224, 3])
    nodes = []
    # Layer indices in the archived topological order. Each projected shortcut
    # immediately follows its block's final 1x1 convolution.
    projections = {5, 18, 35, 60}
    shortcut = 1
    for i, layer in enumerate(layers):
        op, name, shape = layer['operation'], layer['tensor'], layer['shape']
        inputs = [i - 1]
        if i in projections:
            inputs = [shortcut]
        if op == 'Add':
            inputs = [i-2, i-1] if i-1 in projections else [i-1, shortcut]
            shortcut = i
        parents = [layers[j] if j >= 0 else dict(tensor=source['name'], shape=source['shape'])
                   for j in inputs]
        node = dict(op=op, name=name, output=name, shape=shape,
                    inputs=[p['tensor'] for p in parents],
                    relu=name.split('/')[-1].startswith('Relu'))
        if op == 'MaxPool':
            node['attrs'] = dict(kernel=[3, 3], strides=[2, 2], pads=[0, 0, 1, 1])
        if op == 'Conv':
            k = int(layer['kernel_group'].split('x')[0])
            stride = parents[0]['shape'][0] // shape[0]
            node['attrs'] = dict(kernel=[k]*2, strides=[stride]*2, pads=[k//2]*4)
        if op in ('Conv', 'FullyConnected'):
            node['weights'] = dict(shape=[shape[-1], layer['nominal_macs']//math.prod(shape)])
        nodes.append(node)
    return dict(input=source, nodes=nodes, output=nodes[-1]['output'])


def prepare(out, seed, package=False, flexcross=False):
    if flexcross and not package:
        raise ValueError('The four-port schedule requires --package')
    files = ['ddr.bin', 'manifest.json']
    if package:
        files.extend(['descriptors.bin', 'ddr.hex'])
    if flexcross:
        files.append('flexcross_tasks.json')
    if any((out/name).exists() for name in files):
        raise FileExistsError('Use an empty replay directory')

    ref = ROOT / 'docs/reference'
    archive = json.loads((ref/'resnet50_burst_matrix.json').read_text())
    layers = json.loads((ref/'resnet50_readpath_summary.json').read_text())['layers']
    graph = graph_from_archive(layers)
    cfg = dict(target.hardware_defaults(), ddr_capacity_bytes=64*1024**2, ddr_base=0,
               activation_layout='HWC', alignment_bytes=8)
    plan = plan_graph(graph, cfg)
    desc = b''.join(target.encode(d) for d in plan['commands'])
    digest = hashlib.sha256(desc).hexdigest()
    if (digest != archive['package_sha256']['descriptors.bin'] or
            plan['image_bytes'] != archive['checked_full_ddr_bytes']):
        raise ValueError('Replayed commands or DDR size differ from the archived model')
    image = bytearray(plan['image_bytes'])
    base = plan['descriptor_base']
    image[base:base+len(desc)] = desc
    address = plan['regions'][graph['input']['name']]['address']
    data = benchmark_input(graph['input']['shape'], 8)
    image[address:address+len(data)] = data
    rng = np.random.RandomState(seed)
    for d in plan['commands']:
        if d['opcode'] in (1, 2):
            n, k = d['n'], d['k']
            weights = np.zeros((n, target.align(k, 8)), dtype='i1')
            weights[:, :k] = rng.randint(-127, 128, (n, k), dtype='i1')
            image[d['b']:d['b']+weights.size] = weights.tobytes()
            # Keep synthetic activations in range. No scale calibration is implied.
            shift = round(math.log2(74 * math.sqrt(k)))
            for i in range(n):
                struct.pack_into('<3i', image, d['param']+16+12*i, rng.randint(-3000, 3000), 1, shift)
        if d['opcode'] == 5:
            struct.pack_into('<6I', image, d['param'], 0, 0, 0, 1, 1, 0)
    inputs = dict(weights='synthetic', weight_seed=seed, input_seed=8)
    base_ddr_sha256 = hashlib.sha256(image).hexdigest()
    if package:
        # Only the command table may change. Reuse the already populated DDR
        # image and the compiler's scheduling and package-writing code.
        schedule_cfg = dict(cfg, conv_buf_enable=True, conv_buf_policy='cycles')
        if flexcross:
            schedule_cfg['flexcross_p4'] = True
        scheduled = plan_graph(graph, schedule_cfg)
        layout = ('descriptor_base', 'descriptor_count', 'regions', 'constants', 'image_bytes')
        if any(scheduled[key] != plan[key] for key in layout):
            raise ValueError('Convolution scheduling changed the archived memory layout')
        desc = b''.join(target.encode(d) for d in scheduled['commands'])
        image[base:base+len(desc)] = desc
        scheduled.update(
            inputs, purpose='integer_performance',
            input_provided=True, calibrated=False, accuracy_not_measured=True,
            dataset_accuracy_measured=False, archived_base_descriptors_sha256=digest,
            base_ddr_sha256=base_ddr_sha256, descriptors_sha256=hashlib.sha256(desc).hexdigest(),
            validation='Synthetic INT8 timing replay from the archived command stream. '
                       'No pretrained weights, calibration or accuracy claim.')
        write_package(out, scheduled, image, desc)
        print('Synthetic ResNet-50 cycles package', out, scheduled['ddr_sha256'])
    else:
        manifest = dict(descriptor_base=base, descriptor_count=len(layers), **inputs,
                        descriptors_sha256=digest, ddr_sha256=base_ddr_sha256)
        out.mkdir(parents=True, exist_ok=True)
        (out/'ddr.bin').write_bytes(image)
        (out/'manifest.json').write_text(json.dumps(manifest, indent=2) + '\n')
        print('Synthetic ResNet-50 replay', manifest)


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('out', type=Path)
    parser.add_argument('--weight-seed', type=int, default=8)
    parser.add_argument('--package', action='store_true',
                        help='Generate a schema v1 package for benchmark_memory with CBUF and cycles scheduling.')
    parser.add_argument('--flexcross', action='store_true',
                        help='Use the four-port AXI64 GEMM cost model for --package.')
    args = parser.parse_args()
    prepare(args.out, args.weight_seed, package=args.package, flexcross=args.flexcross)
