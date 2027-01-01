#!/usr/bin/env bash
# Exercise native 256-bit iDMA handshakes with the same stimuli in RTL and SC.
set -euo pipefail
cd "$(dirname "$0")/.."
if [[ -z "${BUILD_DIR:-}" ]]; then
    BUILD_DIR=$(mktemp -d)
    trap 'rm -rf -- "$BUILD_DIR"' EXIT
fi
mkdir -p "$BUILD_DIR"
build=$(realpath "$BUILD_DIR")
testdir="$PWD/sim/tb/unit/compute/vae"
PYTHONPATH=compiler "${PYTHON:-python3}" "$testdir/stream_vectors.py" > "$build/cases.bin"
for model in sc rtl; do
    slice=(rtl/compute/{vae_slice,queue5_exp,queue5_recip}.sv)
    if [[ $model == sc ]]; then
        slice=(-DNPU_RECOVERY_SC sim/systemc/vae_slice.sv "$PWD/sim/systemc/vae_slice.cpp")
    fi
    "${VERILATOR:-verilator}" --cc --exe --build --assert -j "${JOBS:-2}" \
        -MAKEFLAGS VM_PARALLEL_BUILDS=0 --Mdir "$build/$model" --top-module vae_stream_tb \
        rtl/compute/vae_pkg.sv rtl/control/npu_command_pkg.sv rtl/dma/npu_idma_pkg.sv \
        "${slice[@]}" rtl/compute/vae_engine.sv "$testdir/stream.sv" "$testdir/stream.cpp"
    "$build/$model/Vvae_stream_tb" < "$build/cases.bin" | tee "$build/$model.log"
done
cmp "$build/sc.log" "$build/rtl.log"
