#include "trans.hpp"
#include "issue.hpp"
#include <systemc>
#include "svdpi.h"
#include <array>
#include <cstdio>
#include <memory>
#include <cstdlib>
#include <cstring>
#include <vector>

namespace {
using Beat = unsigned long long;
#ifdef SC_BUS256
constexpr unsigned beat_bytes = 32;
#else
constexpr unsigned beat_bytes = 8;
#endif
using Payload = std::array<unsigned char,beat_bytes>;

// The event model shares the same storage between a two-word copy FIFO
// and complete permutation blocks. Lockstep keeps the RTL's single slot.
constexpr unsigned bank_bytes = 1024;
#ifdef SC_EVENTS
unsigned capacity = 2*bank_bytes;
#else
constexpr unsigned capacity = bank_bytes;
#endif
struct Trans : sc_core::sc_module {
    using Bank = std::array<unsigned char, bank_bytes>;
    std::vector<Bank> banks;
    explicit Trans(sc_core::sc_module_name name) : sc_module(name), banks(capacity/bank_bytes) {}

    // Dual-bank model: each slot owns a complete 1 KiB bank, even for
    // a short block. The 1 KiB control packs both small slots together.
    unsigned char* slot_data(unsigned slot) {
        if (banks.size() == 2) return banks[slot].data();
        return banks[0].data() + slot*beats*beat_bytes;
    }
    std::array<bool,2> tail{};
    unsigned rx=0, tx=0, head=0, used=0, slots=1, mode=0, beats=0;
    bool last_sent=false;
    bool can_accept() const { return used < slots; }
    bool out_last() const { return used && tail[head] && tx+1 == beats; }
    struct Counters {
        Beat packets=0, blocks=0, packed_blocks=0, reads=0, writes=0, stalls=0, zeros=0, duplex=0;
    } count;

    // The index of the input byte at output position i within this block.
    unsigned source(unsigned i) const {
        switch (mode) {
        case sc_dispatch::copy_mode: return i;
        case 1: return (i%8)*8 + i/8;                      // 8x8 transpose
        case 2: return (i/4%2)*16 + (i/8)*4 + i%4;         // join two tiles
        case 3: return (i/4%4)*8 + (i/16)*4 + i%4;         // split two tiles
        default: return (i%4)*(8*(mode-3)) + i/4;          // [4][K] -> [K][4]
        }
    }

    Payload output() {
        Payload data{};
        if (!used) return data;
        const auto* block = slot_data(head);
        for (unsigned i=0; i<beat_bytes; ++i)
            data[i] = block[source(beat_bytes*tx+i)];
        return data;
    }

    void tick(bool reset, unsigned op, bool valid, bool last, const Payload& data, bool ready) {
        if (reset) {
            rx = tx = head = used = mode = beats = 0;
            slots = 1;
            last_sent = false;
            count = {};
            return;
        }
        if ((rx || used) && op != mode)
            SC_REPORT_FATAL("trans", "mode changed with buffered data");
        // Sample both handshakes before changing occupancy. No combinational
        // path from out_ready to in_ready, even on a full FIFO.
        const bool push = valid && can_accept();
        const bool pop = used && ready;
        count.duplex += push && pop;
        count.stalls += used && !ready;
        if (push && !rx && !used) {
            if (!op || op > sc_dispatch::copy_mode) SC_REPORT_FATAL("trans", "invalid permutation");
            mode = op;
            beats = mode == sc_dispatch::copy_mode ? 1 : (mode == 1 ? 64 : mode <= 3 ? 32 : 32*(mode-3))/beat_bytes;
            slots = trans_slots(beat_bytes*beats);
            head = 0;
        }
        if (pop) {
            ++count.writes;
            last_sent = out_last();
            if (++tx == beats) {
                tx = 0;
                ++count.blocks;
                count.packed_blocks += mode >= 4 && mode <= 35;
                count.packets += last_sent;
                head = (head+1)%slots;
                --used;
            }
        }
        if (push) {
            if (last && rx+1 != beats) SC_REPORT_FATAL("trans", "partial block");
            // A completed pop advances head and decrements used together,
            // preserving the slot of any partially received block.
            const unsigned slot = (head+used)%slots;
            auto* block = slot_data(slot);
            std::memcpy(block+beat_bytes*rx,data.data(),beat_bytes);
            ++count.reads;
            if (++rx == beats) {
                rx = 0;
                tail[slot] = last;
                ++used;
            }
        }
    }
};
std::unique_ptr<Trans> trans;
} // namespace

unsigned trans_slots(unsigned block_bytes) {
#ifdef SC_EVENTS
    if (block_bytes <= capacity/2) return 2;
#endif
    return 1;
}

void init_trans() {
#ifdef SC_EVENTS
    if (const char* kib = std::getenv("SC_TRANS_KIB")) {
        if (std::strcmp(kib,"1") && std::strcmp(kib,"2"))
            SC_REPORT_FATAL("trans", "SC_TRANS_KIB must be 1 or 2");
        capacity = *kib == '2' ? 2*bank_bytes : bank_bytes;
    }
#endif
    trans = std::make_unique<Trans>("trans");
}

// Fill packets bypass the permutation buffer but share P5's egress.
void count_zero_beat(bool last) {
    auto& c=trans->count;
    ++c.zeros;
    c.packets+=last;
}

void report_trans() {
    const auto& c = trans->count;
    std::printf("SC_TRANS,packets=%llu,blocks=%llu,packed_blocks=%llu,"
                "read_beats=%llu,write_beats=%llu,stall_cycles=%llu,zero_beats=%llu,duplex_cycles=%llu,capacity=%u\n",
                c.packets, c.blocks, c.packed_blocks, c.reads, c.writes+c.zeros, c.stalls, c.zeros, c.duplex, capacity);
    if (trans->used || trans->rx || c.reads != c.writes || (c.blocks && !trans->last_sent))
        SC_REPORT_FATAL("trans", "incomplete packet at shutdown");
}

extern "C" void sc_trans_tick(svBit reset, unsigned char mode, svBit valid, svBit last,
#ifdef SC_BUS256
        const svBitVecVal* data, svBit ready, svBit* ready_o, svBit* valid_o, svBit* last_o, svBitVecVal* data_o) {
    Payload in;
    std::memcpy(in.data(),data,beat_bytes);
#else
        Beat data, svBit ready, svBit* ready_o, svBit* valid_o, svBit* last_o, Beat* data_o) {
    Payload in;
    std::memcpy(in.data(),&data,beat_bytes);
#endif
    trans->tick(reset, mode, valid, last, in, ready);
    *ready_o = trans->can_accept();
    *valid_o = trans->used != 0;
    *last_o = trans->out_last();
    std::memcpy(data_o,trans->output().data(),beat_bytes);
}
