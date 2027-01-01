"""Emit short QUEUE 5 programs and their full 256-bit DDR reference images."""
import argparse
from pathlib import Path
import struct
import sys

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / 'compiler'))
from check_program import run_serial
from fp16_matrix import TARGET, compile_matrix
from graph_cases import graph_programs
from program import LOCAL, assemble, disassemble, local_capacity, validate_events
from program_events import dependencies, matrix_loop
from reference_numpy import execute as numpy_reference
from target import FP16_MATRIX, encode, require
from test_fp16_matrix import fixture_matrices, mixed_fixture
from test_vae import cases, configs, vectors
from vae import compile_vae, descriptor


CFG = dict(TARGET, vae256=True)
TOP = local_capacity(5)


def local_case():
    """Exercise unaligned DDR inputs and P3 → P4 → P3 intermediate vectors."""
    meta, image, code = compile_vae(vectors(132), [
        dict(op='add', inputs=['a', 'b'], output='sum', params=dict(shift=1)),
        dict(op='dequant', inputs=['sum'], output='half', params=dict(ma=3, shift=6)),
        dict(op='to_i8', inputs=['half'], output='result')])
    tasks = list(configs(meta, image))
    data = bytearray(image)
    for key in ('a', 'b'):
        addr = tasks[0][key]
        data[addr+4:addr+136] = data[addr:addr+132]
        tasks[0][key] += 4
    for i, cmd in enumerate(tasks):
        if i < 2:
            cmd['c'] = LOCAL + 4092 + i*256
        if i:
            cmd['a'] = tasks[i-1]['c']
        pos = meta['config_base'] + 64*i
        data[pos:pos+64] = encode(cmd)
    return meta, bytes(data), code


def program(data, records):
    """Give the issue stream the compiler's own dependency masks."""
    records = [dict(op='QUEUE', mode=5), *records, dict(op='END')]
    listing = disassemble(assemble(records, sc_pe4=True), sc_pe4=True)
    dependencies(listing, data, CFG)
    code = assemble(listing, sc_pe4=True)
    return dict(base=len(data), count=len(listing)), bytes(data) + code, code


def vae_matrix():
    """P0 → P4 supplies both VAE's INT8 vector and MATRIX's FP16 weights."""
    data = bytearray(64)
    struct.pack_into('<8b', data, 4, *range(-4, 4))
    struct.pack_into('<8e', data, 16, *([0.5]*8))
    cast = descriptor('to_f16', 8, LOCAL+TOP-60, LOCAL+TOP-16)
    dot = dict(opcode=1, flags=FP16_MATRIX, m=1, n=1, k=16, a=cast['c'],
               b=LOCAL+TOP-48, c=36, param=0, words10_12=[16, 16, 4])
    data.extend(encode(cast) + encode(dot))
    return program(data, [dict(op='LOAD', src=0, dst=TOP-64, size=32),
                          dict(op='ADD', src=64),
                          dict(op='MATRIX', src=128, loop=matrix_loop(dot, CFG))])


def vae_high():
    """Cross two DDR page boundaries and L1M banks 254/255, with a short tail."""
    size = 2088  # 64 beats plus one full beat and eight bytes
    a, c = TOP-4096-120, TOP-size
    data = bytearray((i*73 + i//41 + 9) & 255 for i in range(12288))
    data.extend(encode(descriptor('abs', size, LOCAL+a, LOCAL+c)))
    return program(data, [dict(op='LOAD', src=4088, dst=a, size=size),
                          dict(op='ADD', src=12288),
                          dict(op='STORE', src=c, dst=8176, size=size)])


def programs(logits=None):
    for name, a, b in fixture_matrices():
        yield name, compile_matrix(a, b)
    meta, image, code = mixed_fixture()
    yield 'mixed', (meta, image, code)
    # Bytes immediately after the two-word scalar header are unrelated
    # storage. No read of a zero point or a per-channel header is legal.
    poison = bytearray(image)
    for cmd in configs(meta, image):
        if cmd['flags'] == 2:
            struct.pack_into('<II', poison, cmd['param']+8, 55, 79)
    yield 'mixed_header', (meta, bytes(poison), code)
    yield from cases()
    yield 'vae_local', local_case()
    yield 'vae_matrix', vae_matrix()
    yield 'vae_high', vae_high()
    yield from graph_programs(program)
    if logits is not None:
        raw = logits.read_bytes()
        require(len(raw) == 2000, 'Expected 1000 binary16 ImageNet logits')
        yield 'vae_imagenet_softmax', compile_vae({'x': ('fp16', raw)}, [
            dict(op='softmax', inputs=['x'], output='probabilities')])


def hex_words(path, data):
    """Address 0 occupies bits 7:0 of the first line."""
    data = data + bytes(-len(data) % 32)
    path.write_text(''.join(data[i:i+32][::-1].hex()+'\n' for i in range(0, len(data), 32)))


def generate(root, logits=None):
    for name, (meta, image, code) in programs(logits):
        validate_events(code, image, CFG)
        expected = run_serial(image, code)
        require(expected == run_serial(image, code, numpy_reference), name+' reference mismatch')
        path = root/name
        path.mkdir(parents=True, exist_ok=True)
        hex_words(path/'input.hex', image)
        hex_words(path/'expected.hex', expected)
        (path/'args').write_text(f"+BASE={meta['base']:x}\n+COUNT={meta['count']}\n"
                                 f"+WORDS={(len(image)+31)//32}\n")


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('directory', type=Path)
    parser.add_argument('--logits-fp16', type=Path,
                        help='Also validate the ImageNet classifier output from resnet50_fp16_reference.py')
    args = parser.parse_args()
    generate(args.directory, args.logits_fp16)
