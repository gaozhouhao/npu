#include <verilated.h>
#include "Vqueue5_tb.h"
#include <systemc>
#include "l1m.hpp"
#include "array.hpp"


// One kernel time slot per timed testbench event. On a rising edge, DPI
// adapters sample old inputs before the nonblocking register updates.
// No reference trace or precomputed per-job latencies enter this driver.
struct Platform : sc_core::sc_module {
#if SC_VERSION_MAJOR < 3
    SC_HAS_PROCESS(Platform);
#endif
    VerilatedContext& context;
    Vqueue5_tb top;
    Platform(sc_core::sc_module_name name, VerilatedContext& c)
        : sc_module(name), context(c), top(&c, "") {
        SC_METHOD(evaluate);
    }
    void evaluate() {
        const auto now=sc_core::sc_time_stamp().value();
        context.time(now);
        top.eval();
        if (context.gotFinish()) return;
        if (!top.eventsPending()) SC_REPORT_FATAL("platform","no events before finish");
        next_trigger(sc_core::sc_time::from_value(top.nextTimeSlot()-now));
    }
};

int sc_main(int argc, char** argv) {
    sc_core::sc_set_time_resolution(1,sc_core::SC_PS);
    VerilatedContext context;
    context.threads(1);
    context.commandArgs(argc,argv);
    init_l1m();
    init_array();
    Platform platform("platform",context);
    sc_core::sc_start();
    platform.top.final();
    if (!context.gotFinish() || context.gotError()) return 1;
#ifndef SC_L1M_TEST
    report_array();
#endif
    context.statsPrintSummary();
    return 0;
}
