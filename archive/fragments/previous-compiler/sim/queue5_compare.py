"""Replay QUEUE 5 fixtures, or compare a compiled FP16 program to its SC and RTL executions."""
import argparse
import filecmp
import json
from pathlib import Path
import re
import subprocess
import tempfile


def simulate(binary, case, out, stages=1, sc=False, max_cycles=3000000):
    meta = json.loads((case / 'program.json').read_text())
    if (meta['sc_dot_lanes'], meta['pe_rows'], meta['sc_bus_bits']) != (4, 4, 256):
        raise ValueError(f'{case}: not a 4x4 DOT4, 256-bit fixture')
    out.mkdir(parents=True, exist_ok=True)
    if case.resolve() == out.resolve():
        raise ValueError('Choose a separate output directory')
    fp16 = meta.get('target_isa') == 'queue5-fp16-dot2'
    if sc and not fp16:
        raise ValueError('--sc requires a compiled FP16 case with expected.ddr.bin')
    expected = '' if sc else (case / 'simulation.log').read_text()
    for name in ['program.json', 'layers', 'in.hex', *(p.name for p in case.glob('golden*.hex'))]:
        dst = out / name
        if not dst.exists():
            dst.symlink_to((case / name).resolve())
        if dst.resolve() != (case / name).resolve():
            raise ValueError(f'{dst}: stale input')
    output = meta['output']
    args = [binary.resolve(), '+DDR_HEX=in.hex', f"+IMAGE_WORDS={meta['image_bytes']//4}",
            f"+DESC_BASE={meta['base']:x}", f"+DESC_COUNT={meta['count']}",
            f"+LAYER_COUNT={meta['config_count']}", f"+CONFIG_COUNT={meta['config_count']}",
            f"+LOGITS_BASE={output['address']:x}", f"+LOGITS_COUNT={output['logical_bytes']}",
            '+LAYER_CHECKS=layers', '+DDR_DUMP=ddr.hex', f'+MAX_CYCLES={max_cycles}']
    if fp16:
        args.append('+FP32_OUTPUT')
    result = subprocess.run(args, cwd=out, text=True, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
    log = result.stdout
    (out / 'simulation.log').write_text(log)
    if result.returncode or 'PERF_COUNTER_CHECK,PASS' not in log or 'DDR SNAPSHOT FINISHED:' not in log:
        raise RuntimeError(f'{case.name}: {log[-1200:]}')
    cycles = int(re.search(r'PERF_TOTAL,cycles=(\d+)', log).group(1))
    if sc:
        import numpy as np
        expected = (case/'expected.ddr.bin').read_bytes()
        ddr = np.fromiter((int(word,16) for word in (out/'ddr.hex').read_text().splitlines()),
                          dtype='<u4').tobytes()
        if ddr != expected or log.count('SC_TILE PASS') != meta['config_count']:
            raise ValueError(f'{case.name}: SC result differs from compiler reference')
        groups = int(re.search(r'^SC_FP16,groups=(\d+)',log,re.M).group(1))
        if groups != meta.get('fp16_k_steps', meta['matrix_k_steps']):
            raise ValueError(f'{case.name}: FP16 step count {groups}')
        suffix = ''
        if meta['m'] == 1:
            vals = np.frombuffer(ddr,dtype='<f4',count=meta['n'],offset=output['address'])
            if np.isfinite(vals).all():
                suffix = f', top1={vals.argmax()}'
        print(f'{case.name}: SC {cycles} cycles, {groups} DOT2 groups, DDR OK{suffix}', flush=True)
        return
    if not filecmp.cmp(case / 'ddr.hex', out / 'ddr.hex', shallow=False):
        raise ValueError(f'{case.name}: DDR mismatch')
    if log.count('RTL_TILE PASS') != meta['config_count']:
        raise ValueError(f'{case.name}: incomplete tile checks')

    def counters(text):
        return re.findall(r'^(?:PERF_TOTAL,|PROGRAM_(?:COMPUTE|MOVE),|NPU_[A-Z_]+ |'
                          r'(?:OBSERVED|P4),).*$', text.replace('SC_', '').replace('RTL_', ''), re.M)

    starts = re.findall(r'^NPU_OPERAND_EVENTS .*?matrix_start=(\d+)', expected, re.M)
    def core(text):
        return list(map(int, re.findall(r'^NPU_OPERAND_PERF .*?core=(\d+)', text, re.M)))

    baseline = core(expected)
    target = [c + (0 if fp16 else stages-1)*int(n) for c, n in zip(baseline, starts)]
    if len(baseline) != len(starts) or core(log) != target:
        raise ValueError(f'{case.name}: core cycles {core(log)}, expected {target}')
    if (fp16 or stages == 1) and counters(log) != counters(expected):
        import difflib
        diff = '\n'.join(difflib.unified_diff(counters(expected), counters(log)))
        raise ValueError(f'{case.name}: counter/timeline mismatch\n{diff[:1600]}')
    print(f'{case.name}: {cycles} cycles, {meta["config_count"]} checked, DDR OK', flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('binary', type=Path)
    parser.add_argument('fixtures', type=Path)
    parser.add_argument('--out', type=Path)
    parser.add_argument('--stages', type=int, choices=(1, 2, 3), default=1)
    parser.add_argument('--sc',action='store_true',help='Prepare SC fixtures from the FP16 compiler output')
    parser.add_argument('--max-cycles', type=int, default=3000000)
    args = parser.parse_args()
    if args.sc and not args.out:
        parser.error('--sc requires --out to retain SC fixtures')
    cases = sorted(p.parent for p in args.fixtures.glob('*/program.json'))
    if not cases:
        raise ValueError('Expected SC fixtures generated by mesh_dot4.py --out')
    with tempfile.TemporaryDirectory() as tmp:
        for case in cases:
            simulate(args.binary, case, (args.out or Path(tmp))/case.name, args.stages, args.sc, args.max_cycles)


if __name__ == '__main__':
    main()
