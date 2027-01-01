"""Compile a QUEUE 5 FP16 MATRIX from NumPy operands or one supported ONNX layer."""
import argparse
import json
from pathlib import Path

import numpy as np

from check_program import words
from conv_buf import MULTI_K_A_REUSE
from onnx_frontend import load_graph
from program import assemble, disassemble, validate_events
from program_conv import wide_flow
from program_events import matrix_loop
from reference_numpy import execute
from target import FP16_MATRIX, align, encode, require, validate_descriptor

# sc_dot_lanes identifies the physical QUEUE 5 target. Each 4-byte word
# supplies two FP16 values, including the last masked pair for odd K.
TARGET = dict(pe_rows=4, pe_cols=4, sc_dot_lanes=4, sc_bus_bits=256,
              sc_l1m_kib=1024, k_tile_size=256)


def operands_from_onnx(path, inputs):
    """Lower batch-one FC or unpadded 1x1 Conv to [M,K] and [N,K] on the host."""
    graph = load_graph(path)
    require(len(graph['nodes']) == 1, 'Expected a single FC or pointwise Conv')
    node = graph['nodes'][0]
    h, w, c = graph['input']['shape']
    require(inputs.shape == (1, c, h, w), 'Expected the model NCHW input')
    if node['op'] == 'FullyConnected':
        a = inputs.reshape(1, -1)
    else:
        attrs = node['attrs']
        require(node['op'] == 'Conv' and attrs['kernel'] == [1, 1] and not any(attrs['pads']),
                'Expected an unpadded 1x1 Conv')
        sy, sx = attrs['strides']
        a = inputs[0, :, ::sy, ::sx].reshape(c, -1).T
    b = np.asarray(graph.load_weights(node)).reshape(node['weights']['shape'])
    bias = np.asarray(graph.load_tensor(node['bias']['name'])) if 'bias' in node else None
    return a, b, bias


def pack_matrix(a, b, bias=None):
    """Pack DDR operands and reserve the output. Strides and K use bytes."""
    a, b = np.asarray(a), np.asarray(b)
    require(a.ndim == b.ndim == 2 and a.shape[1] == b.shape[1] and a.size and b.size,
            'Expected nonempty A[M,K], B[N,K]')
    require(all(np.asarray(v).dtype.kind in 'fiu' for v in (a, b, bias) if v is not None),
            'Expected real numeric operands')
    (m, k), n = a.shape, b.shape[0]
    if bias is not None:
        require(np.shape(bias) == (n,), 'Expected one bias per output column')
        # Avoid integer postprocessing. The bias occupies one FP16 product
        # with activation 1; K=2048 thus becomes 17 blocks including the tail.
        a = np.column_stack((a, np.ones(m)))
        b = np.column_stack((b, bias))
    k_bytes = 2 * a.shape[1]
    pitch = align(k_bytes, 8)
    output = (m+n)*pitch
    size = 4*m*n
    config = align(output+size, 64)
    flags = FP16_MATRIX | (MULTI_K_A_REUSE if k_bytes > 256 and n > 4 else 0)
    desc = dict(opcode=1, flags=flags, m=m, n=n, k=k_bytes, a=0, b=m*pitch, c=output,
                param=0, words10_12=[pitch, pitch, 4*n])
    desc = wide_flow(desc, 4, 4)
    validate_descriptor(desc, TARGET)
    image = bytearray(config)
    with np.errstate(over='raise'):
        for base, matrix in [(desc['a'], a), (desc['b'], b)]:
            np.ndarray(matrix.shape, dtype='<f2', buffer=image, offset=base,
                       strides=(pitch, 2))[:] = matrix
    meta = dict(m=m, n=n, logical_k=k, k_bytes=k_bytes, block_elements=128,
                bias_as_fp16_product=bias is not None, matrix_dot_lanes=2,
                operand_bits=128, peak_macs=32,
                input=dict(address=0, dtype='float16', shape=[m, k], stride=pitch),
                weights=dict(address=m*pitch, dtype='float16', shape=[n, k], stride=pitch),
                output=dict(address=output, dtype='float32', shape=[m, n], logical_bytes=size))
    return meta, image, desc


def matrix_program(meta, image, descriptors):
    """Emit an event stream of independent, dense MATRIX tasks on QUEUE 5."""
    config = len(image)
    records = [dict(op='QUEUE', mode=5)]
    steps, fp_steps = 0, 0
    sizes = []
    for desc in descriptors:
        sizes.append(validate_descriptor(desc, TARGET)['c'])
        loop = matrix_loop(desc, TARGET)
        amount = loop['mt']*loop['nt']*((desc['k']+3)//4)
        steps += amount
        if desc['flags'] & FP16_MATRIX:
            fp_steps += amount
        records.append(dict(op='MATRIX', src=len(image), loop=loop))
        image.extend(encode(desc))
    records.append(dict(op='END'))
    code = assemble(records, sc_pe4=True)
    base = len(image)
    image.extend(code)
    validate_events(code, image, TARGET)
    meta = dict(meta, schema_version=1, target_isa='queue5-fp16-dot2', **TARGET,
                base=base, count=len(records), config_base=config, config_count=len(descriptors),
                config_layers=list(range(len(descriptors))), layer_output_bytes=sizes,
                layer_outputs=[d['c'] for d in descriptors], listing=disassemble(code, sc_pe4=True),
                image_bytes=len(image), queued=True, events=True, event_tiles=1,
                matrix_k_steps=steps, fp16_k_steps=fp_steps)
    return meta, bytes(image), code


def compile_matrix(a, b, bias=None):
    meta, image, desc = pack_matrix(a, b, bias)
    return matrix_program(meta, image, [desc])


def write_program(directory, meta, image, code):
    """Write the program and independent per-layer / full DDR checks."""
    expected, _ = execute(image, image[meta['config_base']:meta['base']], retain_traces=False)
    out = Path(directory)
    out.mkdir(parents=True, exist_ok=True)
    (out/'program.json').write_text(json.dumps(meta, indent=2)+'\n')
    (out/'program.bin').write_bytes(code)
    (out/'program.ddr.bin').write_bytes(image)
    (out/'expected.ddr.bin').write_bytes(expected)
    words(out/'in.hex', image)
    with (out/'layers').open('w') as checks:
        for i, (addr, size) in enumerate(zip(meta['layer_outputs'], meta['layer_output_bytes'])):
            words(out/f'golden{i}.hex', expected[addr:addr+size])
            checks.write(f'{i} 1 {addr:x} {size} golden{i}.hex\n')
    return meta


def write_matrix(directory, a, b, bias=None):
    return write_program(directory, *compile_matrix(a, b, bias))


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--input', required=True, type=Path, help='NCHW .npy for ONNX or [M,K] .npy')
    group = parser.add_mutually_exclusive_group(required=True)
    group.add_argument('--onnx', type=Path, help='One FC or pointwise Conv with FP32 initializers')
    group.add_argument('--weights', type=Path, help='[N,K] .npy')
    parser.add_argument('--bias', type=Path, help='Optional [N] .npy with --weights')
    parser.add_argument('--out', required=True, type=Path)
    args = parser.parse_args()
    try:
        a = np.load(args.input, allow_pickle=False)
        if args.onnx:
            require(not args.bias, 'ONNX bias is read from the model')
            a, b, bias = operands_from_onnx(args.onnx, a)
        else:
            b = np.load(args.weights, allow_pickle=False)
            bias = np.load(args.bias, allow_pickle=False) if args.bias else None
        meta = write_matrix(args.out, a, b, bias)
        print(f"FP16 DOT2 M={meta['m']} N={meta['n']} K_bytes={meta['k_bytes']} "
              f"blocks={meta['listing'][1]['loop']['kt']} DDR={meta['image_bytes']} bytes")
    except (ValueError, OSError, FloatingPointError) as error:
        parser.error(str(error))
