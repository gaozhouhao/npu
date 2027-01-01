"""Lower Conv residency plans to transfer and MATRIX instructions.

A layer owns only its scratch gap. Whole tensors and residuals tracked by
program.py are never evicted. Each tile completes the full K reduction.
"""
from itertools import product
from math import gcd

import conv_buf
from target import align


LOCAL = 1 << 63


def wide_flow(d, side, group):
    """Compare valid A/B rows fetched across all tile groups for one K slice."""
    if d['opcode'] not in (1, 2) or d['flags'] & 128:
        return d
    m, n = d['m'], d['n']
    mt, nt = (m+side-1)//side, (n+side-1)//side
    multi = d['k'] > 256
    ma, nb = ((mt+group-1)//group, (nt+group-1)//group) if multi else (1, 1)
    # The resident side reloads once per group. The other side streams
    # through every tile of the outer loop. Count actual rows at both tails.
    cost_a, cost_b = m*nb + n*mt, n*ma + m*nt
    flow = 0
    if mt > 1 and (nt == 1 or cost_b < cost_a):
        flow = conv_buf.B_STATIONARY
    elif multi and nt > 1:
        flow = conv_buf.MULTI_K_A_REUSE
    return dict(d, flags=(d['flags'] & ~conv_buf.FLOW_MASK) | flow)


def pack4(data, k):
    """Convert contiguous [groups, 4, K] INT8 rows to [groups, K, 4]."""
    if not 8 <= k <= 256 or k % 8 or not data or len(data) % (4*k):
        raise ValueError('PE4 requires complete groups of four aligned K rows')
    out = bytearray(len(data))
    for start in range(0, len(data), 4*k):
        for lane in range(4):
            row = start + lane*k
            out[start+lane:start+4*k:4] = data[row:row+k]
    return bytes(out)


def pe4_ineligible(d, cfg):
    """The same legality test governs layout propagation and final lowering."""
    if cfg.get('sc_dot_lanes', 1) == 4:
        return 'contiguous_dot4'
    if (cfg['pe_rows'], cfg['pe_cols'], cfg['data_width']) != (4, 4, 8):
        return 'array'
    _, kernel, spatial = d['words10_12']
    if d['opcode'] != 2 or kernel >> 16 != 0x101 or spatial != 0x101:
        return 'not_dense_pointwise'
    if d['flags'] & 128 or not d['flags'] & 2:
        return 'fused_or_non_int8'
    m, n, k = d['m'], d['n'], d['k']
    if m % 4 or n % 4 or k % 8 or k > min(256, cfg['k_tile_size']):
        return 'tail_or_multiple_k_tiles'


def _double_windows(m, k, start, end, bank, resident):
    """Place packed A at the two ends of the free whole-bank interval."""
    if bank < 8 or bank & (bank-1):
        return []
    lo, hi = align(start, bank), end//bank*bank
    banks = (hi-lo)//bank
    best = None
    # The first HWC load can borrow the still unused odd slot. After that,
    # each step needs the preceding packed tile, its own slot and its raw input.
    for odd in range(1, banks):
        if resident:
            first = even = banks-odd
        else:
            # In bank units: 2*first for startup, first+2*odd for tile 1,
            # then odd+2*even and even+2*odd on alternating iterations.
            first = min(banks//2, banks-2*odd)
            even = min(first, (banks-odd)//2)
        head, pong, ping = (b*bank//(4*k)*4 for b in (first, odd, even))
        if min(head, pong, ping) < 4:
            continue
        pairs, tail = divmod(m-head, pong+ping)
        count = 1 + 2*pairs + (tail > 0) + (tail > pong)
        # Prefer fewer commands, then balanced steady-state slots.
        score = (count, -min(pong, ping), -head)
        if best is None or score < best[0]:
            best = score, first, odd, even, head, pong, ping
    if best is None:
        return []

    _, first, odd, even, head, pong, ping = best
    windows = []
    row = 0
    while row < m:
        i = len(windows)
        capacity = head if not i else (ping, pong)[i%2]
        rows = min(m-row, capacity)
        a = hi-odd*bank if i%2 else lo
        # Keep the low slot intact through its reader, including the first
        # (possibly larger) MATRIX. An existing HWC tensor stays in place.
        raw = resident[0]+row*k if resident else lo+(first if i < 2 else even)*bank
        windows.append(dict(row=row, rows=rows, a_l1m=a, raw_l1m=raw))
        row += rows
    return windows


def pe4_plan(d, cfg, space, resident, external, force_trans, cached=None, *, buffering='single'):
    """Use a live packed view before allocating any TRANS scratch space."""
    reason = pe4_ineligible(d, cfg)
    if reason:
        return dict(layout='legacy', reason=reason)
    m, n, k = d['m'], d['n'], d['k']
    source = 'hwc_l1m' if resident else 'hwc_ddr'
    layout = dict(layout='pe4', source=source, m=m, n=n, k=k, trans_bytes=0, mode=2)
    if cached is not None:
        layout.update(source='pe4_l1m', mode=1, a_l1m=cached[0])
        return layout
    if not (external or force_trans):
        # The ordinary four-lane A SRAM already consumes HWC at one vector
        # per cycle. A standalone P5 read and write cannot improve that rate.
        return layout

    start, available = space
    b_bytes = 0 if d['b'] >= LOCAL else n*k
    # A DDR source needs separate incoming and outgoing TRANS windows.
    copies = 2 if source == 'hwc_ddr' else 1
    step = min(m, (available-b_bytes)//(4*k*copies)*4)
    if step < 4:
        if force_trans:
            return dict(layout='legacy', reason='l1m_capacity')
        # Keep packed weights and let the ordinary A banks consume HWC.
        return dict(layout, reason='l1m_capacity')
    a = start+b_bytes
    layout.update(mode=1, b_l1m=start if b_bytes else d['b']-LOCAL, trans_bytes=m*k)
    if step < m and buffering != 'single':
        bank = cfg.get('conv_buf_bank_bytes', 4096)
        windows = _double_windows(m, k, a, start+available, bank, resident)
        if not windows:
            layout['buffer_fallback'] = 'l1m_capacity'
        elif buffering == 'auto' and len(windows) > (m+step-1)//step:
            layout['buffer_fallback'] = 'extra_tiles'
        else:
            return dict(layout, a_slots=[w['a_l1m'] for w in windows[:2]], windows=windows,
                        a_l1m=windows[0]['a_l1m'], raw_l1m=windows[0]['raw_l1m'],
                        scratch_bytes=(start+available)//bank*bank-start)
    return dict(layout, m_step=step, raw_l1m=resident[0] if resident else a+step*k,
                a_l1m=a, a_slots=[a], scratch_bytes=b_bytes+step*k*copies)


def pe4_windows(layout):
    if 'windows' in layout:
        yield from layout['windows']
        return
    m, step = layout['m'], layout['m_step']
    for row in range(0, m, step):
        raw = layout['raw_l1m']
        if layout['source'] == 'hwc_l1m':
            raw += row*layout['k']
        yield dict(row=row, rows=min(step, m-row), a_l1m=layout['a_l1m'], raw_l1m=raw)


def pack_sibling_weights(plan, configs, indices, image, ddr):
    """Change private W0,P0,W1,P1,... into W0,W1,...,P0,P1,... in the same space.

    Only a contiguous span of unaliased constants can be moved. The caller has
    already reserved the L1M block and checked PE4 legality for each consumer.
    """
    nodes = plan['graph']['nodes']
    constants = plan['constants']
    owners = {nodes[i]['output'] for i in indices}
    start = end = configs[indices[0]]['b']
    if start < plan['descriptor_base'] + 64*len(configs):
        return False
    parts = []
    for i in indices:
        d = configs[i]
        entries = constants[nodes[i]['output']]
        size = d['n']*d['k']
        if (set(entries) != {'weights', 'params'} or d['b'] != end or
                entries['weights']['bytes'] != size or d['param'] != end+size or
                entries['params']['address'] != d['param'] or
                entries['params']['bytes'] != 16+12*d['n']):
            return False
        end = d['param'] + entries['params']['bytes']
        parts.append((d, size, end))
    if end > plan['activation_base'] or any(
            r['address'] < end and start < r['address'] + r['bytes']
            for name, entries in constants.items() if name not in owners for r in entries.values()):
        return False
    weight = start
    param = start + sum(size for _, size, _ in parts)
    for d, size, stop in parts:
        params = image[d['param']:stop]
        ddr[weight:weight+size] = pack4(image[d['b']:d['b']+size], d['k'])
        ddr[param:param+len(params)] = params
        d['b'], d['param'] = weight, param
        weight += size
        param += len(params)
    return True


def sampled_windows(d, space, resident, l1m_bytes=65536):
    """Partition a strided HWC projection into complete compact output rows.

    Each window owns the same free gap until MATRIX releases it. Keep the
    original spatial origin in the source address, never in the compact view.
    """
    g, kernel, spatial = d['words10_12']
    h, w, k, n = g & 65535, g >> 16, d['k'], d['n']
    if (d['opcode'] != 2 or kernel >> 16 != 0x101 or spatial not in (0x102, 0x201, 0x202)
            or d['flags'] & 128 or not d['flags'] & 2 or k % 8):
        return
    sh, sw = spatial & 255, spatial >> 8
    oh, ow = (h+sh-1)//sh, (w+sw-1)//sw
    offset, available = space
    src = resident[0] if resident else d['a']
    if src+h*w*k > (l1m_bytes if resident else 2**32) or (sw == 2 and ow > 256):
        return
    # A contiguous row is a single segment for vertical-only subsampling.
    width = ow if sw == 2 else 1
    length = k if sw == 2 else ow*k
    large = l1m_bytes > 65536
    if length > (262144 if large else 65536):
        return
    step = min(oh, 256, available//(ow*k))
    if ow*k >= (524288 if large else 65536):
        step = min(1, step)
    if step < oh:
        # Avoid extra PE tails, misaligned C bases and very small stripes.
        step -= step % (4//gcd(ow, 4))
        if not step or (oh+step-1)//step * 4 >= 65536:
            return
    pitch = sh*w*k if step > 1 else 0
    if pitch >= 2**32:
        return
    for y in range(0, oh, step):
        rows = min(step, oh-y)
        move = dict(nx=width, ny=rows, sx=sw*k if width > 1 else 0, sy=pitch if rows > 1 else 0,
                    dx=k if width > 1 else 0, dy=ow*k if rows > 1 else 0, pad=0)
        task = dict(op='TRANS' if resident else 'LOAD', src=src+y*sh*w*k,
                    dst=offset, size=length, move=move)
        cmd = dict(d, m=rows*ow, a=LOCAL | offset, c=d['c']+y*ow*n,
                   words10_12=[rows | ow<<16, kernel, 0x101])
        yield task, cmd


def split_weights(d, hint):
    """Leave space for input tiles when the original plan grouped weights."""
    _, kernel, spatial = d['words10_12']
    return (hint and hint['mode'] and hint['oc_tile'] < d['n'] and not d['a'] & LOCAL
            and kernel >> 16 == 0x101 and spatial == 0x101 and d['k'] % 8 == 0
            and d['n'] % 4 == 0 and d['flags'] & 2 and not d['flags'] & 128)


def _rows(d, hint, space, ddr, literal, grouped, reuse_halo):
    """Slice output rows, keeping B fixed. The patch reader handles X padding."""
    start, available = space
    h, pitch, kh, sh, top, oh = conv_buf.geometry(d)
    g, kernel, spatial = d['words10_12']
    w, kw, sw, left = g >> 16, kernel >> 24, spatial >> 8 & 255, spatial >> 24
    ow = d['m']//oh
    # Clearing SAME allows a local, unpadded Y origin. Do this only if the
    # resulting symmetric X geometry still agrees with the original width.
    if (pitch % 8 or (w+2*left-kw)//sw+1 != ow or ow*d['n'] % 4 or
            (d['a'] | start) % 8 or top >= kh or (oh-1)*sh-top >= h):
        return
    # With no vertical halo, use two disjoint ranges to prefetch the next
    # window while MATRIX reads this one. Other windows share one gap.
    double = (kh == sh == 1 and d['b'] >= LOCAL and d['c'] < LOCAL and
              available >= 2*pitch and oh*pitch > available)
    slot = available//2 if double else available
    step = min(oh, (slot//pitch-kh)//sh+1)
    if d['b'] >= LOCAL:
        step = min(step, hint['output_tile_h'])
    if grouped:
        # A window must both begin and end on a four-pixel group.
        step -= step % (4//gcd(ow, 4))

    if step < 1 or (oh+step-1)//step * 4 >= 65536:
        return
    # A local VALID convolution cannot express top-only or bottom-only
    # padding. Materialize just those rows using the quantized input zero.
    zp = ddr[d['param']+8] if d['flags'] & 8 else 0
    previous = None
    for y in range(0, oh, step):
        addr = start + (step*pitch if double and (y//step)%2 else 0)
        rows = min(step, oh-y)
        first = y*sh-top
        height = (rows-1)*sh+kh
        lo, hi = max(0, first), min(h, first+height)
        loads = []
        for offset, count in ((0, lo-first), (hi-first, first+height-hi)):
            if count:
                size = count*pitch
                loads.append((literal(bytes([zp])*size), addr+offset*pitch, size))
        if reuse_halo and previous:
            # Save the real rows shared with the preceding stripe before
            # *any* load (including edge padding) can overwrite their tail.
            old_addr, old_first, old_hi = previous
            rows_kept = min(old_hi, hi)-lo
            src = old_addr+(lo-old_first)*pitch
            dst = addr+(lo-first)*pitch
            if 0 < rows_kept <= 256 and abs(src-dst) >= rows_kept*pitch:
                move = dict(nx=1, ny=rows_kept, sx=0, sy=pitch, dx=0, dy=pitch, pad=0)
                loads.insert(0, dict(op='TRANS', src=src, dst=dst, size=pitch, move=move))
                lo += rows_kept
        previous = addr, first, hi
        if lo < hi:
            loads.append((d['a']+lo*pitch, addr+(lo-first)*pitch, (hi-lo)*pitch))
        yield loads, dict(d, m=rows*ow, a=LOCAL | addr,
                          c=d['c']+y*ow*d['n'], flags=d['flags'] & ~16,
                          words10_12=[w << 16 | height, kernel, spatial & ~0xff0000])


def _pointwise(d, hint, space, ddr, literal, grouped):
    """For a dense 1x1 projection, GEMM keeps the full HWC output stride."""
    start, available = space
    m, n, k = d['m'], d['n'], d['k']
    local_a = d['a'] >> 63
    # Rank the previous row/OC partition together with legal 4x4 splits of
    # the remaining space. A LOAD/WAIT + MATRIX/WAIT pair includes fetch,
    # parameter setup, DMA launch and drain: reserve 512 cycles per pair.
    def cost(pair):
        a, b = pair
        na, nb = (m+a-1)//a, (n+b-1)//b
        a_outer = (m+n*na) if not local_a else n
        b_outer = (n+m*nb) if not local_a else n
        return min(a_outer, b_outer)*k//8 + 512*na*nb, na*nb, b_outer < a_outer

    if local_a:
        m_step, n_step = m, min(n, available//k//4*4)
        if not n_step:
            return
    else:
        blocks = available//k//4
        if blocks < 2:
            return
        choices = [(i*4, (blocks-i)*4) for i in range(1, blocks)]
        old = hint['output_tile_h']*(m//conv_buf.geometry(d)[-1]), hint['oc_tile']
        if sum(old)*k <= available and (not grouped or old[0] % 4 == 0):
            choices.insert(0, old)
        m_step, n_step = min(choices, key=cost)
    cycles, count, outer_b = cost((m_step, n_step))
    # Do not fragment the layer if staging alone would exceed a quarter
    # of the ideal 16-MAC/cycle work. Never turn a one-row tail into GEMV.
    if count*4 >= 65536 or cycles*4 > m*n*k//16 or m % m_step == 1 or m_step == 1:
        return
    b_start = start if local_a else start+m_step*k
    ms, ns = range(0, m, m_step), range(0, n, n_step)
    order = ((i, j) for j, i in product(ns, ms)) if outer_b else product(ms, ns)
    prev_i = prev_j = None
    params = {}
    for i, j in order:
        rows, cols = min(m-i, m_step), min(n-j, n_step)
        loads = []
        if not local_a and prev_i != i:
            loads.append((d['a']+i*k, start, rows*k))
        if prev_j != j:
            loads.append((d['b']+j*k, b_start, cols*k))
        prev_i, prev_j = i, j
        # Each group needs the original header followed by its own channels.
        # Group zero can use the unmodified table in the package.
        p = d['param']
        if j and d['flags'] & 9:
            if j not in params:
                stride = 12 if d['flags'] & 8 else 4
                off = p+16+j*stride
                params[j] = literal(bytes(ddr[p:p+16]+ddr[off:off+cols*stride]))
            p = params[j]
        yield loads, dict(d, opcode=1, m=rows, n=cols, flags=d['flags'] & ~16,
                          a=d['a']+i*k if local_a else LOCAL | start,
                          b=LOCAL | b_start, c=d['c']+i*n+j, param=p,
                          words10_12=[k, k, n])


def tiles(d, hint, space, ddr, literal, cfg, *, grouped=False, reuse_halo=False):
    """Yield (loads, config) pairs. Empty means use the intact layer."""
    if d['opcode'] != 2 or d['flags'] & 128 or not d['flags'] & 2 or not space[1]:
        return
    local_a, local_b = d['a'] >> 63, d['b'] >> 63
    if local_a and local_b:
        return
    if not hint or not hint['mode']:
        return
    _, kernel, spatial = d['words10_12']
    pointwise = kernel >> 16 == 0x101 and spatial == 0x101
    if pointwise and not local_b and d['k'] % 8 == 0 and d['n'] % 4 == 0:
        # A single-K stationary B is already read once if all A is local.
        if local_a and d['k'] <= cfg['k_tile_size'] and d['flags'] & conv_buf.B_STATIONARY:
            return
        yield from _pointwise(d, hint, space, ddr, literal, grouped)
    elif not local_a:
        # Avoid staging an input which the array already fetches only once.
        if kernel >> 16 == 0x101 and d['k'] <= cfg['k_tile_size'] and (
                not d['flags'] & conv_buf.B_STATIONARY or d['n'] <= cfg['pe_cols']):
            return
        yield from _rows(d, hint, space, ddr, literal, grouped, reuse_halo)
