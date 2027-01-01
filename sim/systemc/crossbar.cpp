#include <systemc>
#include "svdpi.h"
#include "crossbar.hpp"

#include <array>
#include <cstdint>
#include <cstdio>
#include <memory>

namespace {
constexpr unsigned ports = 6, depth = 4;
using Mask = unsigned;
constexpr auto all_credits = (1ULL << (ports * ports)) - 1;
constexpr auto credit(unsigned i, unsigned j) { return 1ULL << (i * ports + j); }

#ifdef SC_VAE
constexpr unsigned flit_words = 9; // 256 payload + 32 byte enables
#else
constexpr unsigned flit_words = 4;
#endif
struct Flit {
    std::array<svBitVecVal, flit_words> words;
    bool last;
};

struct Queue {
    Flit fifo[depth]{};
    unsigned head = 0, used = 0;
};

struct Output {
    Queue from[ports];
    Mask present = 0;
    unsigned cursor = 0, grant = 0;
    bool locked = false;

    // The cursor stays on the owner between flits of a packet, including
    // empty cycles. A stalled first flit must also keep its grant.
    void arbitrate() {
        grant = cursor;
        if (!locked && present) {
            Mask candidates = present & (~0u << cursor);
            grant = __builtin_ctz(candidates ? candidates : present);
        }
    }
};

struct Switch : sc_core::sc_module {
    explicit Switch(sc_core::sc_module_name name) : sc_core::sc_module(name) {}

    struct State {
        Output dest[ports];
        unsigned long long credits = all_credits;
        Mask valid = 0;
        bool busy = false;
        uint64_t accepted = 0, delivered = 0, blocked = 0, parallel = 0;
        unsigned queued = 0, high_water = 0;
    } s;

    // Driven synchronously by the SystemC simulation thread at each posedge.
    // All transfers use *previous* grants and credits. In particular, popping
    // a full FIFO does not allow a replacement flit on that same edge.
    void tick(bool reset, Mask valid, Mask last, unsigned dest,
              const svBitVecVal* data, Mask ready) {
        if (reset) {
            s = {};
            return;
        }
        for (unsigned i = 0; i < ports; ++i) {
            if (!(valid & (1u << i))) continue;
            const unsigned j = (dest >> (3*i)) & 7u;
            if (j >= ports || !(s.credits & credit(i,j))) {
                ++s.blocked;
                continue;
            }
            auto& out = s.dest[j];
            auto& q = out.from[i];
            if (q.used >= depth) SC_REPORT_FATAL("crossbar", "credit overflow");
            auto& flit = q.fifo[(q.head + q.used) % depth];
            for (unsigned k = 0; k < flit_words; ++k) flit.words[k] = data[flit_words*i+k];
            flit.last = (last >> i) & 1u;
            if (++q.used == depth) s.credits &= ~credit(i,j);
            out.present |= 1u << i;
            ++s.accepted;
            ++s.queued;
        }
        const Mask taken = s.valid & ready;
        if (taken & (taken-1)) ++s.parallel;
        for (unsigned j = 0; j < ports; ++j) {
            if (!(s.valid & (1u << j))) continue;
            auto& out = s.dest[j];
            const unsigned i = out.grant;
            auto& q = out.from[i];
            if (!q.used) SC_REPORT_FATAL("crossbar", "grant on empty queue");
            const bool take = (ready >> j) & 1u;
            out.locked = !(take && q.fifo[q.head].last);
            out.cursor = out.locked ? i : (i+1) % ports;
            if (!take) continue;
            q.head = (q.head + 1) % depth;
            if (--q.used == 0) out.present &= ~(1u << i);
            s.credits |= credit(i,j);
            ++s.delivered;
            --s.queued;
        }
        if (s.queued > s.high_water) s.high_water = s.queued;
        s.valid = 0;
        s.busy = false;
        for (unsigned j = 0; j < ports; ++j) {
            auto& out = s.dest[j];
            out.arbitrate();
            s.valid |= ((out.present >> out.grant) & 1u) << j;
            s.busy |= out.locked || out.present;
        }
    }
};
std::unique_ptr<Switch> fabric;
} // namespace

void init_crossbar() {
    fabric = std::make_unique<Switch>("crossbar");
}

void report_crossbar() {
    const auto& s = fabric->s;
    std::printf("SYSTEMC_CROSSBAR accepted=%llu delivered=%llu blocked_port_cycles=%llu "
                "parallel_cycles=%llu peak_flits=%u queued=%u busy=%d\n",
                (unsigned long long)s.accepted, (unsigned long long)s.delivered,
                (unsigned long long)s.blocked, (unsigned long long)s.parallel,
                s.high_water, s.queued, int(s.busy));
    if (s.busy || s.queued || s.accepted != s.delivered || s.credits != all_credits)
        SC_REPORT_FATAL("crossbar", "undrained network at end of run");
}

extern "C" void sc_crossbar_tick(svBit rst, unsigned valid_i, unsigned last_i,
        unsigned dest_i, const svBitVecVal* data_i, unsigned ready_i,
        unsigned long long* credit_o, unsigned* valid_o, unsigned* last_o,
        unsigned* src_o, svBitVecVal* data_o, svBit* busy_o) {
    fabric->tick(rst, valid_i, last_i, dest_i, data_i, ready_i);
    const auto& s = fabric->s;
    *credit_o = s.credits;
    *valid_o = s.valid;
    *busy_o = s.busy;
    *last_o = *src_o = 0;
    for (unsigned j = 0; j < ports; ++j) {
        const auto& out = s.dest[j];
        const auto& q = out.from[out.grant];
        const auto& head = q.fifo[q.head];
        *src_o |= out.grant << (3*j);
        *last_o |= unsigned(head.last) << j;
        for (unsigned k = 0; k < flit_words; ++k) data_o[flit_words*j+k] = head.words[k];
    }
}
