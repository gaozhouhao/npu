"""Run a SystemC NPU against the upstream RTL devices, optionally check a trace."""
import argparse
import json
from itertools import zip_longest
from pathlib import Path
import subprocess
import sys
import tempfile
import time

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from run import FLOWS, POLICIES, ROOT, V22_PROFILE
from workloads import commands, config, defaults, schedule, target, transaction

BITS = {
    'events': 'issue layer_done buf_launch engine_done scheduler_start scheduler_done '
              'launch core_done matrix_done retired accept_a accept_b done_a done_b psum_rd psum_wr',
    'stream': 'rd_req rd_accept rd_data wr_req wr_accept wr_valid wr_data wr_rsp',
    'axi': 'arvalid arready rvalid rready rlast awvalid awready wvalid wready wlast bvalid bready',
    'status': 'busy done',
}


def compare(expected, actual):
    with expected.open('rb') as ref, actual.open('rb') as model:
        fields = next(ref, b'').decode().split()
        if not fields or fields != next(model, b'').decode().split():
            raise ValueError('Trace headers do not match')
        cycle = -1
        for cycle, (a, b) in enumerate(zip_longest(ref, model)):
            if a == b:
                continue
            if not a or not b:
                raise ValueError(f'Cycle {cycle} — traces differ in length')
            changes = []
            for name, x, y in zip(fields, map(int, a.split()), map(int, b.split()), strict=True):
                if x == y:
                    continue
                if name in BITS:
                    for bit, signal in enumerate(BITS[name].split()):
                        if (x ^ y) & (1 << bit):
                            changes.append(f'{signal}={x >> bit & 1}/{y >> bit & 1}')
                else:
                    changes.append(f'{name}={x}/{y}')
            raise ValueError(f'First mismatch at cycle {cycle} (RTL/SystemC) ' + ', '.join(changes))
        if cycle < 0:
            raise ValueError('Empty trace')
    print(f'MATCH {cycle+1} samples including start and done, {len(fields)-1} timing fields')


def prepare(package, out, limit, layer=None, policy='keep', flow='keep'):
    meta = json.loads((package/'manifest.json').read_text())
    base = meta.get('descriptor_base', meta.get('descriptor_addr'))
    path = package/'descriptors.bin'
    layers = commands(path)
    image = bytearray((package/'ddr.bin').read_bytes())
    if not isinstance(base, int) or base < 0 or base % 4 or len(layers) != meta['descriptor_count']:
        raise ValueError('Invalid descriptor address or count')
    if not image or len(image) > 2**28 or image[base:base+64*len(layers)] != path.read_bytes():
        raise ValueError('Expected a matching DDR image within the 28-bit LiteDRAM address space')
    if layer is not None:
        if not 0 <= layer < len(layers):
            raise ValueError('Invalid layer index')
        layers = [layers[layer]]
        base += 64*layer
    p = defaults()
    if p != V22_PROFILE:
        raise ValueError('Cycle model requires the V22 hardware defaults')
    cfg = config(dict(p, policy=policy))
    header = [base, len(layers), limit, *(p[key] for key in
              ('rows', 'cols', 'k_tile', 'a_buffers', 'b_buffers', 'group', 'outstanding'))]
    lines = [' '.join(map(str, header))]
    for i, source in enumerate(layers):
        d = schedule(source, cfg, flow)
        lines.append(transaction(d, cfg))
        if policy != 'keep' or flow != 'keep':
            image[base+64*i:base+64*(i+1)] = target.encode(d)
    image.extend(bytes(-len(image) % 8))
    out.mkdir(parents=True, exist_ok=True)
    (out/'program.txt').write_text('\n'.join(lines)+'\n')
    (out/'input.bin').write_bytes(image)


def simulate(bindir, out, mode, trace):
    start = time.monotonic()
    print(f'[{mode}]', flush=True)
    subprocess.run([bindir/mode, out/'program.txt', out/'input.bin', out/mode,
                    'trace' if trace else 'run'], check=True)
    print(f'{time.monotonic()-start:.3f} s including preload', flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--bindir', type=Path, default=ROOT/'build/sc-cycle')
    parser.add_argument('--package', type=Path, help='Compiled graph directory (default K288 smoke)')
    parser.add_argument('--out', type=Path)
    parser.add_argument('--limit', type=int, default=500_000_000)
    parser.add_argument('--layer', type=int, help='Only run this zero-based descriptor')
    parser.add_argument('--policy', choices=POLICIES, default='keep')
    parser.add_argument('--flow', choices=FLOWS, default='keep')
    parser.add_argument('--trace', action='store_true', help='Write one text line per clock')
    group = parser.add_mutually_exclusive_group()
    group.add_argument('--diff', action='store_true', help='Generate an offline RTL trace and compare')
    group.add_argument('--golden', type=Path, help='Compare with an existing RTL trace')
    args = parser.parse_args()
    out = args.out or args.bindir/('diff' if args.diff else 'run')
    if not 0 < args.limit < 2**63:
        parser.error('Expected a positive cycle limit below 2^63')
    try:
        with tempfile.TemporaryDirectory() as tmp:
            pkg = args.package
            if pkg is None:
                pkg = Path(tmp)/'smoke'
                subprocess.run([sys.executable, ROOT/'scripts/model/prepare_serial_baseline_smoke.py',
                                '--package', pkg, '--out', Path(tmp)/'expected'],
                               stdout=subprocess.DEVNULL, check=True)
            prepare(pkg, out, args.limit, args.layer, args.policy, args.flow)
        golden = args.golden
        if args.diff:
            simulate(args.bindir, out, 'reference', True)
            golden = out/'reference.trace'
        if golden and golden.resolve() == (out/'hybrid.trace').resolve():
            raise ValueError('Golden and hybrid trace paths must be distinct')
        simulate(args.bindir, out, 'hybrid', bool(golden or args.trace))
        if golden:
            compare(golden, out/'hybrid.trace')
        print(out/'hybrid.csv')
    except (KeyError, OSError, ValueError, subprocess.CalledProcessError) as exc:
        parser.exit(1, f'{exc}\n')


if __name__ == '__main__':
    main()
