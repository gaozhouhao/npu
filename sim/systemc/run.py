"""Run one SystemC estimate or a Cartesian design sweep on the same workload."""

import argparse
import csv
from functools import lru_cache
import hashlib
import itertools
import os
from pathlib import Path
import subprocess
import time

from workloads import ROOT, REF, commands, config, defaults, schedule, target, transaction

OPS = ('', 'GEMM', 'Conv', 'MaxPool', 'GlobalAveragePool', 'Add')
POLICIES = ('cycles', 'balanced', 'traffic', 'direct', 'keep')
FLOWS = ('auto', 'a', 'b', 'keep')
V22_DIGEST = '8539bb6e976d21874b883caf542560d43898632aee8d2032d60828899fb30089'
# Keep the comparison fixed even when npu_top.sv defaults change.
V22_PROFILE = dict(rows=4, cols=4, k_tile=256, a_buffers=2, b_buffers=2, group=4,
                   banks=16, bank_bytes=4096, latency=20, bandwidth=8, write_latency=16,
                   outstanding=4)
TIMING = ('rows', 'cols', 'k_tile', 'a_buffers', 'b_buffers', 'group', 'latency',
          'bandwidth', 'write_latency', 'outstanding')


def points(sweeps, custom=False):
    base = dict(defaults(), policy='keep' if custom else 'cycles', flow='keep' if custom else 'auto')
    axes = {}
    for arg in sweeps:
        name, sep, values = arg.partition('=')
        if not sep or name not in base or name in axes:
            raise ValueError('Expected a distinct name=v1,v2,... from '+', '.join(base))
        values = values.split(',')
        options = {'policy': POLICIES, 'flow': FLOWS}.get(name)
        if options:
            if not set(values) <= set(options):
                raise ValueError(name+' choices are '+', '.join(options))
        else:
            values = list(map(int, values))
        axes[name] = list(dict.fromkeys(values))
    for combination in itertools.product(*axes.values()):
        yield dict(base, **dict(zip(axes, combination)))


def compare_v22(layers, summary):
    with (REF / 'resnet50_versions_layers.csv').open() as f:
        reference = list(csv.DictReader(f))
    with (REF / 'resnet50_versions_summary.csv').open() as f:
        total = next(row for row in csv.DictReader(f) if row['version'] == 'v22')
    if len(reference) != len(layers):
        raise ValueError('V22 reference length differs from workload')
    for row, ref in zip(layers, reference):
        if row['index'] != int(ref['index']):
            raise ValueError('V22 layer index mismatch')
        rtl = int(ref['v22_cycles'])
        row.update(v22_cycles=rtl, error_pct=round(100*(row['cycles']/rtl-1), 4),
                   v22_b_loads=int(ref['v22_b_loads']))
    errors = [abs(r['error_pct']) for r in layers]
    rtl = int(total['cycles'])
    summary.update(v22_cycles=rtl, error_pct=round(100*(summary['total_cycles']/rtl-1), 4),
                   layer_mape_pct=round(sum(errors)/len(errors), 4),
                   max_error_pct=max(errors), worst_index=errors.index(max(errors)))


class Workload:
    def __init__(self, source, layer=None):
        if layer is not None and not 0 <= layer < len(source):
            raise ValueError(f'Layer must be in 0..{len(source)-1}')
        self.offset = layer or 0
        self.source = source if layer is None else [source[layer]]
        # Only host-side planning is cached. Every point runs the SystemC kernel.
        self.prepare = lru_cache(maxsize=16)(self._prepare)

    def _prepare(self, mapping, flow):
        cfg = dict(mapping)
        plan, lines = [], []
        for index, item in enumerate(self.source, self.offset):
            try:
                d = schedule(item, cfg, flow)
                lines.append(transaction(d, cfg))
                plan.append(d)
            except ValueError as exc:
                raise ValueError(f'Layer {index}: {exc}') from exc
        digest = hashlib.sha256(b''.join(map(target.encode, plan))).hexdigest()
        return plan, '\n'.join(lines), digest


def simulate(binary, workload, p):
    cfg = config(p)
    plan, body, digest = workload.prepare(tuple(cfg.items()), p['flow'])
    header = ' '.join([*(str(p[k]) for k in TIMING), str(len(plan))])
    start = time.perf_counter()
    proc = subprocess.run([str(binary)], input=header+'\n'+body+'\n', text=True,
                          env=dict(os.environ, SYSTEMC_DISABLE_COPYRIGHT_MESSAGE='1'),
                          capture_output=True)
    if proc.returncode:
        raise ValueError(f'SystemC exited with {proc.returncode}: {proc.stderr or proc.stdout}')
    runtime = time.perf_counter()-start
    layers = [{k: int(v) for k, v in row.items()} for row in csv.DictReader(proc.stdout.splitlines())]
    if len(layers) != len(plan):
        raise ValueError('Incomplete SystemC output')
    summary = {k: sum(row[k] for row in layers) for k in layers[0] if k != 'index'}
    total = summary['cycles'] + summary['fetch_cycles']
    pes = p['rows']*p['cols']
    summary.update(total_cycles=total, total_read_beats=summary['read_beats']+summary['fetch_beats'],
                   pe_pct=round(100*summary['useful_macs']/total/pes, 4),
                   pes=pes, cbuf_bytes=p['banks']*p['bank_bytes'],
                   psum_bytes=pes*4*p['group'],
                   operand_bytes=p['k_tile']*(p['rows']*p['a_buffers']+p['cols']*p['b_buffers']),
                   descriptors_sha256=digest, sim_ms=round(1000*runtime, 3))
    for row, d in zip(layers, plan):
        row['index'] += workload.offset
        c = d.get('conv_buf', {})
        row.update(op=OPS[d['opcode']], m=d['m'], n=d['n'], k=d['k'],
                   flags=d['flags'], mode=c.get('mode', 0), oc_tile=c.get('oc_tile', 0),
                   tile_h=c.get('output_tile_h', 0), data_banks=c.get('data_banks', 0),
                   weight_outer=int(c.get('weight_outer', 0)),
                   pe_pct=round(100*row['useful_macs']/row['cycles']/pes, 4))
    if digest == V22_DIGEST and all(p[k] == v for k, v in V22_PROFILE.items()):
        compare_v22(layers, summary)
    return summary, layers


def save(path, rows):
    fields = dict.fromkeys(k for row in rows for k in row)
    with path.open('w', newline='') as f:
        writer = csv.DictWriter(f, fieldnames=list(fields))
        writer.writeheader()
        writer.writerows(rows)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--binary', type=Path, default=ROOT / 'build/sc-perf/npu_perf')
    parser.add_argument('--commands', type=Path, help='Raw descriptors.bin or commands.bin (default ResNet-50)')
    parser.add_argument('--layer', type=int, help='Run one descriptor by zero-based index')
    parser.add_argument('--out', type=Path, default=ROOT / 'build/sc-perf/single')
    parser.add_argument('--sweep', action='append', default=[], metavar='NAME=V1,V2,...',
                        help='Repeat for a Cartesian product. Knobs: '+', '.join(defaults())+
                             ', policy ('+', '.join(POLICIES)+'), flow ('+', '.join(FLOWS)+')')
    args = parser.parse_args()
    start = time.perf_counter()
    try:
        workload = Workload(commands(args.commands), args.layer)
        summary, layers = [], []
        for point, p in enumerate(points(args.sweep, args.commands is not None)):
            totals, rows = simulate(args.binary, workload, p)
            summary.append(dict(point=point, workload=str(args.commands or 'resnet50'),
                                layer=args.layer, **p, **totals))
            layers.extend(dict(point=point, **row) for row in rows)
        base = summary[0]['total_cycles']
        summary.sort(key=lambda row: row['total_cycles'])
        axes = [item.split('=')[0] for item in args.sweep]
        for row in summary:
            ratio = base/row['total_cycles']
            row['speedup_vs_first'] = round(ratio, 6)
            label = ' '.join(f'{key}={row[key]}' for key in axes)
            print(f"#{row['point']} {label}  {row['total_cycles']:,} cycles  "
                  f"read {row['total_read_beats']*8/2**20:.2f} MiB  "
                  f"PE {row['pe_pct']:.2f}%  {ratio:.3f}x  SystemC {row['sim_ms']:.1f} ms")
            if 'v22_cycles' in row:
                print(f"  V22 {row['v22_cycles']:,} cycles  error {row['error_pct']:+.2f}%  "
                      f"layer MAPE {row['layer_mape_pct']:.2f}%  "
                      f"max {row['max_error_pct']:.2f}% (layer {row['worst_index']})")
        args.out.mkdir(parents=True, exist_ok=True)
        save(args.out/'summary.csv', summary)
        save(args.out/'layers.csv', layers)
        name = f'layer {args.layer}' if args.layer is not None else f'{len(workload.source)} layers'
        print(f'{name} x {len(summary)} points in {time.perf_counter()-start:.3f} s'
              f' including planning. Results in {args.out}')
    except (ValueError, OSError) as exc:
        parser.error(str(exc))


if __name__ == '__main__':
    main()
