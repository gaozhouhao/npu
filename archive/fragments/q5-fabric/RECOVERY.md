# Queue5 P4, P5, MATRIX recovery

Source tree snapshot from the INT8 4×4 mesh DOT4 agent on explore/flexcross-program, before FP16. The common tracked version was d2f7803. Only recovered paths are listed. No historical checksums are available for uncommitted files.

* High confidence includes all five queue5_*.sv RTL files. Replayed the original edit scripts and outputs from this agent. Historical counts match at 755 lines total. rtl/dma/npu_idma_pkg.sv includes the two wide port structures from the same session.
* High confidence includes sim/systemc/array.hpp, l1m256.sv, l1m.cpp, trans.sv, trans.cpp, ports256.svh, event_p4.svh and tests/loops.py reconstructed from full prior output and tracked baseline. array.hpp also matches the independent previous-rtl INT8 copy.
* sim/systemc/loops.sv, loops.cpp, l1m.hpp, trans.hpp were already present in the tracked version and unchanged during the original session.
* sim/systemc/tests/event_monitor.svh is the early INT8 version, historical lines 1–140 with last end from d2f7803. Prefer previous-compiler for later FP16.
* generated/program_fabric_ports.svh captures the old generated header. fragments/ contains excerpts only. No complete recovery of issue.hpp, event_ports.sv or queue5_dispatch.sv by this agent.
* verification/ contains the standalone test harnesses. reader.sv is a port-only lint stub and must stay out of production. lint.log passed on recovered files. recheck.sh is a new runner for the historical tests. See recheck.log for progress. Original run passed 143987 MATRIX and 75622 TRANS edge checks.
