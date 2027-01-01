#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/../.."
mkdir -p "${1:?build directory}"
out=$(realpath "$1")
ddr=$(realpath "${2:?generated AXI256 LiteDRAM simulation core}")
case "${3:?rtl or sc}" in
    rtl)
        sources=(--binary rtl/compute/{gemm_pe,gemm_array,queue5_fp,vae_slice,queue5_exp,queue5_recip}.sv rtl/memory/queue5_l1m.sv)
        ;;
    sc)
        inc=${SYSTEMC_INCLUDE:-/usr/include}
        lib=${SYSTEMC_LIBDIR:-/usr/lib}
        sources=(--cc --exe --build -DNPU_RECOVERY_SC -DNPU_SC_DOT4 -DSC_PE_SIZE=4
            -CFLAGS "-I$inc -I$PWD/sim/systemc/queue5 -I$PWD/sim/systemc -DSC_CPLUSPLUS=201703L -DVL_TIME_CONTEXT -DSC_MESH_DOT4 -DSC_BUS256"
            -LDFLAGS "-L$lib -Wl,-rpath,$lib -lsystemc"
            sim/systemc/{queue5/array,vae_slice,l1m256}.sv "$PWD"/sim/systemc/{queue5/array,queue5/l1m,vae_slice}.cpp
            "$PWD/sim/recovery/main.cpp")
        ;;
    *) exit 2 ;;
esac
"${VERILATOR:-verilator}" --timing --assert --x-initial 0 -j "${JOBS:-2}" --timescale 1ns/1ps \
    --top-module queue5_tb -Wno-fatal --Mdir "$out" \
    -MAKEFLAGS "VM_PARALLEL_BUILDS=0 OPT_FAST=-O0 OPT_SLOW=-O0 OPT_GLOBAL=-O0" \
    -f sim/recovery/bus.f rtl/compute/vae_pkg.sv "${sources[@]}" -f sim/recovery/tile.f -f sim/recovery/aux.f \
    rtl/compute/vae_engine.sv rtl/control/queue5_{dispatch,program}.sv \
    rtl/queue5_recovery_top.sv "$ddr" sim/recovery/queue5_tb.sv
