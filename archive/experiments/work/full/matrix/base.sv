// Reconstructed dense MATRIX path for QUEUE 5. Uses the scheduled SRAM
// grants even when loading the next operand during the current tile.
module queue5_matrix (
    input logic clk, reset, start,
    input npu_command_pkg::descriptor_t cmd,
    input logic [95:0] plan,
    output logic done, error,
    output npu_idma_pkg::rd_cmd_t rd,
    input npu_idma_pkg::wide_read_t resp,
    output npu_idma_pkg::wide_write_t wr,
    input npu_idma_pkg::wr_ret_t ack
);
    wire fp16 = cmd.flags[8];
    wire quant = cmd.flags[1];
    wire [15:0] lm, ln, lk, cm, cn;
    wire [8:0] load_bytes, compute_bytes;
    wire [1:0] request, grant, bank, loaded, claim, taken, owner, finished, release_slot;
    wire launch, first_k, final_k, tile_done, summed, stored;
    logic pending_params;
    wire bad_params = pending_params && resp.tvalid &&
        (resp.error || resp.tdata[31] || resp.tdata[63:32]>62);
    logic param_error, complete;
    assign done = complete || param_error;
    wire schedule = start && !quant || pending_params && resp.tvalid && !bad_params;
    always_ff @(posedge clk) param_error <= !reset && bad_params;
    queue5_scheduler #(.ENABLE_MULTI_K_A_REUSE(1)) scheduler (
        .clk, .reset, .start(schedule), .loop_plan(plan),
        .enable_multi_k_a_reuse(cmd.flags[5]), .enable_b_stationary(cmd.flags[6]),
        .enable_pool_channel_tiling(1'b0), .m_tile_count(plan[15:0]),
        .n_tile_count(plan[31:16]), .k_tile_count(plan[47:32]),
        .last_k_size({1'b0,plan[71:64]}+9'd1),
        .a_load_req(request[0]), .b_load_req(request[1]),
        .a_load_accept(grant[0]), .b_load_accept(grant[1]),
        .a_load_done(loaded[0]), .b_load_done(loaded[1]),
        .load_m_tile_idx(lm), .load_n_tile_idx(ln), .load_k_tile_idx(lk),
        .load_k_size(load_bytes), .a_compute_req(claim[0]), .b_compute_req(claim[1]),
        .a_compute_grant(taken[0]), .b_compute_grant(taken[1]),
        .a_compute_done(finished[0]), .b_compute_done(finished[1]),
        .a_release_bank(release_slot[0]), .b_release_bank(release_slot[1]),
        .matrix_start(launch), .operand_done(tile_done), .matrix_done(summed),
        .writeback_done(stored), .clear_acc(first_k), .writeback_en(final_k),
        .compute_k_size(compute_bytes), .compute_m_tile_idx(cm), .compute_n_tile_idx(cn),
        .busy(), .done(complete)
    );

    typedef enum logic [2:0] {IDLE, ASK, FILL, PAD, PARAM} read_t;
    read_t reader;
    logic weight;
    logic [1:0] lane;
    logic [2:0] beat;
    logic [8:0] amount;
    logic [63:0] address;
    logic [31:0] stride;
    logic [2:0] lanes;
    logic [63:0] params;
    wire receive = reader==FILL && resp.tvalid;
    wire last = reader==PAD || receive && resp.tlast;
    wire filled = last && &lane;
    assign loaded = {filled && weight, filled && !weight};
    for (genvar i=0; i<2; i++) begin : banks
        queue5_bank_controller #(.BUFFER_COUNT(2)) control (
            .clk, .reset, .planned(1'b1),
            .load_req(reader==IDLE && request[i] && (i==0 || !grant[0])),
            .load_grant(grant[i]), .load_bank(bank[i]), .load_done(loaded[i]),
            .compute_req(claim[i]), .compute_grant(taken[i]), .compute_bank(owner[i]),
            .compute_done(finished[i]), .release_bank(release_slot[i])
        );
    end
    assign rd = '{req_valid:reader==ASK || reader==PARAM, req_addr:address,
        req_bytes:reader==PARAM ? 32'd8 : (32'(amount)+7)&~32'd7,
        tready:reader==FILL};
    wire [31:0] row = 32'(grant[1] ? ln : lm)*4;
    wire [31:0] pitch = grant[1] ? cmd.b_stride : cmd.a_stride;
    wire [31:0] left = (grant[1] ? cmd.n : cmd.m)-row;
    always_ff @(posedge clk) begin
        if (reset || start) begin
            error <= 0;
            pending_params <= start && quant;
            reader <= start && quant ? PARAM : IDLE;
            address <= cmd.param_base;
        end else begin
            if (receive && resp.error || ack.rsp_valid && ack.rsp_error) error <= 1;
            case (reader)
                IDLE: if (|grant) begin
                    address <= (grant[1] ? cmd.b_base : cmd.a_base)+64'(row)*pitch+64'(lk)*256;
                    weight <= grant[1];
                    amount <= load_bytes;
                    stride <= pitch;
                    lanes <= left>=4 ? 4 : left[2:0];
                    lane <= 0;
                    beat <= 0;
                    reader <= ASK;
                end
                ASK, PARAM: if (resp.req_ready) reader <= FILL;
                FILL, PAD: if (pending_params && receive) begin
                    params <= resp.tdata[63:0];
                    if (resp.tdata[31] || resp.tdata[63:32]>62) error <= 1;
                    pending_params <= 0;
                    reader <= IDLE;
                end else if (last) begin
                    address <= address+64'(stride);
                    lane <= lane+1'b1;
                    beat <= 0;
                    reader <= filled ? IDLE : 3'(lane)+1'b1<lanes ? ASK : PAD;
                end else if (receive) beat <= beat+1'b1;
                default: reader <= IDLE;
            endcase
        end
    end

    // Invalid rows/columns are never written to DDR. Mask K tails inside
    // the tile, before mesh skew, including the last single FP16 lane.
    wire put = receive && !pending_params;
    wire [127:0] tile_row;
    logic [1:0] capture;
    logic [1:0] row_q;
    logic capturing, add;
    gemm_tile_compute #(.MEM_WORD_WIDTH(256), .A_BUFFER_COUNT(2), .B_BUFFER_COUNT(2)) tile (
        .clk, .reset, .fp16, .gemv_req('0), .gemv_a_data(), .gemv_b_data(),
        .start(launch), .tile_k_size(compute_bytes), .clear_acc(1'b1),
        .writeback_en(1'b1), .busy(), .done(tile_done), .c_base_addr('0),
        .a_wen(put && !weight), .a_wlane(lane), .a_waddr(beat), .a_wdata(resp.tdata),
        .a_wbank(bank[0]), .a_rbank(owner[0]),
        .b_wen(put && weight), .b_wlane(lane), .b_waddr(beat), .b_wdata(resp.tdata),
        .b_wbank(bank[1]), .b_rbank(owner[1]),
        .psum_ren(1'b0), .psum_raddr('0), .psum_rdata(), .psum_wr_en(1'b0),
        .psum_wr_addr('0), .psum_wr_data('0), .c_ren(capturing),
        .c_raddr({2'b0,capture}), .c_rdata(tile_row), .acc_out()
    );

    // Row-wise folding of K blocks. Each group contains up to four live
    // outputs. Use the same slot for the same inner coordinate at every K.
    wire [1:0] slot = plan[73:72]==2 ? cm[1:0] : cn[1:0];
    logic [127:0] sums [4][4];
    wire [127:0] prior = sums[slot][row_q];
    wire [127:0] next_sum;
    logic [1:0] out_row;
    wire [127:0] result = sums[slot][out_row];
    wire signed [31:0] x [4], zero [4];
    wire signed [7:0] q [4];
    wire [31:0] multiplier [4];
    wire [5:0] shift [4];
    wire [31:0] quantized;
`ifdef NPU_RECOVERY_SC
    import "DPI-C" function int unsigned sc_fp32_add(input int unsigned x,y);
`endif
    for (genvar c=0; c<4; c++) begin : lane_sum
        wire [31:0] a=prior[c*32+:32], b=tile_row[c*32+:32], fp;
`ifdef NPU_RECOVERY_SC
        assign fp = sc_fp32_add(a,b);
`else
        queue5_fp_add plus_fp (.x(a), .y(b), .bits(fp));
`endif
        assign next_sum[c*32+:32] = first_k ? b : fp16 ? fp : a+b;
        assign x[c] = result[c*32+:32];
        assign zero[c] = 0;
        assign multiplier[c] = params[31:0];
        assign shift[c] = params[37:32];
        assign quantized[c*8+:8] = q[c];
    end
    gemm_postprocess post (.bias_en(1'b0), .requant_en(quant), .relu_en(cmd.flags[2]),
        .data_in(x), .bias(zero), .multiplier, .shift, .output_zero_point(8'sd0),
        .data_out_int32(), .data_out_int8(q));
    assign summed = add && &row_q;
    always_ff @(posedge clk) begin
        if (reset) begin
            add <= 0;
            capturing <= 0;
        end else begin
            add <= capturing;
            if (tile_done) begin
                capturing <= 1;
                capture <= 0;
            end else if (capturing) begin
                capture <= capture+1'b1;
                row_q <= capture;
                if (&capture) capturing <= 0;
            end
            if (add) sums[slot][row_q] <= next_sum;
        end
    end

    typedef enum logic [1:0] {WAITING, RESERVE, SEND, RESPONSE} write_t;
    write_t writer;
    wire [31:0] cols = cmd.n-32'(cn)*4;
    wire [31:0] bytes = (cols>4 ? 4 : cols)*(quant ? 1 : 4);
    wire [31:0] y = 32'(cm)*4+32'(out_row);
    wire [63:0] dest = cmd.c_base+64'(y)*cmd.c_stride+64'(cn)*(quant ? 4 : 16);
    wire final_row = &out_row || y+1==cmd.m;
    assign stored = writer==RESPONSE && ack.rsp_valid && final_row;
    assign wr = '{req_valid:writer==RESERVE, req_addr:dest, req_bytes:bytes,
        tvalid:writer==SEND, tdata:quant ? 256'(quantized) : 256'(result),
        tkeep:32'hffff_ffff >> (32-bytes), tlast:1'b1, rsp_ready:writer==RESPONSE};
    always_ff @(posedge clk)
        if (reset) writer <= WAITING;
        else case (writer)
            WAITING: if (summed && final_k) begin
                out_row <= 0;
                writer <= RESERVE;
            end
            RESERVE: if (ack.req_ready) writer <= SEND;
            SEND: if (ack.tready) writer <= RESPONSE;
            RESPONSE: if (ack.rsp_valid) begin
                out_row <= out_row+1'b1;
                writer <= final_row ? WAITING : RESERVE;
            end
        endcase
endmodule
