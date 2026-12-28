#pragma once
#include "ports.hpp"

namespace cycle {
struct Tile {
    Count m = 0, n = 0, k = 0;
    bool first = false, last = false;
    Count tag() const { return m<<32 | n<<16 | k; }
};

// One subcommand resets the traversal. The scheduler may be preparing the
// next tile while the PE consumes the previous one.
struct Order {
    TileRange range;
    Count mt, nt, kt, outer, inner, block;
    Count i = 0, j = 0, k = 0, u = 0;
    bool stationary_b, grouped;

    Order(const Layer &d, TileRange t, const Config &p) : range(t) {
        mt = ceil_div(t.m,p.rows);
        nt = ceil_div(t.n,p.cols);
        kt = ceil_div(d.k,p.k_tile);
        stationary_b = d.flags & 64;
        inner = stationary_b ? mt : nt;
        outer = stationary_b ? nt : mt;
        grouped = kt > 1 && p.group > 1 && inner > 1 && (d.flags & 96);
        block = kt == 1 ? inner : grouped ? p.group : 1;
    }
    bool empty() const { return i == outer; }
    Tile pop() {
        Count end = min(inner,j+block);
        Tile next{stationary_b ? u : i, stationary_b ? i : u, k, u == j, u+1 == end};
        if (++u == end) {
            if (++k == kt) {
                k = 0;
                j = end;
                if (j == inner) { j = 0; ++i; }
            }
            u = j;
        }
        return next;
    }
};

// Compact timing state of one reader. No operand SRAM values are needed.
// A request occupies the shared port through the cycle after the final beat.
struct Reader {
    enum Phase { Idle, Prepare, Requesting, Receiving, Finished } phase = Idle;
    Request req;
    Count due, lane, active, lanes, pos, base, stride, k, len, index, words;
    bool conv, merged;

    void start(const Layer &d, const Config &p, TileRange t, Tile tile, bool a, Count now) {
        conv = a && d.op == 2;
        lanes = a ? p.rows : p.cols;
        Count offset = lanes*(a ? tile.m : tile.n);
        active = min(lanes, (a ? t.m : t.n)-offset);
        pos = offset + (a ? t.m0 : t.n0);
        k = tile.k*p.k_tile;
        len = min(p.k_tile, d.k-k);
        stride = a ? d.a_stride : d.b_stride;
        base = (a ? d.a : d.b) + pos*stride+k;
        words = ceil_div(len,8);
        merged = stride == 8*words;
        lane = index = 0;
        due = now+3; // bank acquisition, packer ready, reader start
        phase = Prepare;
    }

    void prepare(const Layer &d, Count now) {
        if (phase != Prepare || now < due) return;
        if (!conv) {
            req = {base+lane*stride, 8*words*(merged ? active : 1)};
            phase = Requesting;
            return;
        }
        // ST_PREP plans one contiguous kernel-row segment. A partial lane
        // needs a flush edge. A missing lane pads to the end of this K slice.
        if (index == len) {
            due = now+1+(len%8 != 0);
            if (++lane == lanes) { phase = Finished; ++due; }
            index = 0;
            return;
        }
        Count run = len-index;
        if (lane < active) {
            Count tap = (k+index)/d.ci, channel = (k+index)%d.ci;
            Count y = (pos+lane)/d.ow*d.sh + tap/d.kw;
            Count x = (pos+lane)%d.ow*d.sw + tap%d.kw;
            run = min(run, (d.kw-tap%d.kw)*d.ci-channel);
            if (y >= d.top && y < d.top+d.h && x < d.left+d.w) {
                Count edge = x < d.left ? d.left : d.left+d.w;
                run = min(run, (edge-x)*d.ci-channel);
                if (x >= d.left) {
                    Count address = d.a + ((y-d.top)*d.w+(x-d.left))*d.ci + channel;
                    req = {address & ~7ULL, beats(address,run)*8};
                    index += run;
                    phase = Requesting;
                    due = now+1;
                    return;
                }
            }
        }
        index += run;
        due = now+ceil_div(run,8);
    }
    bool valid(Count now) const { return phase == Requesting && due <= now; }
    void end_segment(Count now) {
        phase = Prepare;
        due = now+2;
        if (!conv && (merged || ++lane == active)) {
            phase = Finished;
            Count tail = (lanes-active)*words;
            due = now+3+(tail ? tail+1 : 0);
        }
    }
};

struct Operands {
    Reader a{}, b{};
    int owner = -1;
    int &rr;
    explicit Operands(int &next_owner) : rr(next_owner) {}
    Count local_left = 0, free_at = 0;
    bool held = false;
    bool issued_a = false, issued_b = false, finished_a = false, finished_b = false;
    bool blocked_b = false;
    enum Phase { Idle, Load, Ready } phase = Idle;
    Tile tile;

    void drive(const Layer &d, Count now, Port &p) {
        a.prepare(d, now);
        b.prepare(d, now);
        if (owner < 0 && now >= free_at) {
            bool av = a.valid(now), bv = b.valid(now);
            if (av || bv) {
                owner = av && bv ? rr : int(bv);
                held = true;
            }
        }
        if (owner < 0) return;
        Reader &r = owner ? b : a;
        if (held) {
            if (!d.cached()) p.read = r.req;
        } else if (!d.cached()) p.take = true;
    }

    void tick(const Layer &d, const Config &p, Order &order, Count now, Fires f,
              bool acquire, bool release_b, Probe &probe) {
        if (owner >= 0) {
            Reader &r = owner ? b : a;
            if (held && (d.cached() || f.read)) {
                rr = 1-owner;
                r.phase = Reader::Receiving;
                held = false;
                local_left = r.req.bytes/8;
            } else if (!held && (d.cached() || f.data)) {
                check(local_left && (d.cached() || f.last == (local_left == 1)),
                      "unexpected operand beat");
                if (!--local_left) {
                    r.end_segment(now);
                    owner = -1;
                    free_at = now+2;
                }
            }
        }
        if (phase == Idle && !order.empty()) {
            tile = order.pop();
            issued_a = finished_a = !order.stationary_b && !tile.first;
            issued_b = finished_b = order.stationary_b && !tile.first;
            phase = Load;
        } else if (phase == Load) {
            if (!issued_a) {
                a.start(d,p,order.range,tile,true,now);
                probe.events |= AcceptA;
                issued_a = true;
            }
            if (!issued_b && !blocked_b) {
                b.start(d,p,order.range,tile,false,now);
                probe.events |= AcceptB;
                issued_b = true;
            }
            if (!finished_a && a.phase == Reader::Finished && now >= a.due) {
                finished_a = true;
                a.phase = Reader::Idle;
                probe.events |= DoneA;
            }
            if (!finished_b && b.phase == Reader::Finished && now >= b.due) {
                finished_b = true;
                b.phase = Reader::Idle;
                probe.events |= DoneB;
            }
            if (finished_a && finished_b) phase = Ready;
        } else if (acquire) {
            phase = Idle;
            // Only the single-K B tag waits for actual compute release
            // in V22 with two physical banks.
            blocked_b = order.stationary_b && order.kt == 1 && tile.last;
        }
        if (release_b) blocked_b = false;
    }
};
} // namespace cycle
