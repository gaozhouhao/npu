#!/usr/bin/env python
"""Plan ONNX, compile calibrated INT8, or explicitly benchmark integer execution."""
from __future__ import print_function

import argparse
import json
import os
import sys

from target import hardware_defaults
from graph_compiler import (binary, product, plan_graph, compile_graph,
                            quantization_template, benchmark_quantization, write_package)
from onnx_frontend import load_graph


def benchmark_input(shape, seed=1):
    """Reproducible nonzero INT8 bytes; no NumPy or image data required."""
    state = seed & 0xffffffff
    values = bytearray()
    for unused in range(product(shape)):
        state = (1664525*state+1013904223) & 0xffffffff
        values.append((state >> 24) or 1)
    return binary(values)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('action', choices=['prepare', 'compile'])
    parser.add_argument('--model', required=True)
    parser.add_argument('--output-tensor', help='Optional ONNX logits boundary')
    parser.add_argument('--out', required=True)
    parser.add_argument('--quantization', help='Calibrated activation profile JSON')
    parser.add_argument('--input-bin', help='Signed INT8 input, tightly packed HWC')
    parser.add_argument('--benchmark-only', action='store_true',
                        help='Use uncalibrated fixed scales for integer performance; accuracy not measured')
    parser.add_argument('--benchmark-scale', type=float, default=0.0625,
                        help='Fixed activation scale for an automatically generated benchmark profile')
    parser.add_argument('--input-seed', type=int, default=1,
                        help='Seed for synthetic benchmark input when --input-bin is absent')
    parser.add_argument('--config', help='Target configuration (defaults read from RTL)')
    parser.add_argument('--ddr-capacity', type=int, default=64*1024*1024)
    parser.add_argument('--dataflow', choices=['a', 'b', 'auto'], default='auto')
    parser.add_argument('--conv-buf', action='store_true', help='Plan per-layer Conv SRAM residency')
    parser.add_argument('--flexcross', action='store_true',
                        help='Plan AXI64 FlexCross Conv residency and emit logical task headers')
    parser.add_argument('--program', action='store_true',
                        help='Also emit an AXI64 FlexCross instruction program (Python 3)')
    parser.add_argument('--program-sc-pe4', action='store_true',
                        help='Target SystemC-only packed MATRIX, TRANS and DOT4 GEMV modes')
    parser.add_argument('--program-fc-engine', choices=['auto', 'dot4', 'dot8', 'gemm'], default='auto',
                        help='Eligible FCs only. Auto selects DOT4 with --program-sc-pe4, DOT8 otherwise')
    parser.add_argument('--program-force-trans', action='store_true',
                        help='Stage both operands and repack dynamic A with --program-sc-pe4')
    parser.add_argument('--program-queued', action='store_true',
                        help='Enable SystemC engine queues with --program-sc-pe4')
    parser.add_argument('--program-events', action='store_true',
                        help='Generate event dependencies with --program-queued')
    parser.add_argument('--program-nd-moves', action='store_true',
                        help='Sample stride-2 1x1 inputs with SC event LOAD or TRANS')
    parser.add_argument('--program-event-tiles', type=int, default=2,
                        help='Final MATRIX / ADD stripes in event mode (1 disables)')
    parser.add_argument('--program-l1m-buffering', choices=['auto', 'single', 'double'], default='auto',
                        help='Plan packed A windows for tiled TRANS in event mode')
    parser.add_argument('--program-gemm-prefetch', choices=['auto', 'legacy', '1', '2', '3', '4'],
                        default='auto', help='Resident prefetch distance in tile launches')
    parser.add_argument('--program-gemm-group', type=int, choices=range(1, 5), default=4)
    parser.add_argument('--program-input-layout', choices=['hwc', 'tiles4x4'],
                        help='DDR input layout for --program only (default: hwc)')
    parser.add_argument('--conv-buf-policy', choices=['cycles', 'balanced', 'traffic'],
                        help='Conv scheduling objective with --conv-buf (default: cycles)')
    args = parser.parse_args()
    if args.action != 'compile' and args.benchmark_only:
        parser.error('--benchmark-only applies to compile')
    if args.program and (args.action != 'compile' or sys.version_info < (3, 7)):
        parser.error('--program requires compile with Python 3.7 or newer')
    if args.program_input_layout and not args.program:
        parser.error('--program-input-layout requires --program')
    if args.program_fc_engine != 'auto' and not args.program:
        parser.error('--program-fc-engine requires --program')
    if args.program_fc_engine == 'dot4' and not args.program_sc_pe4:
        parser.error('DOT4 requires --program-sc-pe4')
    if args.program_sc_pe4 and (not args.program or args.program_input_layout == 'tiles4x4'):
        parser.error('--program-sc-pe4 requires --program with HWC source data')
    if args.program_force_trans and not args.program_sc_pe4:
        parser.error('--program-force-trans requires --program-sc-pe4')
    if args.program_queued and not args.program_sc_pe4:
        parser.error('--program-queued requires --program-sc-pe4')
    if args.program_events and not args.program_queued:
        parser.error('--program-events requires --program-queued')
    if args.program_nd_moves and not args.program_events:
        parser.error('--program-nd-moves requires --program-events')
    if args.program_event_tiles != 2 and not args.program_events:
        parser.error('--program-event-tiles requires --program-events')
    if args.program_l1m_buffering != 'auto' and not args.program_events:
        parser.error('--program-l1m-buffering requires --program-events')
    if (args.program_gemm_prefetch != 'auto' or args.program_gemm_group != 4) and not args.program_events:
        parser.error('GEMM loop controls require --program-events')
    if not 1 <= args.program_event_tiles <= 65535:
        parser.error('--program-event-tiles must be in 1..65535')
    cfg = hardware_defaults()
    cfg.update(ddr_capacity_bytes=args.ddr_capacity, ddr_base=0,
               activation_layout='HWC', alignment_bytes=8)
    if args.config:
        with open(args.config) as handle:
            supplied = json.load(handle)
        for key, value in hardware_defaults().items():
            if key in supplied and supplied[key] != value:
                parser.error('Target '+key+' must match the RTL defaults')
        cfg.update(supplied)
    if args.flexcross:
        cfg['flexcross_p4'] = True
    if args.conv_buf or args.flexcross:
        cfg['conv_buf_enable'] = True
    if args.conv_buf_policy:
        if not cfg.get('conv_buf_enable'):
            parser.error('--conv-buf-policy requires --conv-buf or conv_buf_enable')
        cfg['conv_buf_policy'] = args.conv_buf_policy
    graph = load_graph(args.model, output=args.output_tensor)
    if args.action == 'prepare':
        plan = plan_graph(graph, cfg, args.dataflow)
        write_package(args.out, plan)
        with open(os.path.join(args.out, 'quantization.template.json'), 'w') as handle:
            json.dump(quantization_template(graph), handle, indent=2, sort_keys=True)
            handle.write('\n')
        print('PREPARED %d commands; DDR %d bytes; calibration required' %
              (plan['descriptor_count'], plan['image_bytes']))
    else:
        if not args.quantization and not args.benchmark_only:
            parser.error('compile requires --quantization from real calibration')
        if args.quantization:
            with open(args.quantization) as handle:
                profile = json.load(handle)
        else:
            profile = benchmark_quantization(graph, args.benchmark_scale)
        input_data = None
        if args.input_bin:
            with open(args.input_bin, 'rb') as handle:
                input_data = handle.read()
        elif args.benchmark_only:
            input_data = benchmark_input(graph['input']['shape'], args.input_seed)
        plan, image, descriptors = compile_graph(graph, cfg, profile, input_data, args.dataflow,
                                                 benchmark_only=args.benchmark_only)
        if args.benchmark_only:
            plan['benchmark_input'] = (dict(source='file', path=os.path.abspath(args.input_bin))
                                       if args.input_bin else
                                       dict(source='synthetic', generator='lcg32-high8-nonzero',
                                            seed=args.input_seed))
        write_package(args.out, plan, image, descriptors)
        if args.program:
            from program import write_program
            write_program(args.out, plan, image, descriptors, args.program_input_layout or 'hwc',
                          sc_pe4=args.program_sc_pe4, force_trans=args.program_force_trans,
                          queued=args.program_queued, events=args.program_events,
                          event_tiles=args.program_event_tiles, fc_engine=args.program_fc_engine,
                          l1m_buffering=args.program_l1m_buffering,
                          gemm_prefetch=args.program_gemm_prefetch, gemm_group=args.program_gemm_group,
                          nd_moves=args.program_nd_moves)
        if args.benchmark_only:
            with open(os.path.join(args.out, 'quantization.benchmark.json'), 'w') as handle:
                json.dump(profile, handle, indent=2, sort_keys=True)
                handle.write('\n')
            with open(os.path.join(args.out, 'input.bin'), 'wb') as handle:
                handle.write(input_data)
            print('BENCHMARK COMPILED %d commands; DDR %d bytes; uncalibrated; accuracy not measured' %
                  (plan['descriptor_count'], plan['image_bytes']))
        else:
            print('COMPILED %d commands; DDR %d bytes; accuracy/RTL validation pending' %
                  (plan['descriptor_count'], plan['image_bytes']))


if __name__ == '__main__':
    try:
        main()
    except (ValueError, IOError) as error:
        print('Compile error: '+str(error), file=sys.stderr)
        sys.exit(1)
