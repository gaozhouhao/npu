// One P1 DOT4. Only pipeline registers and ownership live here. Both
// operand arrays are the PE4 SRAMs in operands.cpp, with a 32-bit read
// port per operand and a separate 64-bit fill into the inactive B slot.
#include "operands.hpp"
#include "issue.hpp"
#include <systemc>
#include <svdpi.h>
#include <algorithm>
#include <array>
#include <cstdio>
#include <memory>

namespace {
using sc_dispatch::pair;
using sc_dispatch::u64;
constexpr unsigned slot_bytes = 1024;

struct Dot4 : sc_core::sc_module {
    explicit Dot4(sc_core::sc_module_name n) : sc_module(n) {}
    enum State { Idle, Request, Receive, Discard, Flush, Write, Data, Response, Next, Done };
    enum Kind { Header, Vector, Params, Weights };
    struct {
        State state=Idle;
        Kind kind=Header;
        bool error=false, acknowledged=false;
        u64 a=0, b=0, c=0, params=0, output=0;
        unsigned k=0, remaining=0, beat=0, zp=0, channel=0;
        std::array<unsigned,24> records{};  // up to eight (bias, multiplier, shift)
        unsigned filled=0, consumed=0, index=0; // slot sequence and 32-bit read offset
        unsigned valid=0, last=0, x=0, w=0;
        int products[4]{}, pairs[2]{}, dot=0, accumulator=0, sum=0;
    } s;
    unsigned long long steps=0, a_words=0, b_words=0, tiles=0, overlap=0, wait=0;

    unsigned long long weight_requests=0, credit_wait=0;

    unsigned chunks_per_channel() const { return (s.k+slot_bytes-1)/slot_bytes; }
    unsigned chunk_bytes(unsigned seq) const {
        return std::min(slot_bytes,s.k-(seq%chunks_per_channel())*slot_bytes);
    }
    unsigned channels() const { return std::min(8u,s.remaining); }
    unsigned bytes() const {
        switch (s.kind) {
        case Header: return 16;
        case Vector: return s.k;
        case Params: return 12*channels();
        case Weights: return chunk_bytes(s.filled);
        }
        return 0;
    }
    u64 address() const {
        return s.kind==Vector ? s.a : s.kind==Weights ? s.b : s.params;
    }
    // Single outstanding tensor request. Only offer a weight block if the
    // destination slot is free. Receive reserves filled%2 until its last
    // beat, even if the reader pauses. No downstream credit check mid-burst.
    bool request() const {
        return s.state==Request && (s.kind!=Weights || s.filled-s.consumed<2);
    }
    bool ready() const { return s.state==Receive || s.state==Discard; }
    bool rsp_ready() const {
        return (s.state==Data || s.state==Response) && !s.acknowledged;
    }
    unsigned flags() const {
        return (s.state==Idle) | ((s.state!=Idle && s.state!=Done)<<1) |
               ((s.state==Done)<<2) | (s.error<<3) | (request()<<4) |
               (ready()<<5) | ((s.state==Write)<<6) | ((s.state==Data)<<7) |
               (rsp_ready()<<8) | (channels()<<9);
    }
    static int lane(unsigned x, unsigned i) {
        return int(((x>>(8*i))&255u)^128u)-128;
    }
    // Tick back to front. Synchronous SRAM -> products -> pairs -> dot
    // -> INT32 accumulate -> shared combinational requant + byte capture.
    void compute(bool fill, unsigned result) {
        if (s.last & 16) {
            if (s.channel>=channels()) SC_REPORT_FATAL("dot4","excess result");
            const unsigned* rec=&s.records[3*s.channel];
            s.error |= (rec[1]>>31) || rec[2]>62;
            s.output |= u64(result) << (8*s.channel++);
        }
        if (s.valid & 8) {
            s.accumulator+=s.dot; // K <= 2048, so INT8 products cannot overflow INT32
            if (s.last & 8) {
                s.sum=s.accumulator;
                s.accumulator=0;
            }
        }
        if (s.valid & 4) s.dot=s.pairs[0]+s.pairs[1];
        if (s.valid & 2)
            for (unsigned i=0;i<2;++i) s.pairs[i]=s.products[2*i]+s.products[2*i+1];
        if (s.valid & 1)
            for (unsigned i=0;i<4;++i) s.products[i]=lane(s.x,i)*lane(s.w,i);

        const bool issue=s.consumed<s.filled;
        bool end=false;
        if (issue) {
            const unsigned b=s.consumed%2;
            // A stays resident for all channels. B alternates even if the
            // whole channel fits in one bank. Neither crosses an OC boundary.
            const unsigned a=s.consumed%chunks_per_channel();
            const unsigned pitch=chunk_bytes(s.consumed)/4;
            if (fill && b==s.filled%2) SC_REPORT_FATAL("dot4","single-port B conflict");
            s.x=operand_read(false,a,s.index,pitch);
            s.w=operand_read(true,b,s.index,pitch);
            ++steps;
            overlap+=fill;
            if (++s.index==pitch) {
                end=(a*slot_bytes+4*pitch==s.k);
                ++s.consumed;
                s.index=0;
            }
        } else if (s.state==Receive || (s.state==Request && s.filled)) ++wait;
        s.valid=((s.valid<<1)|issue)&31;
        s.last=((s.last<<1)|end)&31;
    }

    // Advance the fill pointer only on a real 64-bit data handshake.
    void receive(u64 data, bool last, bool fault) {
        const unsigned lo=unsigned(data), hi=unsigned(data>>32);
        const bool bad_header=s.kind==Header && (s.beat==0 ? (lo>>31) || hi>62 :
            lo+128u>255u || hi+128u>255u);
        if (fault || bad_header || last!=(s.beat==(bytes()-1)/8)) {
            s.error=true;
            s.state=last ? Done : Discard;
            return;
        }
        switch (s.kind) {
        case Header:
            if (last) { s.zp=hi; s.params+=16; s.kind=Vector; }
            break;
        case Vector:
            operand_write(false,s.beat/128,s.beat%128,data);
            ++a_words;
            if (last) s.kind=Params;
            break;
        case Params:
            s.records.at(2*s.beat)=lo;
            s.records.at(2*s.beat+1)=hi;
            if (last) {
                s.kind=Weights;
                s.filled=s.consumed=s.index=s.channel=0;
                s.output=0;
            }
            break;
        case Weights:
            if (s.filled-s.consumed>=2) SC_REPORT_FATAL("dot4","B slot already in use");
            operand_write(true,s.filled%2,s.beat,data);
            ++b_words;
            if (last) {
                s.b+=bytes();
                ++s.filled;
                ++tiles;
                if (s.filled==channels()*chunks_per_channel()) s.state=Flush;
            }
            break;
        }
        ++s.beat;
        if (last && s.state!=Flush) s.state=Request;
    }
    void tick(bool reset, bool launch, const unsigned* cmd, bool req, bool valid,
              bool last, bool fault, u64 data, bool wreq, bool sent, bool rsp,
              bool rsp_error, unsigned result) {
        if (reset) {
            s={};
            steps=a_words=b_words=tiles=overlap=wait=weight_requests=credit_wait=0;
            return;
        }
        // Sample the old credit before compute potentially frees a bank.
        const bool take=valid && ready();
        const bool post=req && request();
        if (rsp && rsp_ready()) {
            s.acknowledged=true;
            s.error |= rsp_error;
        }
        switch (s.state) {
        case Idle:
            if (launch) {
                s={};
                s.remaining=cmd[2]; s.k=cmd[3];
                s.a=pair(cmd+4); s.b=pair(cmd+6); s.c=pair(cmd+8); s.params=pair(cmd+13);
                s.state=Request;
            }
            break;
        case Request:
            // The consumer runs even while DMA waits for a free slot or
            // request acceptance. A slot freed now is usable next cycle.
            if (s.kind==Weights) {
                credit_wait+=!request();
                compute(false,result);
                weight_requests+=post;
            }
            if (post) { s.beat=0; s.state=Receive; }
            break;
        case Receive:
            if (s.kind==Weights) compute(take,result);
            if (take) receive(data,last,fault);
            break;
        case Discard:
            if (take && last) s.state=Done;
            break;
        case Flush:
            compute(false,result);
            if (s.channel==channels()) {
                if (s.filled!=s.consumed || s.index || s.valid)
                    SC_REPORT_FATAL("dot4","incomplete drain");
                s.acknowledged=false;
                s.state=s.error ? Done : Write;
            }
            break;
        case Write:
            if (wreq) s.state=Data;
            break;
        case Data:
            if (sent) s.state=s.acknowledged ? Next : Response;
            break;
        case Response:
            if (s.acknowledged) s.state=Next;
            break;
        case Next:
            if (s.error || s.remaining<=8) s.state=Done;
            else {
                s.remaining-=8; s.params+=96; s.c+=8;
                s.kind=Params; s.state=Request;
            }
            break;
        case Done: s.state=Idle; break;
        }
    }
};
std::unique_ptr<Dot4> dot;
} // namespace

void init_dot4() { dot=std::make_unique<Dot4>("dot4"); }
void report_dot4() {
    if (dot->s.state!=Dot4::Idle) SC_REPORT_FATAL("dot4","unfinished P1 task");
    if (dot->steps)
        std::printf("SC_DOT4,macs=%llu,steps=%llu,a_words=%llu,b_words=%llu,tiles=%llu,overlap=%llu,wait=%llu,"
                    "weight_requests=%llu,credit_wait=%llu\n",
            4*dot->steps,dot->steps,dot->a_words,dot->b_words,dot->tiles,dot->overlap,dot->wait,
            dot->weight_requests,dot->credit_wait);
}

extern "C" void sc_dot4_tick(svBit reset, svBit launch, const svBitVecVal* cmd,
        svBit req, svBit valid, svBit last, svBit fault, unsigned long long data,
        svBit wreq, svBit sent, svBit rsp, svBit rsp_error, unsigned char result,
        unsigned* flags, unsigned* bytes, unsigned long long* addr, unsigned long long* dst,
        unsigned long long* output, unsigned* sum, unsigned* bias, unsigned* multiplier,
        unsigned* shift, unsigned* zp) {
    dot->tick(reset,launch,cmd,req,valid,last,fault,data,wreq,sent,rsp,rsp_error,result);
    const auto& s=dot->s;
    *flags=dot->flags(); *bytes=dot->bytes(); *addr=dot->address();
    *dst=s.c; *output=s.output; *sum=s.sum; *zp=s.zp;
    const auto* rec=&s.records[3*(s.channel%8)];
    *bias=rec[0]; *multiplier=rec[1]; *shift=rec[2];
}
