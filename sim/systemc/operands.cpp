#include "operands.hpp"
#include <systemc>
#include <svdpi.h>
#include <array>
#include <cstdint>
#include <cstdio>
#include <memory>
#include <string_view>

namespace {
// Each 64-bit word stores two successive K vectors of four INT8 lanes.
// A and B keep independent double buffers and can reuse different tiles.
struct Operand {
    struct Bank {
        std::array<std::uint64_t, 4*256/8> words{};
        unsigned written = 0;
    };
    std::array<Bank, 2> banks{};
    std::uint32_t upper = 0;
    unsigned held_bank = 0, next_k = 0;

    void write(unsigned bank, unsigned offset, std::uint64_t data) {
        auto& dst = banks.at(bank);
        if (!offset) dst.written = 0;
        if (offset != dst.written)
            SC_REPORT_FATAL("operands", "non-sequential PE4 load");
        dst.words.at(offset) = data;
        ++dst.written;
    }
    std::uint32_t read(unsigned bank, unsigned k, unsigned pitch) {
        const auto& src = banks.at(bank);
        if (k >= pitch || src.written != pitch/2)
            SC_REPORT_FATAL("operands", "incomplete PE4 tile or invalid K index");
        if (k && (bank != held_bank || k != next_k))
            SC_REPORT_FATAL("operands", "PE4 feed switched banks or skipped K");
        next_k = k+1;
        if (k & 1u) return upper;
        const auto word = src.words.at(k/2);
        held_bank = bank;
        upper = std::uint32_t(word >> 32);
        return std::uint32_t(word);
    }
};

struct Operands : sc_core::sc_module {
    explicit Operands(sc_core::sc_module_name name) : sc_module(name) {}
    std::array<Operand, 2> ports{};
    unsigned registered = 0;
    unsigned long long read_words = 0, write_words = 0, vectors = 0;
};
std::unique_ptr<Operands> model;
}  // namespace

void init_operands() {
    model = std::make_unique<Operands>("operands");
}

void report_operands() {
    std::printf("SC_OPERANDS,read_words=%llu,write_words=%llu,vectors=%llu\n",
                model->read_words, model->write_words, model->vectors);
}

void operand_write(bool weights, unsigned slot, unsigned offset, std::uint64_t data) {
    model->ports[weights].write(slot,offset,data);
    ++model->write_words;
}

std::uint32_t operand_read(bool weights, unsigned slot, unsigned k, unsigned pitch) {
    model->read_words += !(k & 1u);
    ++model->vectors;
    return model->ports[weights].read(slot,k,pitch);
}

// Bind by the two instance names in gemm_tile_compute, never by the order
// in which the simulator happens to evaluate the initial blocks.
extern "C" unsigned sc_operand_register(const char* instance_name) {
    const std::string_view path(instance_name);
    const bool a = path.find(".u_a_buffer") != path.npos;
    const bool b = path.find(".u_b_buffer") != path.npos;
    if (a == b || (model->registered & (1u << b)))
        SC_REPORT_FATAL("operands", "expected u_a_buffer and u_b_buffer exactly once");
    model->registered |= 1u << b;
    return b;
}

extern "C" void sc_operand_tick(unsigned id, unsigned depth, svBit wen,
        unsigned wbank, unsigned wlane, unsigned waddr, unsigned long long wdata,
        svBit ren, unsigned rbank, unsigned k, svBit* packed_mode, unsigned* vector) {
    const unsigned pitch = sc_pe4_pitch(id == 1);
    *packed_mode = pitch != 0;
    *vector = 0;
    if (!pitch) return;
    if (pitch%8 || pitch > depth || pitch > 256)
        SC_REPORT_FATAL("operands", "PE4 requires one aligned K tile of at most 256 bytes");
    if (wen && ren && wbank == rbank)
        SC_REPORT_FATAL("operands", "concurrent load and compute on a single PE4 bank");
    if (id > 1) SC_REPORT_FATAL("operands", "unknown operand port");
    if (wen) {
        // The existing loader counts in four segments of pitch/8 words.
        // Its lane index is a segment number in the prepacked stream.
        if (wlane >= 4 || waddr >= pitch/8)
            SC_REPORT_FATAL("operands", "PE4 write outside tile");
        operand_write(id, wbank, wlane*(pitch/8)+waddr, wdata);
    }
    if (ren) *vector = operand_read(id, rbank, k, pitch);
}
