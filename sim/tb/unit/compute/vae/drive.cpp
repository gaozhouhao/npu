// Each record has opcode, ReLU flag, two input words, six parameter words
// and one expected word. The RTL and DPI variants use the same driver.
#include "Vvae_slice.h"
#include <cstdint>
#include <cstdio>

int main() {
    Vvae_slice dut;
    std::uint32_t row[11];
    unsigned count = 0;
    while (const auto n = std::fread(row, sizeof(row[0]), 11, stdin)) {
        if (n != 11) return 2;
        dut.op = row[0];
        dut.relu = row[1];
        dut.a = row[2];
        dut.b = row[3];
        for (int i = 0; i < 6; ++i) dut.params[i] = row[4+i];
        dut.eval();
        if (dut.y != row[10]) {
            std::fprintf(stderr, "VAE vector %u: op relu a b za zb zc ma mb shift expected actual\n", count);
            for (auto field : row) std::fprintf(stderr, "%08x ", field);
            std::fprintf(stderr, "%08x\n", dut.y);
            return 1;
        }
        ++count;
    }
    return std::ferror(stdin) || !count;
}
