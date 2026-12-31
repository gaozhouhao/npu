#include "Vcrossbar_diff.h"
#include "crossbar.hpp"
#include <systemc>
#include <random>

SC_MODULE(Stimulus) {
    Vcrossbar_diff dut;
    std::mt19937 rng{0xF1E6};
    unsigned cycles = 0;
    SC_CTOR(Stimulus) { SC_THREAD(run); }

    unsigned edge(unsigned ready) {
        dut.out_ready = ready;
        dut.clk = 0;
        dut.eval();
        const auto accepted = dut.in_valid & dut.in_ready;
        dut.clk = 1;
        dut.eval();
        ++cycles;
        wait(1, sc_core::SC_NS);
        return accepted;
    }

    void offer(unsigned i, unsigned dest, bool last) {
        dut.in_valid |= 1u << i;
        dut.in_last = (dut.in_last & ~(1u << i)) | (unsigned(last) << i);
        dut.in_dest = (dut.in_dest & ~(7u << (3*i))) | (dest << (3*i));
        for (unsigned k=0; k<4; ++k) dut.in_data[4*i+k] = rng();
    }

    void run() {
        dut.reset = 1;
        edge(0);
        dut.reset = 0;
        // Reset while a partially transferred packet owns a grant.
        offer(5, 0, false);
        edge(0);
        dut.in_valid = 0;
        edge(1);
        edge(1);
        dut.reset = 1;
        edge(0);
        dut.reset = 0;
        // Invalid destinations have no credit.
        offer(0, 6, true);
        offer(1, 7, true);
        if (edge(63)) SC_REPORT_FATAL("test", "invalid destination accepted");

        // Fill all 144 slots. The first pop at each output must not
        // immediately return a credit on the same edge.
        for (unsigned j=0; j<6; ++j)
            for (unsigned n=0; n<4; ++n) {
                for (unsigned i=0; i<6; ++i) offer(i, j, true);
                if (edge(0) != 63) SC_REPORT_FATAL("test", "early input stall");
            }
        for (unsigned i=0; i<6; ++i) offer(i, i, true);
        if (edge(63)) SC_REPORT_FATAL("test", "early credit");
        for (unsigned n=0; n<30; ++n) dut.in_valid &= ~edge(63);
        if (dut.busy || dut.in_valid) SC_REPORT_FATAL("test", "drain failed");

        // Six concurrent packet streams with independent stalls, gaps,
        // queue wrap, held valid/data, destination contention and long tails.
        unsigned remaining[6]{}, route[6]{};
        for (unsigned n=0; n<100256; ++n) {
            for (unsigned i=0; i<6; ++i) {
                if (dut.in_valid & (1u << i)) continue;
                if (n<100000 && rng()%4 == 0) continue;
                if (!remaining[i]) {
                    if (n>=100000) continue;
                    remaining[i] = 1 + rng()%16;
                    route[i] = rng()%6;
                }
                offer(i, route[i], --remaining[i] == 0);
            }
            dut.in_valid &= ~edge(n<100000 ? rng() & 63 : 63);
        }
        if (dut.busy || dut.in_valid) SC_REPORT_FATAL("test", "random drain failed");
        dut.final();
        report_crossbar();
        std::printf("SystemC vs RTL crossbar PASS cycles=%u\n", cycles);
    }
};

int sc_main(int argc, char** argv) {
    Verilated::commandArgs(argc, argv);
    init_crossbar();
    Stimulus test("stimulus");
    sc_core::sc_start();
    return 0;
}
