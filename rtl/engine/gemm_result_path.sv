// Banked C storage feeds the PSUM and result paths independently. They
// share one set of adders. A live final bank stays pinned until consumption.
module gemm_result_path #(
    parameter int unsigned ADDR_WIDTH = 64, ID_WIDTH = 1,
    parameter int unsigned ROWS = 4, COLS = 4, ACC_WIDTH = 32,
    parameter int unsigned MEM_WORD_WIDTH = 32, TILE_COUNT_WIDTH = 16,
    parameter int unsigned PSUM_SLOT_COUNT = 4,
    parameter int unsigned POOL_LINE_WORDS = 1024, POOL_OUTPUT_FIFO_DEPTH = 16,
    localparam int unsigned PSUM_SLOT_WIDTH = PSUM_SLOT_COUNT <= 1 ? 1 : $clog2(PSUM_SLOT_COUNT),
    localparam int unsigned C_DEPTH = ROWS * PSUM_SLOT_COUNT,
    localparam int unsigned C_ADDR_WIDTH = C_DEPTH <= 1 ? 1 : $clog2(C_DEPTH)
) (
    input logic clk, reset, cmd_accept, scheduler_start,
    input logic use_psum_path, scheduler_clear_acc, scheduler_writeback_en,
    input logic core_done,
    input logic signed [ACC_WIDTH-1:0] acc_out [ROWS][COLS],
    input logic [PSUM_SLOT_WIDTH-1:0] psum_target_slot,
    output logic result_ren, psum_rd_en, psum_wr_en,
    output logic [C_ADDR_WIDTH-1:0] result_raddr, psum_rd_addr, psum_wr_addr,
    input logic [COLS*ACC_WIDTH-1:0] psum_rd_data,
    output logic [COLS*ACC_WIDTH-1:0] psum_wr_data,
    input logic [COLS*ACC_WIDTH-1:0] c_rdata_raw,

    // Metadata is stable until snapshot completion or direct consumer acceptance.
    input logic [TILE_COUNT_WIDTH-1:0] compute_m_tile_idx, compute_n_tile_idx,
    input logic [31:0] compute_valid_rows, compute_valid_cols,
    input logic [ADDR_WIDTH-1:0] c_base_q, c_tile_addr,
    input logic [31:0] c_stride_q,
    input logic bias_en_q, requant_en_q, relu_en_q, postprocess_ready,
    input logic signed [ACC_WIDTH-1:0] pp_bias [COLS],
    input logic [31:0] pp_multiplier [COLS],
    input logic [5:0] pp_shift [COLS],
    input logic signed [7:0] output_zero_point,
    input logic fuse_maxpool_q, fc_pool_q,
    input logic [31:0] pool_input_h, pool_input_w, fc_pool_c, logical_n_q, pool_config_q,

    output logic matrix_done_effective, result_retired, writeback_drained,
    output logic result_busy, result_error,
`ifdef NPU_PERF_ENABLE
`ifndef SYNTHESIS
    output logic perf_write_busy, perf_snapshot_wait, perf_buffer_full,
    output logic perf_snapshot_copy, perf_snapshot_done, perf_dma_accept,
`endif
`endif

`ifdef NPU_FLEXCROSS
    output logic fc_fuse_valid,
    output logic [127:0] fc_fuse_data,
    input logic fc_fuse_ready,
    input logic fc_pool_valid,
    input logic [127:0] fc_pool_data,
    output logic fc_pool_ready,
`endif
`ifdef NPU_IDMA
    output npu_idma_pkg::wr_cmd_t wr,
    input  npu_idma_pkg::wr_ret_t ack
`else
    output logic [ID_WIDTH-1:0] m_axi_awid,
    output logic [ADDR_WIDTH-1:0] m_axi_awaddr,
    output logic [7:0] m_axi_awlen,
    output logic [2:0] m_axi_awsize,
    output logic [1:0] m_axi_awburst,
    output logic m_axi_awvalid,
    input logic m_axi_awready,

    output logic [MEM_WORD_WIDTH-1:0] m_axi_wdata,
    output logic [(MEM_WORD_WIDTH/8)-1:0] m_axi_wstrb,
    output logic m_axi_wlast,
    output logic m_axi_wvalid,
    input logic m_axi_wready,

    input logic [ID_WIDTH-1:0] m_axi_bid,
    input logic [1:0] m_axi_bresp,
    input logic m_axi_bvalid,
    output logic m_axi_bready
`endif
);
    localparam int unsigned PSUM_ROW_WIDTH =
        (ROWS <= 1) ? 1 : $clog2(ROWS);
    localparam int unsigned PSUM_DATA_WIDTH = COLS * ACC_WIDTH;
    localparam int unsigned PSUM_TILE_WIDTH =
        ROWS * PSUM_DATA_WIDTH;

    logic c_ren, psum_rd_valid;
    logic drain_active_q, slot_locked, psum_wait_q;
    logic [PSUM_SLOT_WIDTH-1:0] drain_slot_q;
    logic signed [ACC_WIDTH-1:0] drain_bias_q [COLS];
    logic [31:0] drain_multiplier_q [COLS], multiplier [COLS];
    logic [5:0] drain_shift_q [COLS], shift [COLS];
    logic bias_req, bias_grant, pp_row_valid, consumer_row_valid;
    logic [PSUM_DATA_WIDTH-1:0] pp_row_data;
    logic [PSUM_ROW_WIDTH-1:0] c_raddr, psum_rd_row, psum_wr_row;
    logic [PSUM_SLOT_WIDTH-1:0] psum_rd_slot, psum_wr_slot;
    logic psum_start, psum_busy, psum_done, final_tile_ready;
    logic [PSUM_TILE_WIDTH-1:0] psum_pe_tile;
    logic [PSUM_DATA_WIDTH-1:0] c_rdata_write;
    logic signed [ACC_WIDTH-1:0] c_lane_int32 [COLS];
    logic signed [7:0] c_lane_int8 [COLS];
    logic [PSUM_DATA_WIDTH-1:0] psum_alu_a;
    logic [PSUM_DATA_WIDTH-1:0] psum_alu_b;
    logic [PSUM_DATA_WIDTH-1:0] psum_alu_sum;
    logic psum_alu_use;

    logic signed [ACC_WIDTH-1:0] pp_data [COLS];
    logic signed [ACC_WIDTH-1:0] pp_addend [COLS];

    logic fc_pool_start, final_result_wait_q, c_tile_pending_q;
    logic c_write_tile_accept, c_write_busy, c_write_done, c_write_error;
    // Non-PSUM result snapshot and decoupled writeback.
    typedef enum logic [2:0] {
        SNAP_IDLE, SNAP_WAIT_PARAMS, SNAP_BEGIN,
        SNAP_READ_REQ, SNAP_READ_CAPTURE
    } snap_state_t;
    snap_state_t snap_state_q;
    logic [PSUM_ROW_WIDTH-1:0] snap_row_q;
    logic snapshot_start;
    logic snapshot_read_en;
    logic snapshot_row_valid;
    logic snapshot_row_ready;
    logic snapshot_done;
    logic snapshot_capture_ready;
    logic snapshot_valid;
    logic snapshot_busy;
    logic [ADDR_WIDTH-1:0] snapshot_addr;
    logic [31:0] snapshot_stride;
    logic [31:0] snapshot_valid_rows, snapshot_valid_cols;
    logic [31:0] snapshot_spatial_base, snapshot_channel_base;
    logic snapshot_int8;
    logic [COLS*ACC_WIDTH-1:0] snapshot_dma_data;
    logic c_dma_ren;
    logic [PSUM_ROW_WIDTH-1:0] c_dma_raddr;

    // The result bank has exactly one consumer: external writeback or the
    // fused pool feeder.  Keep its ownership until that consumer finishes.
`ifdef NPU_IDMA
    npu_idma_pkg::wr_cmd_t matrix_wr, fused_wr;
    npu_idma_pkg::wr_ret_t matrix_ack, fused_ack;
`else
    typedef struct packed {
        logic [ID_WIDTH-1:0] id;
        logic [ADDR_WIDTH-1:0] addr;
        logic [7:0] len;
        logic [2:0] size;
        logic [1:0] burst;
        logic valid;
    } result_aw_t;
    typedef struct packed {
        logic [MEM_WORD_WIDTH-1:0] data;
        logic [MEM_WORD_WIDTH/8-1:0] strb;
        logic last;
        logic valid;
    } result_w_t;
    result_aw_t dma_aw, fused_aw;
    result_w_t dma_w, fused_w;
    logic dma_bready, fused_bready;
`endif
    logic dma_tile_accept, dma_busy, dma_done, dma_error;
    logic dma_ren;
    logic [PSUM_ROW_WIDTH-1:0] dma_raddr;

    typedef enum logic [2:0] {
        F_IDLE, F_READ, F_CAPTURE, F_SEND, F_DONE
    } fused_feed_state_t;
    fused_feed_state_t fused_feed_state_q;
    logic [PSUM_ROW_WIDTH-1:0] fused_row_q;
    logic [31:0] fused_spatial_base_q, fused_channel_base_q;
    logic [31:0] fused_valid_rows_q;
    logic [COLS*8-1:0] fused_row_data_q;
    logic fuse_send_valid, fuse_send_ready, pool_in_valid, pool_in_ready;
    logic [COLS*8-1:0] pool_in_data;
    logic [31:0] pool_in_spatial, pool_in_channel;
    logic fused_pool_busy, fused_pool_error;
    logic pool_coordinate_valid, pool_coordinate_error;
    logic fc_fire;
    logic [31:0] pool_spatial_index, pool_channel_base;
    logic result_source_valid;
    logic [ADDR_WIDTH-1:0] result_source_addr;
    logic [COLS*ACC_WIDTH-1:0] result_source_data;
    logic [31:0] result_source_valid_rows, result_source_valid_cols;

    assign fc_pool_start = scheduler_start && fc_pool_q;
    assign result_ren = c_ren;
    // Only a wrap onto the live output bank blocks a PSUM update. The
    // scheduler holds the current tile and the PE sums until psum_done.
    assign slot_locked = drain_active_q && (drain_slot_q == psum_target_slot);
    assign psum_start = use_psum_path && (core_done || psum_wait_q) && !slot_locked;
    always_ff @(posedge clk) begin
        if (reset || cmd_accept || psum_start)
            psum_wait_q <= 1'b0;
        else if (use_psum_path && core_done && slot_locked)
            psum_wait_q <= 1'b1;
    end
    assign matrix_done_effective = use_psum_path ? psum_done : core_done;
    assign final_tile_ready = matrix_done_effective && scheduler_writeback_en;
    // Retire the compute cursor and its parameter tag independently of
    // bank release. The consumer latches geometry on c_write_tile_accept.
    assign result_retired = use_psum_path ? c_write_tile_accept : snapshot_done;
    assign result_busy = psum_busy || psum_wait_q || !writeback_drained;
    assign writeback_drained = !snapshot_busy && snap_state_q == SNAP_IDLE &&
        !c_write_busy && !drain_active_q && !c_tile_pending_q && !final_result_wait_q;
    assign result_error = c_write_error;

    // Capture all PE accumulators
    for (genvar pr = 0; pr < ROWS; pr++) begin : gen_psum_rows
        for (genvar pc = 0; pc < COLS; pc++) begin : gen_psum_cols
            assign psum_pe_tile[
                (pr * COLS + pc) * ACC_WIDTH +: ACC_WIDTH
            ] = acc_out[pr][pc];
        end
    end

    // PSUM engine
    gemm_psum_accumulator #(
        .ROWS(ROWS),
        .COLS(COLS),
        .ACC_WIDTH(ACC_WIDTH),
        .PSUM_SLOTS(PSUM_SLOT_COUNT)
    ) u_psum_engine (
        .clk,
        .reset,
        .start(psum_start),
        .first_k(scheduler_clear_acc),
        .slot(psum_target_slot),
        .pe_tile(psum_pe_tile),
        .busy(psum_busy),
        .done(psum_done),
        .sram_rd_en(psum_rd_en),
        .sram_rd_slot(psum_rd_slot),
        .sram_rd_row(psum_rd_row),
        .sram_rd_valid(psum_rd_valid),
        .sram_rd_data(psum_rd_data),
        .sram_wr_en(psum_wr_en),
        .sram_wr_slot(psum_wr_slot),
        .sram_wr_row(psum_wr_row),
        .sram_wr_data(psum_wr_data),
        .alu_use_psum(psum_alu_use),
        .alu_a(psum_alu_a),
        .alu_b(psum_alu_b),
        .alu_sum(psum_alu_sum)
    );

    // The compute slot can advance while the preceding slot drains.
    function automatic logic [C_ADDR_WIDTH-1:0] c_address(
        input logic [PSUM_SLOT_WIDTH-1:0] slot,
        input logic [PSUM_ROW_WIDTH-1:0] row
    );
        return C_ADDR_WIDTH'(32'(slot) * ROWS + 32'(row));
    endfunction

    assign result_raddr = c_address(use_psum_path ? drain_slot_q : '0, c_raddr);
    assign psum_rd_addr = c_address(psum_rd_slot, psum_rd_row);
    assign psum_wr_addr = c_address(psum_wr_slot, psum_wr_row);

    // The active writer owns one bank. Pin its coefficients as well. The
    // parameter loader may start fetching another N tile on the next launch.
    always_ff @(posedge clk) begin
        if (reset || cmd_accept) begin
            drain_active_q <= 1'b0;
            drain_slot_q <= '0;
        end else if (use_psum_path && c_write_tile_accept) begin
            drain_active_q <= 1'b1;
            drain_slot_q <= psum_target_slot;
            for (int lane = 0; lane < COLS; lane++) begin
                drain_bias_q[lane] <= pp_bias[lane];
                drain_multiplier_q[lane] <= pp_multiplier[lane];
                drain_shift_q[lane] <= pp_shift[lane];
            end
        end else if (c_write_done) begin
            drain_active_q <= 1'b0;
        end
    end

    // One synchronous read response per client. PSUM owns every add/write
    // cycle it requests. Keep the other bank's returned row until its turn.
    // The consumer can request its next row on the same edge as a grant.
    always_ff @(posedge clk) begin
        if (reset || cmd_accept) begin
            psum_rd_valid <= 1'b0;
            bias_req <= 1'b0;
        end else begin
            psum_rd_valid <= psum_rd_en;
            bias_req <= c_ren || (bias_req && !bias_grant);
        end
    end
    assign pp_row_data = c_rdata_raw;
    assign pp_row_valid = bias_req && !psum_alu_use;
    assign bias_grant = pp_row_valid;
    assign consumer_row_valid = !use_psum_path || bias_grant;

`ifndef SYNTHESIS
    always @(posedge clk) if (!reset) begin
        assert (!(bias_req && !bias_grant && c_ren));
        assert (!(drain_active_q && c_write_tile_accept));
        if (psum_rd_en) assert (!drain_active_q || psum_rd_slot != drain_slot_q);
        if (psum_wr_en) assert (!drain_active_q || psum_wr_slot != drain_slot_q);
        if (use_psum_path && c_ren) assert (drain_active_q);
    end
`endif

    for (genvar lane = 0; lane < COLS; lane++) begin : gen_post_lane
        localparam int OFFSET = lane * ACC_WIDTH;
        assign pp_data[lane] = psum_alu_use ? $signed(psum_alu_a[OFFSET +: ACC_WIDTH])
                                            : $signed(pp_row_data[OFFSET +: ACC_WIDTH]);
        assign pp_addend[lane] = psum_alu_use ? $signed(psum_alu_b[OFFSET +: ACC_WIDTH])
            : (use_psum_path ? drain_bias_q[lane] : pp_bias[lane]);
        assign multiplier[lane] = use_psum_path ? drain_multiplier_q[lane] : pp_multiplier[lane];
        assign shift[lane] = use_psum_path ? drain_shift_q[lane] : pp_shift[lane];
        assign psum_alu_sum[OFFSET +: ACC_WIDTH] = c_lane_int32[lane];
    end

    gemm_postprocess #(
        .LANES(COLS),
        .ACC_WIDTH(ACC_WIDTH),
        .OUT_WIDTH(8)
    ) u_postprocess (
        .bias_en(bias_en_q || psum_alu_use),
        .requant_en(requant_en_q && !psum_alu_use),
        .relu_en(relu_en_q && !psum_alu_use),
        .data_in(pp_data),
        .bias(pp_addend),
        .multiplier,
        .shift,
        .output_zero_point,
        .data_out_int32(c_lane_int32),
        .data_out_int8(c_lane_int8)
    );

    always_comb begin
        c_rdata_write = '0;

        if (requant_en_q) begin
            for (integer i = 0; i < COLS; i = i + 1)
                c_rdata_write[i * 8 +: 8] = c_lane_int8[i];
        end else begin
            for (integer i = 0; i < COLS; i = i + 1)
                c_rdata_write[i * ACC_WIDTH +: ACC_WIDTH] =
                    c_lane_int32[i];
        end
    end

    // Snapshot final non-PSUM tile after all parameters are ready.
    // The postprocessed value is stored, eliminating parameter-tag
    // lifetime dependence during the subsequent AXI writeback.
    assign snapshot_start =
        (snap_state_q == SNAP_BEGIN) && snapshot_capture_ready;
    assign snapshot_read_en = (snap_state_q == SNAP_READ_REQ);
    assign snapshot_row_valid = (snap_state_q == SNAP_READ_CAPTURE) && pp_row_valid;

    // Issue one synchronous read per row. Wait for the corresponding
    // postprocessed row before advancing the snapshot address.
    always_ff @(posedge clk) begin
        if (reset || cmd_accept) begin
            snap_state_q <= SNAP_IDLE;
            snap_row_q <= '0;
        end else begin
            case (snap_state_q)
                SNAP_IDLE: begin
                    if (!use_psum_path && final_tile_ready)
                        snap_state_q <= SNAP_WAIT_PARAMS;
                end
                SNAP_WAIT_PARAMS: begin
                    if (postprocess_ready && snapshot_capture_ready)
                        snap_state_q <= SNAP_BEGIN;
                end
                SNAP_BEGIN: begin
                    if (snapshot_start) begin
                        snap_row_q <= '0;
                        snap_state_q <= SNAP_READ_REQ;
                    end
                end
                SNAP_READ_REQ: begin
                    snap_state_q <= SNAP_READ_CAPTURE;
                end
                SNAP_READ_CAPTURE: begin
                    if (snapshot_row_valid && snapshot_row_ready) begin
                        if (snap_row_q == PSUM_ROW_WIDTH'(ROWS-1))
                            snap_state_q <= SNAP_IDLE;
                        else begin
                            snap_row_q <= snap_row_q + 1'b1;
                            snap_state_q <= SNAP_READ_REQ;
                        end
                    end
                end
                default: snap_state_q <= SNAP_IDLE;
            endcase
        end
    end

    result_tile_buffer #(
        .ROWS(ROWS),
        .COLS(COLS),
        .ACC_WIDTH(ACC_WIDTH),
        .ADDR_WIDTH(ADDR_WIDTH),
        .C_ADDR_WIDTH(PSUM_ROW_WIDTH)
    ) u_result_tile_buffer (
        .clk,
        .reset,
        .clear(cmd_accept),
        .capture_start(snapshot_start),
        .capture_ready(snapshot_capture_ready),
        .capture_addr(c_tile_addr),
        .capture_stride_bytes(c_stride_q),
        .capture_spatial_base(32'(compute_m_tile_idx) * 32'(ROWS)),
        .capture_channel_base(32'(compute_n_tile_idx) * 32'(COLS)),
        .capture_int8_mode(requant_en_q),
        .capture_valid_rows(compute_valid_rows),
        .capture_valid_cols(compute_valid_cols),
        .capture_row_valid(snapshot_row_valid),
        .capture_row_ready(snapshot_row_ready),
        .capture_row_index(snap_row_q),
        .capture_row_data(c_rdata_write),
        .capture_done(snapshot_done),
        .result_valid(snapshot_valid),
        .result_accept(!use_psum_path && c_write_tile_accept),
        .result_done(!use_psum_path && c_write_done),
        .result_addr(snapshot_addr),
        .result_stride_bytes(snapshot_stride),
        .result_spatial_base(snapshot_spatial_base),
        .result_channel_base(snapshot_channel_base),
        .result_int8_mode(snapshot_int8),
        .result_valid_rows(snapshot_valid_rows),
        .result_valid_cols(snapshot_valid_cols),
        .dma_ren(c_dma_ren && !use_psum_path),
        .dma_raddr(c_dma_raddr),
        .dma_rdata(snapshot_dma_data),
        .busy(snapshot_busy)
    );

    assign c_ren = use_psum_path ? c_dma_ren : snapshot_read_en;
    assign c_raddr = use_psum_path
        ? c_dma_raddr : snap_row_q;

    // A live slot bypasses the snapshot queue. Its parameters must be
    // ready before the consumer accepts the tile.
    always_ff @(posedge clk) begin
        if (reset || cmd_accept) begin
            final_result_wait_q <= 1'b0;
            c_tile_pending_q <= 1'b0;
        end else if (use_psum_path) begin
            if (final_tile_ready || final_result_wait_q) begin
                final_result_wait_q <= !postprocess_ready;
                c_tile_pending_q <= postprocess_ready;
            end
            if (c_write_tile_accept) c_tile_pending_q <= 1'b0;
        end
    end

    // Result consumer: writeback or configurable streaming MaxPool
    assign result_source_valid = use_psum_path ? c_tile_pending_q : snapshot_valid;
    assign result_source_addr = use_psum_path ? c_tile_addr : snapshot_addr;
    assign result_source_data = use_psum_path ? c_rdata_write : snapshot_dma_data;
    assign result_source_valid_rows = use_psum_path ? compute_valid_rows : snapshot_valid_rows;
    assign result_source_valid_cols = use_psum_path ? compute_valid_cols : snapshot_valid_cols;

    assign c_write_tile_accept = fuse_maxpool_q
        ? ((fused_feed_state_q == F_IDLE) && result_source_valid)
        : dma_tile_accept;
    assign c_write_done = fuse_maxpool_q
        ? (fused_feed_state_q == F_DONE) : dma_done;
    assign c_write_busy = fuse_maxpool_q
        ? ((fused_feed_state_q != F_IDLE && fused_feed_state_q != F_DONE) ||
            fused_pool_busy) : dma_busy;
    assign c_write_error = fuse_maxpool_q ?
        (fused_pool_error || (fused_feed_state_q == F_SEND && pool_coordinate_error)) :
        (dma_done && dma_error);
    assign c_dma_ren = fuse_maxpool_q
        ? (fused_feed_state_q == F_READ) : dma_ren;
    assign c_dma_raddr = fuse_maxpool_q
        ? fused_row_q : dma_raddr;

    // Advance the FC coordinate mapper and release the source row only
    // after the pool accepts it. Padding and intermediate K rows never fire.
    assign fuse_send_valid = fuse_maxpool_q && fused_feed_state_q == F_SEND &&
        pool_coordinate_valid;
    assign fc_fire = fc_pool_q && fuse_send_valid && fuse_send_ready;
`ifdef NPU_FLEXCROSS
    // Matrix -> Pool. Carry both coordinates with the four quantized lanes.
    // F_SEND holds the source bank through injection and delivery, so a
    // stalled final row cannot be overtaken by tile or command retirement.
    logic fuse_sent_q;
    assign fc_fuse_valid = fuse_send_valid && !fuse_sent_q;
    assign fc_fuse_data = {32'b0, pool_spatial_index, pool_channel_base, fused_row_data_q};
    always_ff @(posedge clk) begin
        if (reset || cmd_accept || fuse_send_ready) fuse_sent_q <= 1'b0;
        else if (fc_fuse_valid && fc_fuse_ready) fuse_sent_q <= 1'b1;
    end
    assign pool_in_valid = fuse_sent_q && fc_pool_valid;
    assign fc_pool_ready = fuse_sent_q && pool_in_ready;
    assign fuse_send_ready = fc_pool_valid && fc_pool_ready;
    assign {pool_in_spatial, pool_in_channel, pool_in_data} = fc_pool_data[95:0];
`ifndef SYNTHESIS
    initial assert (ROWS == 4 && COLS == 4 && ACC_WIDTH == 32);
    always @(posedge clk) if (!reset) begin
        if (fc_pool_valid) assert (fuse_sent_q && fuse_send_valid && fc_pool_data == fc_fuse_data);
    end
`else
    wire unused_pool_padding = ^fc_pool_data[127:96];
`endif
`else
    assign pool_in_valid = fuse_send_valid;
    assign fuse_send_ready = pool_in_ready;
    assign pool_in_data = fused_row_data_q;
    assign pool_in_spatial = pool_spatial_index;
    assign pool_in_channel = pool_channel_base;
`endif

    pool_coordinate_mapper #(.COLS(COLS)) u_pool_coordinate_mapper (
        .clk,
        .reset,
        .clear(cmd_accept),
        .start(fc_pool_start),
        .fc_fire,
        .fc_mode(fc_pool_q),
        .source_spatial_index(fused_spatial_base_q + 32'(fused_row_q)),
        .source_channel_base(fused_channel_base_q),
        .fc_channels(fc_pool_c),
        .mapped_valid(pool_coordinate_valid),
        .mapped_spatial_index(pool_spatial_index),
        .mapped_channel_base(pool_channel_base),
        .mapping_error(pool_coordinate_error)
    );

    // FC admission restricts M to one physical tile. Both ordinary and
    // multi-K A-reuse traversal emit final N tiles in increasing order;
    // snapshot banks preserve that order. Protect the counter-based mapping
    // against future scheduling changes without adding hardware state.
    // synthesis translate_off
`ifndef SYNTHESIS
    logic [32:0] fc_received_outputs_q;
    always_ff @(posedge clk) begin
        if (reset || cmd_accept || fc_pool_start) begin
            fc_received_outputs_q <= '0;
        end else if (fc_fire) begin
            assert ({1'b0, fused_channel_base_q} == fc_received_outputs_q)
                else $fatal(1, "FC pool output order: source=%0d accepted=%0d",
                    fused_channel_base_q, fc_received_outputs_q);
            assert (fc_received_outputs_q + 33'(COLS) <=
                    {1'b0, logical_n_q})
                else $fatal(1, "FC pool received more than the configured outputs");
            fc_received_outputs_q <= fc_received_outputs_q + 33'(COLS);
        end
    end
`endif
    // synthesis translate_on

    // Coordinates travel with the result bank rather than being recovered
    // from byte addresses using a wide divider. No unpooled address reaches AXI.
    always_ff @(posedge clk) begin
        if (reset || cmd_accept) begin
            fused_feed_state_q <= F_IDLE;
            fused_row_q <= '0;
            fused_spatial_base_q <= '0;
            fused_channel_base_q <= '0;
            fused_valid_rows_q <= '0;
            fused_row_data_q <= '0;
        end else begin
            case (fused_feed_state_q)
                F_IDLE: if (fuse_maxpool_q && result_source_valid) begin
                    fused_spatial_base_q <=
                        use_psum_path ? (32'(compute_m_tile_idx) * 32'(ROWS))
                            : snapshot_spatial_base;
                    fused_channel_base_q <=
                        use_psum_path ? (32'(compute_n_tile_idx) * 32'(COLS))
                            : snapshot_channel_base;
                    fused_row_q <= '0;
                    fused_valid_rows_q <= result_source_valid_rows;
                    fused_feed_state_q <= F_READ;
                end
                F_READ: fused_feed_state_q <= F_CAPTURE;
                F_CAPTURE: if (consumer_row_valid) begin
                    fused_row_data_q <= result_source_data[COLS*8-1:0];
                    fused_feed_state_q <= F_SEND;
                end
                F_SEND: if (!pool_coordinate_valid || fuse_send_ready) begin
                    if (32'(fused_row_q) + 32'd1 == fused_valid_rows_q)
                        // All valid rows now belong to the pool's raw input
                        // buffer. Release this source tile independently of
                        // pending pool results and AXI write responses.
                        fused_feed_state_q <= F_DONE;
                    else begin
                        fused_row_q <= fused_row_q + 1'b1;
                        fused_feed_state_q <= F_READ;
                    end
                end
                F_DONE: fused_feed_state_q <= F_IDLE;
                default: fused_feed_state_q <= F_IDLE;
            endcase
        end
    end

    generate
        if (MEM_WORD_WIDTH == 32 && COLS >= 4 && COLS % 4 == 0) begin : gen_fused_pool
            stream_maxpool2x2 #(
                .ADDR_WIDTH(ADDR_WIDTH), .ID_WIDTH(ID_WIDTH),
                .COLS(COLS), .LINE_WORDS(POOL_LINE_WORDS),
                .OUTPUT_FIFO_DEPTH(POOL_OUTPUT_FIFO_DEPTH)
            ) u_pool (
                .clk, .reset,
                .start(scheduler_start && fuse_maxpool_q),
                .cfg_input_h(pool_input_h),
                .cfg_input_w(pool_input_w),
                .cfg_channels(fc_pool_q ? fc_pool_c : logical_n_q),
                .cfg_pool_config(pool_config_q),
                .cfg_output_base(c_base_q),
                .in_valid(pool_in_valid), .in_ready(pool_in_ready),
                .in_data(pool_in_data), .in_spatial_index(pool_in_spatial),
                .in_channel_base(pool_in_channel),
                .busy(fused_pool_busy), .error(fused_pool_error),
`ifdef NPU_IDMA
                .wr(fused_wr), .ack(fused_ack)
`else
                .m_axi_awid(fused_aw.id), .m_axi_awaddr(fused_aw.addr),
                .m_axi_awlen(fused_aw.len), .m_axi_awsize(fused_aw.size),
                .m_axi_awburst(fused_aw.burst), .m_axi_awvalid(fused_aw.valid),
                .m_axi_awready(fuse_maxpool_q && m_axi_awready),
                .m_axi_wdata(fused_w.data), .m_axi_wstrb(fused_w.strb),
                .m_axi_wlast(fused_w.last), .m_axi_wvalid(fused_w.valid),
                .m_axi_wready(fuse_maxpool_q && m_axi_wready),
                .m_axi_bid, .m_axi_bresp,
                .m_axi_bvalid(fuse_maxpool_q && m_axi_bvalid),
                .m_axi_bready(fused_bready)
`endif
            );
        end else begin : gen_no_fused_pool
            // The command checks exclude fused pooling on narrow arrays.
            // Terminate only the absent consumer's configuration and payload.
            wire [ADDR_WIDTH-1:0] unused_pool_base = c_base_q;
            wire [127:0] unused_pool_config = {pool_input_h, pool_input_w, logical_n_q, pool_config_q};
            wire [COLS*8+64:0] unused_pool_vector =
                {pool_in_valid, pool_in_data, pool_in_spatial, pool_in_channel};
`ifndef SYNTHESIS
            always @(posedge clk) if (!reset && scheduler_start)
                assert (!fuse_maxpool_q) else $fatal(1, "Pool launched without a consumer");
`endif
            assign pool_in_ready = 1'b0;
            assign fused_pool_busy = 1'b0;
            assign fused_pool_error = 1'b0;
`ifdef NPU_IDMA
            assign fused_wr = '0;
            wire unused_fused_ack = ^fused_ack;
`else
            assign fused_aw = '0;
            assign fused_w = '0;
            assign fused_bready = 1'b0;
`endif
        end
    endgenerate

`ifdef NPU_IDMA
    // A layer owns the whole write stream through its final response.
    assign wr = fuse_maxpool_q ? fused_wr : matrix_wr;
    assign matrix_ack = fuse_maxpool_q ? '0 : ack;
    assign fused_ack = fuse_maxpool_q ? ack : '0;

    idma_result_writer #(
`else
    assign {m_axi_awid, m_axi_awaddr, m_axi_awlen, m_axi_awsize,
            m_axi_awburst, m_axi_awvalid} = fuse_maxpool_q ? fused_aw : dma_aw;
    assign {m_axi_wdata, m_axi_wstrb, m_axi_wlast, m_axi_wvalid} =
        fuse_maxpool_q ? fused_w : dma_w;
    assign m_axi_bready = fuse_maxpool_q ? fused_bready : dma_bready;

    result_write_dma #(
        .AXI_DATA_WIDTH(MEM_WORD_WIDTH),
        .ID_WIDTH(ID_WIDTH),
`endif
        .ADDR_WIDTH(ADDR_WIDTH),
        .ROWS(ROWS),
        .COLS(COLS),
        .ACC_WIDTH(ACC_WIDTH),
        .C_ADDR_WIDTH(PSUM_ROW_WIDTH)
    ) u_result_write_dma (
        .clk,
        .reset,
        .tile_valid(!fuse_maxpool_q && result_source_valid),
        .tile_accept(dma_tile_accept),
        .tile_addr(result_source_addr),
        .tile_valid_rows(result_source_valid_rows),
        .tile_valid_cols(result_source_valid_cols),
        .tile_stride_bytes(use_psum_path ? c_stride_q : snapshot_stride),
        .int8_mode(use_psum_path ? requant_en_q : snapshot_int8),
        .c_ren(dma_ren),
        .c_raddr(dma_raddr),
        .c_rvalid(consumer_row_valid),
        .c_rdata(result_source_data),
        .busy(dma_busy),
        .done(dma_done),
        .error(dma_error),
`ifdef NPU_IDMA
        .wr(matrix_wr), .ack(matrix_ack)
`else
        .m_axi_awid(dma_aw.id),
        .m_axi_awaddr(dma_aw.addr),
        .m_axi_awlen(dma_aw.len),
        .m_axi_awsize(dma_aw.size),
        .m_axi_awburst(dma_aw.burst),
        .m_axi_awvalid(dma_aw.valid),
        .m_axi_awready(!fuse_maxpool_q && m_axi_awready),
        .m_axi_wdata(dma_w.data),
        .m_axi_wstrb(dma_w.strb),
        .m_axi_wlast(dma_w.last),
        .m_axi_wvalid(dma_w.valid),
        .m_axi_wready(!fuse_maxpool_q && m_axi_wready),
        .m_axi_bid,
        .m_axi_bresp,
        .m_axi_bvalid(!fuse_maxpool_q && m_axi_bvalid),
        .m_axi_bready(dma_bready)
`endif
    );

`ifdef NPU_PERF_ENABLE
`ifndef SYNTHESIS
    // Observe handshakes locally. No monitor reaches through the hierarchy.
    assign perf_write_busy = c_write_busy;
    assign perf_snapshot_wait = snap_state_q == SNAP_WAIT_PARAMS || snap_state_q == SNAP_BEGIN;
    assign perf_buffer_full = snap_state_q == SNAP_WAIT_PARAMS && !snapshot_capture_ready;
    assign perf_snapshot_copy = !use_psum_path && snapshot_row_valid;
    assign perf_snapshot_done = !use_psum_path && snapshot_done;
    assign perf_dma_accept = !use_psum_path && c_write_tile_accept;
`endif
`endif
endmodule
