#!/usr/bin/env bash
# Build the same AXI64, iDMA4 and LiteDRAM configuration as the program RTL.
set -euo pipefail
build=$(realpath -m "${1:?object directory}")
# The short tests reuse the same platform, without LiteDRAM preload.
case "${2:?litedram_core.v, --smoke or --l1m}" in
    --smoke)
        top=program_npu_tb
        opts=(sim/tb/support/axi_memory_model.sv sim/tb/system/program_npu_tb.sv)
        ;;
    --l1m)
        top=program_l1m_tb
        opts=(-CFLAGS -DSC_L1M_TEST sim/tb/unit/dma/program_l1m_tb.sv)
        ;;
    *)
        top=graph_model_npu_tb
        opts=(-GMEM_WORDS="${3:?image words}" -GMAX_LAYER_WORDS="${4:?max layer words}"
              -GAXI_WRITE_WIDTH=64 -DNPU_LITEDRAM -DNPU_PERF_ENABLE -Isim/litedram
              "$(realpath "$2")" sim/litedram/npu_litedram.sv sim/tb/system/graph_model_npu_tb.sv)
        ;;
esac
cd "$(dirname "$0")/../.."
mkdir -p "$build"
inc=${SYSTEMC_INCLUDE:-/usr/include}
lib=${SYSTEMC_LIBDIR:-/usr/lib}
export MAKEFLAGS=VM_PARALLEL_BUILDS=0
mapfile -t sources < <(cat third_party/idma/rtl.f sim/filelists/{idma,rtl}.f |
    grep -vE '/(program_reader|program_dispatch|npu_flexcross|program_l1m|gemm_pe|gemm_array|operand_banks|flexcross_trans|flexcross_gemv)\.sv$')
if [[ ${SC_EVENTS:-0} == 1 ]]; then
    if [[ $top != graph_model_npu_tb || ${LOCKSTEP:-0} == 1 ]]; then
        echo "SC_EVENTS requires the standalone SystemC + LiteDRAM graph platform" >&2
        exit 2
    fi
    "${PYTHON:-python3}" sim/systemc/event_platform.py "$build"
    mapfile -t sources < <(printf '%s\n' "${sources[@]}" |
        grep -vE '/(idma_read_align|idma_add_engine|program_fabric|gemm_tile_scheduler|operand_bank_controller)\.sv$')
    sources+=(-DNPU_SC_EVENTS -CFLAGS -DSC_EVENTS "-I$build" -Isim/systemc
              "$build"/rtl_{idma_read_align,idma_add_engine,gemm_tile_scheduler,operand_bank_controller}.sv
              sim/systemc/event_ports.sv sim/systemc/loops.sv "$PWD"/sim/systemc/loops.cpp)
    opts[-1]="$build/event_graph.sv"
fi
if [[ ${VAE256:-0} == 1 ]]; then
    sources=(-DNPU_VAE -CFLAGS -DSC_VAE rtl/compute/vae_pkg.sv "${sources[@]}" sim/systemc/vae_slice.sv
             rtl/compute/vae_engine.sv rtl/control/vae_fabric.sv "$PWD/sim/systemc/vae_slice.cpp")
fi
# Mode zero still uses the unmodified operand SRAM implementation.
sed 's/^module /module rtl_/' rtl/memory/operand_banks.sv >"$build/rtl_operand_banks.sv"
# DOT8 stays intact as the mode-zero baseline in the SC-only P1 adapter.
sed 's/^module flexcross_gemv /module rtl_flexcross_gemv /' rtl/compute/flexcross_gemv.sv >"$build/rtl_flexcross_gemv.sv"
sources+=("$build/rtl_operand_banks.sv" "$build/rtl_flexcross_gemv.sv")
# Optional independent RTL instances see the same inputs and only drive checks.
if [[ ${LOCKSTEP:-0} == 1 ]]; then
    sources+=(-DNPU_SC_LOCKSTEP -CFLAGS -DSC_RTL_LOCKSTEP rtl/control/program_reader.sv rtl/compute/gemm_pe.sv)
    for file in rtl/control/{program_dispatch,npu_flexcross}.sv rtl/memory/program_l1m.sv rtl/compute/{gemm_array,flexcross_trans}.sv; do
        shadow="$build/rtl_${file##*/}"
        sed 's/^module /module rtl_/' "$file" >"$shadow"
        sources+=("$shadow")
    done
fi
build_model() {
    "${VERILATOR:-verilator}" --cc --exe --build --timing --assert -j "${JOBS:-3}" \
        --timescale 1ns/1ps -Wno-fatal --top-module "$top" --prefix Vgraph_model_npu_tb \
        --Mdir "$build" -MAKEFLAGS OPT_FAST=-O3 "$@" \
        -DNPU_IDMA -DNPU_IDMA_OUTSTANDING=4 -DNPU_FLEXCROSS -DNPU_PROGRAM \
        -CFLAGS "-O3 -march=native -pipe -I$inc -DSC_CPLUSPLUS=201703L -DVL_TIME_CONTEXT" \
        -LDFLAGS "-L$lib -Wl,-rpath,$lib -lsystemc" \
        "${sources[@]}" \
        sim/systemc/{frontend,array,crossbar,l1m,trans,operands,dot4}.sv "${opts[@]}" \
        "$PWD"/sim/systemc/{main,frontend,array,crossbar,l1m,trans,operands,dot4}.cpp
}

# GCC profiles name their object files. Keep both passes in the same
# directory and force a rebuild when changing flags, even on a warm build.
if [[ ${SC_PGO:-0} == 1 && $top == graph_model_npu_tb && ${SC_EVENTS:-0} != 1 ]]; then
    if (( $3 < 40960 || $4 < 7168 )); then
        echo "SC_PGO requires MEM_WORDS >= 40960 and MAX_LAYER_WORDS >= 7168" >&2
        exit 2
    fi
    profile=$(mktemp -d "$build/pgo.XXXXXXXX")
    build_model -MAKEFLAGS -B -CFLAGS "-fprofile-generate=$profile" -LDFLAGS "-fprofile-generate=$profile"
    "${PYTHON:-python3}" sim/systemc/train.py "$build/Vgraph_model_npu_tb"
    build_model -MAKEFLAGS -B -CFLAGS "-fprofile-use=$profile -Werror=missing-profile" -LDFLAGS "-fprofile-use=$profile"
elif grep -qs -- '-fprofile-' "$build/Vgraph_model_npu_tb.mk"; then
    # Do not link instrumented objects into a subsequent plain build.
    build_model -MAKEFLAGS -B
else
    build_model
fi
