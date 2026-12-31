#include "Vflexcross_trans.h"
#include "trans.hpp"
#include <systemc>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <random>
#include <vector>

namespace {
using Bytes = std::vector<unsigned char>;
std::uint64_t word(const Bytes& bytes, unsigned pos) {
    std::uint64_t value = 0;
    for (unsigned i=0; i<8; ++i) value |= std::uint64_t(bytes[pos+i]) << (8*i);
    return value;
}
}

int sc_main(int argc, char** argv) {
    Verilated::commandArgs(argc, argv);
    init_trans();
    Vflexcross_trans dut;
    std::mt19937 rng(138);
    auto edge = [&] {
        dut.clk = 0;
        dut.eval();
        dut.clk = 1;
        dut.eval();
    };
    dut.reset = 1;
    dut.in_last = 0;
    dut.in_data = 0;
    edge();
    // Abort a partial receive and a stalled output.
    for (int beats : {3, 8, 12, 16}) {
        dut.reset = 0;
        dut.mode = 1;
        dut.in_valid = 1;
        dut.out_ready = 0;
        for (int i=0; i<beats; ++i) edge();
        dut.reset = 1;
        edge();
        if (!dut.in_ready || dut.out_valid) SC_REPORT_FATAL("test", "P5 reset");
    }
    dut.reset = 0;
#ifdef SC_EVENTS
    const unsigned max_mode = 36;
    const char* kib = std::getenv("SC_TRANS_KIB");
    const unsigned dual_limit = kib && *kib == '1' ? 512 : 1024;
#else
    const unsigned max_mode = argc > 1 ? 3 : 35;
    const unsigned dual_limit = 0;
#endif
    for (unsigned mode=1; mode<=max_mode; ++mode) {
        // Direct reference transpose of byte cells or 32-bit cells.
        const unsigned rows = mode == 36 ? 1 : mode == 1 ? 8 : mode == 2 ? 2 : 4;
        const unsigned cols = mode == 36 || mode == 1 ? 8 : mode == 2 ? 4 : mode == 3 ? 2 : 8*(mode-3);
        const unsigned cell = mode == 2 || mode == 3 ? 4 : 1;
        const unsigned bytes = rows*cols*cell;
        dut.mode = mode;
        const unsigned blocks = 12;
        Bytes input(bytes*blocks), expected;
        for (unsigned block=0; block<blocks; ++block) {
            for (unsigned i=0; i<bytes; ++i) input[block*bytes+i] = rng();
            for (unsigned x=0; x<cols; ++x)
                for (unsigned y=0; y<rows; ++y)
                    for (unsigned b=0; b<cell; ++b)
                        expected.push_back(input[block*bytes+(y*cols+x)*cell+b]);
        }
        // A continuous stream checks throughput. The second pass forces
        // long output stalls, then independent source and sink bubbles.
        for (bool random : {false,true}) {
            unsigned rx=0, tx=0, cycles=0;
            dut.in_valid = 0;
            bool held = false;
            while (tx < expected.size()) {
                if (++cycles > 12*input.size()) SC_REPORT_FATAL("test","timeout");
                if (!dut.in_valid && rx < input.size() && (!random || rng()%3)) {
                    dut.in_valid = 1;
                    dut.in_data = word(input,rx);
                    dut.in_last = rx+8 == input.size();
                }
                dut.out_ready = !random || (cycles > bytes/2 && rng()%2);
                if (held && !dut.out_valid) SC_REPORT_FATAL("test","output withdrawn");
                if (dut.out_valid && (rx < (tx/bytes+1)*bytes ||
                        dut.out_data != word(expected,tx) ||
                        dut.out_last != (tx+8 == expected.size())))
                    SC_REPORT_FATAL("test","early, incorrect or unstable output");
                const bool push = dut.in_valid && dut.in_ready;
                const bool pop = dut.out_valid && dut.out_ready;
                held = dut.out_valid && !dut.out_ready;
                edge();
                if (push) { rx += 8; dut.in_valid = 0; }
                if (pop) tx += 8;
            }
            if (rx != input.size() || dut.out_valid || !dut.in_ready)
                SC_REPORT_FATAL("test","stream not drained");
            const unsigned ideal = (bytes <= dual_limit ? blocks+1 : 2*blocks)*bytes/8;
            if (!random && cycles != ideal) SC_REPORT_FATAL("test","stream throughput");
        }
    }
    dut.final();
    report_trans();
    std::printf("TRANS PASS modes=1..%u\n", max_mode);
    return 0;
}
