// Arithmetic model of one 64-bit VAE slice. Binary64 represents all finite
// intermediate slice products here exactly (including binary16 times a 31-bit scale).
#include "svdpi.h"
#include <algorithm>
#include <cmath>
#include <cstdint>

namespace {
using Wide = std::int64_t;
enum Op : unsigned char {
    Add, Sub, Mul, Max, Min, Relu, Clamp, Abs, Requant,
    HalfAdd, HalfSub, HalfMul, ToInt, ToHalf, Quant, Dequant,
    Exp, Recip, ReduceMax, ReduceMin, ReduceSum
};

int i8(unsigned x) { return int(x & 127) - int(x & 128); }
unsigned pack_i8(Wide x) { return unsigned(std::clamp<Wide>(x, -128, 127)) & 255; }

// VAE's legacy integer path rounds the magnitude up on a tie. Its largest
// product is 255*255*(2^31-1), so adding the rounding bit fits in int64.
Wide round_shift(Wide x, unsigned shift) {
    if (!shift) return x;
    const Wide magnitude = (std::abs(x) + (Wide{1} << (shift-1))) >> shift;
    return x < 0 ? -magnitude : magnitude;
}

// The half and floating quantize paths use ties-to-even. The argument is
// finite and bounded before conversion, independent of the host rounding mode.
int round_even(double x) {
    const int base = int(std::floor(x));
    const double fraction = x - base;
    return base + (fraction > 0.5 || (fraction == 0.5 && base % 2 != 0));
}

double unpack_half(unsigned h) {
    const int e = (h >> 10) & 31;
    const int f = h & 1023;
    if (e == 31) return f ? NAN : ((h & 0x8000) ? -INFINITY : INFINITY);
    const double magnitude = e ? std::ldexp(1024 + f, e-25) : std::ldexp(f, -24);
    return h & 0x8000 ? -magnitude : magnitude;
}

unsigned pack_half(double x) {
    if (std::isnan(x)) return 0x7e00;
    const unsigned sign = std::signbit(x) ? 0x8000 : 0;
    x = std::abs(x);
    if (x >= 65520) return sign | 0x7c00;
    if (x < 0x1p-14) return sign | round_even(std::ldexp(x, 24));
    const int exponent = std::ilogb(x);
    // Include the hidden bit in the addition so a rounded significand of
    // 2048 naturally carries into the exponent.
    return sign | (((exponent+14) << 10) + round_even(std::ldexp(x, 10-exponent)));
}
} // namespace

extern "C" unsigned sc_vae_slice(unsigned char op, svBit relu, unsigned a,
                                 unsigned b, const svBitVecVal* params) {
    const int za = i8(params[0]), zb = i8(params[1]), zc = i8(params[2]);
    const Wide ma = params[3] & 0x7fffffff, mb = params[4] & 0x7fffffff;
    // Invalid parameters are rejected at issue. Even when the controller is
    // idle its combinational DPI inputs may contain arbitrary shift values.
    const int shift = params[5] & 63;
    if (op == ReduceMax || op == ReduceMin) {
        const double x = unpack_half(a), z = unpack_half(b);
        if (std::isnan(x) || std::isnan(z)) return 0x7e00;
        if (!x && !z) return (op == ReduceMax ? a & b : a | b) & 0x8000;
        return pack_half(op == ReduceMax ? std::max(x,z) : std::min(x,z));
    }
    unsigned y = 0;
    if (op < HalfAdd) {
        for (unsigned lane = 0; lane < 4; ++lane) {
            const int x = i8(a >> (lane*8)), z = i8(b >> (lane*8));
            Wide value;
            switch (op) {
            case Add:     value = (x-za)*ma + (z-zb)*mb; break;
            case Sub:     value = (x-za)*ma - (z-zb)*mb; break;
            case Mul:     value = (x-za)*(z-zb)*ma; break;
            case Max:     value = std::max(x, z); break;
            case Min:     value = std::min(x, z); break;
            case Relu:    value = std::max(x, 0); break;
            case Clamp:   value = std::min(std::max(x, za), zb); break;
            case Abs:     value = std::abs(x); break;
            case Requant: value = (x-za)*ma; break;
            default: return 0;
            }
            if (op <= Mul || op == Requant) {
                value = round_shift(value, shift) + zc;
                if (relu) value = std::max<Wide>(value, zc);
            }
            y |= pack_i8(value) << (lane*8);
        }
        return y;
    }

    for (unsigned lane = 0; lane < 2; ++lane) {
        if (op == ToHalf || op == Dequant) {
            const int x = i8(a >> (lane*8));
            const double result = op == ToHalf ? double(x) : std::ldexp((x-za)*ma, -shift);
            y |= pack_half(result) << (lane*16);
        } else if (op == ToInt || op == Quant) {
            double x = unpack_half(a >> (lane*16));
            if (op == Quant && std::isfinite(x)) x = std::ldexp(x*ma, -shift);
            // Bound infinities and large values before integer conversion.
            // 256 already saturates for any signed 8-bit output zero point.
            x = std::isnan(x) ? 0.0 : std::clamp(x, -256.0, 256.0);
            y |= pack_i8(op == ToInt ? int(x) : round_even(x)+zc) << (lane*8);
        } else if (op <= HalfMul) {
            const double x = unpack_half(a >> (lane*16)), z = unpack_half(b >> (lane*16));
            y |= pack_half(op == HalfAdd ? x+z : op == HalfSub ? x-z : x*z) << (lane*16);
        }
    }
    return y;
}

// One lane shared by P3. The controller models the five registers separately.
// Round directly from double to avoid double rounding via binary32.
extern "C" unsigned short sc_vae_special(svBit reciprocal, unsigned short operand) {
    const double x = unpack_half(operand);
    return static_cast<unsigned short>(pack_half(reciprocal ? 1.0 / x : std::exp(x)));
}

// Accumulate in units of the smallest subnormal. The stream controller
// separately tracks infinities and NaNs, feeding zero for those operands.
extern "C" long long sc_vae_accumulate(long long prior, unsigned short value) {
    const double x = unpack_half(value);
    return std::isfinite(x) ? prior + static_cast<long long>(std::ldexp(x,24)) : prior;
}

extern "C" unsigned short sc_vae_pack_sum(long long total) {
    // Only totals with |total| < 2^40 can round to a finite half.
    return static_cast<unsigned short>(pack_half(std::ldexp(double(total),-24)));
}
