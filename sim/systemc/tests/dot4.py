"""Replay one batch-one FC through the SC_EVENTS DOT4, DOT8 and 4x4 MATRIX paths."""
import argparse
import csv
from concurrent.futures import ThreadPoolExecutor
from hashlib import sha256
import json
from pathlib import Path
import re
import subprocess
import tempfile

from events import check_events, table
from pe4 import check_program_trace, check_sc_execution, counters, read_dump, write_hex
from check_graph_compiler import FixtureGraph
from graph_compiler import benchmark_quantization, compile_graph
from program import OPCODES, assemble, compile_program, validate_events
from reference_numpy import execute
from target import decode, hardware_defaults, require


def load_package(path):
    plan = json.loads((path/'manifest.json').read_text())
    require(len(plan['graph']['nodes']) == 1 and plan['graph']['nodes'][0]['op'] == 'FullyConnected',
            'Use an isolated FC replay package, not a complete network')
    # The earlier fc-package retained the original GAP and FC addresses but
    # did not record the start of its two writable allocations.
    plan.setdefault('activation_base', min(r['address'] for r in plan['regions'].values()))
    return plan, (path/'ddr.bin').read_bytes(), (path/'descriptors.bin').read_bytes()


def fixture(k, n=9):
    # Small weights fit in L1M. K=2048, N=33 exercises DDR and a one-output tail.
    node = dict(name='fc', op='FullyConnected', inputs=['x'], output='y', shape=[n],
                weights=dict(name='fc.w', shape=[n, k]))
    graph = FixtureGraph(input=dict(name='x', shape=[1, 1, k]), nodes=[node], output='y')
    profile = benchmark_quantization(graph)
    profile['tensors']['x']['zero_point'] = -7
    data = bytes(((19*i + i//11) % 47 - 23) & 255 for i in range(k))
    cfg = dict(hardware_defaults(), ddr_capacity_bytes=1024*1024, ddr_base=0,
               alignment_bytes=8, activation_layout='HWC', conv_buf_enable=False, flexcross_p4=True)
    return compile_graph(graph, cfg, profile, data, benchmark_only=True)


def check_counters(path, log, meta, engine, k, n):
    total = counters(log, 'PERF_TOTAL')
    cycles = total['cycles']
    require(total['written_bytes'] == n, 'Expected exactly one INT8 result per channel')
    check_program_trace(log, meta)
    # A pure GEMV legitimately leaves the systolic array idle. MATRIX drives
    # all 16 PEs, including the padded rows and columns of edge tiles.
    check_sc_execution(log, meta, cycles)
    blocked, = re.findall(r'^SYSTEMC_CROSSBAR .+ blocked_port_cycles=(\d+) ', log, re.M)
    array = counters(log, 'SC_ARRAY')['executed_macs']
    require(array == (16*k*((n+3)//4) if engine == 'gemm' else 0), 'Unexpected systolic array activity')
    check_events(path, log, meta, cycles)
    with (path/'timeline.csv').open() as stream:
        task, = [row for row in csv.DictReader(stream)
                 if int(row['op']) in (OPCODES['GEMV'], OPCODES['MATRIX'])]
    duration = int(task['end']) - int(task['start'])
    fields = ('steps', 'a_words', 'b_words', 'tiles', 'overlap', 'wait', 'weight_requests', 'credit_wait')
    dot = counters(log, 'SC_DOT4') if 'SC_DOT4,' in log else {}
    operands = counters(log, 'SC_OPERANDS')
    if engine == 'dot4':
        require((dot['macs'], dot['steps'], dot['a_words'], dot['b_words'], dot['tiles']) ==
                (k*n, k*n//4, k//8, k*n//8, ((k+1023)//1024)*n), 'Incorrect DOT4 work or traffic')
        # This isolated program has no competing readers. The DOT4 endpoint
        # must reserve exactly one B slot before each weight request.
        require(dot['weight_requests'] == dot['tiles'] and int(blocked) == 0,
                'Unexpected weight request count or crossbar backpressure')
        require(0 <= dot['credit_wait'] <= dot['steps'], 'Invalid B credit wait time')
        require(0 <= dot['overlap'] <= dot['b_words'] and 0 <= dot['wait'] <= duration-dot['steps'],
                'Invalid DOT4 overlap or wait counters')
        require(operands == dict(read_words=dot['steps'], write_words=dot['a_words']+dot['b_words'],
                                 vectors=2*dot['steps']), 'Wrong shared A/B SRAM traffic')
    else:
        require(not any(dot.values()) and not any(operands.values()), 'Unexpected DOT4 activity in baseline')
    return dict(engine=engine, k=k, n=n, useful_macs=k*n, cycles=cycles, task_cycles=duration,
                read_requests=total['ar'], read_beats=total['read_beats'], write_beats=total['write_beats'],
                written_bytes=total['written_bytes'], blocked_port_cycles=int(blocked), array_macs=array,
                **{key: dot[key] if engine == 'dot4' else '' for key in fields})


def measure(exe, path, meta, image, expected, engine, k, n):
    path.mkdir(parents=True, exist_ok=True)
    addr = meta['output']['address']
    (path/'program.json').write_text(json.dumps(meta, indent=2)+'\n')
    (path/'program.bin').write_bytes(image[meta['base']:])
    # Check at producer retirement, before an optional STORE from L1M to DDR.
    (path/'layers').write_text(f"0 1 {meta['layer_outputs'][0]:x} {n} golden.hex\n")
    write_hex(path/'golden.hex', expected[addr:addr+n])
    write_hex(path/'in.hex', image)
    args = ['+DDR_HEX=in.hex', f'+IMAGE_WORDS={len(image)//4}', f"+DESC_BASE={meta['base']:x}",
            f"+DESC_COUNT={meta['count']}", '+LAYER_COUNT=1', '+CONFIG_COUNT=1',
            f'+LOGITS_BASE={addr:x}', f'+LOGITS_COUNT={n}', '+LAYER_CHECKS=layers',
            '+DDR_DUMP=ddr.hex', '+MAX_CYCLES=3000000']
    result = subprocess.run([exe.resolve(), *args], cwd=path, stdout=subprocess.PIPE,
                            stderr=subprocess.STDOUT, text=True)
    log = result.stdout
    (path/'simulation.log').write_text(log)
    require(result.returncode == 0, log[-3000:])
    require('AXI_WRITE_WIDTH,64\n' in log and 'DDR_BACKEND,litedram' in log and
            'MODEL_NPU FINISHED:' in log and 'DDR SNAPSHOT FINISHED:' in log and
            'PERF_COUNTER_CHECK,PASS' in log and
            all(f'LITEDRAM_{step} PASS bytes={len(image)}\n' in log for step in ('PRELOAD', 'READBACK')),
            'Incomplete simulation or incorrect memory configuration')
    require(re.findall(r'^SC_TILE PASS .+$', log, re.M) ==
            [f'SC_TILE PASS index=0 opcode=1 checked_bytes={n}'], 'Incomplete FC output check')
    require(read_dump(path/'ddr.hex') == expected, 'Full DDR snapshot differs from NumPy')
    return check_counters(path, log, meta, engine, k, n)


def run(exe, root, package, jobs=1):
    plan, original, desc = package
    require(len(desc) == 64, 'Expected exactly one FC descriptor')
    cfg = decode(desc)
    k, n, a, c = (cfg[key] for key in ('k', 'n', 'a', 'c'))
    require(cfg['opcode'] == cfg['m'] == 1, 'Expected a single input row')
    # Independently evaluate the original descriptor, never the lowered program.
    golden, _ = execute(original, desc)
    hashes = dict(input_sha256=sha256(original[a:a+k]).hexdigest(),
                  logits_sha256=sha256(golden[c:c+n]).hexdigest())
    for key, value in hashes.items():
        require(plan.get(key, value) == value, f'Package {key} mismatch')
    print(f'K={k} N={n}', hashes, flush=True)
    baseline = None
    runs = []
    for engine in ('dot4', 'dot8', 'gemm'):
        meta, image, code = compile_program(*package, sc_pe4=True, queued=True, events=True,
                                           fc_engine=engine)
        validate_events(code, image, plan['target'])
        ops = [dict(i) for i in meta['listing']]
        fc, = [i for i in ops if i['op'] in ('MATRIX', 'GEMV')]
        require(fc['op'] == ('MATRIX' if engine == 'gemm' else 'GEMV') and
                fc['mode'] == int(engine == 'dot4'), 'Compiler did not select requested engine')
        # Strip MATRIX-only loop words along with the compute opcode and mode.
        # Data, config, LOADs, event masks and program addresses must match.
        fc.pop('loop', None)
        fc.update(op='GEMV', mode=0)
        normalized = image[:meta['base']] + assemble(ops, sc_pe4=True)
        if baseline is None:
            baseline = normalized
        require(image.startswith(original) and normalized == baseline, 'FC replay inputs or schedule differ')
        runs.append((exe, root/engine, meta, image, golden + image[len(original):], engine, k, n))
    with ThreadPoolExecutor(max_workers=jobs) as pool:
        for row in pool.map(lambda args: measure(*args), runs):
            print(f"{row['engine']} PASS cycles={row['cycles']} task_cycles={row['task_cycles']}", flush=True)
            yield dict(case=root.name, **row, **hashes)


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('executable', type=Path, help='SystemC LiteDRAM simulator built with SC_EVENTS=1')
    parser.add_argument('--out', type=Path, help='Keep programs, logs, DDR images and cycles.csv')
    parser.add_argument('--package', type=Path, help='Isolated FC replay package. Omit for short K boundary tests')
    parser.add_argument('--jobs', type=int, choices=(1,2,3), default=1, help='Independent SC processes')
    args = parser.parse_args()
    with tempfile.TemporaryDirectory() as tmp:
        root = args.out or Path(tmp)
        if args.package:
            cases = [(args.package.name, load_package(args.package))]
        else:
            cases = [(f'k{k}', fixture(k)) for k in (8, 1024, 1032)]
            cases += [('local_c', fixture(128, 8)), ('ddr_b', fixture(2048, 33))]
        rows = [row for name, package in cases for row in run(args.executable, root/name, package, args.jobs)]
        table(root/'cycles.csv', rows)
