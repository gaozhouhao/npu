`ifdef NPU_FLEXCROSS
// Batch-one INT8 classifier on the Matrix endpoint. Keep x in a 2 KiB
// local store and consume B[channel][k] in its existing contiguous order.
// One group has up to eight output channels, each with a 12-byte record.
module flexcross_gemv (
    input  logic clk, reset, cmd_valid,
    output logic cmd_ready, busy, done, error,
    input  npu_command_pkg::descriptor_t cmd,
    output npu_idma_pkg::rd_cmd_t rd,
    input  npu_idma_pkg::rd_ret_t rd_ack,
    output npu_idma_pkg::wr_cmd_t wr,
    input  npu_idma_pkg::wr_ret_t wr_ack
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
    logic [11:0] k_q, beat_q;
    logic relu_q, rsp_seen_q;
    logic signed [7:0] output_zp_q;
    logic [767:0] records_q;
    wire [3:0] channels = remaining_q >= 8 ? 4'd8 : remaining_q[3:0];
    wire [31:0] param_bytes = 12 * 32'(channels);
    wire [31:0] weight_bytes = 32'(channels) * 32'(k_q);

    assign cmd_ready = state_q == IDLE;
    assign done = state_q == DONE;
    assign busy = !cmd_ready && !done;
    always_comb begin
        rd.req_valid = state_q == REQUEST;
        rd.tready = state_q == RECEIVE || state_q == DISCARD;
        case (kind_q)
            HEADER:  begin rd.req_addr = param_q; rd.req_bytes = 16; end
            VECTOR:  begin rd.req_addr = a_q;     rd.req_bytes = 32'(k_q); end
            PARAMS:  begin rd.req_addr = param_q; rd.req_bytes = param_bytes; end
            default: begin rd.req_addr = b_q;     rd.req_bytes = weight_bytes; end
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
    wire expected_last = 32'(beat_q) == (rd.req_bytes - 1) >> 3;
    wire [63:0] data = rd_ack.tdata;
    // Input zero-point compensation is folded into the FC bias, just as
    // for GEMM. Validate both sign-extended header zero points regardless.
    wire bad_header = kind_q == HEADER && (beat_q == 0 ?
        (data[31] || data[63:32] > 62) :
        (data[31:8] != {24{data[7]}} || data[63:40] != {24{data[39]}}));
    wire bad_read = (rd_ack.tlast != expected_last) || rd_ack.error || bad_header;

    // The synchronous SRAM and the weight register advance on the same
    // handshake. Carry last-of-channel independently of packet tlast.
    logic [7:0] x_index_q;
    logic [63:0] x_data, w_data_q;
    wire vector_write = take && !bad_read && kind_q == VECTOR;
    wire weight_fire = take && !bad_read && kind_q == WEIGHTS;
    wire end_channel = {1'b0,x_index_q} + 9'd1 == k_q[11:3];
    sync_sram #(.DATA_WIDTH(64), .DEPTH(256)) u_vector (
        .clk, .ren(weight_fire), .raddr(x_index_q), .rdata(x_data),
        .wen(vector_write), .waddr(beat_q[7:0]), .wdata(data)
    );

    logic [3:0] valid_q, last_q;
    logic signed [15:0] product_q [8];
    logic signed [16:0] pair_q [4];
    logic signed [17:0] quad_q [2];
    logic signed [31:0] accumulator_q, sum_q;
    logic result_valid_q;
    wire signed [31:0] dot = 32'(quad_q[0]) + 32'(quad_q[1]);
    always_ff @(posedge clk) begin
        if (reset || !((state_q == RECEIVE && kind_q == WEIGHTS) || state_q == FLUSH)) begin
            valid_q <= 0;
            last_q <= 0;
            result_valid_q <= 0;
            accumulator_q <= 0;
            x_index_q <= 0;
        end else begin
            valid_q <= {valid_q[2:0], weight_fire};
            last_q <= {last_q[2:0], weight_fire && end_channel};
            if (weight_fire) begin
                w_data_q <= data;
                x_index_q <= end_channel ? '0 : x_index_q + 1'b1;
            end
            if (valid_q[0])
                for (int i=0; i<8; i++)
                    product_q[i] <= $signed(x_data[i*8+:8]) * $signed(w_data_q[i*8+:8]);
            if (valid_q[1])
                for (int i=0; i<4; i++)
                    pair_q[i] <= 17'(product_q[i*2]) + 17'(product_q[i*2+1]);
            if (valid_q[2])
                for (int i=0; i<2; i++)
                    quad_q[i] <= 18'(pair_q[i*2]) + 18'(pair_q[i*2+1]);
            result_valid_q <= last_q[3];
            if (valid_q[3]) begin
                if (last_q[3]) begin
                    sum_q <= accumulator_q + dot;
                    accumulator_q <= 0;
                end else accumulator_q <= accumulator_q + dot;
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
            beat_q <= 0;
        end else begin
            if (response) begin
                rsp_seen_q <= 1;
                if (wr_ack.rsp_error) error <= 1;
            end
            if (result_valid_q && (state_q == RECEIVE || state_q == FLUSH)) begin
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
                REQUEST: if (rd_ack.req_ready) begin
                    beat_q <= 0;
                    if (kind_q == WEIGHTS) begin
                        packed_q <= 0;
                        channel_q <= 0;
                    end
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
                                PARAMS: kind_q <= WEIGHTS;
                                WEIGHTS: state_q <= FLUSH;
                            endcase
                        end
                    end
                end
                DISCARD: if (rd_ack.tvalid && rd_ack.tlast) state_q <= DONE;
                FLUSH: if (result_valid_q && {1'b0,channel_q} + 4'd1 == channels) begin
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
                          b_q <= b_q + 64'(weight_bytes);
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
`endif
