#include "operands.hpp"
#include <systemc>
#include <svdpi.h>
#include <algorithm>
#include <array>
#include <cstdint>
#include <cstdio>
#include <memory>
#include <string_view>

namespace {
using namespace sc_geometry;
#ifdef SC_BUS256
constexpr unsigned load_words = 4;
#else
constexpr unsigned load_words = 1;
#endif
// A and B keep independent double buffers and can reuse different tiles.
// GEMV uses consecutive 64-bit words, striped over lanes on a DOT4 mesh.
struct Operand {
    struct Bank {
        std::array<std::uint64_t, slot_bytes/8> words{};
        unsigned written = 0;
#ifdef SC_MESH_DOT4
        // Each lane owns one 1 KiB bank. Number consecutive 64-bit words
        // by (bank row, lane) so a GEMV fill touches all four banks.
        std::array<unsigned,side> lane_beats{};
        static constexpr unsigned index(unsigned lane, unsigned row) { return row*side+lane; }

        void load(unsigned lane, unsigned beat, const svBitVecVal* data) {
            if (lane>=side || beat>=256/32) SC_REPORT_FATAL("operands","DOT4 write outside tile");
            if (!beat) lane_beats[lane]=0;
            if (lane_beats[lane]++!=beat) SC_REPORT_FATAL("operands","non-sequential DOT4 load");
            for (unsigned i=0; i<4; ++i)
                words[index(lane,4*beat+i)] = std::uint64_t(data[2*i]) | (std::uint64_t(data[2*i+1])<<32);
        }
        void read_group(unsigned group, svBitVecVal* vector) const {
            for (unsigned lane=0; lane<side; ++lane) {
                if (group>=lane_beats[lane]*8) SC_REPORT_FATAL("operands","DOT4 read outside loaded lane");
                const auto word=words[index(lane,group/2)];
                vector[lane]=std::uint32_t(word >> (32*(group%2)));
            }
        }
#endif
    };
    std::array<Bank, 2> banks{};
    OperandVector upper{};
    unsigned held_bank = 0, next_k = 0;

    void write(unsigned bank, unsigned offset, std::uint64_t data) {
        auto& dst = banks.at(bank);
        if (!offset) dst.written = 0;
        if (offset != dst.written)
            SC_REPORT_FATAL("operands", "non-sequential PE4 load");
        dst.words.at(offset) = data;
        ++dst.written;
    }
    // MATRIX stripes the tile over independent PE4 groups. GEMV stripes
    // consecutive 64-bit words over those groups, keeping K contiguous.
    OperandVector read(unsigned bank, unsigned step, unsigned bytes, bool matrix) {
        const auto& src = banks.at(bank);
        constexpr unsigned groups = operand_vector_bytes / 4;
        if (step*operand_vector_bytes >= bytes || src.written != bytes/8)
            SC_REPORT_FATAL("operands", "incomplete tile or invalid read");
        if (step && (bank != held_bank || step != next_k))
            SC_REPORT_FATAL("operands", "feed switched banks or skipped K");
        next_k = step+1;
        held_bank = bank;
        OperandVector v{};
        if (matrix && (step & 1u)) return upper;
        for (unsigned g=0; g<groups; ++g) {
            const unsigned index = matrix ? g*(bytes/8/groups)+step/2 : (step*groups+g)/2;
            if (index >= src.written) continue; // eight-byte tail on DOT16
            if (!matrix && ((step*groups+g)&1u)) {
                v[g] = upper[g & ~1u];
                continue;
            }
            const auto word = src.words.at(index);
            v[g] = std::uint32_t(word);
            upper[g] = std::uint32_t(word >> 32);
        }
        return v;
    }
};

struct Operands : sc_core::sc_module {
    explicit Operands(sc_core::sc_module_name name) : sc_module(name) {}
    std::array<Operand, 2> ports{};
    unsigned registered = 0;
    std::array<unsigned long long, 2> writes{};
    unsigned long long read_words = 0, write_words = 0, vectors = 0;
};
std::unique_ptr<Operands> model;
}  // namespace

void init_operands() {
    model = std::make_unique<Operands>("operands");
}

void report_operands() {
    std::printf("SC_LOADER,bits=%u,a_writes=%llu,b_writes=%llu\n",
                load_words*64, model->writes[0], model->writes[1]);
    std::printf("SC_OPERANDS,read_words=%llu,write_words=%llu,vectors=%llu\n",
                model->read_words, model->write_words, model->vectors);
}

void operand_write(bool weights, unsigned slot, unsigned offset, std::uint64_t data) {
    model->ports[weights].write(slot,offset,data);
    ++model->write_words;
}

OperandVector operand_read(bool weights, unsigned slot, unsigned step, unsigned bytes) {
    model->read_words += operand_vector_bytes==4 ? !(step & 1u)
                        : std::min(operand_vector_bytes,bytes-step*operand_vector_bytes)/8;
    ++model->vectors;
    return model->ports[weights].read(slot,step,bytes,false);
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
        unsigned wbank, unsigned wlane, unsigned waddr, const svBitVecVal* wdata,
        svBit ren, unsigned rbank, unsigned k, svBit* packed_mode, svBitVecVal* vector) {
    const unsigned pitch = sc_pe4_pitch(id == 1);
    *packed_mode = pitch != 0;
    std::fill_n(vector,operand_vector_bytes/4,0u);
    if (id > 1) SC_REPORT_FATAL("operands", "unknown operand port");
    if (wen && ren && wbank == rbank)
        SC_REPORT_FATAL("operands", "concurrent load and compute on a single bank");
    if (wen) ++model->writes[id];
#ifdef SC_MESH_DOT4
    if (pitch || depth!=256)
        SC_REPORT_FATAL("operands","DOT4 mesh requires native mode and K depth 256");
    auto& ports=model->ports[id].banks;
    if (wen) {
        ports.at(wbank).load(wlane,waddr,wdata);
        model->write_words+=load_words;
    }
    if (ren) {
        ports.at(rbank).read_group(k,vector);
        model->read_words+=operand_vector_bytes/8;
        ++model->vectors;
    }
#else
    if (!pitch) return;
    if (pitch%8 || pitch > depth || pitch > 256)
        SC_REPORT_FATAL("operands", "PE4 requires one aligned K tile of at most 256 bytes");
    if (wen) {
        // One physical write. Keep the packed storage indexed in 64-bit
        // units for the PE4 readers and skip unused bytes of the last word.
        const unsigned base = waddr*load_words;
        if (wlane >= side || base >= pitch/8)
            SC_REPORT_FATAL("operands", "PE4 write outside tile");
        for (unsigned i=0; i<std::min(load_words,pitch/8-base); ++i) {
            const auto word = std::uint64_t(wdata[2*i]) | (std::uint64_t(wdata[2*i+1])<<32);
            operand_write(id, wbank, wlane*(pitch/8)+base+i, word);
        }
    }
    if (ren) {
        auto v = model->ports[id].read(rbank,k,pitch*side,true);
        model->read_words += (k & 1u) ? 0 : groups;
        ++model->vectors;
        std::copy(v.begin(),v.end(),vector);
    }
#endif
}
