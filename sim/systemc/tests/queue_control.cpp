// Edge tests for the SC sequencer. Use real front-end transitions without
// a memory model so a fault or backpressure can land on an exact cycle.
#include "../frontend.cpp"
#include <cassert>

namespace {
constexpr unsigned high=0x80000000u;
Entry matrix(unsigned seq, unsigned a=128) {
    Config d{0x201,4,4,8,a,high,512,high,4096,0,8,8,4,8192};
    return Entry::compute(seq,Matrix,1,d);
}
Entry load(unsigned seq, unsigned dst=1024, unsigned src=0) {
    return Entry::transfer(seq,{32,dst,0,src,0,Load<<8});
}
void dependencies() {
    auto m=matrix(1);
    assert(Queues::compatible(m.job,Load,load(2,160).job)); // adjacent
    assert(!Queues::compatible(m.job,Load,load(2,152).job)); // WAR
    assert(!Queues::compatible(m.job,Load,load(2,1024,4096).job)); // RAW
    assert(!Queues::compatible(m.job,Load,load(2,512).job)); // live weights
    auto store=Entry::transfer(3,{32,4096,0,256,0,Store<<8});
    assert(store.job.conflicts(m.job)); // WAW
    store.job.c.base=8192;
    assert(store.job.conflicts(m.job)); // parameter read
    m.job.c.base|=local;
    assert(!Queues::compatible(m.job,Load,load(2).job)); // shared write port
    auto trans=Entry::transfer(1,{64,4096,0,2048,0,(Trans<<8)|1});
    assert(!Queues::compatible(m.job,Trans,trans.job));
    m.job.a.base=128; m.job.b.base=512; m.job.c.base=4096;
    assert(Queues::compatible(m.job,Trans,trans.job)); // DDR and L1M distinct
    Queues q;
    assert(q.push(matrix(1)) && q.push(matrix(2,1024)));
    assert(!q.push(matrix(3)) && q.full==1 && q.push(load(4)));
    assert(q.mask()==9 && q.blocked(*q.head(false))); // non-head reader
    q.pop(Matrix);
    assert(q.blocked(*q.head(false)) && q.head(true)->seq==2);
    q.pop(Matrix);
    assert(!q.blocked(*q.head(false)) && q.mask()==1);
}

void setup(Frontend& f) {
    Inputs reset{};
    reset.reset=true;
    f.tick(reset);
    auto& s=f.s;
    s.queued=true;
    s.phase=Frontend::Request;
    s.left=2;
    s.code={16384,64};
    s.pc=s.code.base;
}
void backpressure(Frontend& f) {
    setup(f);
    f.s.phase=Frontend::Decode;
    f.s.insn={0x4e500104,8}; // WAIT COMPUTE
    assert(f.q.push(matrix(1)) && f.q.push(load(2)));
    Inputs i{};
    i.format_ok=true;
    f.tick(i);
    assert(f.q.stage==Queues::Check && f.moving()==Load);
    f.tick(i);
    assert(f.q.stage==Queues::Offer);
    for (unsigned n=0;n<5;++n) {
        f.s.words[4]=n;
        f.tick(i);
        assert(f.s.active==matrix(1).words && !f.s.task && f.s.phase==Frontend::Decode);
    }
    i.cmd_ready=true;
    f.tick(i);
    assert(f.s.task && f.s.id==1);
    i.retired=true;
    f.tick(i);
    assert(!f.s.task && f.s.phase==Frontend::Decode);
    i.retired=false;
    f.tick(i);
    assert(f.s.phase==Frontend::Request && f.moving()==Load);
    f.s.phase=Frontend::Drain;
    f.tick(i);
    assert(f.busy());
    i.moved=true;
    f.tick(i);
    assert(f.s.overlapping==1 && f.s.both==1);
    i.moved=false;
    f.tick(i);
    assert(f.s.phase==Frontend::Done && !f.s.error);
}
void errors(Frontend& f) {
    setup(f);
    auto bad=matrix(1);
    bad.words[3]=0;
    assert(f.q.push(Entry::compute(1,Matrix,1,bad.words)));
    f.schedule();
    Inputs i{};
    i.ready=i.format_ok=i.cmd_ready=true;
    f.tick(i);
    assert(f.s.error && !f.s.task && f.s.phase==Frontend::Receive);
    i.rd_done=true;
    f.tick(i);
    assert(f.s.phase==Frontend::Drain);
    f.tick(i);
    assert(!f.busy() && f.s.error);
    setup(f);
    assert(f.q.push(load(1)) && f.q.push(matrix(2)));
    f.schedule();
    i={};
    i.fault=i.moved=true;
    f.tick(i);
    assert(!f.s.task && !f.moving() && f.s.error);
    f.tick({});
    assert(!f.busy() && f.s.id==0);
}
} // namespace

int sc_main(int, char**) {
    dependencies();
    Frontend f("frontend");
    backpressure(f);
    errors(f);
    std::puts("SC queue control PASS");
    return 0;
}
