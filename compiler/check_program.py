"""Exercise the compiler and native program RTL with the same INT8 graphs."""
import argparse
import json
from pathlib import Path
from struct import iter_unpack
import subprocess
import tempfile

from check_graph_compiler import FixtureGraph, fixture
from graph_compiler import benchmark_quantization, compile_graph
from program import LOCAL, L1M_BYTES, assemble, compile_program, disassemble, instruction
from reference_int8 import execute
from target import align, decode, encode


def run_serial(ddr, code, compute=execute, observe=None):
    """Map L1M to a separate arena for the descriptor arithmetic reference."""
    base = len(ddr)
    mem = bytearray(ddr) + bytearray(L1M_BYTES)
    for inst in disassemble(code):
        op, src, dst, n = (inst[k] for k in ('op', 'src', 'dst', 'size'))
        if op == 'LOAD':
            mem[base+dst:base+dst+n] = mem[src:src+n]
        elif op == 'STORE':
            mem[dst:dst+n] = mem[base+src:base+src+n]
        elif op == 'TRANS':
            mode = inst['mode']
            for i in range(n):
                if mode == 1:
                    j = i//64*64 + i%8*8 + i%64//8
                elif mode == 2:
                    j = i//32*32 + i//4%2*16 + i%32//8*4 + i%4
                else:
                    j = i//32*32 + i//4%4*8 + i//16%2*4 + i%4
                mem[base+dst+i] = mem[base+src+j]
        elif op not in ('WAIT', 'END'):
            cfg = decode(mem[src:src+64])
            for key in 'abc':
                if cfg[key] & LOCAL:
                    cfg[key] = base + (cfg[key] - LOCAL)
            mem, trace = compute(mem, encode(cfg))
            if observe:
                observe(trace[0])
    return mem[:base]


def check_package(path):
    """Validate scheduling on large graph packages without cycle simulation."""
    from reference_numpy import execute as evaluate
    import numpy as np

    plan = json.loads((path/'manifest.json').read_text())
    image = (path/'ddr.bin').read_bytes()
    commands = (path/'descriptors.bin').read_bytes()
    meta, ddr, code = compile_program(plan, image, commands)
    golden = []
    def save(trace):
        golden.append(np.asarray(trace['values'], dtype=np.int8))

    expected, _ = evaluate(image, commands, trace_callback=save, retain_traces=False)
    layer = 0
    def compare(trace):
        nonlocal layer
        if not np.array_equal(golden[layer], trace['values']):
            raise ValueError(f'Program mismatch at layer {layer}')
        layer += 1

    actual = run_serial(ddr, code, evaluate, compare)
    out = meta['output']
    start = out['address']
    end = start + out['logical_bytes']
    if layer != len(golden) or actual[start:end] != expected[start:end]:
        raise ValueError('Program output mismatch')
    print(f"Software check passed for {layer} layers, {meta['count']} instructions, "
          f"{end-start} output bytes")


def words(path, data):
    path.write_text(''.join('%08x\n' % word for word, in iter_unpack('<I', data)))


def run(exe, name, image, base, start, expected):
    with tempfile.TemporaryDirectory() as directory:
        # The reference is evaluated on the original DDR layout, before
        # placement, input packing or instruction selection.
        src, ref = (Path(directory)/x for x in ('program.hex', 'expected.hex'))
        golden = bytearray(len(image))
        golden[start:start+len(expected)] = expected
        words(src, image)
        words(ref, golden)
        print('Checking', name, flush=True)
        subprocess.run([exe, f'+IMAGE={src}', f'+EXPECTED={ref}', f'+BASE={base:x}',
                        f'+COUNT={(len(image)-base)//32}', f'+WORDS={len(image)//4}',
                        f'+OUT={start}', f'+BYTES={len(expected)}'], check=True)


def check(exe, name, package, layout='hwc', layers=False):
    meta, image, _ = compile_program(*package, input_layout=layout)
    expected, traces = execute(*package[1:])
    out, base = meta['output'], meta['base']
    start = out['address']
    run(exe, name, image, base, start, expected[start:start+out['logical_bytes']])
    if not layers:
        return
    # Replay prefixes with a diagnostic STORE. The full run above has no
    # probes or intermediate spills. Each prefix can reuse its DDR output.
    prefix = []
    i = 0
    for op in meta['listing']:
        prefix.append(instruction(**op))
        if op['op'] not in ('ADD', 'POOL', 'MATRIX', 'GEMV'):
            continue
        if i == len(traces)-1:
            break
        c = decode(image[op['src']:op['src']+64])['c']
        assert c >= LOCAL, 'expected L1M intermediate'
        trace = traces[i]
        result = bytes(v & 255 for v in trace['values'])
        address = trace['output_address']
        probe = [instruction('WAIT', mode=8),
                 instruction('STORE', c-LOCAL, address, align(len(result), 8)),
                 instruction('END')]
        run(exe, f'{name} layer {i} {op["op"]}', image[:base]+assemble(prefix+probe),
            base, address, result)
        i += 1
    assert i == len(traces)-1


def main(exe):
    check(exe, 'residual graph', compile_graph(*fixture()), layers=True)
    # Nonuniform signed bytes expose swaps in the two pairs of 4x4 tiles.
    graph = FixtureGraph(input=dict(name='x', shape=[8, 1, 8]), output='y',
                         nodes=[dict(name='gap', op='GlobalAveragePool', inputs=['x'],
                                     output='y', shape=[1, 1, 8])])
    data = bytes((i*37 + i//3) % 256 for i in range(64))
    package = compile_graph(graph, fixture()[1], benchmark_quantization(graph),
                            data, benchmark_only=True)
    check(exe, 'tiles4x4 to HWC, GAP and STORE', package, 'tiles4x4')

    # A fits on-chip while B is 66 KiB. GEMV must stream B from DDR.
    graph = FixtureGraph(input=dict(name='x', shape=[1, 1, 2048]), output='y',
                         nodes=[dict(name='fc', op='FullyConnected', inputs=['x'], output='y',
                                     shape=[33], weights=dict(name='w', shape=[33, 2048]))])
    package = compile_graph(graph, fixture()[1], benchmark_quantization(graph),
                            data*32, benchmark_only=True)
    check(exe, 'mixed L1M and DDR, 33-byte GEMV output', package)


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    action = parser.add_mutually_exclusive_group(required=True)
    action.add_argument('--package', type=Path, help='Compare a graph package in software with NumPy')
    action.add_argument('--rtl', help='Path to the compiled program_image_tb executable')
    args = parser.parse_args()
    if args.package:
        check_package(args.package)
    else:
        main(args.rtl)
