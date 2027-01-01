#!/bin/bash
# Standalone SystemVerilog DUT. Reuse the SC graph images, host and monitors.
set -euo pipefail
build=$(realpath -m "${1:?build directory}")
core=$(realpath "${2:?LiteDRAM x32 litedram_core.v}")
cd "$(dirname "$0")/.."
mkdir -p "$build/tests"
"${PYTHON:-python3}" - "$build" <<'PY'
import sys
from pathlib import Path
sys.path.insert(0, 'sim/systemc')
from event_platform import emit
from bus256 import bind_backend
build = Path(sys.argv[1])
emit(build)
bind_backend(build)
tb = build/'event_graph.sv'
text = tb.read_text().replace('u_dut.u_frontend.opcode','u_dut.u_frontend.main_op')
import os
stages = int(os.environ.get('PE_STAGES', 1))
if stages not in (1, 2, 3):
    raise ValueError("Expected PE_STAGES=1, 2, or 3")
port = '#(.AXI_WRITE_WIDTH(AXI_WRITE_WIDTH))'
if text.count(port) != 1:
    raise ValueError("Unable to bind top-level PE_STAGES")
tb.write_text(text.replace(port, f'#(.PE_STAGES({stages}), .AXI_WRITE_WIDTH(AXI_WRITE_WIDTH))'))
monitor = Path('sim/systemc/tests/event_monitor.svh').read_text()
(build/'tests/event_monitor.svh').write_text(monitor.replace('sc_ports::','u_dut.').replace('SC_', 'RTL_').replace('`RTL_PE_SIZE', '4'))
PY

"${VERILATOR:-verilator}" --binary --timing --assert -j "${JOBS:-3}" --timescale 1ns/1ps \
    -MAKEFLAGS CFG_CXXFLAGS_PCH_I=-include -Wno-fatal --top-module graph_model_npu_tb --Mdir "$build" \
    -GAXI_WRITE_WIDTH=256 -GMEM_WORDS="${3:-7500000}" -GMAX_LAYER_WORDS="${4:-200704}" \
    -DNPU_LITEDRAM -DNPU_PERF_ENABLE -I"$build" -Isim/litedram -f sim/filelists/queue5.f \
    "$core" "$build/npu_litedram.sv" "$build/event_graph.sv"
