"""Bind SC event adapters without editing RTL sources or the shared testbench."""
from pathlib import Path
import sys


def emit(build):
    # Import the port lists. The SC event fabric binds the same three
    # endpoints directly. ADD and its read aligner keep their RTL engines.
    for src in ('rtl/compute/idma_add_engine.sv', 'rtl/dma/idma_read_align.sv',
                'rtl/control/program_fabric.sv', 'rtl/control/gemm_tile_scheduler.sv',
                'rtl/memory/operand_bank_controller.sv'):
        path = Path(src)
        text = path.read_text()
        module = 'module ' + path.stem
        start = text.index(module)
        stop = text.index('\n);', start) + 3
        (build/(path.stem+'_ports.svh')).write_text(text[start:stop]+'\n')
        if path.stem != 'program_fabric':
            (build/('rtl_'+path.name)).write_text(text.replace(module,'module rtl_'+path.stem,1))

    # Retain the graph platform's LiteDRAM, DDR snapshot, performance,
    # fetch and independent AXI monitors. The serial layer probe expects
    # one in-order completion. Event programs require two ID-based probes.
    tb = Path('sim/tb/system/graph_model_npu_tb.sv').read_text()
    start = tb.index('    task automatic check_tensor;')
    stop = tb.index('    initial begin : run_model',start)
    tb = tb[:start] + '`include "tests/event_monitor.svh"\n`endif\n' + tb[stop:]
    (build/'event_graph.sv').write_text(tb)


if __name__ == '__main__':
    emit(Path(sys.argv[1]))
