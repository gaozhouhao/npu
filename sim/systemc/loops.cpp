// Cycle model for event MATRIX. Only one P1 context and one outstanding
// request on each operand reader. Both requests use the same address cursor.
#include "issue.hpp"
#include <systemc>
#include <svdpi.h>
#include <cstdio>

namespace {
using sc_dispatch::Loop;

struct Cursor {
    unsigned outer=0, base=0, k=0, slot=0;
};

// Each group holds one resident operand over its slots. K is innermost
// when group=1. A short final group never executes padded slots.
struct Schedule : Loop {
    unsigned inner() const { return resident==2 ? mt : nt; }
    bool valid(Cursor c) const { return c.outer < (resident==2 ? nt : mt); }
    unsigned width(Cursor c) const { return std::min(group, inner()-c.base); }
    unsigned m(Cursor c) const { return resident==2 ? c.base+c.slot : c.outer; }
    unsigned n(Cursor c) const { return resident==2 ? c.outer : c.base+c.slot; }
    unsigned size(Cursor c) const { return c.k+1==kt ? tail : 256; }
    Cursor following(Cursor c) const {
        c.slot=0;
        if (++c.k==kt) {
            c.k=0;
            c.base+=group;
            if (c.base>=inner()) { c.base=0; ++c.outer; }
        }
        return c;
    }
    Cursor advance(Cursor c) const {
        if (c.slot+1==width(c)) return following(c);
        ++c.slot;
        return c;
    }
};

struct Reader {
    enum State { Empty, Request, Loading, Ready } state=Empty;
    void tick(bool accepted, bool complete) {
        if (accepted) {
            if (state!=Request) SC_REPORT_FATAL("loop","spurious load acceptance");
            state=Loading;
        }
        if (complete) {
            if (state!=Loading) SC_REPORT_FATAL("loop","spurious load completion");
            state=Ready;
        }
    }
    void request() { if (state==Empty) state=Request; }
    void consume() {
        if (state!=Ready) SC_REPORT_FATAL("loop","operand consumed before completion");
        state=Empty;
    }
};

struct Controller {
    Schedule p{};
    Cursor next{}, load{}, run{}, ahead{};
    Reader a{}, b{};
    bool busy=false, done=false, filling=false, got_a=false, got_b=false;
    enum Phase { Idle, Launch, Run, Psum, Writeback } phase=Idle;
    unsigned early=0, hits=0, starts=0;
    bool need_a() const { return p.resident!=1 || !load.slot; }
    bool need_b() const { return p.resident!=2 || !load.slot; }
    bool final_k() const { return run.k+1==p.kt; }

    void tick(bool accept_a, bool accept_b, bool loaded_a, bool loaded_b,
              bool grant_a, bool grant_b, bool operands, bool matrix, bool written) {
        done=false;
        if (!busy) return;
        a.tick(accept_a,loaded_a);
        b.tick(accept_b,loaded_b);
        if (!filling && !p.valid(next) && phase==Idle) {
            if (a.state!=Reader::Empty || b.state!=Reader::Empty ||
                starts!=uint64_t(p.mt)*p.nt*p.kt)
                SC_REPORT_FATAL("loop","incomplete loop or speculative read past end");
            busy=false;
            done=true;
            std::printf("SC_LOOP,mt=%u,nt=%u,kt=%u,resident=%u,group=%u,lead=%u,"
                        "starts=%u,early=%u,hits=%u\n",
                        p.mt,p.nt,p.kt,p.resident,p.group,p.lead,starts,early,hits);
            return;
        }

        if (!filling && p.valid(next)) {
            filling=true;
            load=next;
            next=p.advance(load);
            if (!load.slot && (a.state==Reader::Ready || b.state==Reader::Ready)) ++hits;
            if (need_a()) a.request();
            if (need_b()) b.request();
        }

        // Start the next resident read only once, even across stalls. The
        // stream request for the immediately following slot has priority.
        if (phase==Launch) {
            ++starts;
            const auto length=p.width(run);
            if (p.lead>1 && run.slot+std::min(length,p.lead)==length && length>1) {
                ahead=p.following(run);
                if (p.valid(ahead)) {
                    auto& r=p.resident==1 ? a : b;
                    if (r.state!=Reader::Empty) SC_REPORT_FATAL("loop","second lookahead");
                    r.request();
                    ++early;
                }
            }
        }

        got_a|=grant_a;
        got_b|=grant_b;
        const bool advance=phase==Idle || (phase==Psum && matrix && !final_k()) ||
                           (phase==Writeback && written);
        if (advance && got_a && got_b) {
            if (!filling) SC_REPORT_FATAL("loop","grant without tile");
            if (need_a()) a.consume();
            if (need_b()) b.consume();
            run=load;
            got_a=got_b=filling=false;
            phase=Launch;
        } else if (phase==Launch) phase=Run;
        else if (phase==Run && operands) {
            phase=!matrix ? Psum : final_k() ? Writeback : Idle;
        } else if (phase==Psum && matrix) phase=final_k() ? Writeback : Idle;
        else if (phase==Writeback && written) phase=Idle;
    }

    void outputs(svBitVecVal* out) const {
        // K and K-size are common to A and B. Never present two different
        // coordinates together. Both readers latch coordinates at acceptance.
        bool ra=a.state==Reader::Request, rb=b.state==Reader::Request;
        if (ra && rb) { ra=need_a(); rb=need_b(); }
        const auto c=(ra && !need_a()) || (rb && !need_b()) ? ahead : load;
        const bool last=run.slot+1==p.width(run);
        out[0]=p.m(c) | (p.n(c)<<16);
        out[1]=c.k | (p.size(c)<<16);
        out[2]=p.m(run) | (p.n(run)<<16);
        out[3]=p.size(run);
        out[4]=busy | (done<<1) | (ra<<2) | (rb<<3) |
            ((filling && phase!=Run && phase!=Launch)<<4) |
            ((!need_a() || a.state==Reader::Ready)<<5) |
            ((!need_b() || b.state==Reader::Ready)<<6) |
            (got_a<<7) | (got_b<<8) | ((phase==Run)<<9) |
            ((last || p.resident!=1)<<10) | ((last || p.resident!=2)<<11) |
            ((phase==Launch)<<12) | ((run.k==0)<<13) | (final_k()<<14);
    }
};
}

extern "C" void sc_loop_tick(svBit reset, svBit start, svBit aa, svBit ba,
        svBit ad, svBit bd, svBit ag, svBit bg, svBit operands, svBit matrix,
        svBit written, svBitVecVal* out) {
    static Controller c;
    if (reset || start) {
        c={};
        if (!reset) {
            static_cast<Loop&>(c.p)=sc_dispatch::active_loop();
            c.busy=true;
        }
    } else c.tick(aa,ba,ad,bd,ag,bg,operands,matrix,written);
    c.outputs(out);
}
