#include "l1m.hpp"
#include <svdpi.h>

#ifdef SC_BUS256
#include "array.hpp"
#include <array>
#include <algorithm>
namespace {
struct WideL1m : sc_core::sc_module {
    using Word = std::array<svBitVecVal,8>;
    static constexpr unsigned bank_words = sc_geometry::l1m_bank_bytes / sizeof(Word);
    std::array<Word,sc_geometry::wide_l1m / sizeof(Word)> ram{};
    explicit WideL1m(sc_core::sc_module_name name) : sc_module(name) {}
};
WideL1m* endpoint;
}
void init_l1m() {
    static WideL1m memory("p4_l1m");
    endpoint = &memory;
}
#ifdef NPU_GRAPH_DRIVER
const unsigned char* graph_l1m() {
    return reinterpret_cast<const unsigned char*>(endpoint->ram.data());
}
#endif
extern "C" void sc_ram256(svBit ren, unsigned rword, svBit wen, unsigned wword,
                           unsigned mask, const svBitVecVal* data, svBitVecVal* result) {
    if (ren && wen && rword/WideL1m::bank_words == wword/WideL1m::bank_words) SC_REPORT_FATAL("P4","single-port bank conflict");
    if (ren) std::copy_n(endpoint->ram.at(rword).begin(),8,result);
    if (wen) {
        auto& dst = endpoint->ram.at(wword);
        for (unsigned i=0;i<8;++i) {
            unsigned lanes=(mask>>(4*i))&15;
            if (lanes==15) dst[i]=data[i];
            else for (unsigned b=0;b<4;++b) if ((lanes>>b)&1) {
                unsigned m=0xffu<<(8*b);
                dst[i]=(dst[i]&~m)|(data[i]&m);
            }
        }
    }
}
#else
void ProgramL1m::tick(const Edge& e) {
    if (ram.empty()) ram.resize(e.words);
    if (e.reset) {
        read = {};
        write = {};
        return;  // Reset the ports, preserve SRAM contents.
    }

    // A new request performs its first read at the accepting edge.
    // A stalled beat holds its data, even if its address is overwritten.
    if (e.read_start) {
        read.valid = true;
        read.invalid = e.read_invalid;
        read.left = e.read_bytes ? (e.read_bytes - 1) / 8 : 0;
    } else if (read.valid && e.read_ready) {
        if (!read.left) read.valid = false;
        else --read.left;
    }
    if (read.valid && !read.invalid && (e.read_start || e.read_ready)) {
        const auto word = e.read_start ? e.read_word : read.next;
        read.data = ram.at(word);
        read.next = (word + 1) % e.words;
    }

    // Merge only enabled lanes. Most LOADs write complete words.
    if (e.write_enable) {
        auto& dst = ram.at(write.word);
        if (e.enables == 0xff) dst = e.write_data;
        else for (unsigned i = 0; i < 8; ++i) {
            if ((e.enables >> i) & 1u) {
                const auto mask = std::uint64_t{0xff} << (8*i);
                dst = (dst & ~mask) | (e.write_data & mask);
            }
        }
    }
    if (e.write_start) {
        write = {};
        write.phase = Phase::payload;
        write.invalid = e.write_invalid;
        write.word = e.write_address >> 3;
        write.offset = e.write_address & 7;
        write.left = e.write_bytes;
    } else if (e.write_accept) {
        write.invalid |= e.bad_beat;
        if (write.left >= 8) write.left -= 8;
        ++write.word;
        write.carry_mask = e.carry_mask;
        write.carry_data = e.carry_data;
        if (e.last)
            write.phase = e.write_enable && e.carry_mask ? Phase::flush : Phase::response;
    } else if (write.phase == Phase::flush && e.write_enable) {
        write.phase = Phase::response;
    } else if (write.phase == Phase::response && e.response_ready) {
        write.phase = Phase::idle;
    }
}

static ProgramL1m* endpoint;
void init_l1m() {
    static ProgramL1m memory("p4_l1m");
    endpoint = &memory;
}

// Scalar DPI types avoid dependence on compiler-specific packed struct layouts.
extern "C" void sc_l1m_tick(
    svBit reset, unsigned words,
    svBit read_start, svBit read_invalid, svBit read_ready, unsigned read_word, unsigned read_bytes,
    svBit write_start, svBit write_invalid, svBit write_accept, svBit bad_beat,
    svBit last, svBit response_ready, unsigned write_address, unsigned write_bytes,
    svBit write_enable, unsigned long long write_data, unsigned long long carry_data,
    unsigned char enables, unsigned char carry_mask,
    unsigned* status, unsigned* rd_next, unsigned long long* rd_data, unsigned* wr_word,
    unsigned* wr_left, unsigned long long* wr_carry) {
    endpoint->tick({bool(reset), words, bool(read_start), bool(read_invalid), bool(read_ready),
                    read_word, read_bytes, bool(write_start), bool(write_invalid),
                    bool(write_accept), bool(bad_beat), bool(last), bool(response_ready),
                    write_address, write_bytes, bool(write_enable), write_data, carry_data,
                    enables, carry_mask});
    using Phase = ProgramL1m::Phase;
    const auto& r = endpoint->read;
    const auto& w = endpoint->write;
    *status = r.valid | (r.invalid << 1) | ((!r.left) << 2) |
              ((w.phase == Phase::payload) << 3) | ((w.phase == Phase::flush) << 4) |
              ((w.phase == Phase::response) << 5) | (w.invalid << 6) |
              (w.offset << 7) | (w.carry_mask << 10);
    *rd_next = r.next;
    *rd_data = r.invalid ? 0 : r.data;
    *wr_word = w.word;
    *wr_left = w.left;
    *wr_carry = w.carry_data;
}

#endif

#ifdef SC_EVENTS
#include "issue.hpp"
#include "trans.hpp"

// Both arbiters share the existing one-read, one-write P4 endpoint. A
// physical request ends at its own tail/response. The instruction ends
// only after all of its packets have drained.
namespace {
constexpr unsigned result_rows = 4;
#ifdef SC_BUS256
constexpr unsigned beat_bytes = 32;
#else
constexpr unsigned beat_bytes = 8;
#endif
constexpr unsigned mover_packet_bytes = 64 * beat_bytes;

struct P4Arbiter {
    unsigned fetched=0, reserved=0, sent=0;
    bool read_move=false, write_move=false;
    unsigned compute_writes=0;
    bool load_issued=false, store_issued=false, failed=false;
    unsigned flags() const {
        return read_move | (write_move<<1) | ((compute_writes<result_rows)<<2) |
               (load_issued<<3) | (store_issued<<4) | (failed<<5);
    }
};
}

// Combinational, side-effect free. Return the two mover grant lengths.
// Zero leaves that port available for the compute client.
extern "C" unsigned long long sc_p4_grants(
        unsigned op, unsigned mode, unsigned bytes, unsigned fetched,
        unsigned reserved, unsigned sent, unsigned state, svBit shared,
        svBit compute_read, svBit compute_write, svBit payload) {
    using namespace sc_dispatch;
    const bool trans=op==Trans;
    const unsigned block=mode==copy_mode ? beat_bytes : mode==zero_mode ? mover_packet_bytes :
                         mode>=4 ? 32*(mode-3) : mode==1 ? 64 : 32;
    unsigned rd=0, wr=0;
    // Reserve the next block while the previous one drains only when
    // there is a second slot. Avoid pinning a shared read port behind P5.
    const unsigned ahead=trans_slots(block)==2 ? block : beat_bytes;
    // Keep the P4->P5 packet tail on the final block only.
    if (op==Store) rd=bytes-fetched;
    if (trans && mode!=zero_mode && fetched<bytes && sent+ahead>=fetched && !(compute_read && (state&1)))
        rd=shared ? std::min(block,bytes-fetched) : bytes-fetched;

    // Allow the four short rows of a result tile to drain together.
    // Under continuous contention, grant the mover after at most four
    // compute writes and release its switch packet after at most 64 beats.
    if ((trans || op==Load) && payload && sent==reserved && reserved<bytes &&
            !(compute_write && (state&4))) {
        wr=bytes-reserved;
        if (shared) {
            if (trans) wr=std::min(wr, block-reserved%block);
            wr=std::min(wr, mover_packet_bytes);
        }
    }
    return (static_cast<unsigned long long>(wr)<<32) | rd;
}

extern "C" void sc_p4_tick(svBit reset, svBit done, svBit error, svBit fill,
        svBit load_request, svBit store_request, svBit read_request, unsigned read_grant,
        svBit write_request, unsigned write_grant, svBit beat, svBit response,
        unsigned bytes, unsigned* state, unsigned* fetched, unsigned* reserved, unsigned* sent) {
    static P4Arbiter p;
    if (reset) p={};
    else {
        if (read_request) {
            p.read_move=read_grant!=0;
            p.fetched+=read_grant;
        }
        if (write_request) {
            p.write_move=write_grant!=0;
            p.compute_writes=p.write_move ? 0 : std::min(result_rows,p.compute_writes+1);
            p.reserved+=write_grant;
        }
        if (beat) {
            p.sent+=std::min(beat_bytes,bytes-p.sent);
            if (fill) count_zero_beat(p.sent==bytes);
        }
        if (response) {
            if (p.write_move && p.sent!=p.reserved)
                SC_REPORT_FATAL("P4","write response before packet tail");
            p.write_move=false;
        }
        p.failed |= error;
        p.load_issued |= load_request;
        p.store_issued |= store_request;
        if (p.sent>p.reserved || p.reserved>bytes || p.fetched>bytes)
            SC_REPORT_FATAL("P4","move exceeded reserved bytes");
        if (done) {
            if ((p.store_issued ? p.fetched!=bytes : p.sent!=bytes) ||
                (!p.load_issued && !fill && p.fetched!=bytes) || p.write_move)
                SC_REPORT_FATAL("P4","premature transfer completion");
            // Compute may already own the read port on this same edge.
            p.fetched=p.sent=p.reserved=0;
            p.load_issued=p.store_issued=p.failed=false;
        }
    }
    *state=p.flags();
    *fetched=p.fetched;
    *reserved=p.reserved;
    *sent=p.sent;
}
#endif
