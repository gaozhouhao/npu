"""Compile the ordering edges of the six-port SystemC event program."""
from bisect import bisect_left

from conv_buf import B_STATIONARY, MULTI_K_A_REUSE
from program_conv import LOCAL
from target import FP16_MATRIX, decode, require, validate_descriptor


L1M_BYTES = 64 * 1024
LARGE_L1M_BYTES = 1 << 20
# QUEUE selects the address geometry for the entire stream, including ND moves.
# (array side, transport bits, L1M KiB, INT8 products per PE)
EVENT_MODES = {(4, 64, 64, 1): 1, (16, 64, 64, 1): 2, (16, 256, 64, 1): 3,
               (16, 256, 1024, 1): 4, (4, 256, 1024, 4): 5}


def local_capacity(mode):
    return LARGE_L1M_BYTES if mode in (4, 5) else L1M_BYTES


def matrix_loop(cmd, target, prefetch='auto', group=4):
    """Lower one *final* MATRIX config, after any residual/height splitting."""
    if prefetch == 'legacy' or cmd['flags'] & 128:
        return None
    side = target['pe_rows']
    require(side in (4, 16) and (target['pe_cols'], target['k_tile_size'],
             target.get('a_reuse_block_size', 4)) == (side, 256, 4),
            'SC loops require a 4x4 or 16x16 array, K=256 and four PSUM slots')
    mt, nt = ((cmd[key]+side-1)//side for key in ('m', 'n'))
    kt = (cmd['k']+255)//256
    flags = cmd['flags']
    resident = 'B' if flags & B_STATIONARY else 'A' if kt == 1 or flags & MULTI_K_A_REUSE else 'none'
    inner = mt if resident == 'B' else nt
    span = inner if kt == 1 else min(group, inner) if resident != 'none' else 1
    if prefetch == 'auto':
        # Start A early to hide spatial gathers. For B, leave the shared
        # reader available for the stream until the penultimate use.
        prefetch = 1 if kt == 1 else 4 if resident == 'A' else 2
    return dict(mt=mt, nt=nt, kt=kt, tail_k=cmd['k']-256*(kt-1), resident=resident,
                group=span, lead=min(span, int(prefetch)))


def pack_loop(loop):
    """MATRIX reuses the unused destination and length words in event mode."""
    keys = ('mt', 'nt', 'kt', 'group', 'lead', 'tail_k')
    require(isinstance(loop, dict) and set(loop) == set(keys) | {'resident'} and
            all(type(loop[k]) is int and 1 <= loop[k] <= 65535 for k in keys) and
            loop['resident'] in ('none', 'A', 'B'), 'Invalid MATRIX loop')
    mt, nt, kt, group, lead, tail = (loop[k] for k in keys)
    kind = ('none', 'A', 'B').index(loop['resident'])
    inner = mt if kind == 2 else nt
    require(tail <= 256 and lead <= min(4, group) and group <= inner and
            (kind != 0 and group == inner if kt == 1 else group <= (4 if kind else 1)),
            'Invalid MATRIX loop bounds')
    return mt | nt << 16 | kt << 32 | group << 48, 1 << 13 | lead << 10 | kind << 8 | (tail-1)


def unpack_loop(dst, size):
    require(size >> 13 == 1 and (size >> 8 & 3) < 3, 'Reserved MATRIX loop encoding')
    return dict(mt=dst & 65535, nt=dst >> 16 & 65535, kt=dst >> 32 & 65535, group=dst >> 48,
                tail_k=1+(size & 255), resident=('none', 'A', 'B')[size >> 8 & 3],
                lead=size >> 10 & 7)


def move_spans(size, p):
    """Conservative envelopes, including gaps and the last zero tail."""
    if not p:
        return size, size
    return tuple(size + (p['nx']-1)*p[k+'x'] + (p['ny']-1)*p[k+'y'] +
                 (p['pad'] if k=='d' else 0) for k in ('s', 'd'))


def pack_move(op, src, dst, size, mode, p, l1m_bytes):
    """SC event extension. The wider address is DDR for LOAD/STORE, source for TRANS."""
    keys = ('nx', 'ny', 'sx', 'sy', 'dx', 'dy', 'pad')
    require(isinstance(p, dict) and set(p)==set(keys) and
            all(type(p[k]) is int and p[k]>=0 for k in keys), 'Invalid move plan')
    nx, ny, sx, sy, dx, dy, pad = (p[k] for k in keys)
    require(1 <= nx <= 256 and 1 <= ny <= 256 and pad < 2048 and
            not ((sx | sy | dx | dy | pad) & 7), 'Invalid move dimensions or alignment')
    require(op=='TRANS' or not pad, 'Only TRANS can append zero bytes')
    # Support both row- and column-major destination traversal. Source
    # intervals may overlap, e.g. broadcast or overlapping input windows.
    def ordered(n, step, rows, pitch):
        return ((n==1 or step>=size+pad) and
                (rows==1 or pitch>=(n-1)*step+size+pad))
    require(ordered(nx, dx, ny, dy) or ordered(ny, dy, nx, dx), 'Overlapping move writes')
    a, b = move_spans(size, p)
    require(src+a <= (2**32 if op=='LOAD' else l1m_bytes) and
            dst+b <= (2**32 if op=='STORE' else l1m_bytes), 'Move span outside memory')
    require(op!='TRANS' or src+a<=dst or dst+b<=src, 'Overlapping TRANS spans')
    if op=='STORE':
        src, dst, sx, sy, dx, dy = dst, src, dx, dy, sx, sy
    # QUEUE 4 and 5 use 8-byte units on the narrow side: 17 address bits
    # and 15 length bits. The other address and its strides remain in bytes.
    large = l1m_bytes == LARGE_L1M_BYTES
    if large:
        dst, size, dx, dy = dst//8, size//8, dx//8, dy//8
    shift = 49 if large else 48
    require(size <= 1 << (64-shift), 'Move length overflow')
    require(max(sx, sy)<2**32 and max(dx, dy)<65536, 'Move stride overflow')
    flags = 128 | mode | (nx-1)<<8 | (ny-1)<<16 | (pad//8)<<24
    return flags, src | dst<<32 | (size-1)<<shift, sx | sy<<32, dx | dy<<16


def unpack_move(op, flags, bases, wide, narrow, l1m_bytes):
    large = l1m_bytes == LARGE_L1M_BYTES
    shift = 49 if large else 48
    src, dst = bases & 0xffffffff, (bases & ((1 << shift)-1)) >> 32
    size = 1 + (bases >> shift)
    sx, sy, dx, dy = wide & 0xffffffff, wide>>32, narrow & 65535, narrow>>16
    if large:
        dst, size, dx, dy = dst*8, size*8, dx*8, dy*8
    if op=='STORE':
        src, dst, sx, sy, dx, dy = dst, src, dx, dy, sx, sy
    plan = dict(nx=1+(flags>>8 & 255), ny=1+(flags>>16 & 255),
                sx=sx, sy=sy, dx=dx, dy=dy, pad=(flags>>24)*8)
    return dict(mode=flags & 127, src=src, dst=dst, size=size, move=plan)


def _footprint(inst, image, target):
    """Return a read set and one write interval, using tagged half-open addresses."""
    op, src, dst, size = (inst[key] for key in ('op', 'src', 'dst', 'size'))
    if op in ('LOAD', 'STORE', 'TRANS'):
        if op != 'LOAD':
            src |= LOCAL
        if op != 'STORE':
            dst |= LOCAL
        a, b = move_spans(size, inst.get('move'))
        return [(src, src+a)], (dst, dst+b)

    require(src + 64 <= len(image), 'Missing event task config')
    cmd = decode(image[src:src+64])
    if 'loop' in inst:
        loop = inst['loop']
        require(loop == matrix_loop(cmd, target, loop['lead'], loop['group']),
                'MATRIX loop disagrees with config')
    sizes = validate_descriptor(cmd, target)
    if cmd['opcode'] == 5 and cmd['flags'] >= 2:
        require(op == 'ADD', 'VAE requires an ADD instruction')
    if cmd['flags'] & FP16_MATRIX:
        require(op == 'MATRIX' and not inst['mode'], 'FP16 requires contiguous MATRIX')
    # Hardware uses the larger pre-pooling footprint during admission.
    if cmd['flags'] & 128:
        sizes['c'] = max(sizes['c'], cmd['m']*cmd['n'])
    reads = [(cmd[k], cmd[k]+n) for k, n in sizes.items() if k != 'c' and n]
    return reads, (cmd['c'], cmd['c']+sizes['c'])


def overlap(a, b):
    return a[0] < b[1] and b[0] < a[1]


def _conflict(earlier, current):
    reads, write = earlier
    new_reads, new_write = current
    return (overlap(write, new_write) or any(overlap(write, r) for r in new_reads)
            or any(overlap(new_write, r) for r in reads))


def dependencies(listing, image, target, *, verify=False):
    """Attach or check direct RAW, WAR and WAW edges for every pair in a group.

    Bit i names task i within the group. A WAIT 15 drains all engines before
    IDs are reused. Configuration fetch can run ahead of issue, so no task
    may overwrite any configuration, including those in later groups.
    """
    configs = sorted(i['src'] for i in listing if i['op'] in ('MATRIX', 'GEMV', 'POOL', 'ADD'))
    queue = listing[0].get('mode', 0) if listing and listing[0]['op'] == 'QUEUE' else 0
    l1m_bytes = local_capacity(queue)
    prior = []
    for pc, inst in enumerate(listing):
        if inst['op'] in ('QUEUE', 'WAIT', 'END'):
            prior.clear()
            continue
        access = _footprint(inst, image, target)
        for begin, end in access[0]+[access[1]]:
            if begin >= LOCAL:
                require(end <= LOCAL+l1m_bytes, 'Event task exceeds L1M')
        lo, hi = access[1]
        if 'move' in inst:
            if inst['op'] == 'LOAD':
                require(access[0][0][1] <= len(image), 'Strided LOAD exceeds DDR image')
            elif inst['op'] == 'STORE':
                require(hi <= len(image), 'Strided STORE exceeds DDR image')
        if lo < LOCAL:
            first = bisect_left(configs, lo-63)
            require(first == len(configs) or configs[first] >= hi,
                    'Event task overwrites a prefetched config')
        mask = sum(1 << idx for idx, old in enumerate(prior) if _conflict(old, access))
        if verify:
            require(inst['deps'] & mask == mask, 'Missing event dependency at instruction %d' % pc)
        else:
            inst['deps'] = mask
        prior.append(access)
