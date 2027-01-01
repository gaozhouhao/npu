// P1 mode 1. A stays in slot 0, one complete weight channel occupies a
// B slot. gemv_eligible limits K to 2048 bytes, aligned to eight bytes.
// Only header and parameter records travel over the narrow read path.
module queue5_gemv (
    input  logic clk, reset, cmd_valid,
    output logic cmd_ready, busy, done, error,
    input  npu_command_pkg::descriptor_t cmd,
    output npu_idma_pkg::rd_cmd_t rd,
    input  npu_idma_pkg::rd_ret_t rd_ack,
    output npu_idma_pkg::wr_cmd_t wr,
    input  npu_idma_pkg::wr_ret_t wr_ack,
    input  logic [287:0] p1_beat,
    output logic dot_wide,
    output queue5_operand_pkg::request_t gemv_req,
    input  logic [127:0] gemv_a_data, gemv_b_data
);
    import npu_command_pkg::*;
    typedef enum logic [3:0] {
        IDLE, REQUEST, RECEIVE, DISCARD, FLUSH, W_REQ, W_DATA, W_RESP, NEXT, DONE
    } state_t;
    typedef enum logic [1:0] {HEADER, VECTOR, PARAMS, WEIGHTS} read_t;
    state_t state_q;
    read_t kind_q;
    logic [63:0] a_q, b_q, c_q, param_q, packed_q;
    logic [10:0] remaining_q;
    logic [11:0] k_q;
    logic [5:0] beat_q;
    logic [3:0] filled_q, consumed_q;
    logic [6:0] step_q;
    logic relu_q, rsp_seen_q;
    logic signed [7:0] output_zp_q;
    logic [767:0] records_q;
    wire [3:0] channels = remaining_q >= 8 ? 4'd8 : remaining_q[3:0];
    wire [31:0] param_bytes = 12 * 32'(channels);
    // Test credit before posting a request, never partway through a burst.
    // The last SRAM read frees its slot for a request on the next cycle.
    wire credit = (filled_q - consumed_q) < 2;

    assign cmd_ready = state_q == IDLE;
    assign done = state_q == DONE;
    assign busy = !cmd_ready && !done;
    always_comb begin
        rd.req_valid = state_q == REQUEST && (kind_q != WEIGHTS || credit);
        rd.tready = state_q == RECEIVE || state_q == DISCARD;
        case (kind_q)
            HEADER:  begin rd.req_addr = param_q; rd.req_bytes = 16; end
            VECTOR:  begin rd.req_addr = a_q;     rd.req_bytes = 32'(k_q); end
            PARAMS:  begin rd.req_addr = param_q; rd.req_bytes = param_bytes; end
            default: begin rd.req_addr = b_q;     rd.req_bytes = 32'(k_q); end
        endcase
    end
    assign wr.req_valid = state_q == W_REQ;
    assign wr.req_addr = c_q;
    assign wr.req_bytes = 32'(channels);
    assign wr.tvalid = state_q == W_DATA;
    assign wr.tdata = packed_q;
    assign wr.tkeep = 8'hff >> (4'd8 - channels);
    assign wr.tlast = 1'b1;
    assign wr.rsp_ready = (state_q == W_DATA || state_q == W_RESP) && !rsp_seen_q;
    wire response = wr.rsp_ready && wr_ack.rsp_valid;
    wire take = state_q == RECEIVE && rd_ack.tvalid;
    assign dot_wide = rd.tready && (kind_q == VECTOR || kind_q == WEIGHTS);
    wire expected_last = 32'(beat_q) == (rd.req_bytes - 1) >> (dot_wide ? 5 : 3);
    wire [31:0] expected_mask = (expected_last && k_q[4:0] != 0)
        ? (32'hffff_ffff >> (6'd32 - 6'(k_q[4:0]))) : 32'hffff_ffff;
    wire bad_mask = dot_wide && p1_beat[287:256] != expected_mask;
    wire [63:0] data = rd_ack.tdata;
    // Input zero-point compensation is folded into the FC bias, just as
    // for GEMM. Validate both sign-extended header zero points regardless.
    wire bad_header = kind_q == HEADER && (beat_q == 0 ?
        (data[31] || data[63:32] > 62) :
        (data[31:8] != {24{data[7]}} || data[63:40] != {24{data[39]}}));
    wire bad_read = (rd_ack.tlast != expected_last) || rd_ack.error || bad_header || bad_mask;


    wire compute = kind_q == WEIGHTS &&
        (state_q == REQUEST || state_q == RECEIVE || state_q == FLUSH);
    wire issue = compute && consumed_q < filled_q;
    wire last_step = {1'b0,step_q,4'b0} + 12'd16 >= k_q;
    always_comb begin
        gemv_req.active = busy;
        gemv_req.a_wen = take && !bad_read && kind_q == VECTOR;
        gemv_req.b_wen = take && !bad_read && kind_q == WEIGHTS;
        gemv_req.b_wbank = filled_q[0];
        gemv_req.waddr = {1'b0,beat_q};
        // Zero unused 64-bit words so that K = 8 mod 16 has no stale MACs.
        for (int i=0; i<4; i++)
            gemv_req.wdata[i*64+:64] = p1_beat[256+i*8] ? p1_beat[i*64+:64] : '0;
        gemv_req.ren = issue;
        gemv_req.b_rbank = consumed_q[0];
        gemv_req.step = {1'b0,step_q};
    end

    // Match SC DOT16 stage boundaries. SRAM -> 16 products -> four
    // registered reduction levels -> INT32 accumulation -> requantize.
    logic [6:0] valid_q, last_q;
    logic signed [15:0] product_q [16];
    logic signed [16:0] pair_q [8];
    logic signed [17:0] quad_q [4];
    logic signed [18:0] oct_q [2];
    logic signed [19:0] dot_q;
    logic signed [31:0] accumulator_q, sum_q;
    wire result_valid = compute && last_q[6];
    always_ff @(posedge clk) begin
        if (reset || !compute) begin
            valid_q <= 0;
            last_q <= 0;
            accumulator_q <= 0;
            step_q <= 0;
            consumed_q <= 0;
        end else begin
            valid_q <= {valid_q[5:0],issue};
            last_q <= {last_q[5:0],issue && last_step};
            if (issue) begin
                step_q <= last_step ? '0 : step_q + 1'b1;
                if (last_step) consumed_q <= consumed_q + 1'b1;
            end
            if (valid_q[0])
                for (int i=0; i<16; i++)
                    product_q[i] <= $signed(gemv_a_data[i*8+:8]) * $signed(gemv_b_data[i*8+:8]);
            if (valid_q[1])
                for (int i=0; i<8; i++)
                    pair_q[i] <= 17'(product_q[i*2]) + 17'(product_q[i*2+1]);
            if (valid_q[2])
                for (int i=0; i<4; i++)
                    quad_q[i] <= 18'(pair_q[i*2]) + 18'(pair_q[i*2+1]);
            if (valid_q[3])
                for (int i=0; i<2; i++)
                    oct_q[i] <= 19'(quad_q[i*2]) + 19'(quad_q[i*2+1]);
            if (valid_q[4]) dot_q <= 20'(oct_q[0]) + 20'(oct_q[1]);
            if (valid_q[5]) begin
                if (last_q[5]) begin
                    sum_q <= accumulator_q + 32'(dot_q);
                    accumulator_q <= 0;
                end else accumulator_q <= accumulator_q + 32'(dot_q);
            end
        end
    end

    // One postprocessor suffices even at K=8. No repeated zero-point
    // subtraction, intermediate saturation or rounding between beats.
    logic [2:0] channel_q;
    wire [95:0] record = records_q[channel_q*96+:96];
    wire bad_record = record[63] || record[95:64] > 62;
    logic signed [31:0] sum_in [1], bias [1], unused_int32 [1];
    logic [31:0] multiplier [1];
    logic [5:0] shift [1];
    logic signed [7:0] quantized [1];
    assign sum_in[0] = sum_q;
    assign bias[0] = record[31:0];
    assign multiplier[0] = record[63:32];
    assign shift[0] = record[69:64];
    gemm_postprocess #(.LANES(1)) u_post (
        .bias_en(1'b1), .requant_en(1'b1), .relu_en(relu_q),
        .data_in(sum_in), .bias, .multiplier, .shift, .output_zero_point(output_zp_q),
        .data_out_int32(unused_int32), .data_out_int8(quantized)
    );

    always_ff @(posedge clk) begin
        if (reset) begin
            state_q <= IDLE;
            kind_q <= HEADER;
            error <= 0;
            rsp_seen_q <= 0;
            channel_q <= 0;
            filled_q <= 0;
            beat_q <= 0;
        end else begin
            if (response) begin
                rsp_seen_q <= 1;
                if (wr_ack.rsp_error) error <= 1;
            end
            if (result_valid) begin
                packed_q[channel_q*8+:8] <= quantized[0];
                channel_q <= channel_q + 1'b1;
                if (bad_record) error <= 1;
            end
            case (state_q)
                IDLE: if (cmd_valid) begin
                    a_q <= cmd.a_base;
                    b_q <= cmd.b_base;
                    c_q <= cmd.c_base;
                    param_q <= cmd.param_base;
                    k_q <= cmd.k[11:0];
                    remaining_q <= cmd.n[10:0];
                    relu_q <= cmd.flags[RELU];
                    kind_q <= HEADER;
                    error <= 0;
                    state_q <= REQUEST;
                end
                REQUEST: if (rd.req_valid && rd_ack.req_ready) begin
                    beat_q <= 0;
                    state_q <= RECEIVE;
                end
                RECEIVE: if (take) begin
                    beat_q <= beat_q + 1'b1;
                    if (bad_read) begin
                        error <= 1;
                        state_q <= rd_ack.tlast ? DONE : DISCARD;
                    end else begin
                        if (kind_q == PARAMS)
                            records_q[beat_q[3:0]*64+:64] <= data;
                        if (rd_ack.tlast) begin
                            state_q <= REQUEST;
                            case (kind_q)
                                HEADER: begin
                                    output_zp_q <= data[39:32];
                                    param_q <= param_q + 16;
                                    kind_q <= VECTOR;
                                end
                                VECTOR: kind_q <= PARAMS;
                                PARAMS: begin
                                    kind_q <= WEIGHTS;
                                    packed_q <= 0;
                                    channel_q <= 0;
                                    filled_q <= 0;
                                end
                                WEIGHTS: begin
                                    b_q <= b_q + 64'(k_q);
                                    filled_q <= filled_q + 1'b1;
                                    if (filled_q + 4'd1 == channels) state_q <= FLUSH;
                                end
                            endcase
                        end
                    end
                end
                DISCARD: if (rd_ack.tvalid && rd_ack.tlast) state_q <= DONE;
                FLUSH: if (result_valid && {1'b0,channel_q} + 4'd1 == channels) begin
                    rsp_seen_q <= 0;
                    state_q <= (error || bad_record) ? DONE : W_REQ;
                end
                W_REQ: if (wr_ack.req_ready) state_q <= W_DATA;
                W_DATA: if (wr_ack.tready) state_q <= (response || rsp_seen_q) ? NEXT : W_RESP;
                W_RESP: if (response) state_q <= NEXT;
                NEXT: if (error || remaining_q <= 8) state_q <= DONE;
                      else begin
                          remaining_q <= remaining_q - 11'd8;
                          param_q <= param_q + 96;
                          c_q <= c_q + 8;
                          kind_q <= PARAMS;
                          state_q <= REQUEST;
                      end
                DONE: state_q <= IDLE;
                default: state_q <= IDLE;
            endcase
        end
    end
`ifndef SYNTHESIS
    always @(posedge clk) if (!reset && cmd_valid && cmd_ready)
        assert (gemv_eligible(cmd));
`endif
endmodule
