#!/usr/bin/env python3
"""Run one graph with W32-fast, W64-fast and W64-LiteDRAM, independently checked."""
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

from run_graph_model import prepare, read_dump

ROOT = Path(__file__).resolve().parents[2]
SIM = ROOT / 'sim/litedram'
TOP = 'graph_model_npu_tb'
BACKENDS = ('fast32', 'fast64', 'litedram64')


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


def process(directory, mode, ref, expected):
    text = (directory / 'simulation.log').read_text()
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


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--out', type=Path, default=ROOT / 'build/memory-perf')
    parser.add_argument('--package', type=Path, help='Existing serialized graph. Default: five-layer smoke.')
    parser.add_argument('--jobs', type=int, default=2)
    parser.add_argument('--modes', nargs='+', choices=BACKENDS, default=BACKENDS)
    parser.add_argument('--core', type=Path, help='Previously generated and verified litedram_core.v')
    parser.add_argument('--max-cycles', type=int, default=4000000000)
    parser.add_argument('--baseline-top', type=Path, help='Original 0c144b4 rtl/npu_top.sv, before AXI_WRITE_WIDTH.')
    args = parser.parse_args()
    require(args.jobs > 0 and args.max_cycles > 0, 'Positive jobs and max-cycles required')
    out = args.out.resolve()
    require(len(set(args.modes)) == len(args.modes), 'Duplicate benchmark mode')
    require(not out.exists(), f'Choose a new --out directory to preserve existing results: {out}')
    out.mkdir(parents=True)
    refdir = out / 'reference'
    if args.package:
        pkg = args.package.resolve()
        prepare(pkg, refdir)
    else:
        pkg = out / 'package'
        run([sys.executable, str(ROOT / 'scripts/model/prepare_serial_baseline_smoke.py'),
             '--package', str(pkg), '--out', str(refdir)], out / 'prepare.log')
    ref = json.loads((refdir / 'reference.json').read_text())
    expected = (refdir / 'expected.bin').read_bytes()
    manifest = json.loads((pkg / 'manifest.json').read_text())
    words = manifest['image_bytes'] // 4
    require(len(expected) == words*4 and words % 2 == 0, 'Image must be 8-byte aligned')
    logits = manifest['regions'][manifest['output']]
    max_words = max((x['logical_bytes']+3)//4 for x in ref['layers'])
    sim = os.environ.get('VERILATOR') or shutil.which('verilator') or 'verilator-cli'
    files = [ROOT / s.strip() for s in (ROOT / 'sim/filelists/rtl.f').read_text().splitlines() if s.strip()]
    tb = ROOT / 'sim/tb/system' / (TOP+'.sv')
    meta = dict(simulator=subprocess.check_output([sim, '--version'], text=True).strip(),
                input_sha256=sha(pkg / 'ddr.bin'), expected_sha256=sha(refdir / 'expected.bin'),
                files={str(p.relative_to(ROOT)):sha(p) for p in files+[tb,Path(__file__).resolve(),
                       SIM/'generate.py',SIM/'requirements.txt',SIM/'graph_backend.svh',
                       SIM/'npu_litedram.sv',SIM/'ddr3.yml']}, runs={})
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
        if mode == 'fast32' and args.baseline_top:
            baseline = args.baseline_top.resolve()
            require('AXI_WRITE_WIDTH' not in baseline.read_text(), 'Expected original npu_top')
            rtl[rtl.index(ROOT / 'rtl/npu_top.sv')] = baseline
            cmd += ['-DNPU_LEGACY_AXI32']
            meta['baseline_top_sha256'] = sha(baseline)
        if mode == 'litedram64':
            if not args.core:
                run([sys.executable, str(SIM/'generate.py'), '--output-dir', str(out / 'core')],
                    out / 'generate.log')
            core = args.core.resolve() if args.core else out / 'core/gateware/litedram_core.v'
            sys.path.insert(0, str(SIM))
            from generate import check_ports
            check_ports(core.read_text())
            meta['core_sha256'] = sha(core)
            cmd.extend(['-DNPU_LITEDRAM', '-I'+str(SIM), str(core), str(SIM / 'npu_litedram.sv')])
        cmd.extend(map(str, rtl+[tb]))
        run(cmd, directory/'build.log')
        argv = [str(build / ('V'+TOP)), f'+DDR_HEX={refdir}/input.hex', f'+IMAGE_WORDS={words}',
                '+DESC_BASE=%x'%manifest['descriptor_base'], '+DESC_COUNT=%d'%manifest['descriptor_count'],
                '+LOGITS_BASE=%x'%logits['address'], '+LOGITS_COUNT=%d'%logits['logical_bytes'],
                f'+LAYER_CHECKS={refdir}/layers.txt', f'+DDR_DUMP={directory}/ddr.hex',
                f'+MAX_CYCLES={args.max_cycles}']
        run(argv, directory / 'simulation.log', cwd=directory)
        row, layers = process(directory, mode, ref, expected)
        if totals:
            for key in ('read_beats', 'ar', 'aw', 'written_bytes'):
                require(row[key] == totals[0][key], f'Work changed: {key}')
        totals.append(row)
        records.extend(dict(mode=mode, **layer) for layer in layers)
        print('PASS', row, flush=True)
        version = re.search(r': Verilator (\d+\.\d+)', (directory/'simulation.log').read_text())
        if version:
            meta['simulator'] = 'Verilator ' + version.group(1)
        meta['runs'][mode] = dict(build=cmd, command=argv, metrics=row)
        (out/'runs.json').write_text(json.dumps(meta,indent=2)+'\n')
        save_csv(out / 'summary.csv', totals)
        save_csv(out / 'layers.csv', records)


if __name__ == '__main__':
    main()
