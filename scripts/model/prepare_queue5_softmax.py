"""Append an on-chip FP16 Softmax to the seed-8 INT8 ResNet-50 replay.

Generate the source package with prepare_queue5_resnet50.py, then run

    python scripts/model/prepare_queue5_softmax.py build/image/queue5 build/mixed

The original classifier has 1,001 INT8 logits. Its quantization is synthetic.
A fixed 1/16 logit scale exercises inference arithmetic, not model accuracy.
The optional --vectors directory contains a separate short test of the same
tail with recorded logits, for sim/recovery/run.py and the LiteDRAM models.
"""
import argparse
import csv
import json
from pathlib import Path
import sys

import numpy as np

from prepare_queue5_resnet50 import digest, table

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT/'sim/recovery'))
from graph_run import check_image
from vectors import hex_words
from check_program import run_serial
from program import LOCAL, assemble, disassemble, validate_events
from program_events import dependencies
from reference_numpy import execute
from target import QUEUE5_TARGET, align, encode, require
from vae import OPS, descriptor, parameters, spans


TARGET = dict(QUEUE5_TARGET, vae256=True)
CLASSES = 1001
COUNT = align(CLASSES, 4)
STRIDE = align(2*COUNT, 32)
SHIFT = 4


def append_tail(data, logits, prefix):
    """Preserve the original config addresses and drain before reusing L1M."""
    config = len(data)
    params = config + 8*64
    mask = params + 32
    output = mask + STRIDE
    # Two alternating vectors. The max slot dies after subtraction and is
    # reused for the sum. The reciprocal cannot overwrite its own input.
    x, y, scalar = LOCAL, LOCAL + STRIDE, LOCAL + 2*STRIDE
    commands = [
        descriptor('dequant', COUNT, logits, x, param=params),
        descriptor('fadd', COUNT, x, y, b=mask),
        descriptor('reduce_max', COUNT, y, scalar),
        descriptor('fsub_scalar', COUNT, y, x, b=scalar),
        descriptor('exp', COUNT, x, y),
        descriptor('reduce_sum', COUNT, y, scalar),
        descriptor('recip', 4, scalar, scalar+8),
        descriptor('fmul_scalar', COUNT, y, output, b=scalar+8),
    ]
    # The last three INT8 bytes belong to the allocated classifier buffer,
    # but are unspecified. Adding -inf after dequantization masks any value.
    bias = np.zeros(COUNT, dtype='<f2')
    bias[CLASSES:] = -np.inf
    payload = bytearray(data)
    for command in commands:
        payload.extend(encode(command))
    require(len(payload) == params, 'Unexpected Softmax config count')
    payload.extend(parameters(shift=SHIFT).ljust(32, b'\0'))
    payload.extend(bias.tobytes().ljust(STRIDE, b'\0'))
    payload.extend(bytes(STRIDE))

    records = prefix + [dict(op='ADD', src=config+i*64) for i in range(len(commands))]
    records.append(dict(op='END'))
    listing = disassemble(assemble(records, sc_pe4=True), sc_pe4=True)
    dependencies(listing, payload, TARGET)
    code = assemble(listing, sc_pe4=True)
    image = bytes(payload) + code
    validate_events(code, image, TARGET)
    return image, code, listing, commands


def check_tail(raw, vectors):
    """Compare the eight physical results against two instruction interpreters."""
    image, code, _, commands = append_tail(raw.ljust(align(COUNT, 64), b'\0'), 0,
                                            [dict(op='QUEUE', mode=5)])
    values = []

    def save(trace):
        values.append(np.asarray(trace['values'], dtype=np.int8).tobytes())

    expected = run_serial(image, code, execute, save)
    scalar = []
    replay = run_serial(image, code, observe=lambda trace: scalar.append(
        np.asarray(trace['values'], dtype=np.int8).tobytes()))
    require(replay == expected and scalar == values and len(values) == len(commands),
            'Softmax instruction references disagree')
    if vectors:
        directory = vectors/'vae_resnet50_softmax'
        directory.mkdir(parents=True, exist_ok=True)
        hex_words(directory/'input.hex', image)
        hex_words(directory/'expected.hex', expected)
        (directory/'args').write_text(f'+BASE={len(image)-len(code):x}\n'
                                      f'+COUNT={len(code)//32}\n+WORDS={len(image)//32}\n')

    # Compare to a separate, unpadded FP64 stable softmax from the valid logits.
    x = np.frombuffer(raw, 'i1', CLASSES).astype(np.float64) * 2.0**(-SHIFT)
    p = np.exp(x - x.max())
    p /= p.sum()
    actual = np.frombuffer(values[-1], '<f2').astype(np.float64)
    require(actual.shape == (COUNT,) and (actual[CLASSES:] == 0).all(),
            'Padded probabilities must be zero')
    valid = actual[:CLASSES]
    error = float(np.max(abs(valid-p)))
    require(error < 1e-3 and abs(valid.sum()-1) < 2e-3 and valid.argmax() == p.argmax(),
            'Softmax failed the FP64 cross-check')
    metrics = dict(scale=2.0**(-SHIFT), zero_point=0, logical_classes=CLASSES, padded_classes=COUNT,
                   probability_sum=float(valid.sum()), max_abs_error_vs_fp64=error,
                   argmax=int(valid.argmax()), probability_sha256=digest(values[-1][:2*CLASSES]))
    return values, metrics


def prepare(src, out, vectors=None):
    meta = check_image(src)
    ref = json.loads((src/'reference.json').read_text())
    require(src.resolve() != out.resolve(), 'Choose a separate output directory')
    require(ref['synthetic'] and ref['input_seed'] == ref['weight_seed'] == 8 and
            ref['layers_checked'] == 72 and ref['tasks'] == 77 and
            meta['output']['logical_bytes'] == CLASSES and meta['output']['bytes'] >= COUNT,
            'Expected the original 72-layer seed-8 Queue 5 ResNet-50 package')
    old_code = (src/'program.bin').read_bytes()
    original = (src/'program.ddr.bin').read_bytes()
    old_expected = (src/'expected.ddr.bin').read_bytes()
    start = meta['base']
    logits = meta['output']['address']
    require(original[start:] == old_code and old_expected[start:] == old_code and
            start == meta['config_base'] + 64*meta['config_count'] and
            old_expected[logits:logits+CLASSES] == (src/'golden71.bin').read_bytes(),
            'Invalid original code or classifier output')
    prefix = disassemble(old_code, sc_pe4=True)[:-1] + [dict(op='WAIT', mode=15)]
    image, code, listing, commands = append_tail(original[:start], logits, prefix)
    require(code[:-32*(len(commands)+2)] == old_code[:-32], 'Base instruction stream changed')

    # Only the short fixture and the golden oracle consume recorded logits.
    # In the full image the logits region still holds the initial DDR bytes.
    values, metrics = check_tail(old_expected[logits:logits+COUNT], vectors)
    output = commands[-1]['c']
    expected = bytearray(image)
    expected[:start] = old_expected[:start]
    expected[output:output+2*COUNT] = values[-1]

    out.mkdir(parents=True, exist_ok=True)
    with (src/'layers.csv').open() as stream:
        layers = list(csv.DictReader(stream))
    with (src/'tasks.csv').open() as stream:
        tasks = list(csv.DictReader(stream))
    for row in layers + tasks:
        raw = (src/row['file']).read_bytes()
        require(digest(raw) == row['sha256'], 'Bad source result file')
        (out/row['file']).write_bytes(raw)
    for i, (cmd, payload) in enumerate(zip(commands, values)):
        layer, task = len(layers), len(tasks)
        op = OPS[cmd['flags'] >> 1]
        tensor = 'softmax/' + op
        addr, size = cmd['c'], len(payload)
        require(spans(cmd)['c'] == size, 'Mismatched VAE output footprint')
        task_path, layer_path = out/f'task{task}.bin', out/f'golden{layer}.bin'
        for path in (task_path, layer_path):
            path.write_bytes(payload)
        fields = {k: cmd[k] for k in ('opcode', 'flags', 'm', 'n', 'k', 'a', 'b', 'c', 'param')}
        tasks.append(dict(task=task, layer=layer, pc=len(prefix)+i, engine='ADD', mode=0,
                          **fields, stride=size, output_bytes=size, macs=0,
                          file=task_path.name, sha256=digest(payload)))
        layers.append(dict(layer=layer, op=op, tensor=tensor, shape=str(size//2), first_task=task,
                           last_task=task, c=addr, output_bytes=size, macs=0,
                           file=layer_path.name, sha256=digest(payload)))
        meta['config_layers'].append(layer)
        meta['layer_outputs'].append(addr)
        meta['layout_plan'].append(dict(layer=layer, output=tensor, layout='fp16', engine='vae', mode=0))
    meta.update(base=len(image)-len(code), count=len(listing), listing=listing, image_bytes=len(image),
                config_count=len(tasks), vae256=True, logits=meta['output'],
                output=dict(address=output, bytes=STRIDE, dtype='fp16', logical_bytes=2*CLASSES,
                            shape=[CLASSES], born=len(layers)-1, last_use=len(layers)))
    ref.update(program_sha256=digest(code), image_sha256=digest(image),
               expected_ddr_sha256=digest(expected), instructions=len(listing), tasks=len(tasks),
               layers_checked=len(layers), backbone_layers=72, softmax=metrics)
    (out/'program.bin').write_bytes(code)
    (out/'program.ddr.bin').write_bytes(image)
    (out/'expected.ddr.bin').write_bytes(expected)
    (out/'program.json').write_text(json.dumps(meta, indent=2)+'\n')
    (out/'reference.json').write_text(json.dumps(ref, indent=2)+'\n')
    table(out/'tasks.csv', tasks)
    table(out/'layers.csv', layers)
    check_image(out)
    print(json.dumps(dict(base=meta['base'], count=meta['count'], tasks=len(tasks),
                          softmax=metrics), indent=2))


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('source', type=Path)
    parser.add_argument('output', type=Path)
    parser.add_argument('--vectors', type=Path)
    args = parser.parse_args()
    prepare(args.source, args.output, args.vectors)
