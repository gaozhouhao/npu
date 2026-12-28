// V22 INT8 timing model. All durations are in NPU clock cycles.
#pragma once

#include <algorithm>
#include <cstdint>
#include <istream>
#include <vector>

namespace npu {
using Count = std::uint64_t;
using std::max;
using std::min;
inline Count ceil_div(Count x, Count y) { return x/y + (x%y != 0); }
inline Count beats(Count address, Count bytes) { return ceil_div((address & 7) + bytes, 8); }

struct Config {
    Count rows, cols, k_tile, a_buffers, b_buffers, group;
    Count latency, bandwidth, write_latency, outstanding;

    Count transfer(Count words) const { return ceil_div(words*8, bandwidth); }
};

struct Span { Count start, bytes; };

struct Layer {
    Count op, flags, m, n, k, a, b, c, param;
    Count a_stride, b_stride, c_stride;
    Count h, w, ci, oh, ow, kh, kw, sh, sw, top, left;
    Count tile_h, oc_tile, outer, prefetch;
    std::vector<Span> windows;
    bool cached() const { return !windows.empty(); }
};

inline std::istream &operator>>(std::istream &s, Layer &d) {
    Count count;
    if (s >> d.op >> d.flags >> d.m >> d.n >> d.k >> d.a >> d.b >> d.c >> d.param
          >> d.a_stride >> d.b_stride >> d.c_stride >> d.h >> d.w >> d.ci >> d.oh
          >> d.ow >> d.kh >> d.kw >> d.sh >> d.sw >> d.top >> d.left
          >> d.tile_h >> d.oc_tile >> d.outer >> d.prefetch >> count) {
        d.windows.resize(count);
        for (auto &w : d.windows) s >> w.start >> w.bytes;
    }
    return s;
}

struct Stats {
    Count a_loads = 0, b_loads = 0, read_beats = 0, write_beats = 0, written_bytes = 0;
    Count compute = 0, input_wait = 0, output_wait = 0, fill = 0, startup = 0, aux = 0;
    Count commands = 0, grouped_tiles = 0, useful_macs = 0;
};

// Adjacent bytes form a logical request. iDMA splits at natural 2 KiB boundaries.
struct Read {
    Count words = 0, requests = 0, bursts = 0, pad = 0;
    void add(Count address, Count size) {
        words += beats(address, size);
        ++requests;
        bursts += ceil_div((address & 2047) + size, 2048);
    }
};

inline Count taps(Count input, Count output, Count kernel, Count stride, Count pad) {
    Count hits = 0;
    for (Count i = 0; i < kernel; ++i) {
        Count begin = ceil_div(pad-min(i, pad), stride);
        Count end = ceil_div(input+pad-min(i, input+pad), stride);
        hits += min(output, end)-min(output, begin);
    }
    return hits;
}

inline Read matrix_read(Count base, Count stride, Count lanes, Count active, Count k) {
    Read r;
    Count packed = ceil_div(k, 8)*8;
    if (packed == stride) r.add(base, active*packed);
    else for (Count i = 0; i < active; ++i) r.add(base+i*stride, packed);
    r.pad = (lanes-active)*(packed/8);
    return r;
}

// Clip a K slice against each kernel row. Invalid lanes and runs of padding
// are generated locally, up to eight bytes per cycle, without an AXI request.
inline Read patch(const Layer &d, Count m, Count lanes, Count active, Count k, Count len) {
    Read r;
    r.pad = (lanes-active)*ceil_div(len, 8);
    const Count row = d.kw*d.ci;
    for (Count i = m; i < m+active; ++i) {
        Count y = i/d.ow*d.sh, x = i%d.ow*d.sw;
        Count left = max(x, d.left)-x;
        Count right = max(x, d.left+d.w)-x;
        for (Count j = k; j < k+len;) {
            Count ky = j/row, end = min(k+len, (ky+1)*row);
            if (y+ky < d.top || y+ky >= d.top+d.h) {
                r.pad += ceil_div(end-j, 8);
            } else {
                Count lo = std::clamp(ky*row+left*d.ci, j, end);
                Count hi = std::clamp(ky*row+right*d.ci, j, end);
                r.pad += ceil_div(lo-j, 8) + ceil_div(end-hi, 8);
                if (hi > lo) {
                    Count pixel = (y+ky-d.top)*d.w + x;
                    r.add(d.a + pixel*d.ci + (lo-ky*row) - d.left*d.ci, hi-lo);
                }
            }
            j = end;
        }
    }
    return r;
}

struct TileRange { Count m0, n0, m, n; };

// Local time advances by transactions. Only the next operand pair can be
// prepared while the current tile runs (gemm_tile_scheduler.ready_valid_q).
class Matrix {
    const Config &p;
    const Layer &d;
    Stats &s;
    TileRange t;
    Count mt, nt, kt;
    bool b_resident, grouped;
    Count launch = 0, released = 0, cursor = 0, writer = 0, snapshot = 0, params = 0;
    Count read_free = 0;
    std::vector<Count> slot_free;
    std::vector<Read> patches;

    Count load(const Read &a, const Read &b) {
        // Two readers, one shared operand port. Local zero generation can
        // proceed while the other reader is using the port.
        auto port = [&](const Read &r, Count setup) {
            if (!d.cached()) {
                s.read_beats += r.words;
                return p.transfer(r.words) + p.latency*r.bursts + (setup+4)*r.requests;
            }
            return r.words + setup*r.requests;
        };
        Count ac = port(a, 3), bc = port(b, 2);
        Count start = max(read_free, launch);
        Count a_start = (a.requests || a.pad) && p.a_buffers == 1 ? max(start, released) : start;
        Count b_start = (b.requests || b.pad) && (p.b_buffers == 1 || (b_resident && kt == 1))
            ? max(start, released) : start;
        Count bus_end = a_start <= b_start ? max(a_start+ac, b_start)+bc
                                           : max(b_start+bc, a_start)+ac;
        return max({bus_end, a_start+ac+a.pad, b_start+bc+b.pad}) + 9;
    }

    void result(Count m, Count n, Count rows, Count cols, Count slot) {
        Count bytes = cols*(d.flags & 2 ? 1 : 4);
        Count address = d.c + (t.m0+m*p.rows)*d.c_stride +
                        (t.n0+n*p.cols)*(d.flags & 2 ? 1 : 4);
        Count words = 0;
        for (Count i = 0; i < rows; ++i) words += beats(address+i*d.c_stride, bytes);
        s.written_bytes += rows*bytes;
        s.write_beats += words;
        // Grouped results bypass the two snapshots. The bank is locked
        // through the last response, other banks may keep accumulating.
        Count eligible = max(cursor, params);
        Count accepted = max(eligible, grouped ? writer : snapshot);
        s.output_wait += accepted-cursor;
        cursor = accepted;
        snapshot = writer;
        writer = max(writer, accepted) + 4 + rows*4 + p.transfer(words) +
                 ceil_div(rows, p.outstanding)*p.write_latency;
        if (grouped) slot_free[slot] = writer;
    }

    void tile(Count m, Count n, Count k, bool first_use) {
        Count rows = min(p.rows, t.m-m*p.rows), cols = min(p.cols, t.n-n*p.cols);
        Count len = min(p.k_tile, d.k-k*p.k_tile);
        Count slot = (b_resident ? m : n)%p.group;
        Read a, b;
        if (first_use || b_resident) {
            ++s.a_loads;
            Count i = t.m0+m*p.rows;
            if (d.op == 1) {
                a = matrix_read(d.a+i*d.a_stride+k*p.k_tile, d.a_stride, p.rows, rows, len);
            } else if (patches.empty()) {
                a = patch(d, i, p.rows, rows, k*p.k_tile, len);
            } else {
                Read &r = patches[b_resident ? m*kt+k : k];
                if (!n) r = patch(d, i, p.rows, rows, k*p.k_tile, len);
                a = r;
            }
        }
        if (first_use || !b_resident) {
            ++s.b_loads;
            b = matrix_read(d.b+(t.n0+n*p.cols)*d.b_stride+k*p.k_tile,
                            d.b_stride, p.cols, cols, len);
        }
        launch = max(cursor, load(a, b));
        s.input_wait += launch-cursor;
        bool last = k+1 == kt;
        if ((d.flags & 9) && (grouped ? last : k == 0)) {
            Count record = d.flags & 8 ? 12 : 4;
            Count words = beats(d.param+16+(t.n0+n*p.cols)*record, cols*record);
            s.read_beats += words;
            params = launch + 6 + p.latency + max(cols*record/4, p.transfer(words));
            // The control and iDMA branches share the external AXI read port.
            // The narrow adapter can finish unpacking after the port frees.
            if (!d.cached()) read_free = launch + p.latency + p.transfer(words);
        }
        // K sequential issues, SRAM response, wavefront drain, controller
        // transitions. V22 updates a PSUM row in one or two cycles.
        Count core = len + max<Count>(1, p.rows+p.cols-2) + 6;
        cursor = launch + core;
        if (grouped) {
            ++s.grouped_tiles;
            Count stall = max(cursor, slot_free[slot])-cursor;
            s.output_wait += stall;
            cursor += stall + 1 + (k ? 2 : 1)*p.rows;
            s.compute += cursor-launch-stall;
        } else {
            if (last) cursor += p.rows;
            s.compute += cursor-launch;
        }
        released = cursor;
        if (last) {
            Count retire = grouped ? 3 : 2*p.rows+3;
            cursor += retire;
            s.compute += retire;
            result(m, n, rows, cols, slot);
        }
    }

public:
    Matrix(const Config &cfg, const Layer &layer, Stats &stats, TileRange range)
        : p(cfg), d(layer), s(stats), t(range), mt(ceil_div(t.m, p.rows)),
          nt(ceil_div(t.n, p.cols)), kt(ceil_div(d.k, p.k_tile)),
          b_resident(d.flags & 64),
          grouped(kt > 1 && p.group > 1 && (b_resident ? mt > 1 : (d.flags & 32) && nt > 1)),
          slot_free(p.group) {}

    Count run() {
        ++s.commands;
        Count startup = 16;
        if (d.flags & 2) {
            Count header = beats(d.param, d.flags & 8 ? 16 : 8);
            s.read_beats += header;
            startup += p.latency + p.transfer(header) + 6;
        }
        s.startup += startup;
        // gemm_tile_order: outer, group, K, consumer. Single-K residency
        // spans the entire inner dimension. No grouping means K innermost.
        Count outer = b_resident ? nt : mt, inner = b_resident ? mt : nt;
        Count block = kt == 1 ? inner : grouped ? p.group : 1;
        // Repeated A reads have the same geometry across OC tiles. Cache
        // the cost only, never the data or traffic. Bound host memory usage.
        if (d.op == 2 && nt > (b_resident ? 1 : block)) {
            Count entries = b_resident ? mt*kt : kt;
            if (entries <= 65536) patches.resize(entries);
        }
        for (Count i = 0; i < outer; ++i)
            for (Count j = 0; j < inner; j += block)
                for (Count k = 0; k < kt; ++k)
                    for (Count u = j; u < min(inner, j+block); ++u)
                        tile(b_resident ? u : i, b_resident ? i : u, k, u == j);
        s.output_wait += max(cursor, writer)-cursor;
        return startup + max(cursor, writer);
    }
};
} // namespace npu
