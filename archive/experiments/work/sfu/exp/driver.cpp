#include "Vqueue5_exp.h"
#include <cstdio>

int main() {
    Vqueue5_exp dut;
    int errors = 0;
    unsigned short ref[65536];
    FILE* f = fopen("golden.bin","rb");
    if (!f || fread(ref,2,65536,f)!=65536) return 2;
    fclose(f);
    // A permutation to alternate between widely different exponents and signs.
    auto operand = [](int i) { return (i*28837 + 1771) & 0xffff; };
    for (int i=0; i<65536+4; ++i) {
        dut.x=operand(i);
        dut.clk=0;
        dut.eval();
        dut.clk=1;
        dut.eval();
        if (i<4) continue;
        int x=operand(i-4);
        if (dut.y!=ref[x] && ++errors<=16) printf("x=%04x RTL=%04x ref=%04x\n",x,dut.y,ref[x]);
    }
    printf("5 rising edges, 65536 exp inputs, %d errors\n", errors);
    return errors!=0;
}
