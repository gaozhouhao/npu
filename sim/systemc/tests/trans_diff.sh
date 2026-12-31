#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/../../.."
build=$(realpath -m "${1:-$(mktemp -d)}")
mkdir -p "$build"
inc=${SYSTEMC_INCLUDE:-/usr/include}
lib=${SYSTEMC_LIBDIR:-/usr/lib}
export MAKEFLAGS=VM_PARALLEL_BUILDS=0
sed 's/^module /module rtl_/' rtl/compute/flexcross_trans.sv >"$build/rtl_flexcross_trans.sv"
for variant in lockstep extended stream; do
    args=()
    flags=()
    if [[ $variant == lockstep ]]; then
        flags=(-DNPU_SC_LOCKSTEP "$build/rtl_flexcross_trans.sv")
        args=(--lockstep)
    elif [[ $variant == stream ]]; then
        flags=(-CFLAGS -DSC_EVENTS)
    fi
    "${VERILATOR:-verilator}" --cc --exe --build --assert -j "${JOBS:-3}" \
        --Mdir "$build/$variant" --top-module flexcross_trans -DNPU_PROGRAM \
        -CFLAGS "-I$PWD/sim/systemc -I$inc -DSC_CPLUSPLUS=201703L -std=c++17 -pipe" \
        -LDFLAGS "-L$lib -Wl,-rpath,$lib -lsystemc" "${flags[@]}" \
        sim/systemc/trans.sv "$PWD"/sim/systemc/{trans,tests/trans_diff}.cpp
    if [[ $variant == stream ]]; then
        SC_TRANS_KIB=1 "$build/$variant/Vflexcross_trans"
        env -u SC_TRANS_KIB "$build/$variant/Vflexcross_trans"
        SC_TRANS_KIB=2 "$build/$variant/Vflexcross_trans"
    else
        "$build/$variant/Vflexcross_trans" "${args[@]}"
    fi
done
