// Simulation diagnostics for one GEMM/Conv command. All inputs are observations
// of existing handshakes. The hardware performance counters live in npu_top.
`ifdef NPU_PERF_ENABLE
`ifndef SYNTHESIS
module gemm_perf_monitor (
    input logic clk, reset,
    input logic cmd_accept, running, completed,
    input logic core_busy, core_done, matrix_start, scheduler_busy,
    input logic read_path_busy, write_busy,
    input logic a_load_req, a_load_accept, a_load_done, a_bank_wait,
    input logic b_load_req, b_load_accept, b_load_done, b_bank_wait,
    input logic snapshot_wait, buffer_full, snapshot_copy, snapshot_done, dma_accept
);
    typedef struct packed {
        logic inflight;
        logic [31:0] age, latency_sum, latency_max;
        logic [31:0] loads, completions, load_wait, bank_wait;
        logic [31:0] pending_idle, pending_compute;
    } operand_stats_t;

    // A same-cycle completion takes zero cycles; a completion on the next edge
    // takes one. Only one load may be in flight per operand stream.
    function automatic operand_stats_t next_operand(
        input operand_stats_t prev,
        input logic req, accepted, finished, bank_wait, computing
    );
        operand_stats_t value;
        logic [31:0] latency;
        value = prev;
        latency = accepted ? 0 : prev.age + 1;
        if (req && !accepted) value.load_wait++;
        if (bank_wait) value.bank_wait++;
        if (accepted) value.loads++;
        if (finished) value.completions++;
        if (prev.inflight && !computing) value.pending_idle++;
        if (prev.inflight && computing) value.pending_compute++;
        if (prev.inflight || accepted) begin
            value.age = latency;
            value.inflight = !finished;
            if (finished) begin
                value.latency_sum += latency;
                if (latency > prev.latency_max) value.latency_max = latency;
            end
        end
        return value;
    endfunction

    typedef struct packed {
        logic [31:0] cycles, core, operand, overlap, operand_only, core_only, idle;
        logic [31:0] matrix_starts, operand_no_compute;
        logic [31:0] write_overlap, write_cycles, snapshot_wait, buffer_full;
        logic [31:0] copy_overlap, snapshots, dma_tiles;
    } activity_t;

    typedef struct packed {
        logic active;
        logic [31:0] age, count, sum, longest;
        logic [31:0] a_pending, b_pending, operand_busy, write_busy;
    } gap_t;

    operand_stats_t a, b;
    activity_t activity;
    gap_t gap;

    always_ff @(posedge clk) begin
        if (reset || cmd_accept) begin
            a <= '0;
            b <= '0;
            activity <= '0;
            gap <= '0;
        end else if (running) begin
            a <= next_operand(a, a_load_req, a_load_accept, a_load_done, a_bank_wait, core_busy);
            b <= next_operand(b, b_load_req, b_load_accept, b_load_done, b_bank_wait, core_busy);

            // Gap age includes all stalls between consecutive matrix tasks.
            // The trailing interval has no next start and is excluded from sum.
            if (core_done) begin
                gap.active <= 1'b1;
                gap.age <= '0;
            end else if (matrix_start && gap.active) begin
                gap.active <= 1'b0;
                gap.sum <= gap.sum + gap.age;
                gap.count <= gap.count + 1;
                if (gap.age > gap.longest) gap.longest <= gap.age;
            end else if (gap.active) begin
                gap.age <= gap.age + 1;
                if (a.inflight) gap.a_pending <= gap.a_pending + 1;
                if (b.inflight) gap.b_pending <= gap.b_pending + 1;
                if (read_path_busy) gap.operand_busy <= gap.operand_busy + 1;
                if (write_busy) gap.write_busy <= gap.write_busy + 1;
            end

            activity.cycles <= activity.cycles + 1;
            if (core_busy) activity.core <= activity.core + 1;
            if (read_path_busy) activity.operand <= activity.operand + 1;
            if (core_busy && read_path_busy) activity.overlap <= activity.overlap + 1;
            if (core_busy && !read_path_busy) activity.core_only <= activity.core_only + 1;
            if (!core_busy && !read_path_busy) activity.idle <= activity.idle + 1;
            if (!core_busy && read_path_busy) begin
                activity.operand_only <= activity.operand_only + 1;
                if (scheduler_busy) activity.operand_no_compute <= activity.operand_no_compute + 1;
            end
            if (matrix_start) activity.matrix_starts <= activity.matrix_starts + 1;
            if (write_busy) begin
                activity.write_cycles <= activity.write_cycles + 1;
                if (core_busy) activity.write_overlap <= activity.write_overlap + 1;
                if (snapshot_copy) activity.copy_overlap <= activity.copy_overlap + 1;
            end
            if (snapshot_done) activity.snapshots <= activity.snapshots + 1;
            if (dma_accept) activity.dma_tiles <= activity.dma_tiles + 1;
            if (snapshot_wait) activity.snapshot_wait <= activity.snapshot_wait + 1;
            if (buffer_full) activity.buffer_full <= activity.buffer_full + 1;
        end
    end

    // Keep the per-command log format consumed by the benchmark tools.
    always @(posedge clk) if (!reset && completed) begin
        $display("NPU_DECOUPLED_PERF compute_dma_overlap=%0d writeback=%0d snapshot_wait=%0d buffer_full=%0d snapshot_dma_overlap=%0d snapshots=%0d dma_tiles=%0d",
            activity.write_overlap, activity.write_cycles, activity.snapshot_wait, activity.buffer_full,
            activity.copy_overlap, activity.snapshots, activity.dma_tiles);
        $display("NPU_OPERAND_PERF run=%0d core=%0d operand=%0d overlap=%0d operand_only=%0d compute_only=%0d neither=%0d",
            activity.cycles, activity.core, activity.operand, activity.overlap,
            activity.operand_only, activity.core_only, activity.idle);
        $display("NPU_OPERAND_STALL a_load_wait=%0d b_load_wait=%0d a_acquire_wait=%0d b_acquire_wait=%0d operand_no_compute=%0d",
            a.load_wait, b.load_wait, a.bank_wait, b.bank_wait, activity.operand_no_compute);
        $display("NPU_OPERAND_EVENTS a_accept=%0d b_accept=%0d a_done=%0d b_done=%0d matrix_start=%0d",
            a.loads, b.loads, a.completions, b.completions, activity.matrix_starts);
        $display("NPU_LOAD_LATENCY a_sum=%0d a_max=%0d b_sum=%0d b_max=%0d a_idle_pending=%0d b_idle_pending=%0d b_compute_pending=%0d",
            a.latency_sum, a.latency_max, b.latency_sum, b.latency_max,
            a.pending_idle, b.pending_idle, b.pending_compute);
        $display("NPU_MATRIX_GAP count=%0d sum=%0d max=%0d a_pending=%0d b_pending=%0d operand_busy=%0d writeback_busy=%0d",
            gap.count, gap.sum, gap.longest, gap.a_pending, gap.b_pending, gap.operand_busy, gap.write_busy);
    end
endmodule
`endif
`endif
