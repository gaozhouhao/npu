#!/bin/bash
# Check the whole tile, keeping SRAM arrays as memories. No timing model.
set -euo pipefail
out=$(realpath -m "${1:-build/queue5/synth}")
cd "$(dirname "$0")/../.."
mkdir -p "$out"
sv2v -DSYNTHESIS -DNPU_QUEUE5 rtl/memory/{operand_sram,queue5_operands}.sv \
    rtl/compute/{gemm_pe,gemm_array,gemm_cycle_controller,gemm_tile_compute}.sv >"$out/tile.v"
sv2v -DSYNTHESIS rtl/compute/gemm_pe.sv >"$out/pe.v"
cd "$out"
for stages in 1 2 3; do
    # Count generic logic levels without assigning library delays.
    yosys -p "read_verilog -sv pe.v;
        hierarchy -top gemm_pe -chparam DOT_LANES 4 -chparam PE_STAGES $stages;
        synth -noabc -top gemm_pe; ltp -noff" >"pe$stages.log"
    printf 'PE_STAGES=%s ' "$stages"
    grep 'Longest topological path' "pe$stages.log"
    yosys -p "read_verilog -sv tile.v;
        hierarchy -check -top gemm_tile_compute -chparam MEM_WORD_WIDTH 256 \
            -chparam A_BUFFER_COUNT 2 -chparam B_BUFFER_COUNT 2 -chparam PE_STAGES $stages;
        flatten; proc; opt; memory -nomap; opt; check -assert; stat;
        write_json tile$stages.json" >"tile$stages.log"
done
python3 - <<'PY'
import json
from collections import Counter
for stages in (1, 2, 3):
    with open(f'tile{stages}.json') as f:
        cells = json.load(f)['modules']['gemm_tile_compute']['cells']
    multipliers = [v for v in cells.values() if v['type'] == '$mul']
    assert len(multipliers) == 64
    for m in multipliers:
        for port in ('A', 'B'):
            assert int(m['parameters'][port+'_SIGNED'], 2) == 1
            assert int(m['parameters'][port+'_WIDTH'], 2) == 8
    banks = Counter((int(v['parameters']['SIZE'],2), int(v['parameters']['WIDTH'],2))
                    for v in cells.values() if v['type'] == '$mem_v2')
    assert banks == {(4, 128): 4, (32, 64): 64}, banks
    print(f'PE_STAGES={stages} PASS, 64 signed INT8 multipliers, 64 operand RAMs, 4 result RAMs')
PY
