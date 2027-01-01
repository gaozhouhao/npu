#include "Vqueue5_recip.h"
#include <cstdio>
extern "C" {
#include "softfloat.h"
}
static uint16_t pattern(unsigned i) { return uint16_t(0x9e37u * i + 0x7c00u); }
int main() {
    Vqueue5_recip dut;
    uint16_t results[65536];
    int mismatch = 0;
    for (unsigned clock=0; clock<65536+4; ++clock) {
        dut.clk = 0;
        dut.x = pattern(clock);
        dut.eval();
        dut.clk = 1;
        dut.eval();
        if (clock < 4) continue;
        uint16_t x = pattern(clock-4);
        uint16_t expected = f16_div(float16_t{0x3c00}, float16_t{x}).v;
        if ((expected & 0x7fff) > 0x7c00) expected = 0x7e00;
        if (expected != dut.y && ++mismatch < 10)
            printf("x=%04x result=%04x expected=%04x\n", x, dut.y, expected);
        results[x] = dut.y;
    }
    FILE *out = fopen("recip.bin", "wb");
    fwrite(results, sizeof(results[0]), 65536, out);
    fclose(out);
    printf("5-stage SoftFloat RNE reciprocal mismatch count=%d / 65536\n", mismatch);
    return mismatch != 0;
}
