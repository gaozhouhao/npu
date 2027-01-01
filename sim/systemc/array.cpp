#include <systemc>
#include "svdpi.h"
#include "array.hpp"

#include <array>
#include <cstdint>
#include <cstdio>
#include <memory>

namespace {
struct Lane {
    // Byte zero holds this edge's sample. The initial skew and the hops
    // through the array are one continuous chain, even across a clear.
    std::uint64_t data = 0;
    unsigned valid = 0;

    void shift(unsigned word, unsigned mask, unsigned i) {
        data = (data << 8) | ((word >> (8*i)) & 255u);
        valid = (valid << 1) | ((mask >> i) & 1u);
    }
    int sample(unsigned delay) const {
        unsigned byte = (data >> (8*delay)) & 255u;
        return int(byte ^ 128u) - 128;
    }
    // After this edge, position j receives the sample at delay i+j-1.
    // Position (0,0) is driven directly by the adapter.
    unsigned outputs(unsigned i) const {
        return (((valid << 1) >> i) & 31u) << (5*i);
    }
};

struct Array : sc_core::sc_module {
    explicit Array(sc_core::sc_module_name name) : sc_core::sc_module(name) {}

    std::array<Lane,4> rows{}, cols{};
    std::array<std::uint32_t,16> sums{};
    std::uint64_t macs = 0;

    void tick(bool reset, bool clear, unsigned a, unsigned b, unsigned av, unsigned bv,
              unsigned& mask_a, unsigned& mask_b) {
        mask_a = mask_b = 0;
        if (reset) {
            rows = {};
            cols = {};
            sums.fill(0);
            macs = 0;
            return;
        }
        for (unsigned i=0; i<4; ++i) {
            rows[i].shift(a, av, i);
            cols[i].shift(b, bv, i);
            mask_a |= rows[i].outputs(i);
            mask_b |= cols[i].outputs(i);
        }
        if (clear) {
            sums.fill(0);
            return;
        }
        for (unsigned r=0; r<4; ++r) {
            for (unsigned c=0; c<4; ++c) {
                unsigned delay = r + c;
                if ((rows[r].valid & cols[c].valid) & (1u << delay)) {
                    int product = rows[r].sample(delay) * cols[c].sample(delay);
                    sums[4*r+c] += std::uint32_t(product); // modulo 2^32
                    ++macs;
                }
            }
        }
    }
};
std::unique_ptr<Array> mesh;
}  // namespace

void init_array() {
    mesh = std::make_unique<Array>("systolic_array");
}

void report_array() {
    std::printf("SC_ARRAY,executed_macs=%llu\n", static_cast<unsigned long long>(mesh->macs));
}

extern "C" void sc_array_tick(svBit reset, svBit clear, unsigned a, unsigned b,
                              unsigned av, unsigned bv, unsigned* mask_a,
                              unsigned* mask_b, svBitVecVal* sums) {
    mesh->tick(reset, clear, a, b, av, bv, *mask_a, *mask_b);
    for (unsigned i=0; i<16; ++i) sums[i] = mesh->sums[i];
}
