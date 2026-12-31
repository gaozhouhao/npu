#!/usr/bin/env bash
# Set SYSTEMC_INCLUDE and SYSTEMC_LIBDIR for non-system installations.
set -euo pipefail
cd "$(dirname "$0")/../../.."
build=$(realpath -m "${1:-$(mktemp -d)}")
mkdir -p "$build"
sed 's/^module npu_flexcross /module systemc_flexcross /' sim/systemc/crossbar.sv >"$build/model.sv"
export MAKEFLAGS=VM_PARALLEL_BUILDS=0
inc=${SYSTEMC_INCLUDE:-/usr/include}
lib=${SYSTEMC_LIBDIR:-/usr/lib}
"${VERILATOR:-verilator}" --cc --exe --build --Mdir "$build" --top-module crossbar_diff \
    -CFLAGS "-I$PWD/sim/systemc -I$inc -DSC_CPLUSPLUS=201703L -std=c++17 -pipe" \
    -LDFLAGS "-L$lib -Wl,-rpath,$lib -lsystemc" \
    rtl/control/npu_flexcross.sv "$build/model.sv" sim/systemc/tests/crossbar_diff.sv \
    "$PWD/sim/systemc/crossbar.cpp" "$PWD/sim/systemc/tests/crossbar_diff.cpp"
"$build/Vcrossbar_diff"
