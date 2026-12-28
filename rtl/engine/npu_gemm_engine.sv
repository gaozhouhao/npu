// Layer control for GEMM, FC and Conv. One scheduler overlaps three paths:
// operand/parameter input, local matrix computation and result processing.
// Only this module accepts commands, advances tiles and completes the layer.
module npu_gemm_engine #(
    parameter int unsigned ADDR_WIDTH = 64,
    parameter int unsigned TILE_COUNT_WIDTH = 16,
    parameter int unsigned ROWS = 4,
    parameter int unsigned COLS = 4,
    parameter int unsigned DATA_WIDTH = 8,
    parameter int unsigned ACC_WIDTH = 32,
    parameter int unsigned MEM_WORD_WIDTH = 32,
    parameter int unsigned OPERAND_WORD_WIDTH = 64,
    parameter int unsigned ID_WIDTH = 1,
    parameter int unsigned K_TILE_SIZE = 256,
    parameter int unsigned A_BUFFER_COUNT = 2,
    parameter int unsigned B_BUFFER_COUNT = 2,
    parameter int unsigned PSUM_SLOT_COUNT = 4,
    parameter int unsigned A_REUSE_BLOCK_SIZE = 4,
    parameter int unsigned CONV_MAX_REQUEST_BEATS = 64,
    parameter int unsigned POOL_LINE_WORDS = 1024,
    parameter int unsigned POOL_OUTPUT_FIFO_DEPTH = 16,
    parameter int unsigned K_SIZE_WIDTH = $clog2(K_TILE_SIZE + 1),
    parameter int unsigned CORE_ADDR_WIDTH =
        ((K_TILE_SIZE > ROWS ? K_TILE_SIZE : ROWS) <= 1) ? 1 :
        $clog2(K_TILE_SIZE > ROWS ? K_TILE_SIZE : ROWS),
    parameter int unsigned ELEMS_PER_WORD =
        OPERAND_WORD_WIDTH / DATA_WIDTH,
    parameter int unsigned WORD_DEPTH =
        (K_TILE_SIZE + ELEMS_PER_WORD - 1) / ELEMS_PER_WORD,
    parameter int unsigned WORD_ADDR_WIDTH =
        (WORD_DEPTH <= 1) ? 1 : $clog2(WORD_DEPTH),
    parameter int unsigned A_LANE_WIDTH =
        (ROWS <= 1) ? 1 : $clog2(ROWS),
    parameter int unsigned B_LANE_WIDTH =
        (COLS <= 1) ? 1 : $clog2(COLS)
) (
    input logic clk,
    input logic reset,
`ifdef NPU_FLEXCROSS
    output logic fc_fuse_valid,
    output logic [127:0] fc_fuse_data,
    input logic fc_fuse_ready,
    input logic fc_pool_valid,
    input logic [127:0] fc_pool_data,
    output logic fc_pool_ready,
`endif

    input logic cmd_valid,
    output logic cmd_ready,
    input logic [31:0] cmd_m,
    input logic [31:0] cmd_n,
    input logic [31:0] cmd_k,
    input logic [ADDR_WIDTH-1:0] cmd_a_base,
    input logic [ADDR_WIDTH-1:0] cmd_b_base,
    input logic [ADDR_WIDTH-1:0] cmd_c_base,
    input logic [31:0] cmd_a_stride_bytes,
    input logic [31:0] cmd_b_stride_bytes,
    input logic [31:0] cmd_c_stride_bytes,

    input logic cmd_conv_mode,
    // Stable for the full subcommand, supplied by the outer Conv scheduler.
    input logic [31:0] conv_buf_m_offset, conv_buf_n_offset,
    input logic [31:0] cmd_conv_input_h,
    input logic [31:0] cmd_conv_input_w,
    input logic [31:0] cmd_conv_input_c,
    input logic [31:0] cmd_conv_kernel_h,
    input logic [31:0] cmd_conv_kernel_w,
    input logic [31:0] cmd_conv_stride_h,
    input logic [31:0] cmd_conv_stride_w,
    input logic [31:0] cmd_conv_pad_top,
    input logic [31:0] cmd_conv_pad_left,
    input logic [31:0] cmd_conv_output_w,
    input logic [31:0] cmd_conv_output_positions,

    input logic cmd_bias_en,
    input logic cmd_requant_en,
    input logic cmd_relu_en,
    input logic cmd_per_channel_en,
    input logic cmd_multi_k_a_reuse,
    input logic cmd_b_stationary,
    input logic cmd_fuse_maxpool,
    input logic [31:0] cmd_pool_config,
    input logic [ADDR_WIDTH-1:0] cmd_param_base,

    output logic busy,
    output logic done,
    output logic error,
    output logic signed [ACC_WIDTH-1:0] acc_out [ROWS][COLS],

    output logic [ID_WIDTH-1:0] operand64_arid,
    output logic [ADDR_WIDTH-1:0] operand64_araddr,
`ifdef NPU_FLEXCROSS
    output logic [31:0] operand64_rows, operand64_stride,
`endif
`ifdef NPU_IDMA
    // Internal logical length (words minus one). Physical AXI ARLEN stays 8 bits.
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
    output logic m_axi_rready,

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

    localparam int unsigned PARAM_BIAS_OFFSET = 16;
    localparam int unsigned FC_PARAM_BIAS_OFFSET = 32;
    localparam int unsigned ACC_BYTES = ACC_WIDTH / 8;
    localparam int unsigned OPERAND_BYTES = OPERAND_WORD_WIDTH / 8;

    initial begin
        if (A_REUSE_BLOCK_SIZE == 0 || A_REUSE_BLOCK_SIZE > PSUM_SLOT_COUNT)
            $fatal(1, "A_REUSE_BLOCK_SIZE must be in [1, PSUM_SLOT_COUNT]");
        if (K_TILE_SIZE == 0 || K_TILE_SIZE % OPERAND_BYTES != 0)
            $fatal(1, "K_TILE_SIZE must be a positive multiple of the operand beat size");
    end

    localparam int unsigned PSUM_SLOT_WIDTH =
        (PSUM_SLOT_COUNT <= 1) ? 1 : $clog2(PSUM_SLOT_COUNT);
    localparam bit ENABLE_MULTI_K_A_REUSE = 1'b1;

    typedef enum logic [1:0] {
        EX_IDLE,
        EX_LAUNCH,
        EX_RUN,
        EX_DONE
    } exec_state_t;

    exec_state_t exec_state;

    logic [ADDR_WIDTH-1:0] a_base_q;
    logic [ADDR_WIDTH-1:0] b_base_q;
    logic [ADDR_WIDTH-1:0] c_base_q;
    logic [ADDR_WIDTH-1:0] param_base_q;

    logic [31:0] a_stride_q;
    logic [31:0] b_stride_q;
    logic [31:0] c_stride_q;
    logic [31:0] logical_m_q, logical_n_q;
    logic [31:0] compute_valid_rows, compute_valid_cols;
    logic [31:0] load_valid_rows, load_valid_cols;

    function automatic logic [31:0] valid_extent(
        input logic [31:0] total,
        input logic [TILE_COUNT_WIDTH-1:0] tile_index,
        input int unsigned lanes
    );
        logic [63:0] base_index, remaining;
        begin
            base_index = 64'(tile_index) * 64'(lanes);
            remaining = 64'(total) > base_index ? 64'(total) - base_index : 64'd0;
            valid_extent = remaining >= 64'(lanes) ? 32'(lanes) : 32'(remaining);
        end
    endfunction

    logic bias_en_q;
    logic requant_en_q;
    logic relu_en_q;
    logic per_channel_en_q;
    logic multi_k_a_reuse_q;
    logic b_stationary_q;
    logic fuse_maxpool_q;
    logic pool_channel_tiling_q;
    logic fc_pool_q;
    logic [31:0] pool_config_q;
    logic [31:0] fc_pool_h, fc_pool_w, fc_pool_c, fc_pool_batch;
    logic [31:0] conv_output_h_q, pool_input_h, pool_input_w, pool_channels;
    logic [31:0] pool_output_h, pool_output_w;
    logic [95:0] fc_pool_words, pool_output_bytes;
    logic fc_pool_geometry_valid, pool_output_fits, conv_pool_overflow;
    logic [31:0] pool_config_for_calc;
    logic launch_ready;

    logic conv_mode_q;
    logic [31:0] conv_input_h_q;
    logic [31:0] conv_input_w_q;
    logic [31:0] conv_input_c_q;
    logic [31:0] conv_kernel_h_q;
    logic [31:0] conv_kernel_w_q;
    logic [31:0] conv_stride_h_q;
    logic [31:0] conv_stride_w_q;
    logic [31:0] conv_pad_top_q;
    logic [31:0] conv_pad_left_q;
    logic [31:0] conv_output_w_q;
    logic [31:0] conv_output_positions_q;

    logic [TILE_COUNT_WIDTH-1:0] m_tile_count_calc;
    logic [TILE_COUNT_WIDTH-1:0] n_tile_count_calc;
    logic [TILE_COUNT_WIDTH-1:0] k_tile_count_calc;
    logic [63:0] m_tiles_wide, n_tiles_wide, k_tiles_wide;
    logic tile_counts_valid;

    logic [TILE_COUNT_WIDTH-1:0] m_tile_count_q;
    logic [TILE_COUNT_WIDTH-1:0] n_tile_count_q;
    logic [TILE_COUNT_WIDTH-1:0] k_tile_count_q;

    logic [K_SIZE_WIDTH-1:0] last_k_size_calc;
    logic [K_SIZE_WIDTH-1:0] last_k_size_q;

    assign m_tile_count_calc = TILE_COUNT_WIDTH'(m_tiles_wide);
    assign n_tile_count_calc = TILE_COUNT_WIDTH'(n_tiles_wide);
    assign k_tile_count_calc = TILE_COUNT_WIDTH'(k_tiles_wide);
    assign last_k_size_calc = (cmd_k % K_TILE_SIZE == 0) ?
        K_SIZE_WIDTH'(K_TILE_SIZE) : K_SIZE_WIDTH'(cmd_k % K_TILE_SIZE);

    logic cmd_accept, command_invalid, operand_layout_valid;
    logic [31:0] pool_kernel_h, pool_kernel_w;
    logic [31:0] pool_stride_h, pool_stride_w;
    logic [31:0] fused_input_h_calc;
    logic [95:0] fused_full_words_calc, fused_channel_words_calc;
    logic fused_pool_config_valid;

    // Check against the scheduler's actual counters before truncation can
    // turn a large matrix into a shorter, apparently legal operation.
    assign m_tiles_wide = (64'(cmd_m) + 64'(ROWS) - 64'd1) / 64'(ROWS);
    assign n_tiles_wide = (64'(cmd_n) + 64'(COLS) - 64'd1) / 64'(COLS);
    assign k_tiles_wide = (64'(cmd_k) + 64'(K_TILE_SIZE) - 64'd1) /
        64'(K_TILE_SIZE);
    assign tile_counts_valid = m_tiles_wide == 64'(m_tile_count_calc) &&
        n_tiles_wide == 64'(n_tile_count_calc) && k_tiles_wide == 64'(k_tile_count_calc);

    // Admission uses the live command. During FC header validation and
    // processing, only the accepted descriptor may control the pool geometry.
    assign pool_config_for_calc = exec_state == EX_IDLE ? cmd_pool_config : pool_config_q;
    assign pool_kernel_h = pool_config_for_calc == 0 ? 32'd2 :
        {24'd0, pool_config_for_calc[7:0]};
    assign pool_kernel_w = pool_config_for_calc == 0 ? 32'd2 :
        {24'd0, pool_config_for_calc[15:8]};
    assign pool_stride_h = pool_config_for_calc == 0 ? 32'd2 :
        {24'd0, pool_config_for_calc[23:16]};
    assign pool_stride_w = pool_config_for_calc == 0 ? 32'd2 :
        {24'd0, pool_config_for_calc[31:24]};
    assign fused_pool_config_valid = pool_kernel_h != 0 &&
        pool_kernel_w != 0 && pool_stride_h != 0 &&
        pool_stride_w != 0;
    assign fused_input_h_calc = cmd_m /
        (cmd_conv_output_w == 0 ? 32'd1 : cmd_conv_output_w);
    // Preserve raw inputs for KH complete rows, independent of pool stride.
    // Keep all capacity products wide before comparing with physical SRAM.
    assign fused_full_words_calc = 96'(pool_kernel_h) *
        96'(cmd_conv_output_w) * (96'(cmd_n) >> 2);
    // When all channels do not fit, finish one COLS-channel tile over the
    // complete image before reusing its pooling state for the next tile.
    assign fused_channel_words_calc = 96'(pool_kernel_h) *
        96'(cmd_conv_output_w) * 96'(COLS / 4);

    // Invalid matrix reads complete without allocating a bank. Reject them
    // before launching the scheduler, which would wait for that bank forever.
    // Conv A uses a byte-addressed patch reader. Zero stride repeats one row.
    assign operand_layout_valid =
        (cmd_b_base & ADDR_WIDTH'(OPERAND_BYTES - 1)) == 0 &&
        (cmd_b_stride_bytes & (OPERAND_BYTES - 1)) == 0 &&
        (cmd_conv_mode ?
            (cmd_conv_input_h != 0 && cmd_conv_input_w != 0 && cmd_conv_input_c != 0 &&
             cmd_conv_kernel_h != 0 && cmd_conv_kernel_w != 0 &&
             cmd_conv_stride_h != 0 && cmd_conv_stride_w != 0 &&
             cmd_conv_output_w != 0 && cmd_conv_output_positions != 0) :
            ((cmd_a_base & ADDR_WIDTH'(OPERAND_BYTES - 1)) == 0 &&
             (cmd_a_stride_bytes & (OPERAND_BYTES - 1)) == 0));

    // Compare end-exclusive byte ranges. The address just beyond the last
    // byte may equal 2**ADDR_WIDTH. Never truncate the end to a bus address.
    function automatic logic span_fits(
        input logic [ADDR_WIDTH-1:0] base,
        input logic [95:0] bytes
    );
        return bytes <= (96'd1 << ADDR_WIDTH) - 96'(base);
    endfunction

    logic [63:0] a_row_offset, b_row_offset, c_row_offset;
    logic [63:0] operand_row_bytes, result_row_bytes, param_bytes;
    logic [95:0] feature_elements;
    logic tensor_spans_valid;
    // Share the FC reshape product with the Conv HWC input check. FC metadata
    // is consumed only in EX_LAUNCH, after the parameter header has arrived.
    assign feature_elements =
        96'(cmd_ready ? cmd_conv_input_h : fc_pool_h) *
        96'(cmd_ready ? cmd_conv_input_w : fc_pool_w) *
        96'(cmd_ready ? cmd_conv_input_c : fc_pool_c);

    // K tails consume whole operand beats. The output DMA masks byte tails.
    assign operand_row_bytes = (64'(cmd_k) * 64'(DATA_WIDTH / 8) +
        64'(OPERAND_BYTES - 1)) & ~64'(OPERAND_BYTES - 1);
    assign result_row_bytes = 64'(cmd_n) * (cmd_requant_en ? 64'd1 : 64'(ACC_BYTES));

    // Ordinary requantization reads only two words. Bias starts at byte 16
    // even without requantization. Per-channel records hold three words per
    // valid column. Fused FC always reads the extended eight-word header.
    // Buffered Conv leaves the global header at its original address; a
    // channel subcommand starts its records at the absolute N offset.
    logic [31:0] record_offset;
    assign record_offset = cmd_conv_mode ? conv_buf_n_offset : 32'd0;
    always_comb begin
        if (cmd_per_channel_en || cmd_bias_en)
            param_bytes = 64'(cmd_fuse_maxpool && !cmd_conv_mode ?
                FC_PARAM_BIAS_OFFSET : PARAM_BIAS_OFFSET) +
                (64'(record_offset) + 64'(cmd_n)) * (cmd_per_channel_en ? 64'd12 : 64'd4);
        else if (cmd_requant_en)
            param_bytes = cmd_fuse_maxpool && !cmd_conv_mode ?
                64'(FC_PARAM_BIAS_OFFSET) : 64'd8;
        else
            param_bytes = '0;
    end

    // Offsets select the last logical row during admission (see generator).
    // The fused intermediate is never written; its smaller C is checked below.
    assign tensor_spans_valid =
        span_fits(cmd_a_base, cmd_conv_mode ? feature_elements :
            96'(a_row_offset) + 96'(operand_row_bytes)) &&
        span_fits(cmd_b_base, 96'(b_row_offset) + 96'(operand_row_bytes)) &&
        (cmd_fuse_maxpool ||
            span_fits(cmd_c_base, 96'(c_row_offset) + 96'(result_row_bytes))) &&
        span_fits(cmd_param_base, 96'(param_bytes));

    assign command_invalid =
        (cmd_m == 32'd0) ||
        (cmd_n == 32'd0) ||
        (cmd_k == 32'd0) ||
        !tile_counts_valid ||
        !operand_layout_valid ||
        !tensor_spans_valid ||
        (cmd_relu_en && !cmd_requant_en) ||
        (cmd_per_channel_en && !cmd_requant_en) ||
        (cmd_multi_k_a_reuse && cmd_b_stationary) ||
        (cmd_fuse_maxpool && (
            !cmd_requant_en || DATA_WIDTH != 8 ||
            MEM_WORD_WIDTH != 32 || COLS < 4 || COLS % 4 != 0 ||
            !fused_pool_config_valid ||
            cmd_n % 32'(COLS) != 0 ||
            cmd_n[1:0] != 0 || cmd_c_base[1:0] != 0 ||
            cmd_c_stride_bytes != cmd_n ||
            (cmd_conv_mode && (
                cmd_conv_output_w < pool_kernel_w ||
                cmd_conv_output_positions != cmd_m ||
                cmd_m % (cmd_conv_output_w == 0 ? 32'd1 : cmd_conv_output_w) != 0 ||
                fused_input_h_calc < pool_kernel_h ||
                fused_channel_words_calc > 96'(POOL_LINE_WORDS))) ||
            (!cmd_conv_mode && cmd_m != 32'(ROWS))
        )) ||
        (
            cmd_fuse_maxpool && cmd_b_stationary &&
            (cmd_k > 32'(K_TILE_SIZE))
        ) ||
        (
            (cmd_bias_en || cmd_requant_en) &&
            (cmd_param_base[1:0] != 2'b00)
        );

    // Conv height is latched at acceptance so its division by output width
    // is not in series with the two pool dividers. FC and Conv share them.
    function automatic logic [31:0] pool_extent(
        input logic [31:0] size, kernel, stride
    );
        if (size < kernel || kernel == 0 || stride == 0) return '0;
        return (size - kernel) / stride + 1;
    endfunction

    assign pool_input_h = fc_pool_q ? fc_pool_h : conv_output_h_q;
    assign pool_input_w = fc_pool_q ? fc_pool_w : conv_output_w_q;
    assign pool_channels = fc_pool_q ? fc_pool_c : logical_n_q;
    assign pool_output_h = pool_extent(pool_input_h, pool_kernel_h, pool_stride_h);
    assign pool_output_w = pool_extent(pool_input_w, pool_kernel_w, pool_stride_w);
    assign pool_output_bytes = 96'(pool_output_h) * 96'(pool_output_w) * 96'(pool_channels);
    assign pool_output_fits = span_fits(c_base_q, pool_output_bytes);
    assign conv_pool_overflow = exec_state == EX_LAUNCH && fuse_maxpool_q &&
        conv_mode_q && !pool_output_fits;

    assign fc_pool_words = 96'(pool_kernel_h) * 96'(fc_pool_w) *
        (96'(fc_pool_c) >> 2);
    assign fc_pool_geometry_valid = fc_pool_batch == 1 &&
        fc_pool_h != 0 && fc_pool_w != 0 &&
        fc_pool_c >= 32'(COLS) && fc_pool_c % 32'(COLS) == 0 &&
        fused_pool_config_valid && pool_output_h != 0 && pool_output_w != 0 &&
        feature_elements == 96'(logical_n_q) &&
        fc_pool_words <= 96'(POOL_LINE_WORDS) && pool_output_fits;

    // The scheduler is the single source of load and compute coordinates.
    logic scheduler_start;
    logic scheduler_busy;
    logic scheduler_done;

    logic scheduler_a_load_req;
    logic scheduler_a_load_accept;
    logic scheduler_a_load_done;

    logic scheduler_b_load_req;
    logic scheduler_b_load_accept;
    logic scheduler_b_load_done;

    logic [TILE_COUNT_WIDTH-1:0] load_m_tile_idx;
    logic [TILE_COUNT_WIDTH-1:0] load_n_tile_idx;
    logic [TILE_COUNT_WIDTH-1:0] load_k_tile_idx;

    logic [K_SIZE_WIDTH-1:0] scheduler_load_k_size;

    logic scheduler_a_compute_req;
    logic scheduler_a_compute_grant;
    logic scheduler_a_compute_done;
    logic scheduler_a_release_bank;

    logic scheduler_b_compute_req;
    logic scheduler_b_compute_grant;
    logic scheduler_b_compute_done;
    logic scheduler_b_release_bank;

    logic scheduler_matrix_start;
    logic scheduler_clear_acc;
    logic scheduler_writeback_en;
    logic [K_SIZE_WIDTH-1:0] scheduler_compute_k_size;

    logic [TILE_COUNT_WIDTH-1:0] compute_m_tile_idx;
    logic [TILE_COUNT_WIDTH-1:0] compute_n_tile_idx;

    // Shared tile metadata and the three datapath boundaries.
    localparam int unsigned C_DEPTH = ROWS * PSUM_SLOT_COUNT;
    localparam int unsigned C_ADDR_WIDTH = C_DEPTH <= 1 ? 1 : $clog2(C_DEPTH);
    logic [ADDR_WIDTH-1:0] a_tile_addr, b_tile_addr, c_tile_addr, param_records_base;
    logic [31:0] conv_m_start, conv_k_start;
    logic [PSUM_SLOT_WIDTH-1:0] psum_target_slot;
    logic use_psum_path;
    logic a_compute_bank, b_compute_bank, a_wen, b_wen, a_wbank, b_wbank;
    logic [A_LANE_WIDTH-1:0] a_wlane;
    logic [B_LANE_WIDTH-1:0] b_wlane;
    logic [WORD_ADDR_WIDTH-1:0] a_waddr, b_waddr;
    logic [OPERAND_WORD_WIDTH-1:0] a_wdata, b_wdata;
    logic read_path_busy, read_path_error, param_busy, param_load_error, param_slot_error;
    logic global_param_ready_q, postprocess_ready;
    logic signed [ACC_WIDTH-1:0] pp_bias [COLS];
    logic [31:0] pp_multiplier [COLS];
    logic [5:0] pp_shift [COLS];
    logic signed [7:0] output_zero_point;

    logic core_busy, core_done, result_ren, psum_rd_en, psum_wr_en;
    logic [C_ADDR_WIDTH-1:0] result_raddr, psum_rd_addr, psum_wr_addr;
    logic [COLS*ACC_WIDTH-1:0] c_rdata_raw, psum_rd_data, psum_wr_data;
    logic matrix_done_effective, result_retired, writeback_drained;
    logic result_busy, result_error, scheduler_finished_q, command_fault;
`ifdef NPU_PERF_ENABLE
`ifndef SYNTHESIS
    logic perf_write_busy, perf_snapshot_wait, perf_buffer_full;
    logic perf_snapshot_copy, perf_snapshot_done, perf_dma_accept;
`endif
`endif

    // Command admission, launch and completion. The last tile can retire
    // several cycles before its queued writes receive the final B response.
    assign cmd_ready = (exec_state == EX_IDLE);
    assign cmd_accept = cmd_valid && cmd_ready;

    assign launch_ready = !conv_pool_overflow && (!per_channel_en_q || global_param_ready_q) &&
        (!fc_pool_q || (global_param_ready_q && fc_pool_geometry_valid));
    assign scheduler_start = (exec_state == EX_LAUNCH) && launch_ready;
    assign done = (exec_state == EX_DONE);
    assign busy = (exec_state != EX_IDLE && exec_state != EX_DONE) ||
        scheduler_busy || read_path_busy || param_busy || core_busy || result_busy;
    assign command_fault = read_path_error || param_load_error || param_slot_error || result_error;

    always_ff @(posedge clk) begin
        if (reset || cmd_accept)
            scheduler_finished_q <= 1'b0;
        else if (exec_state == EX_RUN && scheduler_done)
            scheduler_finished_q <= 1'b1;
    end

    always_ff @(posedge clk) begin
        if (reset) begin
            exec_state <= EX_IDLE;
            error <= 1'b0;
        end else begin
            case (exec_state)
                EX_IDLE: if (cmd_accept) begin
                    error <= command_invalid;
                    exec_state <= command_invalid ? EX_DONE : EX_LAUNCH;
                end
                EX_LAUNCH: begin
                    // A failed mandatory parameter header must not dispatch tiles.
                    if (conv_pool_overflow || param_load_error ||
                        (fc_pool_q && global_param_ready_q && !fc_pool_geometry_valid)) begin
                        error <= 1'b1;
                        exec_state <= EX_DONE;
                    end else if (launch_ready) begin
                        exec_state <= EX_RUN;
                    end
                end
                EX_RUN: begin
                    if (command_fault) error <= 1'b1;
                    if ((scheduler_finished_q || scheduler_done) && writeback_drained)
                        exec_state <= EX_DONE;
                end
                EX_DONE: exec_state <= EX_IDLE;
                default: exec_state <= EX_IDLE;
            endcase
        end
    end

    // Latch every layer setting on the same accepted command.
    always_ff @(posedge clk) begin
        if (reset) begin
            a_base_q <= '0;
            b_base_q <= '0;
            c_base_q <= '0;

            a_stride_q <= '0;
            b_stride_q <= '0;
            c_stride_q <= '0;
            logical_m_q <= '0;
            logical_n_q <= '0;

            bias_en_q <= 1'b0;
            requant_en_q <= 1'b0;
            relu_en_q <= 1'b0;
            per_channel_en_q <= 1'b0;
            multi_k_a_reuse_q <= 1'b0;
            b_stationary_q <= 1'b0;
            fuse_maxpool_q <= 1'b0;
            pool_channel_tiling_q <= 1'b0;
            fc_pool_q <= 1'b0;
            pool_config_q <= '0;
            param_base_q <= '0;

            conv_mode_q <= 1'b0;
            conv_input_h_q <= '0;
            conv_input_w_q <= '0;
            conv_input_c_q <= '0;
            conv_kernel_h_q <= '0;
            conv_kernel_w_q <= '0;
            conv_stride_h_q <= '0;
            conv_stride_w_q <= '0;
            conv_pad_top_q <= '0;
            conv_pad_left_q <= '0;
            conv_output_h_q <= '0;
            conv_output_w_q <= '0;
            conv_output_positions_q <= '0;

            m_tile_count_q <= '0;
            n_tile_count_q <= '0;
            k_tile_count_q <= '0;
            last_k_size_q <= '0;
        end else if (cmd_accept && !command_invalid) begin
            fuse_maxpool_q <= cmd_fuse_maxpool;
            fc_pool_q <= cmd_fuse_maxpool && !cmd_conv_mode;
            pool_config_q <= cmd_pool_config;
            pool_channel_tiling_q <= cmd_fuse_maxpool && cmd_conv_mode &&
                (fused_full_words_calc > 96'(POOL_LINE_WORDS));
            a_base_q <= cmd_a_base;
            b_base_q <= cmd_b_base;
            c_base_q <= cmd_c_base;

            a_stride_q <= cmd_a_stride_bytes;
            b_stride_q <= cmd_b_stride_bytes;
            c_stride_q <= cmd_c_stride_bytes;
            logical_m_q <= cmd_m;
            logical_n_q <= cmd_n;

            bias_en_q <= cmd_bias_en;
            requant_en_q <= cmd_requant_en;
            relu_en_q <= cmd_relu_en;
            per_channel_en_q <= cmd_per_channel_en;

            multi_k_a_reuse_q <= cmd_multi_k_a_reuse;
            b_stationary_q <= cmd_b_stationary;

            param_base_q <= cmd_param_base;

            conv_mode_q <= cmd_conv_mode;
            conv_input_h_q <= cmd_conv_input_h;
            conv_input_w_q <= cmd_conv_input_w;
            conv_input_c_q <= cmd_conv_input_c;
            conv_kernel_h_q <= cmd_conv_kernel_h;
            conv_kernel_w_q <= cmd_conv_kernel_w;
            conv_stride_h_q <= cmd_conv_stride_h;
            conv_stride_w_q <= cmd_conv_stride_w;
            conv_pad_top_q <= cmd_conv_pad_top;
            conv_pad_left_q <= cmd_conv_pad_left;
            conv_output_h_q <= fused_input_h_calc;
            conv_output_w_q <= cmd_conv_output_w;
            conv_output_positions_q <= cmd_conv_output_positions;

            m_tile_count_q <= m_tile_count_calc;
            n_tile_count_q <= n_tile_count_calc;
            k_tile_count_q <= k_tile_count_calc;
            last_k_size_q <= last_k_size_calc;
        end
    end

    // Tile order, slot identity and physical addresses are shared by the
    // paths. Only advance the compute cursor after the corresponding release.
    // A groups keep one sum per N. B groups keep one sum per M.
    // A single inner tile can accumulate directly in the PE array.
    assign use_psum_path =
        !pool_channel_tiling_q && (A_REUSE_BLOCK_SIZE > 1) && (k_tile_count_q > 1) &&
        ((multi_k_a_reuse_q && n_tile_count_q > 1) ||
         (b_stationary_q && m_tile_count_q > 1));

    assign psum_target_slot = PSUM_SLOT_WIDTH'(
        ((b_stationary_q && use_psum_path) ? compute_m_tile_idx : compute_n_tile_idx) %
        TILE_COUNT_WIDTH'(A_REUSE_BLOCK_SIZE));
    assign param_records_base = param_base_q +
        ADDR_WIDTH'(fc_pool_q ? FC_PARAM_BIAS_OFFSET : PARAM_BIAS_OFFSET) +
        ADDR_WIDTH'(conv_mode_q ? conv_buf_n_offset : 32'd0) *
        ADDR_WIDTH'(per_channel_en_q ? 12 : 4);
    assign conv_m_start = conv_buf_m_offset + 32'(load_m_tile_idx) * 32'(ROWS);
    assign conv_k_start = 32'(load_k_tile_idx) * 32'(K_TILE_SIZE);

    // A is row-major [M,K]; weights are stored transposed [N,K].
    assign compute_valid_rows = valid_extent(logical_m_q, compute_m_tile_idx, ROWS);
    assign compute_valid_cols = valid_extent(logical_n_q, compute_n_tile_idx, COLS);
    assign load_valid_rows = valid_extent(logical_m_q, load_m_tile_idx, ROWS);
    assign load_valid_cols = valid_extent(logical_n_q, load_n_tile_idx, COLS);
    // Reuse the three tile address multipliers for last-row bounds while idle.
    // A valid tile count guarantees these indices also cover M-1 and N-1.
    typedef logic [TILE_COUNT_WIDTH+$clog2(ROWS)-1:0] m_index_t;
    typedef logic [TILE_COUNT_WIDTH+$clog2(COLS)-1:0] n_index_t;
    m_index_t a_row, c_row;
    n_index_t b_row;
    assign a_row = cmd_ready ? m_index_t'(cmd_m - 1) : m_index_t'(load_m_tile_idx) * m_index_t'(ROWS);
    assign b_row = cmd_ready ? n_index_t'(cmd_n - 1) : n_index_t'(load_n_tile_idx) * n_index_t'(COLS);
    assign c_row = cmd_ready ? m_index_t'(cmd_m - 1) : m_index_t'(compute_m_tile_idx) * m_index_t'(ROWS);
    assign a_row_offset = 64'(a_row) * 64'(cmd_ready ? cmd_a_stride_bytes : a_stride_q);
    assign b_row_offset = 64'(b_row) * 64'(cmd_ready ? cmd_b_stride_bytes : b_stride_q);
    assign c_row_offset = 64'(c_row) * 64'(cmd_ready ? cmd_c_stride_bytes : c_stride_q);

    assign a_tile_addr = a_base_q + ADDR_WIDTH'(a_row_offset)
        + ADDR_WIDTH'(load_k_tile_idx) * ADDR_WIDTH'(K_TILE_SIZE * DATA_WIDTH / 8);
    assign b_tile_addr = b_base_q + ADDR_WIDTH'(b_row_offset)
        + ADDR_WIDTH'(load_k_tile_idx) * ADDR_WIDTH'(K_TILE_SIZE * DATA_WIDTH / 8);
    assign c_tile_addr = c_base_q + ADDR_WIDTH'(c_row_offset)
        + ADDR_WIDTH'(compute_n_tile_idx) * ADDR_WIDTH'(COLS)
          * ADDR_WIDTH'(requant_en_q ? 32'd1 : ACC_BYTES);

    gemm_tile_scheduler #(
        .TILE_COUNT_WIDTH(TILE_COUNT_WIDTH),
        .K_TILE_SIZE(K_TILE_SIZE),
        .K_SIZE_WIDTH(K_SIZE_WIDTH),
        .ENABLE_MULTI_K_A_REUSE(ENABLE_MULTI_K_A_REUSE),
        .A_REUSE_BLOCK_SIZE(A_REUSE_BLOCK_SIZE),
        .A_BUFFER_COUNT(A_BUFFER_COUNT),
        .B_BUFFER_COUNT(B_BUFFER_COUNT)
    ) u_gemm_tile_scheduler (
        .clk,
        .reset,
        .start(scheduler_start),
        .enable_multi_k_a_reuse(multi_k_a_reuse_q),
        .enable_b_stationary(b_stationary_q),
        .enable_pool_channel_tiling(pool_channel_tiling_q),
        .m_tile_count(m_tile_count_q),
        .n_tile_count(n_tile_count_q),
        .k_tile_count(k_tile_count_q),
        .last_k_size(last_k_size_q),
        .a_load_req(scheduler_a_load_req),
        .a_load_accept(scheduler_a_load_accept),
        .a_load_done(scheduler_a_load_done),
        .b_load_req(scheduler_b_load_req),
        .b_load_accept(scheduler_b_load_accept),
        .b_load_done(scheduler_b_load_done),
        .load_m_tile_idx,
        .load_n_tile_idx,
        .load_k_tile_idx,
        .load_k_size(scheduler_load_k_size),
        .a_compute_req(scheduler_a_compute_req),
        .a_compute_grant(scheduler_a_compute_grant),
        .a_compute_done(scheduler_a_compute_done),
        .a_release_bank(scheduler_a_release_bank),
        .b_compute_req(scheduler_b_compute_req),
        .b_compute_grant(scheduler_b_compute_grant),
        .b_compute_done(scheduler_b_compute_done),
        .b_release_bank(scheduler_b_release_bank),
        .matrix_start(scheduler_matrix_start),
`ifdef NPU_FLEXCROSS
        .operand_done(core_done),
`endif
        .matrix_done(matrix_done_effective),
        .writeback_done(result_retired),
        .clear_acc(scheduler_clear_acc),
        .writeback_en(scheduler_writeback_en),
        .compute_k_size(scheduler_compute_k_size),
        .compute_m_tile_idx,
        .compute_n_tile_idx,
        .busy(scheduler_busy),
        .done(scheduler_done)
    );

    // 1. Fetch A/B and parameters. The scheduler exchanges ownership with
    // the input path. Only the granted banks feed the array below.
    gemm_input_path #(
        .ADDR_WIDTH(ADDR_WIDTH), .ID_WIDTH(ID_WIDTH), .TILE_COUNT_WIDTH(TILE_COUNT_WIDTH),
        .ROWS(ROWS), .COLS(COLS), .ACC_WIDTH(ACC_WIDTH), .DATA_WIDTH(DATA_WIDTH),
        .MEM_WORD_WIDTH(MEM_WORD_WIDTH), .OPERAND_WORD_WIDTH(OPERAND_WORD_WIDTH),
        .PSUM_SLOT_COUNT(PSUM_SLOT_COUNT), .K_TILE_SIZE(K_TILE_SIZE),
        .CONV_MAX_REQUEST_BEATS(CONV_MAX_REQUEST_BEATS),
        .A_BUFFER_COUNT(A_BUFFER_COUNT), .B_BUFFER_COUNT(B_BUFFER_COUNT),
        .K_SIZE_WIDTH(K_SIZE_WIDTH), .WORD_ADDR_WIDTH(WORD_ADDR_WIDTH),
        .A_LANE_WIDTH(A_LANE_WIDTH), .B_LANE_WIDTH(B_LANE_WIDTH)
    ) u_input_path (
        .clk, .reset, .cmd_accept,
        .load_header(!command_invalid && cmd_requant_en), .cancel_header(conv_pool_overflow),
        .bias_en_q, .requant_en_q, .per_channel_en_q, .fc_pool_q,
        .param_base_q, .param_records_base, .global_param_ready_q,
        .fc_pool_h, .fc_pool_w, .fc_pool_c, .fc_pool_batch,
        .a_tile_addr, .b_tile_addr, .a_base_q, .a_stride_q, .b_stride_q,
        .load_valid_rows, .load_valid_cols, .scheduler_load_k_size,
        .conv_mode_q, .conv_input_h_q, .conv_input_w_q, .conv_input_c_q,
        .conv_kernel_h_q, .conv_kernel_w_q, .conv_stride_h_q, .conv_stride_w_q,
        .conv_pad_top_q, .conv_pad_left_q, .conv_output_w_q, .conv_output_positions_q,
        .conv_m_start, .conv_k_start,
        .scheduler_a_load_req, .scheduler_a_load_accept, .scheduler_a_load_done,
        .scheduler_b_load_req, .scheduler_b_load_accept, .scheduler_b_load_done,
        .scheduler_a_compute_req, .scheduler_a_compute_grant,
        .scheduler_a_compute_done, .scheduler_a_release_bank,
        .scheduler_b_compute_req, .scheduler_b_compute_grant,
        .scheduler_b_compute_done, .scheduler_b_release_bank,
        .a_compute_bank, .a_wen, .a_wbank, .a_wlane, .a_waddr, .a_wdata,
        .b_compute_bank, .b_wen, .b_wbank, .b_wlane, .b_waddr, .b_wdata,
        .scheduler_matrix_start, .scheduler_clear_acc, .scheduler_writeback_en,
        .use_psum_path, .result_retired, .psum_target_slot, .compute_n_tile_idx, .compute_valid_cols,
        .postprocess_ready, .pp_bias, .pp_multiplier, .pp_shift, .output_zero_point,
        .read_path_busy, .read_path_error, .param_busy, .param_load_error, .param_slot_error,
        .operand64_arid, .operand64_araddr, .operand64_arlen, .operand64_arsize,
`ifdef NPU_FLEXCROSS
        .operand64_rows, .operand64_stride,
`endif
        .operand64_arburst, .operand64_arvalid, .operand64_arready,
        .operand64_rid, .operand64_rdata, .operand64_rresp, .operand64_rlast,
        .operand64_rvalid, .operand64_rready,
        .m_axi_arid, .m_axi_araddr, .m_axi_arlen, .m_axi_arsize, .m_axi_arburst,
        .m_axi_arvalid, .m_axi_arready, .m_axi_rid, .m_axi_rdata, .m_axi_rresp,
        .m_axi_rlast, .m_axi_rvalid, .m_axi_rready
    );

    // 2. Compute one local K tile. In PSUM mode, the result path performs
    // the accumulation and writes C. Otherwise the core writes slot zero.
    gemm_tile_compute #(
        .ROWS(ROWS), .COLS(COLS), .DATA_WIDTH(DATA_WIDTH), .ACC_WIDTH(ACC_WIDTH),
        .A_BUFFER_COUNT(A_BUFFER_COUNT), .B_BUFFER_COUNT(B_BUFFER_COUNT),
        .DEPTH(K_TILE_SIZE), .PSUM_SLOTS(PSUM_SLOT_COUNT), .ADDR_WIDTH(CORE_ADDR_WIDTH),
        .MEM_WORD_WIDTH(OPERAND_WORD_WIDTH)
    ) u_gemm_tile_compute (
        .clk, .reset, .start(scheduler_matrix_start), .tile_k_size(scheduler_compute_k_size),
        .clear_acc(use_psum_path || scheduler_clear_acc),
        .writeback_en(!use_psum_path && scheduler_writeback_en),
        .busy(core_busy), .done(core_done), .c_base_addr('0),
        .a_wen, .a_wlane, .a_waddr, .a_wdata, .a_wbank, .a_rbank(a_compute_bank),
        .b_wen, .b_wlane, .b_waddr, .b_wdata, .b_wbank, .b_rbank(b_compute_bank),
        .psum_ren(psum_rd_en), .psum_raddr(psum_rd_addr), .psum_rdata(psum_rd_data),
        .psum_wr_en, .psum_wr_addr, .psum_wr_data,
        .c_ren(result_ren), .c_raddr(result_raddr), .c_rdata(c_rdata_raw), .acc_out
    );

    // 3. Accumulate, postprocess and consume final rows. Tile retirement
    // releases the scheduler and the matching parameter slot together.
    gemm_result_path #(
        .ADDR_WIDTH(ADDR_WIDTH), .ID_WIDTH(ID_WIDTH), .TILE_COUNT_WIDTH(TILE_COUNT_WIDTH),
        .ROWS(ROWS), .COLS(COLS), .ACC_WIDTH(ACC_WIDTH), .MEM_WORD_WIDTH(MEM_WORD_WIDTH),
        .PSUM_SLOT_COUNT(PSUM_SLOT_COUNT), .POOL_LINE_WORDS(POOL_LINE_WORDS),
        .POOL_OUTPUT_FIFO_DEPTH(POOL_OUTPUT_FIFO_DEPTH)
    ) u_result_path (
`ifdef NPU_FLEXCROSS
        .fc_fuse_valid, .fc_fuse_data, .fc_fuse_ready, .fc_pool_valid, .fc_pool_data, .fc_pool_ready,
`endif
        .clk, .reset, .cmd_accept, .scheduler_start,
        .use_psum_path, .scheduler_clear_acc, .scheduler_writeback_en,
        .core_done, .acc_out, .psum_target_slot,
        .result_ren, .result_raddr, .c_rdata_raw,
        .psum_rd_en, .psum_rd_addr, .psum_rd_data, .psum_wr_en, .psum_wr_addr, .psum_wr_data,
        .compute_m_tile_idx, .compute_n_tile_idx, .compute_valid_rows, .compute_valid_cols,
        .c_base_q, .c_tile_addr, .c_stride_q,
        .bias_en_q, .requant_en_q, .relu_en_q, .postprocess_ready,
        .pp_bias, .pp_multiplier, .pp_shift, .output_zero_point,
        .fuse_maxpool_q, .fc_pool_q, .pool_input_h, .pool_input_w,
        .fc_pool_c, .logical_n_q, .pool_config_q,
        .matrix_done_effective, .result_retired, .writeback_drained, .result_busy, .result_error,
`ifdef NPU_PERF_ENABLE
`ifndef SYNTHESIS
        .perf_write_busy, .perf_snapshot_wait, .perf_buffer_full,
        .perf_snapshot_copy, .perf_snapshot_done, .perf_dma_accept,
`endif
`endif
`ifdef NPU_IDMA
        .wr, .ack
`else
        .m_axi_awid, .m_axi_awaddr, .m_axi_awlen, .m_axi_awsize, .m_axi_awburst,
        .m_axi_awvalid, .m_axi_awready, .m_axi_wdata, .m_axi_wstrb,
        .m_axi_wlast, .m_axi_wvalid, .m_axi_wready,
        .m_axi_bid, .m_axi_bresp, .m_axi_bvalid, .m_axi_bready
`endif
    );

`ifdef NPU_PERF_ENABLE
`ifndef SYNTHESIS
    gemm_perf_monitor u_gemm_perf_monitor (
        .clk, .reset, .cmd_accept,
        .running(exec_state == EX_RUN), .completed(done && !error),
        .core_busy, .core_done, .matrix_start(scheduler_matrix_start),
        .scheduler_busy, .read_path_busy, .write_busy(perf_write_busy),
        .a_load_req(scheduler_a_load_req), .a_load_accept(scheduler_a_load_accept),
        .a_load_done(scheduler_a_load_done),
        .a_bank_wait(scheduler_a_compute_req && !scheduler_a_compute_grant),
        .b_load_req(scheduler_b_load_req), .b_load_accept(scheduler_b_load_accept),
        .b_load_done(scheduler_b_load_done),
        .b_bank_wait(scheduler_b_compute_req && !scheduler_b_compute_grant),
        .snapshot_wait(perf_snapshot_wait), .buffer_full(perf_buffer_full),
        .snapshot_copy(perf_snapshot_copy), .snapshot_done(perf_snapshot_done),
        .dma_accept(perf_dma_accept)
    );
`endif
`endif
endmodule
