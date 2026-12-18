"""Summarize matched C++ RTL simulations. DDR traffic excludes writes."""
import argparse
import csv
import json
from pathlib import Path


def records(log, prefix):
    for line in log.splitlines():
        if line.startswith(prefix + ','):
            yield {k: int(v) for k, v in (pair.split('=') for pair in line.split(',')[1:])}


def resnet50_useful_pe_pct(cycles):
    # Fixed, hash-checked MLPerf graph. Conv + FC, excluding padding.
    return round(100 * 3948253952 / (16 * cycles), 4)


def measure(path):
    log = (path/'log').read_text()
    plans = json.loads((path/'plan.json').read_text())
    if ('PERF_COUNTER_CHECK,PASS' not in log or 'DDR SNAPSHOT FINISHED' not in log
            or log.count('LAYER_CHECK PASS') != len(plans)):
        raise ValueError('Incomplete run: '+str(path))
    total, = records(log, 'PERF_TOTAL')
    conv = list(records(log, 'CONV_BUF'))
    layers = list(records(log, 'PERF_LAYER'))
    if len(conv) != sum(layer['opcode']==2 for layer in layers):
        raise ValueError('Missing Conv metrics')
    for cfg, counters in zip([p for p,l in zip(plans,layers) if l['opcode']==2], conv):
        if cfg['mode'] and any(cfg[k] != counters[k] for k in ('a_bytes','b_bytes')):
            raise ValueError('DMA volume differs from plan')
        if counters['a_bytes'] + counters['b_bytes'] != 8*(counters['a_beats']+counters['b_beats']):
            raise ValueError('AXI byte count mismatch')
    row = {'name':path.name, 'cycles':total['cycles'], 'read_bytes':8*total['read_beats'],
           'write_beats':total['write_beats']}
    if len(plans) == 1:
        for k in ('mode','data_banks','weight_banks','buf_rows','oc_tile','output_tile_h','prefetch'):
            row[k] = plans[0].get(k,0)
    for k in conv[0]:
        row[k] = sum(c[k] for c in conv)
    row['operand_bytes'] = row['a_bytes']+row['b_bytes']
    # Only Conv MACs are tapped here. Use the network SV report for GEMM+Conv.
    row['conv_pe_pct'] = round(100*row['mac']/(16*row['cycles']),4)
    if path.name.startswith('resnet50-'):
        if len(layers) != 72 or len(conv) != 53:
            raise ValueError('Expected the complete ResNet-50 workload')
        row['useful_pe_pct'] = resnet50_useful_pe_pct(row['cycles'])
        print(path.name, 'whole-network useful PE %', row['useful_pe_pct'])
    return row


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('root', type=Path)
    parser.add_argument('cases', nargs='+')
    parser.add_argument('--baseline', default='off', choices=['off', 'traffic', 'balanced', 'on', 'cycles'],
                        help='Reference schedule for speedup and read savings')
    args = parser.parse_args()
    rows = []
    for case in args.cases:
        name,*variants = case.split(':')
        ref = measure(args.root/(name+'-'+args.baseline))
        rows.append(ref)
        for variant in variants or ['on']:
            row = measure(args.root/(name+'-'+variant))
            row['speedup'] = round(ref['cycles']/row['cycles'],5)
            row['read_saving_pct'] = round(100*(1-row['read_bytes']/ref['read_bytes']),4)
            row['operand_saving_pct'] = round(100*(1-row['operand_bytes']/ref['operand_bytes']),4)
            rows.append(row)
            print(row['name'],row['cycles'],row['speedup'],row['read_saving_pct'])
    with (args.root/'performance.csv').open('w', newline='') as out:
        writer = csv.DictWriter(out, fieldnames=list(dict.fromkeys(k for row in rows for k in row)))
        writer.writeheader()
        writer.writerows(rows)


if __name__ == '__main__':
    main()
