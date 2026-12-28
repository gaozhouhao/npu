#pragma once
#include "ports.hpp"

namespace cycle {
// idma_read_align has one extra output cycle if an upper-half start
// leaves four bytes after the final aligned bus beat.
struct Auxiliary {
    enum State { Window, Read, Receive, Drain, Done } state;
    enum Input { Params, A, B, Pool } input;
    enum Write { Idle, IssueWrite, Send, Response } write;
    const Layer *d;
    Count offset, oy, ox, y, x, x0, y1, x1;
    Request rd, wr;
    Count left;
    bool flush, responded;

    void start(const Layer &layer) {
        *this = {};
        d = &layer;
        if (d->op == 5) {
            input = Params;
            rd = {d->param, 24};
            state = Read;
        } else input = Pool;
    }

    Count block() const { return min<Count>(64, d->k-offset); }
    void row() {
        Count pixels = d->k <= 64 && !(d->k%8) ? min<Count>(32,x1-x) : 1;
        rd = {d->a + (y*d->n+x)*d->k + offset, pixels*block()};
        state = Read;
    }
    void window() {
        if (d->op == 4) {
            y = x0 = 0;
            y1 = d->m;
            x1 = d->n;
        } else {
            y = max(oy*d->sh, d->top)-d->top;
            x0 = max(ox*d->sw, d->left)-d->left;
            y1 = min(d->m, oy*d->sh+d->kh-d->top);
            x1 = min(d->n, ox*d->sw+d->kw-d->left);
        }
        x = x0;
        row();
    }
    void drive(Port &p) const {
        if (state == Read && (input != B || write == Idle))
            p.read = {rd.addr & ~7ULL, beats(rd.addr, rd.bytes)*8};
        p.take = state == Receive && !flush;
        if (write == IssueWrite) p.write = wr;
        p.send = write == Send;
        p.last = left <= 8;
        p.keep = p.last && left == 4 ? 15 : 255;
        p.respond = write == Response || (input != Pool && write == Send && !responded);
    }
    void issue(Request r) {
        wr = r;
        write = IssueWrite;
        left = r.bytes;
        responded = false;
    }
    void next_output() {
        offset += block();
        if (offset == d->k) {
            offset = 0;
            if (d->op == 4) { state = Done; return; }
            if (++ox == d->ow) { ox = 0; ++oy; }
            if (oy == d->oh) { state = Done; return; }
        }
        state = Window;
    }
    void received() {
        state = Read;
        if (input == Pool) {
            x += rd.bytes/block();
            if (x == x1) { ++y; x = x0; }
            if (y != y1) row();
            else {
                issue({d->c + (oy*d->ow+ox)*d->k+offset, block()});
                state = Drain;
            }
        } else if (input == A) {
            input = B;
            rd = {d->b+offset, rd.bytes};
        } else {
            if (input == B) {
                issue({d->c+offset, rd.bytes});
                offset += rd.bytes;
            }
            input = A;
            if (offset == d->m) state = Drain;
            else rd = {d->a+offset, min<Count>(128,d->m-offset)};
        }
    }
    void tick(Fires f) {
        if (state == Drain && write == Idle) state = Done;
        if (f.response) responded = true;
        if (f.write) write = Send;
        if (f.send) {
            if (left > 8) left -= 8;
            else write = responded ? Idle : Response;
        }
        if (write == Response && responded) write = Idle;
        if (f.response && input == Pool) next_output();
        else if (state == Window) window();
        else if (f.read) state = Receive;
        else if (flush || (f.data && f.last)) {
            flush = !flush && (rd.addr & 4) && (rd.bytes & 4);
            if (!flush) received();
        }
    }
};
} // namespace cycle
