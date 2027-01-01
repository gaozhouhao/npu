#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/../.."
build=$(realpath -m "${BUILD_DIR:-build/queue5-recovery}")
core=${QUEUE5_CORE:-$build/ddr/gateware/litedram_core.v}
python=${PYTHON:-python3}
mkdir -p "$build"
if [[ ! -f "$core" ]]; then
    "${DDR_PYTHON:-$python}" sim/litedram/generate.py --config sim/systemc/ddr3_x32.yml --output-dir "$build/ddr"
fi
"$python" -m unittest discover -s compiler -p 'test_*.py'
"$python" sim/tb/unit/compute/vae/check.py --sc
BUILD_DIR="$build/stream" bash sim/vae_stream.sh
cases=$(mktemp -d "$build/vectors.XXXXXXXX")
"$python" sim/recovery/vectors.py "$cases"
for model in sc rtl; do
    bash sim/recovery/build.sh "$build/$model" "$core" "$model"
done
"$python" sim/recovery/run.py "$cases" "$build/sc/Vqueue5_tb" "$build/rtl/Vqueue5_tb" --csv "$build/queue5.csv"
