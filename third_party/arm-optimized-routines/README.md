# Arm optimized-routines exponential

The binary16 [RTL port](../../rtl/compute/queue5_exp.sv) uses the MIT option of
Arm's dual license. This directory preserves the following upstream files
byte-for-byte at commit `bf55a9a4002b30ff1b74ecfd13133704c72cda58`.

- [Scalar expf implementation](https://github.com/ARM-software/optimized-routines/blob/bf55a9a4002b30ff1b74ecfd13133704c72cda58/math/scalar/ha/expf.c)
- [Shared table and polynomial coefficients](https://github.com/ARM-software/optimized-routines/blob/bf55a9a4002b30ff1b74ecfd13133704c72cda58/math/scalar/ha/exp2f_data.c)
- [License](https://github.com/ARM-software/optimized-routines/blob/bf55a9a4002b30ff1b74ecfd13133704c72cda58/LICENSE)

The two C files document the source of the algorithm and constants. The build
uses only the SystemVerilog port.

## Adaptation

Each lane accepts one binary16 value on each rising edge. An input sampled on
edge 1 produces a registered result after edge 5. The caller tracks validity
and ignores the first four outputs. There is no internal stall or reset.

1. Capture the binary16 operand.
2. Compute `z = x * 32 * log2(e)` with 20 fractional bits. Classify exceptional
   results, including overflow from 11.09375 and underflow to zero from
   −17.34375 downward.
3. Split `z` into integer `k` and residual `r` in [−0.5, 0.5). Read
   `2^((k mod 32) / 32)` from a 32 × 28-bit table while evaluating
   `delta = c1*r + (c2 + c3*r)*r²`. Keep all 20 fractional bits in the
   linear term and the upper 12 in the quadratic and cubic terms.
4. Multiply the table entry by `1 + delta`, retaining 54 fractional bits.
5. Apply the remaining power of two, normalize and round to binary16,
   including gradual underflow. NaNs map to `0x7e00`.

To recover the table from the upstream `N == 32` block, add `i << 47` to
the unsigned 64-bit word at index `i`, reinterpret the sum as an IEEE
binary64, multiply by `2^27` and round to the nearest integer. For example,
the first two values are 134217728 and 137156714. Rounding the three
`poly_scaled` coefficients times `2^27` gives 227, 31487 and 2907270 in
descending polynomial order. The range-reduction multiplier 387270501 is
`round(log2(e) * 2^28)`.

## Validation

Verilator matched all 65,536 input bit patterns against binary64 exponential
rounded directly to binary16, round-to-nearest ties-to-even with canonical
NaNs. An independent 80-digit decimal exponential compared against binary16
midpoints produced the same reference codes. The stream used
`(28837 * i + 1771) mod 65536` to vary signs and exponents on consecutive
cycles. This check covers the binary16 port only. It makes no claim about
clock frequency or the original binary32 implementation.
