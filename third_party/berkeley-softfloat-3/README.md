# Berkeley SoftFloat reciprocal port

[Berkeley SoftFloat Release 3e](https://github.com/ucb-bar/berkeley-softfloat-3/tree/c7108fe3ed4138751b141840b1cc359af0f1d445)
by John R. Hauser is licensed under the [BSD 3-Clause terms](COPYING.txt).
The two unmodified C files in this directory document the port. The NPU
build uses only [queue5_recip.sv](../../rtl/compute/queue5_recip.sv).

- [f16_div.c](https://github.com/ucb-bar/berkeley-softfloat-3/blob/c7108fe3ed4138751b141840b1cc359af0f1d445/source/f16_div.c)
  supplies the reciprocal estimate and the residual correction approach
  used when `SOFTFLOAT_FAST_DIV32TO16` is disabled.
- [s_approxRecip_1Ks.c](https://github.com/ucb-bar/berkeley-softfloat-3/blob/c7108fe3ed4138751b141840b1cc359af0f1d445/source/s_approxRecip_1Ks.c)
  supplies the 16 pairs of 16-bit linear coefficients (512 bits in total).

## Specialization for binary16

Fixing the numerator to 1.0 allows one signed remainder comparison to
replace the general division refinement. For normalized input significand
`d` in 1024 through 2047, set `i = (d >> 6) & 15` and compute

```
seed = K0[i] - ((K1[i] * (d & 63)) >> 10)
s    = 5 + max(0, biased_input_exponent - 28)
q    = (seed + 46) >> s
N    = 1 << (26 - s)
```

Checking the 1024 integer significands gives
`0 <= 2^26 - seed*d <= 60*d`. The bias of 46 centers the seed error
by 30 and adds 16 for rounding at bit 5. For every shift from 5 to 7,
`-1.5 < q - N/d < 1.5`, so the rounded result can differ from `q` by
at most one. The exact remainder `N - q*d` has magnitude below 3072.
Since `N` is divisible by 8192, the low 13 bits of `-q*d` interpreted as
signed give that remainder exactly. Comparing twice the remainder with
`+d` and `-d` implements a single nearest-even rounding, including for
subnormal outputs.

## Timing and special values

The datapath accepts one input per clock. Rising edge 1 captures the
normalization and coefficient lookup, edge 2 the initial estimate, edge 3
the remainder, edge 4 the corrected significand and edge 5 the registered
binary16 output. All stages advance each clock. The caller tracks valid
cycles and ignores the initial four outputs.

Signed zero reciprocates to signed infinity,
signed infinity to signed zero, and all NaNs map to `0x7e00`. It reports
no exception flags. Round-to-nearest-even is the only rounding mode.
