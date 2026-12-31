"""Event-mode multidimensional movers on the 64-bit LiteDRAM platform."""
import argparse
import json
from hashlib import sha256
from pathlib import Path

from events import measure, table
from pe4 import counters, read_dump
from program import assemble, compile_program, disassemble, validate_events
from target import decode, require
from test_program import ProgramTests
from check_program import run_serial
from reference_numpy import execute
from program_events import dependencies
from check_graph_compiler import FixtureGraph, fixture
from graph_compiler import benchmark_quantization, compile_graph


def small_case(mode, local_dst=8192):
    # Keep a real compute consumer. Also copy a gapped 3x2 grid via
    # TRANS into column-major slots, expand, then scatter back to DDR.
    package = ProgramTests.conv_package(4, 4, 16, 8, stride=2, buffered=False)
    plan, _, _ = package
    meta, raw, _ = compile_program(*package, sc_pe4=True, queued=True, events=True, nd_moves=True)
    _, traces = execute(*package[1:])
    start = meta['base']
    dest = start+1024
    image = bytearray(raw[:start]) + bytearray((i*17+i//13) & 255 for i in range(1024))
    image.extend(b'\xa5'*1024)
    tasks = meta['listing'][:-1]
    tasks.extend([
        dict(op='LOAD', src=start, dst=4096, size=64, mode=0,
             move=dict(nx=3, ny=2, sx=96, sy=384, dx=80, dy=256, pad=0)),
        # Dirty the destination so missing zero writes are observable.
        dict(op='LOAD', src=dest, dst=local_dst, size=768, mode=0),
        dict(op='TRANS', src=4096, dst=local_dst, size=64, mode=mode,
             move=dict(nx=3, ny=2, sx=80, sy=256, dx=256, dy=128, pad=64)),
        dict(op='STORE', src=local_dst, dst=dest, size=128, mode=0,
             move=dict(nx=3, ny=2, sx=256, sy=128, dx=144, dy=480, pad=0)),
        dict(op='END')])
    dependencies(tasks, image, plan['target'])
    code = assemble(tasks, sc_pe4=True)
    meta.update(listing=disassemble(code, sc_pe4=True), count=len(tasks), base=len(image))
    image.extend(code)
    validate_events(code, image, plan['target'])
    expected = image.copy()
    out = meta['output']['address']
    expected[out:out+32] = bytes(v & 255 for v in traces[0]['values'])
    for y in range(2):
        for x in range(3):
            src, dst = start+y*384+x*96, dest+y*480+x*144
            data = image[src:src+64]
            if mode == 1:
                data = b''.join(data[i::8] for i in range(8))
            expected[dst:dst+128] = data + bytes(64)
    require(run_serial(image, code, execute, meta=meta)==expected, 'Bad scalar reference')
    return meta, image, traces, expected, 4*16*8


def local_projection():
    # An on-chip producer immediately feeds a stride-2 projection.
    nodes = [dict(name=dst, op='Conv', inputs=[src], output=dst, shape=[side, side, 16],
                  attrs=dict(kernel=[1, 1], strides=[stride]*2, pads=[0]*4),
                  weights=dict(name=dst+'.w', shape=[16, 16]))
             for src, dst, side, stride in [('x', 'mid', 8, 1), ('mid', 'y', 4, 2)]]
    graph = FixtureGraph(input=dict(name='x', shape=[8, 8, 16]), output='y', nodes=nodes)
    package = compile_graph(graph, dict(fixture()[1], flexcross_p4=True), benchmark_quantization(graph),
                            bytes(range(256))*4, benchmark_only=True)
    meta, image, code = compile_program(*package, sc_pe4=True, queued=True, events=True, nd_moves=True)
    validate_events(code, image, package[0]['target'])
    task, = [op for op in meta['listing'] if 'move' in op]
    require(task['op']=='TRANS' and task['move']['nx']==task['move']['ny']==4, 'Expected P5 gather')
    golden, traces = execute(*package[1:])
    expected = bytearray(image)
    out = meta['output']['address']
    expected[out:out+256] = golden[out:out+256]
    require(run_serial(image, code, execute, meta=meta)==expected, 'Bad local reference')
    return meta, image, traces, expected, (64+16)*16*16


def replay60(src, enabled):
    """Keep the full graph addresses and replay the projection in isolation."""
    pkg = src/'package'
    plan = json.loads((pkg/'manifest.json').read_text())
    meta, image, _ = compile_program(plan, (pkg/'ddr.bin').read_bytes(),
                                     (pkg/'descriptors.bin').read_bytes(), sc_pe4=True,
                                     queued=True, events=True, nd_moves=enabled)
    layers = json.loads((src/'reference/reference.json').read_text())['layers']

    def golden(i):
        row = layers[i]
        data = read_dump(src/'reference/layers'/Path(row['expected_hex']).name)[:row['logical_bytes']]
        require(sha256(data).hexdigest() == row['sha256'], 'Bad layer reference')
        return data

    ops = meta['listing']
    indices = [j for j, op in enumerate(ops) if op['op'] in ('MATRIX', 'ADD', 'POOL', 'GEMV')]
    index, = [j for j, layer in zip(indices, meta['config_layers']) if layer == 60]
    mat = ops[index]
    d = decode(image[mat['src']:mat['src']+64])
    a = plan['commands'][60]['a']
    require((d['m'], d['n'], d['k']) == (49, 2048, 1024), 'Unexpected projection')
    tasks = [dict(op='QUEUE', mode=1)]
    if enabled:
        load = ops[index-1]
        require(load['op']=='LOAD' and load['src']==a and 'move' in load, 'Missing gather')
        tasks.append(dict(load, deps=0))
    tasks += [dict(mat, deps=int(enabled)), dict(op='END')]
    code = assemble(tasks, sc_pe4=True)
    image = bytearray(image[:meta['base']] + code)
    inp, result = golden(56), golden(60)
    image[a:a+len(inp)] = inp
    validate_events(code, image, plan['target'])
    expected = image.copy()
    expected[d['c']:d['c']+len(result)] = result
    single = dict(base=meta['base'], count=len(tasks), listing=disassemble(code, sc_pe4=True),
                  layer_outputs=[d['c']], config_layers=[0], config_count=1, event_tiles=1,
                  output=dict(address=d['c'], logical_bytes=len(result)))
    return single, image, [dict(values=result)], expected, 52*2048*1024


def run(exe, root, name, case):
    path = root/name
    cycles, _ = measure(exe, path, *case, False, max_cycles=20000000)
    log = (path/'simulation.log').read_text()
    if name.startswith('grid'):
        # 48 data beats in, 48 data + 48 generated zero beats out.
        p5 = counters(log, 'SC_TRANS')
        require((p5['read_beats'], p5['write_beats'], p5['zero_beats']) == (48, 96, 48),
                'Incorrect P5 data and zero counters')
        port = counters(log, 'SC_P4')
        require(port['trans_io']==144, 'Unexpected physical P5 transfers')
        if 'duplex_cycles' in p5:
            require(port['trans_duplex']==p5['duplex_cycles'], 'Incorrect P5 overlap')
            if name=='grid0':
                require(port['trans_duplex']==6*7, 'Bubbles in independent-bank copies')
            if name=='grid_same_bank':
                require(p5['stall_cycles']>0, 'Expected same-bank backpressure')
    if name=='gather':
        require(log.count('PROGRAM_MOVE,op=01,bytes=1024,')==49, 'Expected 49 input runs')
    perf = counters(log, 'PERF_TOTAL')
    return dict(case=name, cycles=cycles, read_beats=perf['read_beats'],
                write_beats=perf['write_beats'], segments=log.count('PROGRAM_MOVE,'))


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('executable', type=Path)
    parser.add_argument('--out', required=True, type=Path)
    parser.add_argument('--resnet50', type=Path)
    args = parser.parse_args()
    rows = [run(args.executable, args.out, 'grid'+str(mode), small_case(mode)) for mode in (0, 1)]
    # Same 4 KiB bank for source and destination, non-overlapping ranges.
    rows.append(run(args.executable, args.out, 'grid_same_bank', small_case(0, 5120)))
    rows.append(run(args.executable, args.out, 'local', local_projection()))
    if args.resnet50:
        rows += [run(args.executable, args.out, name, replay60(args.resnet50, enabled))
                for name, enabled in [('direct', False), ('gather', True)]]
    table(args.out/'cycles.csv', rows)
