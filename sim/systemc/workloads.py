"""Translate compiler descriptors into transactions for the SystemC model."""

import json
from pathlib import Path
import sys

ROOT = Path(__file__).resolve().parents[2]
REF = ROOT / 'docs/reference'
sys.path[:0] = [str(ROOT / 'compiler'), str(ROOT / 'scripts/model')]
import conv_buf
import graph_compiler
import target


def defaults():
    rtl = target.hardware_defaults()
    return dict(rows=rtl['pe_rows'], cols=rtl['pe_cols'], k_tile=rtl['k_tile_size'],
                a_buffers=rtl['a_buffer_count'], b_buffers=rtl['b_buffer_count'],
                group=rtl['a_reuse_block_size'], banks=rtl['conv_buf_banks'],
                bank_bytes=rtl['conv_buf_bank_bytes'], latency=20, bandwidth=8,
                write_latency=16, outstanding=4)


def config(p):
    if not (1 <= p['rows'] <= 256 and 1 <= p['cols'] <= 256):
        raise ValueError('rows and cols must be in 1..256')
    if not (8 <= p['k_tile'] <= 65536 and p['k_tile'] % 8 == 0):
        raise ValueError('k_tile must be a multiple of 8 in 8..65536')
    if p['a_buffers'] not in (1, 2) or p['b_buffers'] not in (1, 2):
        raise ValueError('a_buffers and b_buffers must be 1 or 2')
    if not (1 <= p['group'] <= 256 and 1 <= p['outstanding'] <= 256):
        raise ValueError('group and outstanding must be in 1..256')
    size = p['bank_bytes']
    if not (2 <= p['banks'] <= 16 and 16 <= size <= 2**24 and not size & (size-1)):
        raise ValueError('CBUF needs 2..16 banks and a power-of-two bank_bytes in 16..2^24')
    if not (1 <= p['bandwidth'] <= 8 and 0 <= p['latency'] <= 10**6 and
            0 <= p['write_latency'] <= 10**6):
        raise ValueError('AXI64 bandwidth must be 1..8 B/cycle, latencies 0..1000000 cycles')
    return dict(target.hardware_defaults(), pe_rows=p['rows'], pe_cols=p['cols'],
                k_tile_size=p['k_tile'], a_reuse_block_size=p['group'],
                a_buffer_count=p['a_buffers'], b_buffer_count=p['b_buffers'],
                conv_buf_banks=p['banks'], conv_buf_bank_bytes=size,
                conv_ddr_read_latency=p['latency'], conv_buf_policy=p['policy'])


def commands(path):
    if path is None:
        # Same layout and shapes as make perf, without allocating a DDR image.
        from prepare_resnet50_replay import graph_from_archive
        layers = json.loads((REF / 'resnet50_readpath_summary.json').read_text())['layers']
        graph = graph_from_archive(layers)
        cfg = dict(target.hardware_defaults(), ddr_capacity_bytes=64*1024**2)
        return graph_compiler.plan_graph(graph, cfg)['commands']
    raw = path.read_bytes()
    if not raw or len(raw) % 64 or len(raw)//64 >= 65536:
        raise ValueError('Expected 1..65535 complete 64-byte descriptors')
    result = []
    for i in range(0, len(raw), 64):
        try:
            result.append(target.decode(raw[i:i+64]))
        except (ValueError, ZeroDivisionError) as exc:
            raise ValueError(f'Invalid descriptor {i//64}: {exc}') from exc
    return result


def schedule(source, cfg, flow):
    """Replan only when requested. Never modify the input package."""
    d = source.copy()
    policy = cfg['conv_buf_policy']
    # The existing CBUF partitioner requires four columns. Keep its OC
    # granularity for hypothetical arrays, then retile in the timing model.
    mapping = dict(cfg, pe_cols=4)
    if d['flags'] & 128:
        raise ValueError('Fused pooling is unsupported. Use separate matrix and Pool commands.')
    # Validate geometry and flags before a sweep can replace any of them.
    plain = d.copy()
    plain.pop('conv_buf', None)
    target.validate_descriptor(plain, cfg)
    if d['opcode'] in (1, 2):
        if flow != 'keep':
            flags = graph_compiler.select_dataflow(d['m'], d['n'], d['k'], cfg, flow)
            d['flags'] = (d['flags'] & ~conv_buf.FLOW_MASK) | flags
        if d['opcode'] == 2 and policy != 'keep':
            d.pop('conv_buf', None)
            if policy != 'direct':
                choice = conv_buf.plan(d, mapping, preference=flow if flow != 'keep' else 'auto')
                if flow == 'keep':
                    choice.pop('dataflow_flags', None)
                conv_buf.configure(d, choice)
    if 'conv_buf' in d:
        target.validate_descriptor(d, mapping)
    return d


def transaction(d, cfg):
    """Each line is one layer. Window ranges are aligned half-open DDR spans."""
    op = d['opcode']
    x, y, z = d['words10_12']
    h = w = ci = oh = ow = kh = kw = sh = sw = top = left = 0
    if op == 2:
        h, w, ci = x & 65535, x >> 16, y & 65535
        kh, kw = y >> 16 & 255, y >> 24
        sh, sw, top, left = (z >> (8*i) & 255 for i in range(4))
        oh = conv_buf.geometry(d)[-1]
        ow = d['m']//oh
        x, y, z = 0, target.align(d['k'], 8), d['n']*(1 if d['flags'] & 2 else 4)
    if op == 3:
        pool = d.get('pool_config', 0)
        kh, kw, sh, sw = target.unpack_pool_config(pool)
        top, left, _, _ = target.unpack_pool_padding(x)
        oh, ow = target.pool_output_shape(d['m'], d['n'], pool, x)
    c = d.get('conv_buf', {})
    windows = []
    prefetch = False
    if c:
        windows = list(conv_buf.ranges(d, c['output_tile_h']))
        size = cfg['conv_buf_bank_bytes']
        slot = target.align(c['oc_tile']*y, size)
        free = (cfg['conv_buf_banks']-c['data_banks'])*size
        prefetch = c['weight_outer'] and 2*slot <= free
    fields = [op, d['flags'], d['m'], d['n'], d['k'], d['a'], d['b'], d['c'], d['param'],
              x, y, z, h, w, ci, oh, ow, kh, kw, sh, sw, top, left,
              c.get('output_tile_h', 0), c.get('oc_tile', 0), int(c.get('weight_outer', 0)),
              int(prefetch), len(windows)]
    for lo, hi in windows:
        fields.extend((lo, hi-lo))
    return ' '.join(map(str, fields))
