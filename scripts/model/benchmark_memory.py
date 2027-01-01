#!/usr/bin/env python3
"""Measure the full ResNet-50 INT8 replay with native 64-bit LiteDRAM by default."""
import argparse
import csv
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile

from run_graph_model import prepare, read_dump, write_hex

ROOT = Path(__file__).resolve().parents[2]
SIM = ROOT / 'sim/litedram'
TOP = 'graph_model_npu_tb'
BACKENDS = ('fast32', 'fast64', 'litedram64')
sys.path.insert(0, str(SIM))
from generate import check_ports, native_width


def sha(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def require(ok, why):
    if not ok:
        raise ValueError(why)


def run(cmd, logfile, cwd=ROOT):
    print('+', *cmd, flush=True)
    with logfile.open('w') as log:
        rc = subprocess.call(cmd, stdout=log, stderr=subprocess.STDOUT, cwd=cwd)
    if rc:
        print(logfile.read_text(errors='replace')[-2500:], file=sys.stderr)
        raise RuntimeError(f'Command exited {rc}, see {logfile}')


def check_task_trace(text, tasks):
    """Compare the completed RTL headers with the serialized graph plan."""
    actual = [line for line in text.splitlines() if line.startswith('FLEXCROSS_TASK')]
    require(len(actual) == len(tasks), 'Unexpected FlexCross task count')
    for task, line in zip(tasks, actual):
        match = re.fullmatch(r'FLEXCROSS_TASK header=([0-9a-fA-F]{8}) error=0', line)
        require(match and int(match.group(1), 16) == task['header'],
                f"FlexCross completion differs at task {task['task_id']}")


def program_config_layers(program):
    """Map each dispatch to its graph node. Older recordings used one dispatch per node."""
    count = program['config_count']
    indices = program.get('config_layers', list(range(count)))
    require(len(indices) == count and count > 0 and indices[0] == 0 and
            all(b in (a, a+1) for a, b in zip(indices, indices[1:])),
            'Invalid program config-to-layer mapping')
    return indices


def prepare_program(pkg, manifest, ref, out, whole_tensors=False):
    """Keep the descriptor goldens, but check each tensor at its program address."""
    from check_program import run_serial
    from program import compile_program, LOCAL
    from reference_numpy import execute
    from target import decode

    image = (pkg / 'ddr.bin').read_bytes()
    program, initial, code = compile_program(manifest, image, (pkg / 'descriptors.bin').read_bytes(),
                                             whole_tensors=whole_tensors)
    require(initial.startswith(image), 'Unexpected program data layout')
    write_hex(out / 'append.hex', initial[len(image):])
    (out / 'program.bin').write_bytes(code)
    (out / 'program.json').write_text(json.dumps(program, indent=2)+'\n')
    indices = program_config_layers(program)
    outputs = program['layer_outputs']
    configs = [i['src'] for i in program['listing'] if i['op'] in ('MATRIX','GEMV','POOL','ADD')]
    require(len(outputs) == len(ref['layers']) == indices[-1]+1 and len(configs) == len(indices),
            'Program must cover all graph nodes')
    checks = []

    def compare(trace):
        i = len(checks)
        layer = ref['layers'][i]
        addr = outputs[i]
        physical = len(initial)+(addr-LOCAL) if addr & LOCAL else addr
        payload = bytes(value & 255 for value in trace['values'])
        # A 1x1 Conv can be lowered to GEMM with the original output stride.
        require(trace['output_address'] == physical and
                (trace['opcode'] == layer['opcode'] or (trace['opcode'], layer['opcode']) == (1, 2)) and
                hashlib.sha256(payload).hexdigest() == layer['sha256'],
                f'Program differs from descriptor reference at layer {i}')
        checks.append(f"{i} {layer['opcode']} {addr:x} {layer['logical_bytes']} {layer['expected_hex']}")

    # Outputs retained on chip must leave the previous DDR contents intact.
    expected = run_serial(initial, code, execute, compare, meta=program)
    require(len(checks) == len(outputs), 'Incomplete program reference')
    # Each config record checks the dispatched tile, including its own C offset.
    # A complete golden follows the last tile, before any buffer can be reused.
    with (out / 'program_layers.txt').open('w') as stream:
        for index, (layer, pos) in enumerate(zip(indices, configs)):
            cfg = decode(initial[pos:pos+64])
            last = index+1 == len(configs) or indices[index+1] != layer
            print(f"{index} {layer} {cfg['opcode']} {cfg['c']:x} {int(last)}", file=stream)
            if last:
                print(checks[layer], file=stream)
    return program, initial, expected


def check_program_trace(text, program):
    from program import OPCODES
    indices = program_config_layers(program)
    count, layers = program['count'], indices[-1]+1
    require(f"PROGRAM_CONFIG,ports=6,base={program['base']:016x},instructions={count},layers={layers}\n" in text
            and f'PROGRAM_FETCH PASS instructions={count} configs={len(indices)}\n' in text,
            'Incomplete program fetch or wrong hardware')
    actual = [(int(index), int(op, 16)) for index, op in
              re.findall(r'^PROGRAM_COMPUTE,index=(\d+),op=([0-9a-fA-F]+),', text, re.M)]
    ops = [i['op'] for i in program['listing'] if i['op'] in ('MATRIX','GEMV','POOL','ADD')]
    require(len(ops) == len(indices) and actual == [(i, OPCODES[name]) for i, name in enumerate(ops)],
            'Unexpected compute sequence')
    moves = [(int(op, 16), int(n)) for op, n in
             re.findall(r'^PROGRAM_MOVE,op=([0-9a-fA-F]+),bytes=(\d+),', text, re.M)]
    require(moves == [(OPCODES[i['op']], i['size']) for i in program['listing']
                      if i['op'] in ('LOAD','STORE','TRANS')], 'Unexpected movement sequence')
    return [indices[i] for i, name in enumerate(ops) if name == 'GEMV']


def check_systemc_trace(text, program, cycles, lockstep):
    # PERF_TOTAL also includes the clock on which DONE is sampled.
    match = re.findall(r'^SYSTEMC_FRONTEND cycles=(\d+) fetched=(\d+) compute=(\d+) loads=(\d+) ', text, re.M)
    expected = (cycles-1, program['count'], program['config_count'],
                sum(i['op'] == 'LOAD' for i in program['listing']))
    require(len(match) == 1 and tuple(map(int, match[0])) == expected,
            'SystemC frontend counters differ from program or RTL monitor')
    require(re.search(r'^SC_ARRAY,executed_macs=[1-9]\d*$', text, re.M) and
            re.search(r'^SYSTEMC_CROSSBAR accepted=([1-9]\d*) delivered=\1 .* queued=0 busy=0$', text, re.M),
            'Missing SystemC datapath or undrained switch')
    checks = re.findall(r'^SYSTEMC_LOCKSTEP PASS cycles=(\d+)$', text, re.M)
    require(checks == ([str(cycles-1)] if lockstep else []), 'Unexpected SystemC lockstep coverage')


def process(directory, mode, ref, expected, dma=None, tasks=None):
    """Read an archived log, or require the specified DMA for a fresh run."""
    text = (directory / 'simulation.log').read_text()
    if tasks is not None:
        check_task_trace(text, tasks)
    width = 32 if mode == 'fast32' else 64
    def entries(tag):
        return [dict((key, int(value)) for key, value in
                     (pair.split('=') for pair in row.split(',')))
                for row in re.findall('^' + tag + ',(.+)$', text, re.M)]
    require(f'AXI_WRITE_WIDTH,{width}\n' in text, 'Incorrect write width')
    require('PERF_COUNTER_CHECK,PASS' in text and 'MODEL_NPU FINISHED:' in text, 'Unfinished run')
    require('DDR SNAPSHOT FINISHED:' in text, 'No DDR snapshot')
    if mode == 'litedram64':
        require('DDR_BACKEND,litedram' in text and
                all(f'LITEDRAM_{step} PASS bytes={len(expected)}\n' in text for step in ('PRELOAD', 'READBACK')),
                'Missing or incomplete LiteDRAM transfer')
    else:
        require('DDR_BACKEND,fast' in text and 'DDR_READ_LATENCY_CYCLES,20\n' in text and
                'DDR_WRITE_LATENCY_CYCLES,0\n' in text, 'Incorrect fast memory settings')
    layers = entries('PERF_LAYER')
    checks = re.findall(r'^LAYER_CHECK PASS index=(\d+) opcode=(\d+) checked_bytes=(\d+)', text, re.M)
    require(len(layers) == len(checks) == len(ref['layers']), 'Incomplete layer count')
    for i, (actual, checked, golden) in enumerate(zip(layers, checks, ref['layers'])):
        require((actual['index'], actual['opcode']) == (i, golden['opcode']) and
                list(map(int, checked)) == [i, golden['opcode'], golden['logical_bytes']],
                f'Layer {i} metadata differs')
    total, = entries('PERF_TOTAL')
    waits, = entries('PERF_WAIT')
    require(total['cycles'] > 0 and total['write_beats'] > 0, 'Invalid counters')
    for key in ('aw', 'write_beats', 'written_bytes'):
        require(sum(layer[key] for layer in layers) == total[key], 'Layer sum mismatch ' + key)
    require(all(0 <= layer['written_bytes'] <= layer['write_beats'] * (width // 8) for layer in layers),
            'Strobed bytes exceed available byte lanes')
    require(read_dump(directory / 'ddr.hex') == expected, 'Full image mismatch')
    result = dict(mode=mode, width=width, **total, **waits)
    peaks = entries('PERF_OUTSTANDING')
    if dma == 'idma' or (dma is None and peaks):
        require(len(peaks) == 1 and 1 <= peaks[0]['max_write'] <= 16,
                'Missing or invalid iDMA outstanding-write measurement')
        result['max_write_outstanding'] = peaks[0]['max_write']
    else:
        require(not peaks, 'Unexpected iDMA build for legacy DMA')
    result['write_util_pct'] = round(800 * total['written_bytes'] / (width * total['write_beats']), 4)
    result['read_bus_bytes'] = total['read_beats'] * 8
    result['write_bus_bytes'] = total['write_beats'] * (width // 8)
    result['checked_layers'] = len(layers)
    result['checked_bytes'] = len(expected)
    result['final_sha256'] = hashlib.sha256(expected).hexdigest()
    return result, layers


def save_csv(path, rows):
    with path.open('w', newline='') as file:
        writer = csv.DictWriter(file, list(rows[0]), lineterminator='\n')
        writer.writeheader()
        writer.writerows(rows)


def parse_args(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--out', type=Path, help='New run directory. Default: unique directory under --out-root.')
    parser.add_argument('--out-root', type=Path, default=ROOT / 'build/memory-perf')
    graph = parser.add_mutually_exclusive_group()
    graph.add_argument('--package', type=Path, help='Existing serialized graph in place of the built-in workload.')
    graph.add_argument('--workload', choices=['resnet50', 'smoke'], default='resnet50',
                       help='Full ResNet-50 with synthetic INT8 weights (default), or the five-layer smoke graph.')
    parser.add_argument('--jobs', type=int, default=2)
    parser.add_argument('--flexcross', action='store_true', help='Route iDMA and tensor streams through the 5x5 switch with shared L1M.')
    parser.add_argument('--program', action='store_true',
                        help='Use the six-port instruction-driven ResNet-50 RTL and program image.')
    parser.add_argument('--systemc', action='store_true',
                        help='Drive the six-port SoC with SystemC scheduling, switch, L1M and PE models.')
    parser.add_argument('--lockstep', action='store_true',
                        help='Check SystemC interfaces against parallel RTL instances on every cycle.')
    parser.add_argument('--sc-pgo', type=int, choices=(0, 1),
                        help='GCC profile-guided SystemC build. Defaults on with GCC outside lockstep.')
    parser.add_argument('--whole-tensors', action='store_true',
                        help='Replay the six-port baseline without Conv subtiles.')
    parser.add_argument('--no-gemv', action='store_true', help='Use the original P1 GEMM engine for all FlexCross FC tasks.')
    parser.add_argument('--dma', choices=['legacy', 'idma'],
                        help='DMA path. Default: idma, or legacy for a comparison including fast32.')
    parser.add_argument('--outstanding', type=int, choices=range(1, 17), default=4,
                        help='Maximum outstanding iDMA result row requests (default: 4).')
    parser.add_argument('--modes', nargs='+', choices=BACKENDS, default=['litedram64'],
                        help='AXI backends to run. Default: litedram64 only.')
    dram = parser.add_mutually_exclusive_group()
    dram.add_argument('--core', type=Path, help='Reuse an explicitly supplied LiteDRAM simulation core.')
    dram.add_argument('--config', type=Path, help='Generate a core from this YAML. Default: sim/litedram/ddr3.yml.')
    parser.add_argument('--prepare-only', action='store_true',
                        help='Prepare the input, integer reference, core and run commands without compiling or simulating.')
    parser.add_argument('--max-cycles', type=int, default=4000000000)
    parser.add_argument('--baseline-top', type=Path, help='Original 0c144b4 rtl/npu_top.sv for fast32.')
    args = parser.parse_args(argv)
    if args.sc_pgo is not None and not args.systemc:
        parser.error('--sc-pgo requires --systemc.')
    if args.lockstep and not args.systemc:
        parser.error('--lockstep requires --systemc.')
    if args.systemc and (not args.program or args.modes != ['litedram64'] or args.outstanding != 4):
        parser.error('--systemc requires --program, litedram64 only, and --outstanding 4.')
    if args.whole_tensors and not args.program:
        parser.error('--whole-tensors requires --program.')
    if args.program:
        args.flexcross = True
        if args.no_gemv or args.workload != 'resnet50' or args.package:
            parser.error('--program expects the ResNet-50 replay with GEMV.')
    if args.dma is None:
        args.dma = 'legacy' if 'fast32' in args.modes else 'idma'
    if args.flexcross and args.dma != 'idma':
        parser.error('--flexcross requires --dma idma.')
    if args.no_gemv and not args.flexcross:
        parser.error('--no-gemv requires --flexcross.')
    if args.dma == 'idma' and 'fast32' in args.modes:
        parser.error('PULP iDMA requires AXI64. Use --dma legacy for fast32.')
    if args.package:
        args.workload = 'package'
    if args.jobs <= 0 or args.max_cycles <= 0:
        parser.error('Positive jobs and max-cycles required')
    if len(set(args.modes)) != len(args.modes):
        parser.error('Duplicate benchmark mode')
    if args.baseline_top and 'fast32' not in args.modes:
        parser.error('--baseline-top requires fast32 in --modes')
    return args


def prepare_graph(args, out):
    refdir = out / 'reference'
    pkg = args.package.resolve() if args.package else out / 'package'
    if args.workload == 'smoke':
        run([sys.executable, str(ROOT / 'scripts/model/prepare_serial_baseline_smoke.py'),
             '--package', str(pkg), '--out', str(refdir)], out / 'prepare.log')
    else:
        if args.workload == 'resnet50':
            print('ResNet-50 replay: 72 commands, synthetic INT8 weights and input, seed 8, CBUF cycles',
                  flush=True)
            cmd = [sys.executable, str(ROOT / 'scripts/model/prepare_resnet50_replay.py'),
                   str(pkg), '--package']
            if args.flexcross:
                cmd.append('--flexcross')
            run(cmd, out / 'prepare.log')
        prepare(pkg, refdir)
    return pkg


def systemc_pgo(args):
    """Use the longer two-pass build for performance runs with a GCC host."""
    if args.sc_pgo is not None:
        return bool(args.sc_pgo)
    if args.lockstep or not shutil.which('c++'):
        return False
    version = subprocess.run(['c++', '-v'], stderr=subprocess.PIPE, text=True)
    return version.returncode == 0 and 'gcc version' in version.stderr


def prepare_dram(args, out, meta):
    if args.core:
        core = args.core.resolve()
    else:
        cfg = (args.config or SIM / 'ddr3.yml').resolve()
        run([sys.executable, str(SIM / 'generate.py'), '--output-dir', str(out / 'core'),
             '--config', str(cfg)], out / 'generate.log')
        meta['config_sha256'] = sha(cfg)
        meta['config'] = str(cfg)
        core = out / 'core/gateware/litedram_core.v'
    source = core.read_text()
    check_ports(source)
    width = native_width(source)
    if not args.core and cfg == (SIM / 'ddr3.yml').resolve():
        require(width == 64, 'Default LiteDRAM must use a native 64-bit controller')
    meta.update(core_sha256=sha(core), native_width=width)
    print(f'LiteDRAM AXI64, native {width} bits, core {core}', flush=True)
    return core


def main(cli_args=None):
    args = parse_args(cli_args)
    if args.out:
        out = args.out.resolve()
        require(not out.exists(), f'Choose a new --out directory to preserve existing results: {out}')
        out.mkdir(parents=True)
    else:
        args.out_root.mkdir(parents=True, exist_ok=True)
        out = Path(tempfile.mkdtemp(prefix=args.workload+'-', dir=args.out_root.resolve()))
    print(f'Output: {out}', flush=True)
    refdir = out / 'reference'
    pkg = prepare_graph(args, out)
    ref = json.loads((refdir / 'reference.json').read_text())
    expected = (refdir / 'expected.bin').read_bytes()
    manifest = json.loads((pkg / 'manifest.json').read_text())
    if args.workload == 'resnet50':
        require(manifest['descriptor_count'] == len(ref['layers']) == 72 and
                manifest['weights'] == 'synthetic', 'Expected the complete ResNet-50 INT8 replay')
    words = manifest['image_bytes'] // 4
    require(len(expected) == words*4 and words % 2 == 0, 'Image must be 8-byte aligned')
    logits = manifest['regions'][manifest['output']]
    max_words = max((x['logical_bytes']+3)//4 for x in ref['layers'])
    sim = os.environ.get('VERILATOR') or shutil.which('verilator') or 'verilator-cli'
    lists = ['sim/filelists/rtl.f']
    if args.dma == 'idma':
        lists = ['third_party/idma/rtl.f', 'sim/filelists/idma.f'] + lists
    files = [ROOT / line.strip() for name in lists
             for line in (ROOT / name).read_text().splitlines() if line.strip()]
    print('DMA:', args.dma, 'row limit:', args.outstanding if args.dma == 'idma' else 1, flush=True)
    tb = ROOT / 'sim/tb/system' / (TOP+'.sv')
    meta = dict(workload=args.workload, descriptor_count=manifest['descriptor_count'],
                flexcross=args.flexcross, flexcross_ports=5 if args.flexcross else 0,
                dma=args.dma, outstanding=args.outstanding if args.dma == 'idma' else 1,
                package_sha256=ref['package_sha256'], status='prepared' if args.prepare_only else 'running',
                simulator=subprocess.check_output([sim, '--version'], text=True).strip(),
                input_sha256=sha(pkg / 'ddr.bin'), expected_sha256=sha(refdir / 'expected.bin'),
                files={str(p.relative_to(ROOT)):sha(p) for p in files+[tb,Path(__file__).resolve(),
                       SIM/'generate.py',SIM/'requirements.txt',SIM/'graph_backend.svh',
                       SIM/'npu_litedram.sv']}, runs={})
    tasks = None
    program = None
    entry, count = manifest['descriptor_base'], manifest['descriptor_count']
    checks = refdir / 'layers.txt'
    if args.program:
        program, initial, expected = prepare_program(pkg, manifest, ref, out, args.whole_tensors)
        words = len(initial) // 4
        entry, count = program['base'], program['count']
        checks = out / 'program_layers.txt'
        meta.update(flexcross_ports=6, flexcross_gemv=True, program_base=entry, instruction_count=count,
                    config_count=program['config_count'], whole_tensors=program['whole_tensors'],
                    input_sha256=hashlib.sha256(initial).hexdigest(),
                    expected_sha256=hashlib.sha256(expected).hexdigest(),
                    program_sha256=sha(out/'program.bin'), program_checks_sha256=sha(checks))
        for path in ('compiler/program.py', 'compiler/program_conv.py', 'compiler/conv_buf.py',
                     'compiler/check_program.py', 'compiler/target.py', 'compiler/flexcross_tasks.py',
                     'compiler/reference_numpy.py'):
            meta['files'][path] = sha(ROOT / path)
    elif args.flexcross:
        from flexcross_tasks import plan_tasks
        task_plan = plan_tasks(manifest, (pkg / 'descriptors.bin').read_bytes())
        if manifest.get('target', {}).get('flexcross_p4'):
            require(json.loads((pkg / 'flexcross_tasks.json').read_text()) == task_plan,
                    'Package task plan differs from the serialized descriptors')
        plan_file = out / 'flexcross_tasks.json'
        plan_file.write_text(json.dumps(task_plan, indent=2, sort_keys=True) + '\n')
        tasks = task_plan['tasks']
        meta['flexcross_tensor_reader'] = 'strided_3d'
        meta['flexcross_scheduler'] = 'early_bank_reservation'
        meta['flexcross_gemv'] = not args.no_gemv
        meta['flexcross_plan'] = dict(file=plan_file.name, sha256=sha(plan_file),
                                      tasks=len(tasks), max_active=task_plan['max_active'])
        meta['flexcross_compile'] = ('p4_cycles' if args.workload == 'resnet50'
                                     else 'existing_descriptors')
        for path in ('compiler/conv_buf.py', 'compiler/flexcross_tasks.py', 'compiler/graph_compiler.py',
                     'scripts/model/prepare_resnet50_replay.py'):
            meta['files'][path] = sha(ROOT / path)
    if args.workload == 'resnet50':
        meta.update(weights=manifest['weights'], weight_seed=manifest['weight_seed'],
                    input_seed=manifest['input_seed'], conv_buf_policy=manifest['conv_schedule']['policy'])
    if 'litedram64' in args.modes:
        core = prepare_dram(args, out, meta)
    if args.systemc:
        sc_dir = ROOT / 'sim/systemc'
        meta.update(systemc=True, lockstep=args.lockstep, sc_pgo=systemc_pgo(args))
        for path in sc_dir.iterdir():
            if path.suffix in {'.sh', '.cpp', '.hpp', '.sv'} or path.name == 'train.py':
                meta['files'][str(path.relative_to(ROOT))] = sha(path)
    totals, records = [], []
    for mode in args.modes:
        directory = out / mode
        directory.mkdir()
        width = 32 if mode == 'fast32' else 64
        build = directory / 'obj'
        cmd = [sim, '--binary', '--timing', '--assert', '-j', str(args.jobs),
               '-MAKEFLAGS', 'CFG_CXXFLAGS_PCH_I=-include',
               '--timescale', '1ns/1ps', '-Wno-fatal', '-DNPU_PERF_ENABLE', '--top-module', TOP,
               '--Mdir', str(build), f'-GMEM_WORDS={words}', f'-GMAX_LAYER_WORDS={max_words}',
               f'-GAXI_WRITE_WIDTH={width}']
        rtl = files[:]
        if args.dma == 'idma':
            cmd += ['-DNPU_IDMA', f'-DNPU_IDMA_OUTSTANDING={args.outstanding}',
                    '-CFLAGS', '-O3 -march=native']
        if args.flexcross:
            cmd += ['-DNPU_FLEXCROSS']
            if args.no_gemv:
                cmd += ['-DNPU_DISABLE_GEMV']
        if args.program:
            cmd.append('-DNPU_PROGRAM')
        if mode == 'fast32' and args.baseline_top:
            baseline = args.baseline_top.resolve()
            require('AXI_WRITE_WIDTH' not in baseline.read_text(), 'Expected original npu_top')
            rtl[rtl.index(ROOT / 'rtl/npu_top.sv')] = baseline
            cmd += ['-DNPU_LEGACY_AXI32']
            meta['baseline_top_sha256'] = sha(baseline)
        if mode == 'litedram64':
            cmd.extend(['-DNPU_LITEDRAM', '-I'+str(SIM), str(core), str(SIM / 'npu_litedram.sv')])
        cmd.extend(map(str, rtl+[tb]))
        if args.systemc:
            cmd = ['env', f'VERILATOR={sim}', f'JOBS={args.jobs}', f'LOCKSTEP={int(args.lockstep)}',
                   f'SC_PGO={int(meta["sc_pgo"])}', f'PYTHON={sys.executable}',
                   'bash', str(sc_dir/'build.sh'), str(build), str(core), str(words), str(max_words)]
        argv = [str(build / ('V'+TOP)), f'+DDR_HEX={refdir}/input.hex', f'+IMAGE_WORDS={words}',
                '+DESC_BASE=%x'%entry, '+DESC_COUNT=%d'%count,
                '+LOGITS_BASE=%x'%logits['address'], '+LOGITS_COUNT=%d'%logits['logical_bytes'],
                f'+LAYER_CHECKS={checks}', f'+DDR_DUMP={directory}/ddr.hex',
                f'+MAX_CYCLES={args.max_cycles}']
        if args.program:
            argv.extend([f'+PROGRAM_APPEND={out}/append.hex', f"+DATA_WORDS={manifest['image_bytes']//4}",
                         f"+LAYER_COUNT={len(ref['layers'])}", f"+CONFIG_COUNT={program['config_count']}"])
        meta['runs'][mode] = dict(build=cmd, command=argv)
        (out/'runs.json').write_text(json.dumps(meta,indent=2)+'\n')
        if args.prepare_only:
            continue
        run(cmd, directory/'build.log')
        # Expose layer checks while long full-network simulations are running.
        run((['stdbuf', '-oL'] if shutil.which('stdbuf') else []) + argv,
            directory / 'simulation.log', cwd=directory)
        row, layers = process(directory, mode, ref, expected, dma=args.dma, tasks=tasks)
        row.update(dma=args.dma, outstanding=meta['outstanding'])
        row.update(workload=args.workload, native_width=meta['native_width'] if mode == 'litedram64' else '')
        if totals:
            for key in ('read_beats', 'ar', 'aw', 'written_bytes'):
                require(row[key] == totals[0][key], f'Work changed: {key}')
        totals.append(row)
        records.extend(dict(mode=mode, **layer) for layer in layers)
        print('PASS', row, flush=True)
        version = re.search(r': Verilator (\d+\.\d+)', (directory/'simulation.log').read_text())
        if version:
            meta['simulator'] = 'Verilator ' + version.group(1)
        meta['runs'][mode]['metrics'] = row
        if args.flexcross:
            trace = (directory / 'simulation.log').read_text()
            if program:
                ids = check_program_trace(trace, program)
                if args.systemc:
                    check_systemc_trace(trace, program, row['cycles'], args.lockstep)
                useful = ref['useful_macs']
                array = useful - sum(ref['layers'][i]['useful_macs'] for i in ids)
                row.update(equivalent_pe_pct=100*useful/(16*row['cycles']),
                           array_pe_pct=100*array/(16*row['cycles']))
                print('Equivalent PE %.4f%%, array-only PE %.4f%%' %
                      (row['equivalent_pe_pct'], row['array_pe_pct']), flush=True)
            else:
                ids = [int(x) for x in re.findall(r'^GEMV_TASK id=(\d+) ', trace, re.M)]
            if args.no_gemv:
                require(not ids, 'Unexpected GEMV dispatch while disabled')
            elif args.workload == 'resnet50':
                require(ids == [71], 'ResNet-50 final FC did not use GEMV')
            meta['runs'][mode]['gemv_tasks'] = ids
        if len(totals) == len(args.modes):
            meta['status'] = 'passed'
        (out/'runs.json').write_text(json.dumps(meta,indent=2)+'\n')
        save_csv(out / 'summary.csv', totals)
        save_csv(out / 'layers.csv', records)


if __name__ == '__main__':
    main()
