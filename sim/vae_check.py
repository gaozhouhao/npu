"""Replay identical Queue 5 programs on RTL and/or SC and compare the whole DDR image."""
import argparse
from pathlib import Path
import re
import struct
import subprocess
import sys

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / 'compiler'))
from test_vae import write_cases, write_hex, vectors, configs
from vae import compile_vae, reference, spans
from target import decode, encode
from program import disassemble, validate_events


def local_case(root):
    """Unaligned input reads and a real P3 -> P4 -> P3 dependency."""
    path = root / 'vae_local'
    path.mkdir(exist_ok=True)
    meta, image, code = compile_vae(vectors(132), [
        dict(op='add', inputs=['a', 'b'], output='sum', params=dict(shift=1)),
        dict(op='dequant', inputs=['sum'], output='half', params=dict(ma=3, shift=6)),
        dict(op='to_i8', inputs=['half'], output='result')])
    tasks = list(configs(meta, image))
    image = bytearray(image)
    for key in ('a', 'b'):
        addr = tasks[0][key]
        image[addr+4:addr+136] = image[addr:addr+132]
        tasks[0][key] += 4
    # Keep the software golden dense in DDR. Hardware uses a tagged local
    # address for these two intermediate results and must leave DDR untouched.
    gold = bytearray(image)
    with (path/'layers').open('w') as checks:
        for i, task in enumerate(tasks):
            out = reference(task, gold)
            gold[task['c']:task['c']+len(out)] = out
            if i < 2:
                addr = (1 << 63) + 4092 + i*256
                task['c'] = addr
            else:
                addr = task['c']
            if i:
                task['a'] = tasks[i-1]['c']
            pos = meta['config_base'] + 64*i
            image[pos:pos+64] = encode(task)
            write_hex(path/f'golden{i}.hex', out)
            print(i, 5, f'{addr:x}', len(out), f'golden{i}.hex', file=checks)
    validate_events(code, bytes(image), meta['target'])
    write_hex(path/'in.hex', image)
    image[addr:addr+len(out)] = out
    (path/'expected.bin').write_bytes(image)
    args = ['+DDR_HEX=in.hex', f'+IMAGE_WORDS={len(image)//4}', f"+DESC_BASE={meta['base']:x}",
            f"+DESC_COUNT={meta['count']}", '+LAYER_COUNT=3', '+CONFIG_COUNT=3',
            f'+LOGITS_BASE={addr:x}', f'+LOGITS_COUNT={len(out)}',
            '+LAYER_CHECKS=layers', '+DDR_DUMP=ddr.hex', '+MAX_CYCLES=300000']
    (path/'args').write_text('\n'.join(args)+'\n')


def replay(exe, kind, path):
    args = (path/'args').read_text().splitlines()
    # The in-order RTL monitor reads one metadata line per operation.
    if kind == 'rtl':
        args = [arg for arg in args if not arg.startswith('+CONFIG_COUNT=')]
    log = path / (kind+'.log')
    result = subprocess.run([exe.resolve(), *args], cwd=path, text=True,
                            stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=150)
    log.write_text(result.stdout)
    if result.returncode or 'PERF_COUNTER_CHECK,PASS' not in result.stdout:
        raise RuntimeError(f'{log}\n{result.stdout[-900:]}')
    words = (path/'ddr.hex').read_text().splitlines()
    actual = b''.join(struct.pack('<I', int(s, 16)) for s in words)
    if actual != (path/'expected.bin').read_bytes():
        raise RuntimeError(f'DDR mismatch in {log}')
    # Count each logical stream separately, including 24-byte parameters.
    # A single packed beat never spans two different operands.
    base = int(next(a.split('=')[1] for a in args if a.startswith('+DESC_BASE=')), 16)
    reads, writes = 0, 0
    for inst in disassemble(actual[base:], sc_pe4=True):
        if inst['op'] == 'ADD':
            pos = inst['src']
            lengths = spans(decode(actual[pos:pos+64]))
            writes += (lengths.pop('c')+31)//32
            reads += sum((size+31)//32 for size in lengths.values())
    if f'VAE_P3,read={reads},write={writes}\n' not in result.stdout:
        raise RuntimeError(f'Expected {reads} P3 loads and {writes} stores in {log}')
    if kind == 'sc' and f'SYSTEMC_CROSSBAR accepted={reads+writes} delivered={reads+writes} ' not in result.stdout:
        raise RuntimeError(f'Unexpected routed transfer count in {log}')
    cycles = re.search(r'MODEL_NPU FINISHED: cycles=(\d+)', result.stdout).group(1)
    print(f'PASS {kind} {path.name}  DDR={len(actual)} B  P3={reads}R+{writes}W  cycles={cycles}', flush=True)


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--sc', type=Path)
    parser.add_argument('--rtl', type=Path)
    parser.add_argument('--out', type=Path, required=True)
    options = parser.parse_args()
    if not (options.sc or options.rtl):
        parser.error('specify --sc and/or --rtl')
    options.out.mkdir(parents=True, exist_ok=True)
    write_cases(options.out)
    local_case(options.out)
    for case in ('vae_tail', 'vae_chain', 'vae_all', 'vae_local', 'vae_events'):
        for name, exe in [('sc', options.sc), ('rtl', options.rtl)]:
            if exe:
                replay(exe, name, options.out/case)
