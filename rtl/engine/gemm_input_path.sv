// Input path for one scheduled layer. The engine owns the command and tile
// indices. This block owns both read ports, bank grants and parameter tags.
// Configuration inputs ending in _q are held by the engine for the whole layer.
module gemm_input_path #(
    parameter int unsigned ADDR_WIDTH = 64, ID_WIDTH = 1,
    parameter int unsigned ROWS = 4, COLS = 4, ACC_WIDTH = 32,
    parameter int unsigned MEM_WORD_WIDTH = 32, TILE_COUNT_WIDTH = 16,
    parameter int unsigned PSUM_SLOT_COUNT = 4,
    parameter int unsigned DATA_WIDTH = 8, OPERAND_WORD_WIDTH = 64,
    parameter int unsigned K_TILE_SIZE = 256, CONV_MAX_REQUEST_BEATS = 64,
    parameter int unsigned A_BUFFER_COUNT = 2, B_BUFFER_COUNT = 2,
    parameter int unsigned K_SIZE_WIDTH = $clog2(K_TILE_SIZE + 1),
    parameter int unsigned A_LANE_WIDTH = ROWS <= 1 ? 1 : $clog2(ROWS),
    parameter int unsigned B_LANE_WIDTH = COLS <= 1 ? 1 : $clog2(COLS),
    localparam int unsigned ELEMS_PER_WORD = OPERAND_WORD_WIDTH / DATA_WIDTH,
    localparam int unsigned WORD_DEPTH = (K_TILE_SIZE + ELEMS_PER_WORD - 1) / ELEMS_PER_WORD,
    parameter int unsigned WORD_ADDR_WIDTH = WORD_DEPTH <= 1 ? 1 : $clog2(WORD_DEPTH),
    localparam int unsigned PSUM_SLOT_WIDTH = PSUM_SLOT_COUNT <= 1 ? 1 : $clog2(PSUM_SLOT_COUNT)
) (
    input logic clk, reset, cmd_accept,
    input logic load_header, cancel_header,
    input logic bias_en_q, requant_en_q, per_channel_en_q, fc_pool_q,
    input logic [ADDR_WIDTH-1:0] param_base_q, param_records_base,
    output logic global_param_ready_q,
    output logic [31:0] fc_pool_h, fc_pool_w, fc_pool_c, fc_pool_batch,

    // Operand requests, including the exact lane counts of a tail tile.
    input logic [ADDR_WIDTH-1:0] a_tile_addr, b_tile_addr, a_base_q,
    input logic [31:0] a_stride_q, b_stride_q, load_valid_rows, load_valid_cols,
    input logic [K_SIZE_WIDTH-1:0] scheduler_load_k_size,
    input logic conv_mode_q,
    input logic [31:0] conv_input_h_q, conv_input_w_q, conv_input_c_q,
    input logic [31:0] conv_kernel_h_q, conv_kernel_w_q, conv_stride_h_q, conv_stride_w_q,
    input logic [31:0] conv_pad_top_q, conv_pad_left_q, conv_output_w_q, conv_output_positions_q,
    input logic [31:0] conv_m_start, conv_k_start,
    input logic scheduler_a_load_req, scheduler_b_load_req,
    output logic scheduler_a_load_accept, scheduler_b_load_accept,
    output logic scheduler_a_load_done, scheduler_b_load_done,
    input logic scheduler_a_compute_req, scheduler_b_compute_req,
    output logic scheduler_a_compute_grant, scheduler_b_compute_grant,
    input logic scheduler_a_compute_done, scheduler_b_compute_done,
    input logic scheduler_a_release_bank, scheduler_b_release_bank,

    // The local A/B SRAMs are inside gemm_tile_compute.
    output logic a_compute_bank, b_compute_bank,
    output logic a_wen, a_wbank, b_wen, b_wbank,
    output logic [A_LANE_WIDTH-1:0] a_wlane,
    output logic [B_LANE_WIDTH-1:0] b_wlane,
    output logic [WORD_ADDR_WIDTH-1:0] a_waddr, b_waddr,
    output logic [OPERAND_WORD_WIDTH-1:0] a_wdata, b_wdata,

    // Fetch at the scheduled K boundary. Keep the selected parameters live
    // until the result path acknowledges the same N tile and slot.
    input logic scheduler_matrix_start, scheduler_clear_acc, scheduler_writeback_en,
    input logic use_psum_path, result_retired,
    input logic [PSUM_SLOT_WIDTH-1:0] psum_target_slot,
    input logic [TILE_COUNT_WIDTH-1:0] compute_n_tile_idx,
    input logic [31:0] compute_valid_cols,
    output logic postprocess_ready,
    output logic signed [ACC_WIDTH-1:0] pp_bias [COLS],
    output logic [31:0] pp_multiplier [COLS],
    output logic [5:0] pp_shift [COLS],
    output logic signed [7:0] output_zero_point,
    output logic read_path_busy, read_path_error, param_busy, param_load_error, param_slot_error,

    // Native operand reads and narrow parameter reads proceed independently.
    output logic [ID_WIDTH-1:0] operand64_arid,
    output logic [ADDR_WIDTH-1:0] operand64_araddr,
`ifdef NPU_FLEXCROSS
    output logic [31:0] operand64_rows, operand64_stride,
`endif
`ifdef NPU_IDMA
    output logic [31:0] operand64_arlen,
`else
    output logic [7:0] operand64_arlen,
`endif
    output logic [2:0] operand64_arsize,
    output logic [1:0] operand64_arburst,
    output logic operand64_arvalid,
    input logic operand64_arready,
    input logic [ID_WIDTH-1:0] operand64_rid,
    input logic [63:0] operand64_rdata,
    input logic [1:0] operand64_rresp,
    input logic operand64_rlast,
    input logic operand64_rvalid,
    output logic operand64_rready,

    output logic [ID_WIDTH-1:0] m_axi_arid,
    output logic [ADDR_WIDTH-1:0] m_axi_araddr,
    output logic [7:0] m_axi_arlen,
    output logic [2:0] m_axi_arsize,
    output logic [1:0] m_axi_arburst,
    output logic m_axi_arvalid,
    input logic m_axi_arready,

    input logic [ID_WIDTH-1:0] m_axi_rid,
    input logic [MEM_WORD_WIDTH-1:0] m_axi_rdata,
    input logic [1:0] m_axi_rresp,
    input logic m_axi_rlast,
    input logic m_axi_rvalid,
    output logic m_axi_rready
);
    localparam int unsigned BIAS_TILE_BYTES = COLS * (ACC_WIDTH / 8);
    logic a_bank_load_req, a_bank_load_grant, a_bank_load_bank, a_bank_load_done;
    logic b_bank_load_req, b_bank_load_grant, b_bank_load_bank, b_bank_load_done;
    logic unused_a_load_error, unused_b_load_error;

    logic global_param_request_pending_q;
    logic bias_request_pending_q;
    logic bias_ready_q;

    logic global_load_accept;
    logic global_load_done;
    logic bias_load_accept;
    logic bias_load_done;

    logic param_loader_busy;
    logic param_loader_error;

    logic [31:0] requant_multiplier;
    logic [5:0] requant_shift;
    logic signed [7:0] input_zero_point;
    logic signed [ACC_WIDTH-1:0] bias_values [COLS];

    logic [31:0] loaded_multiplier_lane [COLS];
    logic [5:0] loaded_shift_lane [COLS];

    logic signed [31:0] bank_bias [COLS];
    logic [31:0] bank_multiplier [COLS];
    logic [5:0] bank_shift [COLS];

    logic [PSUM_SLOT_WIDTH-1:0] param_fill_slot_q;
    logic [TILE_COUNT_WIDTH-1:0] param_fill_n_tile_q;

    logic param_bank_fill_ready;
    logic param_bank_read_hit;
    logic param_bank_retire_hit;

    logic [ADDR_WIDTH-1:0] bias_tile_addr_q;

    logic param_read_req_valid;
    logic param_read_req_ready;
    logic [ADDR_WIDTH-1:0] param_read_req_addr;
    logic [31:0] param_read_req_beats;

    logic param_read_data_valid;
    logic param_read_data_ready;
    logic [MEM_WORD_WIDTH-1:0] param_read_data;
    logic param_read_data_last;

    logic param_axi_busy;
    logic param_axi_done;
    logic param_axi_error;
    logic [31:0] bias_tile_valid_cols_q;

    // operand_fetch qualifies errors on completion of its shared bus
    // request or A/B loads. Parameter status also persists until reissue.
    assign param_busy = param_loader_busy || param_axi_busy || param_axi_done ||
                        global_param_request_pending_q || bias_request_pending_q;
    assign param_load_error = (param_axi_done && param_axi_error) ||
        ((global_load_done || bias_load_done) && param_loader_error);
    assign param_slot_error = per_channel_en_q &&
        ((bias_load_done && !param_bank_fill_ready) ||
         (result_retired && !param_bank_retire_hit));

    // A/B storage ownership and the native read channel.
    operand_bank_controller #(
        .BUFFER_COUNT(A_BUFFER_COUNT)
    ) u_a_buffer_manager (
        .clk,
        .reset,
        .load_req(a_bank_load_req),
        .load_grant(a_bank_load_grant),
        .load_bank(a_bank_load_bank),
        .load_done(a_bank_load_done),
        .compute_req(scheduler_a_compute_req),
        .compute_grant(scheduler_a_compute_grant),
        .compute_bank(a_compute_bank),
        .compute_done(scheduler_a_compute_done),
        .release_bank(scheduler_a_release_bank)
    );

    operand_bank_controller #(
        .BUFFER_COUNT(B_BUFFER_COUNT)
    ) u_b_buffer_manager (
        .clk,
        .reset,
        .load_req(b_bank_load_req),
        .load_grant(b_bank_load_grant),
        .load_bank(b_bank_load_bank),
        .load_done(b_bank_load_done),
        .compute_req(scheduler_b_compute_req),
        .compute_grant(scheduler_b_compute_grant),
        .compute_bank(b_compute_bank),
        .compute_done(scheduler_b_compute_done),
        .release_bank(scheduler_b_release_bank)
    );

    // GEMM/Conv operand read path
    operand_fetch #(
        .ADDR_WIDTH(ADDR_WIDTH),
        .CONV_MAX_REQUEST_BEATS(CONV_MAX_REQUEST_BEATS),
        .ELEM_WIDTH(DATA_WIDTH),
        .MEM_WORD_WIDTH(OPERAND_WORD_WIDTH),
        .ID_WIDTH(ID_WIDTH),
        .A_LANE_COUNT(ROWS),
        .B_LANE_COUNT(COLS),
        .K_DEPTH(K_TILE_SIZE),
        .A_BUFFER_COUNT(A_BUFFER_COUNT),
        .B_BUFFER_COUNT(B_BUFFER_COUNT)
    ) u_read_path (
        .clk,
        .reset,
        .conv_mode(conv_mode_q),
        .conv_input_base(a_base_q),
        .conv_input_h(conv_input_h_q),
        .conv_input_w(conv_input_w_q),
        .conv_input_c(conv_input_c_q),
        .conv_kernel_h(conv_kernel_h_q),
        .conv_kernel_w(conv_kernel_w_q),
        .conv_stride_h(conv_stride_h_q),
        .conv_stride_w(conv_stride_w_q),
        .conv_pad_top(conv_pad_top_q),
        .conv_pad_left(conv_pad_left_q),
        .conv_pad_zero_point(requant_en_q ? input_zero_point : 8'sd0),
        .conv_output_w(conv_output_w_q),
        .conv_output_positions(conv_output_positions_q),
        .conv_m_start,
        .conv_k_start,
        .a_load_req(scheduler_a_load_req),
        .a_load_accept(scheduler_a_load_accept),
        .a_base_addr(a_tile_addr),
        .a_stride_bytes(a_stride_q),
        .a_load_size(scheduler_load_k_size),
        .a_valid_lanes(load_valid_rows),
        .a_load_done(scheduler_a_load_done),
        .a_load_error(unused_a_load_error),
        .b_load_req(scheduler_b_load_req),
        .b_load_accept(scheduler_b_load_accept),
        .b_base_addr(b_tile_addr),
        .b_stride_bytes(b_stride_q),
        .b_load_size(scheduler_load_k_size),
        .b_valid_lanes(load_valid_cols),
        .b_load_done(scheduler_b_load_done),
        .b_load_error(unused_b_load_error),
        .a_bank_load_req,
        .a_bank_load_grant,
        .a_bank_load_bank,
        .a_bank_load_done,
        .b_bank_load_req,
        .b_bank_load_grant,
        .b_bank_load_bank,
        .b_bank_load_done,
        .a_wen,
        .a_wbank,
        .a_wlane,
        .a_waddr,
        .a_wdata,
        .b_wen,
        .b_wbank,
        .b_wlane,
        .b_waddr,
        .b_wdata,
        .busy(read_path_busy),
        .error(read_path_error),
        .m_axi_arid(operand64_arid),
        .m_axi_araddr(operand64_araddr),
`ifdef NPU_FLEXCROSS
        .tensor_rows(operand64_rows), .tensor_stride(operand64_stride),
`endif
        .m_axi_arlen(operand64_arlen),
        .m_axi_arsize(operand64_arsize),
        .m_axi_arburst(operand64_arburst),
        .m_axi_arvalid(operand64_arvalid),
        .m_axi_arready(operand64_arready),
        .m_axi_rid(operand64_rid),
        .m_axi_rdata(operand64_rdata),
        .m_axi_rresp(operand64_rresp),
        .m_axi_rlast(operand64_rlast),
        .m_axi_rvalid(operand64_rvalid),
        .m_axi_rready(operand64_rready)
    );

    // Parameter prefetch. load_header describes the incoming command on
    // cmd_accept, before the engine replaces its configuration registers.
    // A multi-K schedule requests bias just before the last K tile.
    // The ordinary schedule uses its first tile to hide read latency.
    logic request_tile_params;
    assign request_tile_params = scheduler_matrix_start && (bias_en_q || per_channel_en_q) &&
        (use_psum_path ? scheduler_writeback_en : scheduler_clear_acc);

    always_ff @(posedge clk) begin
        if (reset || cmd_accept) begin
            global_param_request_pending_q <= !reset && load_header;
            global_param_ready_q <= 1'b0;
            bias_request_pending_q <= 1'b0;
            bias_ready_q <= 1'b0;
            bias_tile_addr_q <= '0;
            bias_tile_valid_cols_q <= '0;
            param_fill_slot_q <= '0;
            param_fill_n_tile_q <= '0;
        end else begin
            if (global_load_accept || cancel_header) global_param_request_pending_q <= 1'b0;
            if (global_load_done) global_param_ready_q <= 1'b1;
            if (request_tile_params) begin
                bias_tile_addr_q <= param_records_base +
                    ADDR_WIDTH'(compute_n_tile_idx) *
                    ADDR_WIDTH'(per_channel_en_q ? 3 * BIAS_TILE_BYTES : BIAS_TILE_BYTES);
                param_fill_slot_q <= psum_target_slot;
                param_fill_n_tile_q <= compute_n_tile_idx;
                bias_request_pending_q <= 1'b1;
                bias_tile_valid_cols_q <= compute_valid_cols;
                bias_ready_q <= 1'b0;
            end
            if (bias_load_accept) bias_request_pending_q <= 1'b0;
            if (bias_load_done) bias_ready_q <= 1'b1;
        end
    end

    quant_param_loader #(
        .ADDR_WIDTH(ADDR_WIDTH),
        .COLS(COLS),
        .DATA_WIDTH(MEM_WORD_WIDTH),
        .BIAS_WIDTH(ACC_WIDTH)
    ) u_quant_param_loader (
        .clk,
        .reset,
        .global_load_req(global_param_request_pending_q && !cancel_header),
        .global_load_accept,
        .global_param_addr(param_base_q),
        .fc_pool_en(fc_pool_q),
        .global_load_done,
        .bias_load_req(bias_request_pending_q),
        .bias_load_accept,
        .bias_addr(bias_tile_addr_q),
        .per_channel_en(per_channel_en_q),
        .bias_valid_cols(bias_tile_valid_cols_q),
        .bias_load_done,
        .multiplier_out(requant_multiplier),
        .shift_out(requant_shift),
        .input_zero_point_out(input_zero_point),
        .output_zero_point_out(output_zero_point),
        .fc_pool_h_out(fc_pool_h),
        .fc_pool_w_out(fc_pool_w),
        .fc_pool_c_out(fc_pool_c),
        .fc_pool_batch_out(fc_pool_batch),
        .bias_out(bias_values),
        .multiplier_lane_out(loaded_multiplier_lane),
        .shift_lane_out(loaded_shift_lane),
        .busy(param_loader_busy),
        .error(param_loader_error),
        .read_req_valid(param_read_req_valid),
        .read_req_ready(param_read_req_ready),
        .read_req_addr(param_read_req_addr),
        .read_req_beats(param_read_req_beats),
        .read_data_valid(param_read_data_valid),
        .read_data_ready(param_read_data_ready),
        .read_data(param_read_data),
        .read_data_last(param_read_data_last)
    );

    // Narrow parameter reads have an independent AXI port.
    axi_read_master #(
        .ADDR_WIDTH(ADDR_WIDTH),
        .DATA_WIDTH(MEM_WORD_WIDTH),
        .ID_WIDTH(ID_WIDTH)
    ) u_param_axi (
        .clk,
        .reset,
        .req_valid(param_read_req_valid),
        .req_ready(param_read_req_ready),
        .req_addr(param_read_req_addr),
        .req_beats(param_read_req_beats),
        .data_valid(param_read_data_valid),
        .data_ready(param_read_data_ready),
        .data(param_read_data),
        .data_last(param_read_data_last),
        .busy(param_axi_busy),
        .done(param_axi_done),
        .error(param_axi_error),
        .m_axi_arid,
        .m_axi_araddr,
        .m_axi_arlen,
        .m_axi_arsize,
        .m_axi_arburst,
        .m_axi_arvalid,
        .m_axi_arready,
        .m_axi_rid,
        .m_axi_rdata,
        .m_axi_rresp,
        .m_axi_rlast,
        .m_axi_rvalid,
        .m_axi_rready
    );

    // Both schedules expose one ready bit and a complete vector per N tile.
    result_param_buffer #(
        .SLOTS(PSUM_SLOT_COUNT),
        .COLS(COLS),
        .TAG_WIDTH(TILE_COUNT_WIDTH)
    ) u_result_param_buffer (
        .clk,
        .reset,
        .clear(cmd_accept),
        .fill_valid(per_channel_en_q && bias_load_done),
        .fill_ready(param_bank_fill_ready),
        .fill_slot(param_fill_slot_q),
        .fill_n_tile(param_fill_n_tile_q),
        .fill_bias(bias_values),
        .fill_multiplier(loaded_multiplier_lane),
        .fill_shift(loaded_shift_lane),
        .read_valid(per_channel_en_q && requant_en_q),
        .read_slot(psum_target_slot),
        .read_n_tile(compute_n_tile_idx),
        .read_hit(param_bank_read_hit),
        .read_bias(bank_bias),
        .read_multiplier(bank_multiplier),
        .read_shift(bank_shift),
        .retire_valid(per_channel_en_q && result_retired),
        .retire_slot(psum_target_slot),
        .retire_n_tile(compute_n_tile_idx),
        .retire_hit(param_bank_retire_hit)
    );

    assign postprocess_ready = per_channel_en_q ? param_bank_read_hit :
        ((!bias_en_q || bias_ready_q) && (!requant_en_q || global_param_ready_q));
    for (genvar lane = 0; lane < COLS; lane++) begin : gen_params
        assign pp_bias[lane] = per_channel_en_q ? bank_bias[lane] : bias_values[lane];
        assign pp_multiplier[lane] = per_channel_en_q ? bank_multiplier[lane] : requant_multiplier;
        assign pp_shift[lane] = per_channel_en_q ? bank_shift[lane] : requant_shift;
    end
endmodule
