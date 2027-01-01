#pragma once
#include "issue.hpp"
#include <systemc>
#include "svdpi.h"
#include <cstdio>

namespace sc_dispatch {
struct EventInputs {
    bool ready, format_ok, retired, serialize, serial_p4, serial_trans;
};

struct Events {
    struct Slot {
        Entry entry{};
        u64 start=0;
    } main, add, move;
    Queues::Stage stage=Queues::Free;
    bool running=false;
    unsigned tasks=0, configs=0, defined=0, done=0;
    u64 matrix_busy=0, add_busy=0, overlap=0;

    bool occupied() const { return running || stage!=Queues::Free; }
    bool push(Queues& q, Entry e, unsigned mask) {
        e.seq=tasks;
        e.deps=mask;
        e.event_bit=1u<<defined;
        e.config_id=configs;
        if (!q.push(e)) return false;
        ++defined;
        ++tasks;
        configs+=e.op>=Matrix;
        return true;
    }
    void retire(const Slot& slot, u64 cycle) {
        const auto& e=slot.entry;
        done |= e.event_bit;
        std::printf("SC_TASK,seq=%u,op=%u,deps=%u,start=%llu,end=%llu\n",
                    e.seq,e.op,e.deps,(unsigned long long)slot.start,(unsigned long long)cycle);
    }
    // Structural limits of P0/P4. No range comparisons or scans of older
    // readers/writers: the compiler's event masks encode all data hazards.
    static bool routes(const Job& job, unsigned mover, const EventInputs& ctl) {
        // P0 still has one DMA reader. LOAD can pass a local MATRIX even
        // when C is local. P4 arbitrates reads and writes separately.
        if (!ctl.serial_p4 && job.port==1 && !job.gemv && !job.fused) {
            if (mover==Trans && !ctl.serial_trans) return true;
            if (mover==Load && job.a.base>=local && job.b.base>=local) return true;
        }
        if (mover==Load)
            return !job.gemv && job.a.base>=local && job.c.base<local &&
                (job.port==2 || (job.port==1 && job.b.base>=local));
        return mover==Trans && job.a.base<local && job.b.base<local && job.c.base<local;
    }
    const Entry* select(const Queues& q, bool main_busy, unsigned mover, const EventInputs& ctl) const {
        const Entry* next=nullptr;
        for (const auto& queue : q.fifo) {
            if (queue.empty()) continue;
            const auto& e=queue.front();
            if ((e.deps & ~done) || (next && next->seq<e.seq)) continue;
            if (e.op<Matrix) {
                if (mover || occupied() || (main_busy && !routes(main.entry.job,e.op,ctl))) continue;
            } else if (e.op==Add) {
                if (occupied() || mover || (main_busy && (ctl.serialize || main.entry.op!=Matrix))) continue;
            } else if (main_busy || (mover && !routes(e.job,mover,ctl)) ||
                       (occupied() && (ctl.serialize || e.op!=Matrix))) continue;
            next=&e;
        }
        return next;
    }
};

// One grant per transaction. Keep the selection stable from a stalled
// request through the aligned read tail or all outstanding write responses.
struct Owner {
    unsigned outstanding=0;
    bool prefer=false;
    void tick(bool reset, bool add, bool valid, bool ready, bool tail, bool read,
              svBit* locked, svBit* selected) {
        if (reset) { *this={}; *locked=*selected=0; return; }
        if (valid && ready) ++outstanding;
        if (tail) {
            if (!outstanding) SC_REPORT_FATAL("events","unmatched port response");
            --outstanding;
        }
        *locked=outstanding || (valid && !ready && !(read && tail));
        if (*locked) prefer=add;
        else if (tail) prefer=!add;
        *selected=prefer;
    }
};
} // namespace sc_dispatch
