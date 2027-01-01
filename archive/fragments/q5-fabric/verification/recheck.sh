#!/bin/bash
# Recovery-only checks. Use the older issue.hpp definitions in d2f7803
# for the matching Loop field order and fixed copy/zero mode constants.
set -eu
cd "$(dirname "$0")/.."
R=/workspace/npu-router
D="$PWD/verification"
export TMPDIR="$D" PYTHONDONTWRITEBYTECODE=1 CCACHE_DISABLE=1
v=/workspace/npu-env/bin/verilator-cli
build=$(mktemp -d "$D/build.XXXXXX")
trap 'python3 -c "import shutil,sys;shutil.rmtree(sys.argv[1])" "$build"' EXIT
git -C "$R" show d2f7803:sim/systemc/issue.hpp > "$build/issue.hpp"
sed 's|#include <systemc>|#define SC_REPORT_FATAL(A,B) throw B|' sim/systemc/loops.cpp > "$build/reference_loop.cpp"
sed '/#include <systemc>/d' sim/systemc/trans.cpp > "$build/reference_trans.cpp"
flags="-I$build -I$PWD/sim/systemc -I/workspace/npu-env/lib/python3.11/site-packages/verilator/include/vltstd"
"$v" --cc --exe --build --assert --top-module queue5_scheduler --Mdir "$build/sched" -CFLAGS "$flags" -DNPU_QUEUE5 -DNPU_FLEXCROSS "$R"/rtl/control/{gemm_tile_order,gemm_tile_scheduler}.sv rtl/control/queue5_scheduler.sv "$D/sched.cpp"
"$build/sched/Vqueue5_scheduler"
"$v" --cc --exe --build --assert --top-module queue5_trans --Mdir "$build/trans" -CFLAGS "$flags" -DNPU_QUEUE5 rtl/compute/queue5_trans.sv "$D/trans.cpp"
"$build/trans/Vqueue5_trans"
