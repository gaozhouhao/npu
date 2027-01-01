#include <systemc>
#include "svdpi.h"
#include "array.hpp"

#include <algorithm>
#include <array>
#include <cstdint>
#include <cstdio>
#include <memory>
#include <cstring>
#include <cmath>

namespace {
using sc_geometry::side;
using sc_geometry::dot_lanes;
using Vector = std::array<std::int8_t, dot_lanes>;

int dot(const Vector& a, const Vector& b) {
    if constexpr (dot_lanes == 1) return a[0]*b[0];
    // Sum of four signed INT8 products needs 18 bits. The single-cycle
    // model reduces in two pairs before updating the INT32 accumulator.
    return (a[0]*b[0] + a[1]*b[1]) + (a[2]*b[2] + a[3]*b[3]);
}
constexpr unsigned history = dot_lanes == 4 ? 16 : 2 * side;
constexpr unsigned fp_delay = 4; // product + expansion registers, then two carry flushes

// Independent reference. Store a mathematical integer sum, not copies
// of the local carry registers. No FP32 rounding until a whole K block
// has been consumed. A finite half is an integer multiple of 2^-24.
std::uint32_t encode(float f) {
    if (std::isnan(f)) return 0x7fc00000u;
    std::uint32_t bits;
    std::memcpy(&bits,&f,sizeof(bits));
    return bits;
}
struct HalfDot {
    __int128 exact = 0;
    bool nan = false, pos_inf = false, neg_inf = false;
    static std::int64_t units(unsigned x) {
        int e = (x>>10)&31;
        std::int64_t significand = (x&1023) + (e ? 1024 : 0);
        return (x&32768 ? -1 : 1)*(significand << std::max(0,e-1));
    }
    void product(unsigned a, unsigned b) {
        const unsigned x = a&32767, y = b&32767;
        if (x >= 0x7c00 || y >= 0x7c00) {
            if (x>0x7c00 || y>0x7c00 || !x || !y) nan = true;
            else if ((a^b)&32768) neg_inf = true;
            else pos_inf = true;
        } else exact += __int128(units(a))*units(b);
    }
    std::uint32_t bits() const {
        if (nan || (pos_inf && neg_inf)) return 0x7fc00000u;
        if (pos_inf || neg_inf) return neg_inf ? 0xff800000u : 0x7f800000u;
        return encode(static_cast<float>(exact) * 0x1p-48f);
    }
};
unsigned half(const Vector& a, unsigned i) {
    return std::uint8_t(a[i]) + (unsigned(std::uint8_t(a[i+1]))<<8);
}

// Age r+c includes both edge skew and mesh forwarding. The ring also
// retains bubbles, so stalls and the last diagonal have the same latency.
struct Lane {
    std::array<Vector,history> data{};
    unsigned valid = 0;

    void shift(unsigned pos, const svBitVecVal* words, unsigned mask, unsigned i, unsigned bytes) {
        for (unsigned l=0; l<dot_lanes; ++l) {
            const unsigned index = i*dot_lanes + l;
            data[pos][l] = l < bytes ? std::int8_t(words[index/4] >> (8*(index%4))) : 0;
        }
        valid = (valid << 1) | ((mask >> i) & 1u);
    }
    unsigned outputs(unsigned i) const {
        return ((valid << 1) >> i) & ((2u << side)-1);
    }
};

struct Array : sc_core::sc_module {
    explicit Array(sc_core::sc_module_name name) : sc_module(name) {}

    std::array<Lane,side> rows{}, cols{};
    std::array<std::uint32_t,side*side> sums{};
    std::array<HalfDot, dot_lanes == 4 ? side*side : 0> blocks{};
    std::uint64_t half_groups = 0;
    unsigned pos = 0;
    std::uint64_t macs = 0, groups = 0, masked_macs = 0;
    unsigned peak = 0;

    void tick(bool reset, bool clear, bool fp16, const svBitVecVal* a, const svBitVecVal* b,
              unsigned av, unsigned bv, unsigned bytes, svBitVecVal* mask_a, svBitVecVal* mask_b) {
        if (reset) {
            rows = {};
            cols = {};
            sums.fill(0);
            pos = 0;
            macs = groups = half_groups = masked_macs = 0;
            peak = 0;
            std::fill_n(mask_a,side,0u);
            std::fill_n(mask_b,side,0u);
            return;
        }
        if constexpr (dot_lanes == 4) {
            if (av || bv) {
                if (av != (1u<<side)-1 || av != bv || clear || !bytes || bytes>dot_lanes)
                    SC_REPORT_FATAL("DOT4", "invalid operand group");
                ++groups;
                if (fp16 && bytes%2) SC_REPORT_FATAL("DOT2","partial half element");
                half_groups += fp16;
                masked_macs += side*side*(dot_lanes-bytes)/(fp16 ? 2 : 1);
            }
        }
        pos = (pos-1) & (history-1);
        for (unsigned i=0; i<side; ++i) {
            rows[i].shift(pos, a, av, i, bytes);
            cols[i].shift(pos, b, bv, i, bytes);
            mask_a[i] = rows[i].outputs(i);
            mask_b[i] = cols[i].outputs(i);
        }
        if (clear) {
            if constexpr (dot_lanes == 4) blocks.fill({});
            sums.fill(0);
            return;
        }
        // The consumer sees a complete FP32 result four clocks later
        // than the old dot4 datapath, while the mesh still advances at II=1.
        const unsigned extra = fp16 ? fp_delay : 0;
        const auto before = macs;
        for (unsigned r=0; r<side; ++r) {
            if (!(rows[r].valid >> (r+extra))) continue;
            for (unsigned c=0; c<side; ++c) {
                unsigned delay = r + c + extra;
                if ((rows[r].valid & cols[c].valid) & (1u << delay)) {
                    const unsigned at = (pos + delay) & (history-1);
                    if constexpr (dot_lanes == 4) {
                        if (fp16) {
                            auto& block = blocks[side*r+c];
                            for (unsigned i : {0u,2u})
                                block.product(half(rows[r].data[at],i),half(cols[c].data[at],i));
                            sums[side*r+c] = block.bits();
                            macs += 2;
                            continue;
                        }
                    }
                    const int product = dot(rows[r].data[at], cols[c].data[at]);
                    sums[side*r+c] += std::uint32_t(product); // modulo 2^32
                    macs += dot_lanes;
                }
            }
        }
        peak = std::max(peak, unsigned(macs-before));
    }
};
std::unique_ptr<Array> mesh;
}  // namespace

void init_array() {
    mesh = std::make_unique<Array>("systolic_array");
}

void report_array() {
    if constexpr (dot_lanes == 4) {
        if (mesh->macs != (mesh->groups*dot_lanes-mesh->half_groups*2)*side*side)
            SC_REPORT_FATAL("DOT4", "incomplete wavefront");
        if (mesh->half_groups)
            std::printf("SC_FP16,groups=%llu,macs=%llu,drain_extra=%u\n",
                static_cast<unsigned long long>(mesh->half_groups),
                static_cast<unsigned long long>(mesh->half_groups*side*side*2),fp_delay);
        std::printf("SC_MESH,side=%u,operand_bits=%u,peak_active=%u,dot_lanes=%u,groups=%llu,masked_macs=%llu\n",
                    side,side*dot_lanes*8,mesh->peak,mesh->half_groups && mesh->half_groups == mesh->groups ? 2u : dot_lanes,
                    static_cast<unsigned long long>(mesh->groups),
                    static_cast<unsigned long long>(mesh->masked_macs));
    } else if constexpr (side == 16)
        std::printf("SC_MESH,side=%u,operand_bits=%u,peak_active=%u\n", side, side*8, mesh->peak);
    std::printf("SC_ARRAY,executed_macs=%llu\n", static_cast<unsigned long long>(mesh->macs));
}

extern "C" void sc_array_tick(svBit reset, svBit clear, svBit fp16, const svBitVecVal* a,
                              const svBitVecVal* b, unsigned av, unsigned bv, unsigned bytes,
                              svBitVecVal* mask_a, svBitVecVal* mask_b, svBitVecVal* sums) {
    mesh->tick(reset, clear, fp16, a, b, av, bv, bytes, mask_a, mask_b);
    std::copy(mesh->sums.begin(),mesh->sums.end(),sums);
}

#ifdef SC_MESH_DOT4
extern "C" unsigned sc_fp32_add(unsigned x, unsigned y) {
    float a,b;
    std::memcpy(&a,&x,sizeof(a));
    std::memcpy(&b,&y,sizeof(b));
    return encode(a+b);
}
#endif
