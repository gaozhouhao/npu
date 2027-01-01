#pragma once
#include <algorithm>
#include <array>
#include <cstdint>
#include <deque>

namespace sc_dispatch {
using u64 = std::uint64_t;
using Wide = unsigned __int128;
using Config = std::array<unsigned,16>;
enum Op : unsigned { Load=1, Store, Trans, Wait, Queue, Matrix=16, Add, Pool, Gemv, End=255 };
constexpr u64 local = 1ull << 63, capacity = 65536;
#ifdef SC_RTL_LOCKSTEP
constexpr bool pe4_enabled = false;
#else
constexpr bool pe4_enabled = true;
#endif
inline u64 pair(const unsigned* w) { return w[0] | (u64(w[1]) << 32); }

struct Region {
    u64 base;
    Wide size;
    bool fits() const {
        return (base & (local-1)) + size <= (base & local ? capacity : local);
    }
    bool separate(Region b) const {
        return !size || !b.size || base+size <= b.base || b.base+b.size <= base;
    }
};

// Footprints are in bytes, including padding of the last K row. The high
// address bit keeps L1M distinct from DDR during dependency checks.
struct Job {
    Region a{}, b{}, c{}, params{};
    unsigned port = 0, packed_a = 0, packed_b = 0;
    bool fused = false, gemv = false, dot4 = false;

    Job() = default;
    Job(const Config& d, unsigned op, u64 pool_last) {
        a.base = pair(&d[4]); b.base = pair(&d[6]);
        c.base = pair(&d[8]); params.base = pair(&d[13]);
        const Wide m=d[1], n=d[2], k=d[3], pitch=(k+7)/8*8;
        const unsigned flags=d[0]>>8;
        if (op == Pool) {
            port=2; a.size=m*n*k; c.size=Wide(pool_last)+1-c.base;
        } else if (op == Add) {
            port=3;
            const unsigned op=(flags >> 1) & 31;
            a.size=m << ((op>=9 && op<=12) || op==14);
            b.size=(op<=4 || (op>=9 && op<=11)) ? a.size : 0;
            c.size=m << ((op>=9 && op<=11) || op==13 || op==15);
            params.size=(op<=2 || op==6 || op==8 || op==14 || op==15) ? 24 : 0;
        } else {
            port=1; gemv=op==Gemv; fused=flags & 128;
            const bool conv=(d[0]&255)==2;
            const unsigned bytes=(flags&2) ? 1 : 4;
            a.size=conv ? Wide(d[10]&65535)*(d[10]>>16)*(d[11]&65535)
                        : (m-1)*d[10]+pitch;
            b.size=(n-1)*(conv ? pitch : d[11])+pitch;
            c.size=(m-1)*(conv ? n*bytes : d[12])+n*bytes;
            params.size=(flags&9) ? 16+n*((flags&8) ? 12 : 4) : (flags&2) ? 8 : 0;
        }
    }
    bool packed_format(const Config& d) const {
        const auto m=d[1], n=d[2], k=d[3], flags=d[0]>>8;
        return (d[0]&255)==1 && (flags&2) && !fused && m && n && !(m%4) && !(n%4) &&
            k && k<=256 && !(k%8) && d[10]==k && d[11]==k && d[12]>=n && !(d[12]%4) &&
            a.separate(b) && !((a.base|b.base)&7);
    }
    bool allowed(Region code) const {
        return !(params.base & local) && params.fits() && a.fits() && b.fits() &&
            c.fits() && c.separate(code) && c.separate(a) && c.separate(b) && c.separate(params);
    }
    bool can_prefetch(u64 src, u64 dst, unsigned bytes) const {
        const Region write{dst|local,bytes};
        return !gemv && a.base>=local && c.base<local &&
            (port==2 || (port==1 && b.base>=local)) &&
            c.separate({src,bytes}) && write.separate(a) && write.separate(b);
    }
    bool conflicts(const Job& other) const {
        // The output is the only writer. Reads may overlap freely.
        return !c.separate(other.c) || !c.separate(other.a) || !c.separate(other.b) ||
               !c.separate(other.params) || !other.c.separate(a) || !other.c.separate(b) ||
               !other.c.separate(params);
    }
    unsigned header(unsigned id) const {
        return id | (port<<16) | ((fused ? 2 : port)<<18) | (unsigned(fused)<<20)
            | (unsigned(id!=0)<<22);
    }
};

using Transfer = std::array<unsigned,6>;
// Event MATRIX words 4..6. A zero extension selects the original scheduler.
struct Loop {
    unsigned mt=0, nt=0, kt=0, group=0, tail=0, resident=0, lead=0;
    bool enabled() const { return mt!=0; }
    bool decode(const unsigned* w, const Config& d) {
        if (!(w[0]|w[1]|w[2])) return true;
        mt=w[0]&65535; nt=w[0]>>16; kt=w[1]&65535; group=w[1]>>16;
        tail=1+(w[2]&255); resident=(w[2]>>8)&3; lead=(w[2]>>10)&7;
        const unsigned flags=d[0]>>8;
        const unsigned kind=(flags&64) ? 2 : (kt==1 || (flags&32)) ? 1 : 0;
        const unsigned inner=kind==2 ? mt : nt;
        return (w[2]>>13)==1 && mt && nt && kt && !(flags&128) &&
               mt==(u64(d[1])+3)/4 && nt==(u64(d[2])+3)/4 &&
               d[3]==(kt-1)*256+tail && resident==kind &&
               group && group<=inner && (kt==1 ? group==inner : group<=(kind ? 4u : 1u)) &&
               lead && lead<=std::min(group,4u);
    }
};
const Loop& active_loop();

// Event moves use an inline, byte-addressed 2-D plan. The existing
// P0/P4/P5 transaction interface sees one contiguous run at a time.
constexpr unsigned copy_mode=36, zero_mode=37;
struct MovePlan {
    unsigned nx=1, ny=1, sx=0, sy=0, dx=0, dy=0, pad=0;
    static bool ordered(unsigned count, unsigned step, unsigned rows, unsigned pitch, unsigned size) {
        return (count==1 || step>=size) &&
               (rows==1 || pitch>=u64(count-1)*step+size);
    }
    bool decode(const unsigned* w, Transfer& t, Region code) {
        const unsigned op=w[0]&255, m=w[1]&127;
        nx=1+((w[1]>>8)&255); ny=1+((w[1]>>16)&255); pad=(w[1]>>24)*8;
        const unsigned size=1+(w[3]>>16), small=w[3]&65535;
        const bool store=op==Store;
        const unsigned src=store ? small : w[2], dst=store ? w[2] : small;
        sx=w[4]; sy=w[5]; dx=w[6]&65535; dy=w[6]>>16;
        if (store) { std::swap(sx,dx); std::swap(sy,dy); }
        if ((src|dst|size|sx|sy|dx|dy|pad)&7) return false;
        if (op!=Trans && (m || pad)) return false;
        if (m>35 || (m && size%(m==1 ? 64 : m<4 ? 32 : 32*(m-3)))) return false;
        if (!ordered(nx,dx,ny,dy,size+pad) && !ordered(ny,dy,nx,dx,size+pad)) return false;
        const Region from{src,u64(nx-1)*sx+u64(ny-1)*sy+size};
        const Region to{dst,u64(nx-1)*dx+u64(ny-1)*dy+size+pad};
        constexpr u64 ddr=1ull<<32;
        if (src+from.size>(op==Load ? ddr : capacity) || dst+to.size>(store ? ddr : capacity)
            || (op==Trans && !from.separate(to)) || (store && !to.separate(code))) return false;
        t={size,dst,0,src,0,(op<<8)|(op==Trans && !m ? copy_mode : m)};
        return true;
    }
};

// Advance only on a physical write response. A fill packet is part of
// the same event and never consumes a second read from L1M.
struct MoveCursor {
    unsigned x=0, y=0;
    bool next(const MovePlan& p, const Transfer& first, Transfer& t) {
        if (p.pad && (t[5]&255)!=zero_mode) {
            t[1]+=first[0];
            t[0]=p.pad;
            t[5]=(Trans<<8)|zero_mode;
            return true;
        }
        if (++x==p.nx) { x=0; ++y; }
        if (y==p.ny) return false;
        t=first;
        t[3]+=x*p.sx+y*p.sy;
        t[1]+=x*p.dx+y*p.dy;
        return true;
    }
};

struct Entry {
    unsigned seq, op, mode;
    Config words{};
    Job job{};
    Transfer move{};
    unsigned deps=0, event_bit=0, config_id=0;
    Loop loop{};
    MovePlan plan{};

    static Entry transfer(unsigned seq, const Transfer& v) {
        const unsigned op=v[5]>>8;
        Entry e{seq,op,v[5]&255};
        e.move=v;
        e.job.a={pair(&v[3]) | (op==Load ? 0 : local),v[0]};
        e.job.c={pair(&v[1]) | (op==Store ? 0 : local),v[0]};
        return e;
    }
    static Entry compute(unsigned seq, unsigned op, unsigned mode, const Config& d) {
        // The shared POOL decoder only sees this command at issue. Until
        // then conservatively reserve the rest of its output address space.
        const u64 last=pair(&d[8]) & local ? local+capacity-1 : local-1;
        return {seq,op,mode,d,Job(d,op,last)};
    }
};

// Independent FIFOs feed two physical command interfaces. Each interface
// preserves program order (including the layer IDs observed by the host).
// A ready head can pass the other interface's older work only when both
// its data dependencies and the physical routes permit it.
struct Queues {
    static constexpr unsigned depth=2, engines=7;
    static constexpr unsigned index(unsigned op) { return op<Matrix ? op-Load : op-Matrix+3; }
    std::array<std::deque<Entry>,engines> fifo;
    std::array<unsigned,engines> peak{};
    unsigned waiting=0, high=0;
    u64 full=0;
    Job transfer{};
    unsigned opcode=0;
    bool packed=false, counted_load=false;
    enum Stage { Free, Check, Offer } stage=Free;

    bool push(const Entry& e) {
        auto k=index(e.op);
        if (fifo[k].size()==depth) { ++full; return false; }
        fifo[k].push_back(e);
        peak[k]=std::max(peak[k],unsigned(fifo[k].size()));
        high=std::max(high,++waiting);
        return true;
    }
    void pop(unsigned op) {
        fifo[index(op)].pop_front();
        --waiting;
    }
    unsigned mask() const {
        unsigned bits=stage!=Free ? 8 : 0;
        if (waiting)
            for (unsigned k=0;k<engines;++k)
                if (!fifo[k].empty()) bits |= k<3 ? (1u<<k) : 8;
        return bits;
    }
    const Entry* head(bool compute) const {
        const Entry* oldest=nullptr;
        for (unsigned k=compute ? 3 : 0; k<(compute ? engines : 3); ++k)
            if (!fifo[k].empty() && (!oldest || fifo[k].front().seq<oldest->seq))
                oldest=&fifo[k].front();
        return oldest;
    }
    bool blocked(const Entry& e) const {
        // Inspect all older entries on the other side, not just its head.
        // The same-side head cannot pass an older task by construction.
        const bool move=e.op<Matrix;
        for (unsigned k=move ? 3 : 0; k<(move ? engines : 3); ++k)
            for (const auto& older : fifo[k])
                if (older.seq<e.seq && older.job.conflicts(e.job)) return true;
        return false;
    }
    bool writes(Region r) const {
        for (const auto& q : fifo)
            for (const auto& e : q)
                if (!e.job.c.separate(r)) return true;
        return false;
    }
    static bool compatible(const Job& job, unsigned op, const Job& move) {
        if (job.conflicts(move)) return false;
        // P0 and P4 are packet routes, so check the entire transaction,
        // including delayed parameters and write responses. STORE owns
        // DDR writeback until retirement. TRANS owns both L1M directions.
        if (op==Load)
            return job.can_prefetch(move.a.base,move.c.base,unsigned(move.c.size));
        return op==Trans && job.a.base<local && job.b.base<local && job.c.base<local;
    }
};
} // namespace sc_dispatch
