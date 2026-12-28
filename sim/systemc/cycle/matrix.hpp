#pragma once
#include "operands.hpp"
#include <deque>
#include <optional>

namespace cycle {
struct Result {
    Count addr, rows, bytes, slot;
};

// Requests can run ahead of data. A bank remains locked until both the
// stream and the ordered response path have drained.
struct Writer {
    enum State { Idle, Active, Done } state = Idle;
    Result tile{};
    Count issued, sent, responses, left;
    bool pending;

    void accept(Result r) {
        state = Active;
        tile = r;
        issued = sent = responses = left = 0;
        pending = false;
    }
    void drive(const Layer &d, bool psum_alu, Port &p) const {
        if (state != Active) return;
        if (issued < tile.rows) p.write = {tile.addr + issued*d.c_stride, tile.bytes};
        p.respond = responses < tile.rows;
        p.send = sent < issued && left && !(pending && psum_alu);
        p.last = left <= 8;
        p.keep = left >= 8 ? 255 : (1u<<left)-1;
    }
    void tick(Fires f, bool psum_alu) {
        if (state == Done) { state = Idle; return; }
        if (state != Active) return;
        issued += f.write;
        responses += f.response;
        if (pending && !psum_alu) pending = false;
        if (f.send) {
            if (left <= 8) { ++sent; left = 0; }
            else left -= 8;
        }
        if (!left && sent < tile.rows) {
            pending = true;
            left = tile.bytes;
        }
        if (sent == tile.rows && responses == tile.rows) state = Done;
    }
};

class Engine {
    const Config &p;
    const Layer &d;
    Order order;
    Operands in;
    Writer out;
    std::deque<Result> snapshots;
    enum State { Launching, Running, Draining, Complete } state = Launching;
    enum Compute { Idle, Acquire, Start, Run, Update, WaitResult } cp = Idle;
    Tile t;
    Count core_end = 0, update = 0, capture = 0;
    bool header = false, records = false, waiting = false, pending = false;
    Request queued;

    bool final_k() const { return t.k+1 == order.kt; }
    Count slot() const { return (order.stationary_b ? t.m : t.n)%p.group; }
    Count cols() const { return min(p.cols,order.range.n-t.n*p.cols); }
    bool valid_params() const {
        return (!(d.flags&2) || header) && (!(d.flags&9) || records);
    }
    Result result() const {
        Count width = d.flags & 2 ? 1 : 4;
        Count x = order.range.n0+t.n*p.cols, y = order.range.m0+t.m*p.rows;
        return {d.c+y*d.c_stride+x*width, min(p.rows, order.range.m-t.m*p.rows),
                cols()*width, slot()};
    }
    void launch(Count now) {
        Count len = min(p.k_tile,d.k-t.k*p.k_tile);
        // Controller: clear, K issues, synchronous response, mesh drain,
        // optional row capture and the registered transition to DONE.
        core_end = now+len+2+(order.grouped || !t.k)+max<Count>(1,p.rows+p.cols-2)
                   +(!order.grouped && final_k() ? p.rows : 0);
        if ((d.flags & 9) && (order.grouped ? final_k() : !t.k)) {
            Count record = d.flags & 8 ? 12 : 4;
            queued = {d.param+16+(order.range.n0+t.n*p.cols)*record,cols()*record};
            records = false;
        }
    }
    bool psum_add() const {
        return cp == Update && t.k && update < 2*p.rows && update%2;
    }
public:
    Engine(const Config &cfg, const Layer &layer, TileRange range, Control &ctrl, int &rr)
        : p(cfg), d(layer), order(layer,range,cfg), in(rr) {
        if (d.flags&2) ctrl.request(Control::Header,d.param,d.flags&8 ? 4 : 2,3);
    }
    bool done() const { return state == Complete; }
    void drive(Count now, Port &port) {
        if (state == Running) in.drive(d,now,port);
        out.drive(d,psum_add(),port);
    }
    void tick(Count now, Fires f, Control &ctrl, Control::Kind ack, Probe &probe) {
        bool empty = out.state == Writer::Idle && snapshots.empty() && !pending && !waiting;
        bool schedule_done = false, acquire = false, matrix_done = false, retire = false;
        bool locked = out.state != Writer::Idle && slot() == out.tile.slot;
        bool writable = snapshots.size() < 2;
        bool accept = out.state == Writer::Idle && (order.grouped ? pending : !snapshots.empty());
        bool add = psum_add();
        if (queued && ctrl.kind == Control::None && ack == Control::None) {
            ctrl.request(Control::Records,queued.addr,queued.bytes/4,2);
            queued = {};
        }
        if (state == Launching) {
            if (!(d.flags&8) || header) {
                probe.events |= Schedule;
                state = Running;
            }
        } else if (state == Running) {
            schedule_done = order.empty() && in.phase == Operands::Idle && cp == Idle;
            if (cp == Idle && in.phase == Operands::Ready) cp = Acquire;
            else if (cp == Acquire) {
                acquire = true;
                t = in.tile;
                cp = Start;
            } else if (cp == Start) {
                launch(now);
                probe.tile = t.tag();
                probe.events |= Launch;
                cp = Run;
            } else if (cp == Run && now >= core_end) {
                if (now == core_end) probe.events |= CoreDone;
                if (!order.grouped) matrix_done = true;
                else if (!locked) { cp = Update; update = 0; }
            } else if (cp == Update) {
                if (update == (t.k ? 2 : 1)*p.rows) matrix_done = true;
                else {
                    probe.events |= !t.k || add ? PsumWrite : PsumRead;
                    ++update;
                }
            } else if (cp == WaitResult) {
                if (order.grouped) {
                    if (waiting && valid_params()) { pending = true; waiting = false; }
                    retire = accept;
                } else if (!capture) {
                    if (valid_params() && writable) capture = now+1+2*p.rows;
                } else if (capture == now) {
                    snapshots.push_back(result());
                    retire = true;
                }
                if (retire) {
                    probe.events |= Retired;
                    cp = Idle;
                }
            }
            if (matrix_done) {
                probe.events |= MatrixDone;
                cp = final_k() ? WaitResult : Idle;
                capture = 0;
                if (final_k() && order.grouped) {
                    pending = valid_params();
                    waiting = !pending;
                }
            }
            in.tick(d,p,order,now,f,acquire,matrix_done,probe);
            if (schedule_done) state = Draining;
        } else if (state == Draining) {
            if (!scheduler_reported) probe.events |= Scheduled;
            scheduler_reported = true;
            if (empty) state = Complete;
        }
        if (accept) {
            out.accept(order.grouped ? result() : snapshots.front());
            pending = false;
        } else {
            if (out.state == Writer::Done && !order.grouped) snapshots.pop_front();
            out.tick(f,add);
        }
        if (ack == Control::Header) header = true;
        if (ack == Control::Records) records = true;
    }
private:
    bool scheduler_reported = false;
};

// Frontend of conv_buf.sv. SRAM hits use the local synchronous port in
// Operands. Only fills and speculative weights use the external reader.
struct MatrixPath {
    enum State { Plan, LoadA, LoadB, Requesting, Receiving, IssueEngine, Run, Complete } state;
    const Config &p;
    const Layer &d;
    int &next_owner;
    std::optional<Engine> engine;
    Count h = 0, g = 0, ng = 0, nh = 0;
    Span old_a{}, old_b{};
    Request transfer;
    State after;
    bool drained = false, prefetched = false;

    MatrixPath(const Config &cfg, const Layer &layer, Control &ctrl, int &rr)
        : p(cfg), d(layer), next_owner(rr) {
        state = Plan;
        if (d.cached()) {
            nh = d.windows.size();
            ng = ceil_div(d.n,d.oc_tile);
        } else {
            state = Run;
            engine.emplace(p,d,TileRange{0,0,d.m,d.n},ctrl,next_owner);
        }
    }
    Span weights(Count group) const {
        Count n = group*d.oc_tile;
        return {d.b+n*d.b_stride, min(d.oc_tile,d.n-n)*d.b_stride};
    }
    void fill(Span r, State next) {
        transfer = {r.start,r.bytes};
        after = next;
        state = r.bytes ? Requesting : next;
    }
    bool done() const { return d.cached() ? state == Complete : engine->done(); }
    void drive(Count now, Port &port) {
        if (engine) engine->drive(now,port);
        if (state == Requesting) port.read = transfer;
        if (state == Receiving) port.take = true;
    }
    void tick(Count now, Fires f, Control &ctrl, Control::Kind ack, Probe &probe) {
        if (engine) {
            if (engine->done()) {
                probe.events |= EngineDone;
                drained = true;
                engine.reset();
            } else engine->tick(now,f,ctrl,ack,probe);
        }
        if (!d.cached()) return;
        switch (state) {
        case Plan: state = LoadA; break;
        case LoadA: {
            Span a = d.windows[h];
            if (a.start >= old_a.start && a.start-old_a.start < old_a.bytes) {
                Count skip = min(a.bytes,old_a.bytes-(a.start-old_a.start));
                a.start += skip;
                a.bytes -= skip;
            }
            old_a = d.windows[h];
            fill(a,LoadB);
            break;
        }
        case LoadB: {
            Span b = weights(g);
            if (old_b.start == b.start && old_b.bytes == b.bytes) state = IssueEngine;
            else if (prefetched) { prefetched = false; state = IssueEngine; }
            else fill(b,IssueEngine);
            old_b = b;
            break;
        }
        case Requesting: if (f.read) state = Receiving; break;
        case Receiving: if (f.data && f.last) state = after; break;
        case IssueEngine: {
            probe.events |= BufLaunch;
            Count m = h*d.tile_h*d.ow, n = g*d.oc_tile;
            TileRange t{m,n,min(d.tile_h*d.ow,d.m-m),min(d.oc_tile,d.n-n)};
            engine.emplace(p,d,t,ctrl,next_owner);
            drained = false;
            if (d.prefetch && !prefetched && g+1 < ng) {
                prefetched = true;
                fill(weights(g+1),Run);
            } else state = Run;
            break;
        }
        case Run:
            if (drained) {
                if (d.outer) { if (++h == nh) { ++g; h = 0; } }
                else if (++g == ng) { ++h; g = 0; }
                state = (h == nh || g == ng) ? Complete : Plan;
            }
            break;
        case Complete: break;
        }
    }
};
} // namespace cycle
