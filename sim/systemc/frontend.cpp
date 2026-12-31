#include <systemc>
#include "svdpi.h"
#include "operands.hpp"
#include <algorithm>
#include "issue.hpp"
#include "events.hpp"
#include <cstdio>
#include <memory>

namespace {
using namespace sc_dispatch;
EventInputs extra{};

struct Inputs {
    bool reset, start;
    u64 base;
    unsigned count;
    bool ready, valid, last, rd_done, rd_error;
    unsigned data;
    bool cmd_ready, format_ok, retired, moved, fault;
    u64 pool_last;
};

struct Frontend : sc_core::sc_module {
    explicit Frontend(sc_core::sc_module_name n) : sc_module(n) {}
    enum Phase { Idle, Request, Receive, Decode, Issue, Drain, Done };
    struct State {
        Phase phase = Idle;
        Region code{};
        u64 pc = 0;
        unsigned left=0, pos=0, id=0, task=0;
        bool error=false, config=false, reject=false, queued=false, events=false;
        std::array<unsigned,8> insn{};
        Config words{}, active{};
        Job job{};
        Transfer move{};
        unsigned fetched=0, loads=0, overlapping=0;
        u64 wait_cycles=0, cycles=0, both=0, fetch_busy=0, config_busy=0;
    } s;
    Queues q;
    Events ev;
    MoveCursor cursor;
    bool strided() const { return op()>=Load && op()<=Trans && (mode()&128); }

    unsigned op() const { return s.insn[0]&255; }
    unsigned mode() const { return s.insn[1]; }
    u64 src() const { return pair(&s.insn[2]); }
    u64 dst() const { return pair(&s.insn[4]); }
    unsigned size() const { return s.insn[6]; }
    unsigned moving() const { return s.move[5]>>8; }
    bool compute() const { return op()>=Matrix && op()<=Gemv; }
    unsigned pending() const {
        return (s.task || ev.running ? 8u : 0u) | (moving() ? 1u<<(moving()-1) : 0u);
    }
    bool busy() const { return s.phase!=Idle && s.phase!=Done; }
    bool valid_insn() const {
        if ((s.insn[0]>>8)!=0x4e5001 || (mode()>255 && !strided()) ||
                (s.left==1)!=(op()==End)) return false;
        if (s.events && (compute() || (op()>=Load && op()<=Trans))) {
            if (ev.defined>=32 || (s.insn[7]>>ev.defined)) return false;
        } else if (s.insn[7]) return false;
#ifdef SC_EVENTS
        if (s.fetched==1 && (op()!=Queue || mode()!=1)) return false;
#endif
        if (strided()) return s.events;  // Check all spans at enqueue.
        const Region from{src(),size()}, to{dst(),size()};
        const bool aligned=size() && !((src()|dst()|size())&7);
        const bool clean=!src() && !dst() && !size();
        switch (op()) {
        case Load: return aligned && !mode() && src()+from.size<=local && dst()+to.size<=capacity;
        case Store: return aligned && !mode() && src()+from.size<=capacity &&
                           dst()+to.size<=local && to.separate(s.code);
        case Trans: return aligned && src()+from.size<=capacity && dst()+to.size<=capacity &&
                    from.separate(to) && ((mode()==1 && !(size()%64)) ||
                    ((mode()==2 || mode()==3) && !(size()%32)) ||
                    (pe4_enabled && mode()>=4 && mode()<=35 && !(size()%(32*(mode()-3)))));
        case Wait: return clean && mode() && mode()<16 && (!s.events || mode()==15);
        case Queue:
#ifdef SC_EVENTS
            return s.fetched==1 && clean && mode()==1;
#else
            return pe4_enabled && s.fetched==1 && clean && !mode();
#endif
        case End: return clean && !mode();
        default: return compute() && (!mode() || (pe4_enabled &&
                        ((op()==Matrix && mode()<=2) || (op()==Gemv && mode()==1)))) &&
                        ((!dst() && !size()) || (s.events && op()==Matrix && (size()>>13)==1)) &&
                        !(src()&7) && src()<=local-64;
        }
    }
    void advance() {
        s.left--; s.pc+=32; s.config=false; s.phase=Request;
    }
    void fail() { s.error=true; s.phase=Drain; }

    Transfer transfer() const {
        return {size(),s.insn[4],s.insn[5],s.insn[2],s.insn[3],op()<<8|mode()};
    }
    bool config_dirty() const {
        const Region config{src(),64};
        return ((s.task || q.stage!=Queues::Free) && !s.job.c.separate(config)) ||
               (moving() && !q.transfer.c.separate(config)) || q.writes(config);
    }
    void prepare(const Entry& e) {
        // Pin the whole command from validation through retirement. Fetch
        // may now overwrite s.words without changing the active PE layout.
        q.opcode=e.op;
        q.packed=e.op==Matrix && e.mode!=0;
        q.stage=Queues::Check;
        s.active=e.words;
        s.job=e.job;
        s.job.dot4=e.op==Gemv && e.mode==1;
        if (q.packed) {
            s.job.packed_b=e.words[3];
            if (e.mode==1) s.job.packed_a=e.words[3];
        }
        q.pop(e.op);
    }
    void issue_move(const Entry& e) {
        cursor={};
        s.move=e.move;
        q.transfer=e.job;
        s.loads+=e.op==Load;
        q.counted_load=false;
        q.pop(e.op);
    }
    void schedule() {
        if (!q.waiting) return;
        const bool occupied=s.task || q.stage!=Queues::Free;
        if (s.events) {
            const auto* e=ev.select(q,occupied,moving(),extra);
            if (!e) return;
            if (e->op==Add) {
                ev.add.entry=*e;
                ev.stage=Queues::Check;
                q.pop(Add);
            } else if (e->op>=Matrix) {
                ev.main.entry=*e;
                prepare(*e);
            } else {
                ev.move={*e,s.cycles};
                issue_move(*e);
            }
            return;
        }
        const auto* calc=occupied ? nullptr : q.head(true);
        const auto* move=moving() ? nullptr : q.head(false);
        if (calc && move) {
            // Both slots idle. Reserve the oldest first so the other
            // cannot block it, even in the presence of a port conflict.
            if (calc->seq<move->seq) { prepare(*calc); calc=nullptr; }
            else { issue_move(*move); move=nullptr; }
        }
        if (calc && !q.blocked(*calc) &&
            (!moving() || Queues::compatible(calc->job,moving(),q.transfer)))
            prepare(*calc);
        if (move && !q.blocked(*move) &&
            ((!s.task && q.stage==Queues::Free) || Queues::compatible(s.job,move->op,move->job)))
            issue_move(*move);
    }
    void accept(const Inputs& i) {
        if (ev.stage==Queues::Check) {
            if (!extra.format_ok || !ev.add.entry.job.allowed(s.code)) s.error=true;
            else ev.stage=Queues::Offer;
        } else if (ev.stage==Queues::Offer && extra.ready && extra.format_ok) {
            ++s.id;
            ev.stage=Queues::Free;
            ev.running=true;
            ev.add.start=s.cycles;
        }
        if (q.stage==Queues::Check) {
            if (q.opcode==Pool) s.job=Job(s.active,Pool,i.pool_last);
            if (!i.format_ok || !s.job.allowed(s.code) ||
                (q.packed && !s.job.packed_format(s.active))) {
                s.error=true;
                return;
            }
            q.stage=Queues::Offer;
        } else if (q.stage==Queues::Offer && i.cmd_ready && i.format_ok) {
            s.task=s.job.header(s.id++ & 65535);
            if (s.events) ev.main.start=s.cycles;
            q.stage=Queues::Free;
        }
    }

    void tick(const Inputs& i) {
        if (i.reset) { if (s.queued) q={}; ev={}; s={}; return; }
        if (!busy()) {
            if (!i.start) { s.phase=Idle; return; }
            if (s.queued) q={};
            ev={};
            s={}; s.pc=i.base; s.left=i.count;
            s.code={i.base,Wide(i.count)*32};
            if (!i.count || (i.base&7) || i.base+s.code.size>local) fail();
            else s.phase=Request;
            return;
        }
        ++s.cycles;
        // Pending is sampled BEFORE completions. This matters on the last
        // cycle of a WAIT and when a slot retires in the issue cycle.
        const auto slots=pending() | (s.queued && !s.error ? q.mask() | (ev.occupied()?8u:0u) : 0u);
        s.both+=(s.task || ev.running) && moving();
        if (s.queued && s.task && moving()==Load && !q.counted_load) {
            ++s.overlapping;
            q.counted_load=true;
        }
        if ((s.task || ev.running || moving()) && (s.phase==Request || s.phase==Receive)) {
            ++s.fetch_busy;
            s.config_busy+=s.config;
        }
        bool completed=i.moved;
        if (s.events) {
            const auto& move=ev.move.entry;
            if (i.moved && !i.fault && !s.error && cursor.next(move.plan,move.move,s.move))
                completed=false;
            const bool matrix=s.task && q.opcode==Matrix;
            ev.matrix_busy+=matrix;
            ev.add_busy+=ev.running;
            ev.overlap+=matrix && ev.running;
            if (!i.fault && !s.error) {
                if (i.retired) ev.retire(ev.main,s.cycles);
                if (extra.retired) ev.retire(ev.add,s.cycles);
                if (completed) ev.retire(ev.move,s.cycles);
            }
            if (extra.retired) ev.running=false;
        }
        if (i.retired) s.task=0;
        if (completed) s.move={};
        if (s.queued && !s.error && !i.fault) accept(i);
        // A local validation error can coincide with an accepted fetch.
        // External faults mask mem_read_req in the adapter, local ones do not.
        if (s.queued && s.error && s.phase!=Receive && !(s.phase==Request && i.ready)) fail();
        if (i.fault) {
            s.error=true;
            if (s.phase!=Receive && s.phase!=Drain) { fail(); return; }
        }
        switch (s.phase) {
        case Request:
            if (i.ready) { s.phase=Receive; s.pos=0; }
            break;
        case Receive: {
            const unsigned beats=s.config ? 16 : 8, pos=s.pos;
            if (i.valid) {
                if (pos>=beats || i.last!=(pos+1==beats)) s.error=true;
                if (s.config) s.words[pos%16]=i.data;
                else s.insn[pos%8]=i.data;
                ++s.pos;
            }
            if (i.rd_done) {
                if (s.error || i.rd_error || pos!=beats) fail();
                else if (s.config) {
                    s.phase=Issue;
                } else { s.phase=Decode; ++s.fetched; }
            }
            break;
        }
        case Decode:
            if (!valid_insn()) fail();
            else if (op()==Queue) { s.queued=true; s.events=mode()==1; advance(); }
            else if (op()==End) s.phase=Drain;
            else if (op()==Wait) {
                if (!(slots&mode())) {
                    if (s.events) ev.defined=ev.done=0;
                    advance();
                }
                else ++s.wait_cycles;
            } else if (compute()) {
                if (!s.queued || s.events || !config_dirty()) { s.config=true; s.phase=Request; }
            }
            else s.phase=Issue;
            break;
        case Issue:
            if (s.queued) {
                auto packet=transfer();
                MovePlan plan;
                if (strided() && !plan.decode(s.insn.data(),packet,s.code)) { fail(); break; }
                auto e=compute() ? Entry::compute(s.fetched,op(),mode(),s.words)
                                 : Entry::transfer(s.fetched,packet);
                e.plan=plan;
                if (op()==Matrix && !e.loop.decode(&s.insn[4],s.words)) { fail(); break; }
                if (s.events ? ev.push(q,e,s.insn[7]) : q.push(e)) advance();
                break;
            }
            if (slots&7) break;
            if (compute()) {
                if (slots&8) break;
                if (s.reject || !i.format_ok) { fail(); break; }
                if (!i.cmd_ready) break;
                s.job=Job(s.words,op(),i.pool_last);
                s.job.dot4=op()==Gemv && mode()==1;
                if (op()==Matrix && mode()) {
                    s.job.packed_b=s.words[3];
                    if (mode()==1) s.job.packed_a=s.words[3];
                }
                s.task=s.job.header(s.id++ & 65535);
                s.active=s.words;
            } else {
                if ((slots&8) && (op()!=Load || !s.job.can_prefetch(src(),dst(),size()))) break;
                s.move=transfer();
                s.loads+=op()==Load;
                s.overlapping+=bool(slots&8);
            }
            advance();
            break;
        case Drain:
            if (!slots) s.phase=Done;
            break;
        default: fail();
        }
        if (s.queued) {
            if (!s.error) schedule();
            else q.stage=ev.stage=Queues::Free;
            return;
        }
        // A config may be fetched behind another task. Validate it only
        // when its descriptor is presented to the shared decoder.
        if (s.phase==Issue && compute() && !s.task) {
            const Job job(s.words,op(),i.pool_last);
            s.reject=!job.allowed(s.code) || (op()==Matrix && mode() && !job.packed_format(s.words));
        }
    }
};
std::unique_ptr<Frontend> frontend;
}

unsigned sc_pe4_pitch(bool weights) {
    const auto& s=frontend->s;
    return s.task ? (weights ? s.job.packed_b : s.job.packed_a) : 0;
}

void init_frontend() { frontend=std::make_unique<Frontend>("frontend"); }

void report_frontend() {
    auto& s=frontend->s;
    const auto& ev=frontend->ev;
    if (s.events)
        std::printf("SC_EVENTS,gemm_add=%llu,matrix_busy=%llu,add_busy=%llu\n",
            (unsigned long long)ev.overlap,(unsigned long long)ev.matrix_busy,
            (unsigned long long)ev.add_busy);
    std::printf("SYSTEMC_FRONTEND cycles=%llu fetched=%u compute=%u loads=%u concurrent_loads=%u wait_cycles=%llu\n",
        (unsigned long long)s.cycles, s.fetched, s.id, s.loads, s.overlapping, (unsigned long long)s.wait_cycles);
    const auto& q=frontend->q;
    std::printf("SC_PIPELINE,move_compute=%llu,fetch_overlap=%llu,config_overlap=%llu\n",
        (unsigned long long)s.both,(unsigned long long)s.fetch_busy,(unsigned long long)s.config_busy);
    if (s.queued)
        std::printf("SC_QUEUES,depth=%u,peak=%u,load=%u,store=%u,trans=%u,matrix=%u,add=%u,pool=%u,gemv=%u,"
                    "full_cycles=%llu\n",
            q.depth,q.high,q.peak[0],q.peak[1],q.peak[2],q.peak[3],q.peak[4],q.peak[5],q.peak[6],
            (unsigned long long)q.full);
    if (s.error || s.left!=1 || frontend->pending() || frontend->busy() || q.mask() || ev.occupied())
        SC_REPORT_FATAL("frontend","incomplete or failed program");
}

#ifdef SC_EVENTS
const sc_dispatch::Loop& sc_dispatch::active_loop() {
    return frontend->ev.main.entry.loop;
}

extern "C" void sc_event_inputs(svBit ready, svBit format_ok, svBit retired, svBit serialize,
        svBit serial_p4, svBit serial_trans) {
    extra={bool(ready),bool(format_ok),bool(retired),bool(serialize),bool(serial_p4),bool(serial_trans)};
}
extern "C" void sc_event_outputs(unsigned* id, unsigned* aid, svBit* valid, svBitVecVal* words,
        svBit* shared, svBit* planned) {
    const auto& ev=frontend->ev;
    *planned=ev.main.entry.loop.enabled();
    const auto& job=ev.main.entry.job;
    *shared=!extra.serial_p4 && (frontend->s.task || frontend->q.stage!=Queues::Free)
        && ev.main.entry.op==Matrix && (job.a.base>=local || job.b.base>=local || job.c.base>=local);
    *id=ev.main.entry.config_id;
    *aid=ev.add.entry.config_id;
    *valid=!frontend->s.error && ev.stage==Queues::Offer;
    const auto& cmd=ev.add.entry.words;
    std::copy(cmd.begin(),cmd.end(),words);
}
extern "C" void sc_read_owner(svBit rst, svBit add, svBit valid, svBit ready, svBit last,
        svBit* held, svBit* prefer) {
    static Owner owner;
    owner.tick(rst,add,valid,ready,last,true,held,prefer);
}
extern "C" void sc_write_owner(svBit rst, svBit add, svBit valid, svBit ready, svBit response,
        svBit* held, svBit* prefer) {
    static Owner owner;
    owner.tick(rst,add,valid,ready,response,false,held,prefer);
}
#endif

extern "C" void sc_frontend_tick(svBit reset, svBit start, unsigned long long base, unsigned count,
        svBit ready, svBit valid, svBit last, svBit rd_done, svBit rd_error, unsigned data,
        svBit cmd_ready, svBit format_ok, svBit retired, svBit moved, svBit fault,
        unsigned long long pool_last, unsigned* flags, unsigned long long* addr,
        svBitVecVal* command, unsigned* header, svBitVecVal* move) {
    auto& f=*frontend;
    f.tick({bool(reset),bool(start),base,count,bool(ready),bool(valid),bool(last),bool(rd_done),
            bool(rd_error),data,bool(cmd_ready),bool(format_ok),bool(retired),bool(moved),bool(fault),pool_last});
    const auto& s=f.s;
    const bool offer=s.queued ? !s.error && f.q.stage==Queues::Offer :
        s.phase==Frontend::Issue && f.compute() && !s.reject && !f.pending();
    const unsigned opcode=s.queued ? f.q.opcode : f.op();
    // Keep the selected GEMV implementation stable while the next instruction is fetched.
    const bool dot4=(s.task || s.queued) ? s.job.dot4 : opcode==Gemv && f.mode()==1;
    *flags=(dot4<<7) | f.busy() | ((s.phase==Frontend::Done)<<1) | (s.error<<2) |
        ((s.phase==Frontend::Request)<<3) | (offer<<4) |
        ((s.task ? s.job.gemv : opcode==Gemv)<<5) | (s.config<<6) | (opcode<<8);
    *addr=s.config ? f.src() : s.pc;
    *header=s.task;
    const auto& cmd=(s.task || s.queued) ? s.active : s.words;
    std::copy(cmd.begin(),cmd.end(),command);
    std::copy(s.move.begin(),s.move.end(),move);
}
