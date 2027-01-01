"""Joint Conv scheduling for HWC row buffers and the tiled GEMM array.

Only candidates() determines which bank and loop configurations are legal.
Timing estimates rank them without changing the 64-byte command format.
"""
from __future__ import print_function


MULTI_K_A_REUSE = 1 << 5
B_STATIONARY = 1 << 6
FLOW_MASK = MULTI_K_A_REUSE | B_STATIONARY


def geometry(d):
    g, kernel, spatial = d['words10_12']
    h, w = g & 65535, g >> 16
    ci, kh = kernel & 65535, kernel >> 16 & 255
    sh, top = spatial & 255, spatial >> 16 & 255
    oh = (h+sh-1)//sh if d['flags'] & 16 else (h+2*top-kh)//sh+1
    return h, w*ci, kh, sh, top, oh


def ranges(d, tile):
    h, pitch, kh, sh, top, oh = geometry(d)
    for y in range(0, oh, tile):
        first = max(0, min(h, y*sh-top))
        end = max(0, min(h, (min(y+tile, oh)-1)*sh-top+kh))
        if tile >= oh:
            first, end = 0, h
        yield ((d['a']+pitch*first) & ~7, (d['a']+pitch*end+7) & ~7)


def burst_count(start, end, limit):
    """INCR64 aligned span, split on the RTL burst limit and 4 KiB."""
    count = 0
    while start < end:
        length = min(4096-start%4096, end-start)
        count += (length+limit-1)//limit
        start += length
    return count


def candidates(d, cfg):
    banks = cfg.get('conv_buf_banks', 16)
    size = cfg.get('conv_buf_bank_bytes', 4096)
    limit = 8*cfg.get('conv_max_request_beats', 64)
    if not (2 <= banks <= 16 and size >= 16 and not size & (size-1)
            and 8 <= limit <= 2048):
        return
    if d['opcode'] != 2 or d['b'] % 8 or cfg.get('pe_cols', 4) != 4:
        return
    h, pitch, kh, sh, top, oh = geometry(d)
    stride, n = (d['k']+7) & ~7, d['n']
    if oh <= 0 or not pitch or oh > 65535 or n > 65535:
        return
    full_lo, full_hi = next(ranges(d, oh))
    if full_lo < d['b']+stride*n and d['b'] < full_hi:
        return
    for db in range(1, min(16, banks)):
        cap = db*size
        group = (banks-db)*size//stride
        group = n if group >= n else group//4*4
        if not group:
            continue
        tile = oh if full_hi-full_lo <= cap else min(oh-1, (cap//pitch-kh)//sh+1)
        while tile > 0:
            windows = list(ranges(d, tile))
            if all(hi-lo <= cap for lo, hi in windows):
                break
            tile -= 1
        if tile <= 0:
            continue
        nh, ng = len(windows), (n+group-1)//group
        mode = 1 + 2*(nh > 1) + (ng > 1)
        if d['flags'] & 128 and mode != 1:
            continue  # fused pooling needs the entire raster
        once = a_ar = 0
        last = 0
        for lo, hi in windows:
            once += max(0, hi-max(last, lo))
            a_ar += burst_count(max(last, lo), hi, limit)
            last = hi

        def weight_ar(channels):
            return sum(burst_count(d['b']+i*stride,
                                   d['b']+min(i+channels,n)*stride, limit)
                       for i in range(0, n, channels))

        for outer in ([False, True] if mode == 4 else [mode == 2]):
            # LOAD_A retains the entire input across OC groups for a single window.
            passes = ng if outer and nh > 1 else 1
            a = once*passes
            b = stride*n*(1 if outer or ng == 1 else nh)
            choice = dict(mode=mode, data_banks=db, weight_banks=banks-db,
                          buf_rows=cap//pitch, output_tile_h=tile, oc_tile=group,
                          overlap_h=max(0, kh-sh), weight_outer=outer, nh=nh, ng=ng,
                          a_bytes=a, b_bytes=b, total=a+b, prefetch=False,
                          a_ar=a_ar*passes,
                          b_ar=weight_ar(group)*(1 if outer or ng == 1 else nh))
            yield choice
            if outer and ng > 1:
                double = ((banks-db)//2*size//stride)//4*4
                if double:
                    groups = (n+double-1)//double
                    reads = once*groups if nh > 1 else once
                    yield dict(choice, oc_tile=double, ng=groups, a_bytes=reads,
                               total=reads+b, prefetch=True,
                               a_ar=a_ar*(groups if nh > 1 else 1), b_ar=weight_ar(double))


def _ceil(x, y):
    return (x+y-1)//y


def _valid_taps(size, outputs, kernel, step, pad):
    """Count input hits across one axis without materializing a feature map."""
    return sum(max(0, min(outputs, _ceil(size+pad-i, step)) -
                   max(0, _ceil(pad-i, step))) for i in range(kernel))


def _patch(d, cfg):
    """Traffic for one unreplicated sweep of the logical activation patch."""
    h, _, kh, sh, pt, oh = geometry(d)
    g, kernel, spatial = d['words10_12']
    w, ci, kw = g >> 16, kernel & 65535, kernel >> 24
    sw, pl = spatial >> 8 & 255, spatial >> 24
    ow = d['m']//oh
    hits = _valid_taps(h, oh, kh, sh, pt)*_valid_taps(w, ow, kw, sw, pl)
    # conv_patch_reader splits each kernel row at K tile boundaries. Use
    # the fraction of valid taps to approximate clipping at image edges.
    row = ci*kw
    tile = cfg.get('k_tile_size', 256)
    limit = cfg.get('conv_max_request_beats', 64)*8
    segments = sum(max(_ceil((i*row)%tile+row, tile), _ceil(row, limit))
                   for i in range(kh))
    requests = _ceil(hits*segments, kh*kw)
    return ow, hits*ci, requests


def _estimate(d, cfg, c, flags, patch, compare_multi_k=False):
    """Estimate steady state plus exposed DMA and subcommand overhead.

    M tiles restart on every height slice. N tiles restart their A reuse
    block on every OC group. Count the ragged last slice/group separately.
    """
    rows, cols = cfg.get('pe_rows', 4), cfg.get('pe_cols', 4)
    k_tile = cfg.get('k_tile_size', 256)
    k, n, m = d['k'], d['n'], d['m']
    kt = _ceil(k, k_tile)
    p4 = cfg.get('flexcross_p4', False)
    ow, valid_bytes, a_requests = patch
    nh, ng = c.get('nh', 1), c.get('ng', 1)
    height_m = c.get('output_tile_h', 0)*ow
    group = c.get('oc_tile', n)
    mt = (nh-1)*_ceil(height_m, rows) + _ceil(m-(nh-1)*height_m, rows)
    nt = _ceil(n, cols)
    latency = cfg.get('conv_ddr_read_latency', 20)
    wait = 0 if c['mode'] else latency

    # A valid segment costs a request, assembly and 64-bit data beats.
    # Keep the conservative byte cost for schedule reproducibility. The RTL
    # can now pack 1..8 pad bytes, depending on the run and tile boundaries.
    a_beats = max(_ceil(valid_bytes, 8), a_requests)
    padding = mt*rows*k - valid_bytes
    pad_cycles = _ceil(padding, 8) if compare_multi_k or p4 else padding
    a_load = a_beats + pad_cycles + (4+wait)*a_requests + 8*mt*kt
    # A full single-K B tile is contiguous. A partial K slice is strided.
    b_beats = n*_ceil(k, 8)
    b_requests = nt if kt == 1 else n*kt
    b_load = b_beats + (2+wait)*b_requests + 6*nt*kt

    outputs = mt*nt
    if flags & B_STATIONARY:
        a_passes, b_passes = nt, nh
        if kt > 1:
            # Refill B at each M group, restarting groups at every height
            # slice. The final slice can have a different number of groups.
            block = rows*cfg.get('a_reuse_block_size', 4)
            b_passes = (nh-1)*_ceil(height_m, block) + _ceil(m-(nh-1)*height_m, block)
    elif kt == 1:
        a_passes, b_passes = ng, mt
    else:
        reuse = cfg.get('a_reuse_block_size', 4) if flags & MULTI_K_A_REUSE else 1
        block = cols*reuse
        a_passes = (ng-1)*_ceil(group, block) + _ceil(n-(ng-1)*group, block)
        b_passes = mt
    a_time, b_time = a_load*a_passes, b_load*b_passes

    # Include wavefront, control and writeback. Multi-K PSUM costs 5
    # cycles for the first block and 13 for each subsequent block at 4x4.
    wave = rows+cols+1
    # DOT4 reduces four adjacent INT8 K products in a single array step.
    # The 256-byte split is aligned, so only the final step may have a tail.
    k_steps = _ceil(k, cfg.get('sc_dot_lanes', 1))
    compute = outputs*(k_steps + (wave+3)*kt)
    if p4:
        # Model one control cycle per adjacent pair as hidden. A new CBUF
        # subcommand needs its own first launch. A memory-bound schedule
        # need not improve, since the load cost is still a separate bound.
        handoffs = max(0, outputs*kt - nh*ng)
        compute -= handoffs
    if kt > 1 and (a_passes < nt or b_passes < mt):
        compute += outputs*((2*rows+5)*kt - 2*rows)
        compute += (5*m + 2*mt)*(nt-a_passes)
    else:
        compute += outputs*(2*rows+6)
    # A resident tile is released only after its last consumer. The other
    # operand can stream via double buffering during the array computation.
    if flags & B_STATIONARY or a_passes < nt:
        if flags & B_STATIONARY:
            resident, stream, passes, tiles = b_time, a_time, b_passes, mt
            banks = cfg.get('b_buffer_count', 2)
        else:
            resident, stream, passes, tiles = a_time, b_time, a_passes, nt
            banks = cfg.get('a_buffer_count', 2)
        # A second bank hides a refill during the previous group's last
        # consumer, only to the extent that the streaming side leaves time.
        if p4 and banks > 1:
            # Both stationary orders can prefetch into the spare bank,
            # including B for single K. Do not hide the first fill of a
            # subcommand, or more time than the streaming operand leaves.
            loads = (outputs//tiles)*passes*kt
            refills = max(0, loads - nh*ng)
            available = max(0, compute-stream)*refills//(outputs*kt)
            resident -= min(available, resident*refills//loads)
        elif compare_multi_k and banks > 1:
            resident = max(0, resident-max(0, compute-stream)*passes//tiles)
        body = max(compute, stream) + resident
    else:
        # Without A reuse the operand readers can work concurrently. If a
        # pixel contains whole K tiles, a padded lane is all zeros. Its
        # local generation can hide one B lane's worth of SRAM data beats.
        overlap = 0
        ci = d['words10_12'][1] & 65535
        if c['mode'] and kt > 1 and n % cols == 0 and ci % k_tile == 0:
            overlap = min(b_time, (padding//8)*a_passes)
        body = max(compute, a_time+b_time-overlap)

    fill = 0
    if c['mode']:
        read_bytes = c['total']
        fill = c['a_bytes']//8 + (latency+1)*c['a_ar']
        weights = c['b_bytes']//8 + (latency+1)*c['b_ar']
        if c['prefetch']:
            # Only the first group is compulsory. A short first subcommand
            # of each group cannot hide an arbitrarily long next DMA.
            first = _ceil(weights*group, n)
            weights = first + max(0, weights-first - (ng-1)*(body//(nh*ng)))
        fill += weights
    else:
        read_bytes = 8*(a_beats*a_passes + b_beats*b_passes)
    # Launch, first operand and final drain at each engine boundary.
    restart = nh*ng*(36 + cols*_ceil(min(k, k_tile), 8) + wait)
    estimate = dict(c, dataflow_flags=flags, estimated_cycles=body+fill+restart,
                    estimated_read_bytes=read_bytes)
    if p4:
        estimate['tile_handoffs'] = handoffs
    return estimate


def plan(d, cfg, preference='auto'):
    """Joint SRAM partition, loop order and legal array dataflow search."""
    policy = cfg.get('conv_buf_policy', 'cycles')
    if policy not in ('cycles', 'balanced', 'traffic') or preference not in ('auto', 'a', 'b'):
        raise ValueError('Invalid convolution scheduling policy or dataflow')
    slack = cfg.get('conv_buf_cycle_slack_pct', 7)
    latency = cfg.get('conv_ddr_read_latency', 20)
    if (not isinstance(slack, (float, int)) or not 0 <= slack <= 100 or
            not isinstance(latency, int) or latency < 0):
        raise ValueError('Invalid convolution cycle slack or DDR latency')
    if d['opcode'] != 2:
        return dict(mode=0)
    multi_k = d['k'] > cfg.get('k_tile_size', 256)
    can_reuse_b = (d['m'] > cfg.get('pe_rows', 4) and
                   cfg.get('a_reuse_block_size', 4) > 1)
    if d['flags'] & 128:
        flows = [d['flags'] & FLOW_MASK]
    elif multi_k:
        # Preserve the original partition search for automatic scheduling.
        # Compare grouped dataflows within that partition below.
        a_flag = MULTI_K_A_REUSE if d['n'] > cfg.get('pe_cols', 4) else 0
        if preference == 'auto' and not d['flags'] & FLOW_MASK:
            a_flag = 0  # Preserve the caller's output-stationary candidate.
        flows = [B_STATIONARY if can_reuse_b and preference == 'b' else a_flag]
    elif d['m'] <= cfg.get('pe_rows', 4) or preference == 'a':
        flows = [0]
    elif preference == 'b':
        flows = [B_STATIONARY]
    else:
        flows = [0, B_STATIONARY]
    options = list(candidates(d, cfg))
    # The router still schedules A/B residency for a direct DDR read
    # when no CBUF split fits. Balanced and traffic policies keep their
    # original fallback and never rank an empty list of buffered plans.
    rank_ddr_only = cfg.get('flexcross_p4', False) and policy == 'cycles'
    if (not options and not rank_ddr_only) or policy == 'traffic':
        # These paths don't rank array flows. Honor an explicit preference
        # even when re-planning a descriptor compiled with the other flow.
        best = dict(mode=0)
        if options:
            best = min(options, key=lambda x: (
                x['total'], x['mode'] != 1, not x['prefetch'], x['nh']*x['ng'],
                x['ng'], x['a_ar']+x['b_ar'], -x['output_tile_h']))
        if preference != 'auto' and not d['flags'] & 128:
            best['dataflow_flags'] = flows[0]
        return best

    patch = _patch(d, cfg)
    choices = [_estimate(d, cfg, c, flags, patch)
               for c in options + [dict(mode=0)] for flags in flows]
    if policy == 'balanced':
        # Preserve the minimum physical A+B load volume, with cycles as
        # tie-breaker. Direct DDR traffic is approximate, so omit it here.
        near = [x for x in choices if x['mode']]
    else:
        # Don't trade substantial bandwidth for marginal predicted speed.
        fastest = min(x['estimated_cycles'] for x in choices)
        near = [x for x in choices if 100*x['estimated_cycles'] <= (100+slack)*fastest]
    best = min(near, key=lambda x: (x['estimated_read_bytes'], x['estimated_cycles'],
                                    x.get('nh', 1)*x.get('ng', 1), x['mode'],
                                    -x.get('output_tile_h', 0)))
    if multi_k and can_reuse_b and preference == 'auto' and not d['flags'] & 128:
        # Compare the same height/OC split with double-buffered prefetch
        # and parallel padding on both sides. Require 4% headroom for
        # arbitration and unmodeled PSUM/writeback stalls.
        a = _estimate(d, cfg, best, a_flag, patch, compare_multi_k=True)
        b = _estimate(d, cfg, best, B_STATIONARY, patch, compare_multi_k=True)
        if 100*b['estimated_cycles'] < 96*a['estimated_cycles']:
            best = _estimate(d, cfg, best, B_STATIONARY, patch)
        # Keep the partition score separate from the residency comparison.
        best.update(grouped_a_cycles=a['estimated_cycles'],
                    grouped_b_cycles=b['estimated_cycles'])
    return best


def configure(d, choice):
    d.pop('conv_buf', None)
    if 'dataflow_flags' in choice:
        d['flags'] = (d['flags'] & ~FLOW_MASK) | choice['dataflow_flags']
    if choice['mode']:
        d['conv_buf'] = {key: choice[key] for key in
                         ('mode', 'data_banks', 'weight_outer', 'output_tile_h', 'oc_tile')}


def fields(d):
    c = d['conv_buf']
    if (d['opcode'] != 2 or not 1 <= c['mode'] <= 4 or
            not 1 <= c['data_banks'] <= 15 or not 1 <= c['output_tile_h'] <= 65535 or
            not 1 <= c['oc_tile'] <= 65535 or c['weight_outer'] not in (0, 1)):
        raise ValueError('Invalid conv_buf encoding')
    flags = 0xa50000 | c['data_banks'] << 12 | int(c['weight_outer']) << 11 | c['mode'] << 8
    word = d.get('pool_config', 0) if d['flags'] & 128 else c['output_tile_h'] | c['oc_tile'] << 16
    return flags, word


def parse(d, flags, word):
    mode = flags >> 8 & 7
    if d['opcode'] != 2 or flags >> 16 != 0xa5 or not 1 <= mode <= 4:
        raise ValueError('Invalid conv_buf signature or mode')
    d['flags'] &= 255
    if flags & 128:
        if mode != 1:
            raise ValueError('Split fused Conv is unsupported')
        tile, group = geometry(d)[-1], d['n']
    else:
        tile, group = word & 65535, word >> 16
        # RTL derives each fully resident dimension from the original shape.
        if mode in (1, 2):
            tile = geometry(d)[-1]
        if mode in (1, 3):
            group = d['n']
        d.pop('pool_config', None)
    d['conv_buf'] = dict(mode=mode, data_banks=flags >> 12 & 15,
                         weight_outer=bool(flags & 2048), output_tile_h=tile, oc_tile=group)
    if not tile or not group or not d['conv_buf']['data_banks']:
        raise ValueError('Empty conv_buf partition')
