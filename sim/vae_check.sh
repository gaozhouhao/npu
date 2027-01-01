#!/usr/bin/env bash
# Short VAE regression. No network download and no full-network workload.
set -euo pipefail
cd "$(dirname "$0")/.."
export VERILATOR=${VERILATOR:-verilator} PYTHON=${PYTHON:-python3} JOBS=${JOBS:-2}
out=$(realpath -m "${BUILD_DIR:-build}/vae")
core=$(realpath "${1:?pass the path to the AXI64 LiteDRAM simulation core}")
mkdir -p "$out"

"$PYTHON" -m unittest discover -s compiler -p 'test_*.py'
"$PYTHON" sim/tb/unit/compute/vae/check.py --sc
BUILD_DIR="$out/stream" bash sim/vae_stream.sh
"$VERILATOR" --binary --timing --assert -j "$JOBS" --timescale 1ns/1ps -Wno-fatal \
    --top-module graph_model_npu_tb --Mdir "$out/rtl" \
    -MAKEFLAGS "OPT_FAST=-O0 VM_PARALLEL_BUILDS=0" -GMEM_WORDS=65536 -GMAX_LAYER_WORDS=8192 \
    -GAXI_WRITE_WIDTH=64 -DNPU_PERF_ENABLE -DNPU_IDMA -DNPU_IDMA_OUTSTANDING=4 \
    -DNPU_FLEXCROSS -DNPU_PROGRAM -DNPU_VAE -DNPU_LITEDRAM -Isim/litedram \
    rtl/compute/vae_pkg.sv -f third_party/idma/rtl.f -f sim/filelists/idma.f -f sim/filelists/rtl.f \
    rtl/compute/{vae_slice,vae_engine}.sv rtl/control/vae_fabric.sv \
    "$core" sim/litedram/npu_litedram.sv sim/tb/system/graph_model_npu_tb.sv
VAE256=1 SC_EVENTS=1 LOCKSTEP=0 bash sim/systemc/build.sh "$out/sc" "$core" 65536 8192
"$PYTHON" sim/vae_check.py --sc "$out/sc/Vgraph_model_npu_tb" \
    --rtl "$out/rtl/Vgraph_model_npu_tb" --out "$out/cases"
PYTHONPATH=compiler:sim/systemc/tests "$PYTHON" sim/systemc/tests/events.py \
    "$out/sc/Vgraph_model_npu_tb" --quick --out "$out/branch"
