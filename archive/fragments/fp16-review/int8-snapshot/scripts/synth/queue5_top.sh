#!/bin/bash
# Technology-independent check. Preserve inferred L1M memories.
set -euo pipefail
out=$(realpath -m "${1:-build/queue5/top}")
stages=${PE_STAGES:-1}
case "$stages" in 1|2|3) ;; *) echo "Expected PE_STAGES=1, 2 or 3" >&2; exit 2 ;; esac
cd "$(dirname "$0")/../.."
mkdir -p "$out"

# This sv2v version cannot parse a typedef inside an ANSI function.
# Lift the same shortint alias to package scope only in a build copy.
axi=third_party/idma/rtl/axi_pkg.sv
sed '/typedef shortint unsigned SU;/d; /^package axi_pkg;/a\  typedef shortint unsigned SU;
' "$axi" >"$out/axi_pkg.sv"

# Expand the Verilator manifest so synthesis uses the same defines and files.
rtl=()
read_list() {
    local line
    while read -r line || [[ -n $line ]]; do
        case "$line" in
            ''|'//'*) ;;
            '-f '*) read_list "${line#-f }" ;;
            '+define+'*) rtl+=("-D${line#+define+}") ;;
            "$axi") rtl+=("$out/axi_pkg.sv") ;;
            *) rtl+=("$line") ;;
        esac
    done < "$1"
}
read_list sim/filelists/queue5.f
sv2v -DSYNTHESIS "${rtl[@]}" >"$out/top.v"
cd "$out"
# Flatten the iDMA backend so unused fields of each direction's packed
# response are pruned before checking for undriven signals.
# Full optimization after memory sharing simplifies per-byte write
# enables while keeping the 256 128x256 L1M banks as memories.
yosys -p "read_verilog -sv top.v; chparam -set PE_STAGES $stages npu_top;
    hierarchy -check -top npu_top; proc; flatten *npu_idma_channel; hierarchy -check;
    opt -fast; memory -nomap; opt -full; check -assert; stat" >"top$stages.log"
echo "QUEUE5 PE_STAGES=$stages preflight passed. See $out/top$stages.log"
