#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/../.."
mkdir -p "${1:?build directory}"
out=$(realpath "$1")
inc=${SYSTEMC_INCLUDE:-/usr/include}
lib=${SYSTEMC_LIBDIR:-/usr/lib}
q="$PWD/sim/systemc/queue5"
"${VERILATOR:-verilator}" --cc --exe --build --assert --x-initial 0 -O3 -j "${JOBS:-2}" \
    --timescale 1ns/1ps --top-module queue5_graph -Wno-fatal --Mdir "$out" \
    -MAKEFLAGS "CFG_CXXFLAGS_PCH_I=-include OPT_FAST=-O3 OPT_SLOW=-O0" \
    -DNPU_RECOVERY_SC -DNPU_SC_DOT4 -DSC_PE_SIZE=4 -DNPU_SC_FAST_MEM \
    -CFLAGS "-march=native -I$inc -I$q -I$PWD/sim/systemc -DSC_CPLUSPLUS=201703L -DVL_TIME_CONTEXT -DSC_MESH_DOT4 -DSC_BUS256 -DNPU_GRAPH_DRIVER" \
    -LDFLAGS "-L$lib -Wl,-rpath,$lib -lsystemc" \
    -f sim/recovery/bus.f rtl/compute/vae_pkg.sv sim/systemc/{queue5/array,vae_slice,l1m256}.sv \
    "$q"/{array,l1m,graph}.cpp "$PWD"/sim/systemc/vae_slice.cpp -f sim/recovery/tile.f -f sim/recovery/aux.f \
    rtl/compute/vae_engine.sv rtl/control/queue5_{dispatch,program}.sv \
    rtl/queue5_recovery_top.sv "$q"/{fast_mem,graph}.sv
