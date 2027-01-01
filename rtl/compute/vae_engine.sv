// P3 vector arithmetic engine. The two input banks and two output banks
// are independent. Bank ownership changes only at a complete logical block,
// never on a speculative read or before a write response.
module vae_engine (
    input logic clk, reset, cmd_valid,
    input npu_command_pkg::descriptor_t cmd,
    output logic cmd_ready, busy, done, error,
    output npu_idma_pkg::rd_cmd_t rd,
    input vae_pkg::rd_ret_t rd_ret,
    output vae_pkg::wr_cmd_t wr,
    input npu_idma_pkg::wr_ret_t wr_ret
);
    import vae_pkg::*;
    typedef enum logic [3:0] {
        IDLE, PARAM_REQ, PARAM_DATA, RESERVE, A_REQ, A_DATA, B_REQ, B_DATA, DRAIN, FINISH
    } read_state_t;
    typedef enum logic [1:0] {W_IDLE,W_REQ,W_DATA,W_RESP} write_state_t;
    read_state_t state_q;
    write_state_t write_q;
    logic [4:0] op_q;
    logic relu_q;
    logic [191:0] params_q;
    logic [63:0] a_q, b_q, c_q, param_q;
    logic [31:0] remaining_q;
    logic [1:0] rd_idx, wr_idx;
    logic fill, issue, drain;
    logic [1:0] loaded, computed, final_block;
    logic [7:0] elements [2], out_bytes [2];
    logic [63:0] dst [2], out_addr [2];
    logic [255:0] a_buf [2][4], b_buf [2][4], c_buf [2][4];
    logic [2:0] group_idx;
    logic rsp_seen;

    // 128 bytes per operand. Mixed formats use the wider side for sizing.
    wire hin = half_in(op_q), hout = half_out(op_q);
    wire [31:0] limit = hin || hout ? 64 : 128;
    wire [31:0] chunk = remaining_q > limit ? limit : remaining_q;
    wire [31:0] nread = chunk << hin, nwrite = chunk << hout;
    wire [4:0] requested = cmd.flags[5:1];
    wire [63:0] src_size = 64'(cmd.m) << half_in(requested);
    wire [63:0] dst_size = reduction(requested) ? 64'd8 : 64'(cmd.m) << half_out(requested);
    wire invalid = !encoding_ok(cmd.flags,cmd.b_base,cmd.param_base) ||
        !length_ok(requested,cmd.m) || cmd.a_base[1:0] != 0 ||
        cmd.b_base[1:0] != 0 || cmd.c_base[1:0] != 0 || cmd.param_base[1:0] != 0 ||
        ~cmd.a_base < src_size-1 || ~cmd.c_base < dst_size-1 ||
        (binary_op(requested) && ~cmd.b_base < src_size-1) ||
        (broadcast(requested) && ~cmd.b_base < 7) ||
        (has_params(requested) && ~cmd.param_base < 23);
    assign cmd_ready = state_q == IDLE;
    assign done = state_q == FINISH;
    assign busy = !cmd_ready && !done;

    // A scalar B occupies one eight-byte slot and is fetched once per command.
    wire scalar = broadcast(op_q);
    assign rd.req_valid = state_q == PARAM_REQ || state_q == A_REQ || state_q == B_REQ;
    assign rd.req_addr = state_q == PARAM_REQ ? param_q : state_q == B_REQ ? b_q : a_q;
    assign rd.req_bytes = state_q == PARAM_REQ ? (scalar ? 8 : 24) : nread;
    assign rd.tready = state_q == PARAM_DATA || state_q == A_DATA || state_q == B_DATA;
    wire rd_fire = rd.tready && rd_ret.tvalid;
    wire rd_last = state_q == PARAM_DATA || rd_idx == 2'((nread-1) >> 5);
    wire bad_params = op_q == CLAMP ?
        $signed(rd_ret.tdata[7:0]) > $signed(rd_ret.tdata[39:32]) :
        rd_ret.tdata[127] || rd_ret.tdata[159] || rd_ret.tdata[191:160] > 62;
    wire read_fault = rd_fire && (rd_ret.tlast != rd_last ||
        (rd_ret.tlast && rd_ret.error) || (state_q == PARAM_DATA && !scalar && bad_params));
    wire rsp_fire = wr.rsp_ready && wr_ret.rsp_valid;
    wire fault = error || read_fault || (rsp_fire && wr_ret.rsp_error);
    wire block_read = rd_fire && rd_last && !fault &&
        (state_q == B_DATA || (state_q == A_DATA && !binary_op(op_q)));

    // Each slice takes one 32-bit word from A and B. Widen and narrow
    // instructions use two elements per slice, packed without holes.
    wire active = loaded[issue] && !computed[issue] && !fault;
    wire special = special_op(op_q);
    wire reduce = reduction(op_q);
    wire execute = active && !special && !reduce;
    wire [7:0] step = hin || hout ? 8 : 16;
    wire last_group = (8'(group_idx)+1) * step >= elements[issue];
    wire [255:0] a_beat = a_buf[issue][hout && !hin ? {1'b0,group_idx[2]} : group_idx[2:1]];
    wire [255:0] b_beat = b_buf[issue][group_idx[2:1]];
    wire [127:0] x = a_beat[128*group_idx[0]+:128];
    wire [127:0] z = b_beat[128*group_idx[0]+:128];
    wire [63:0] narrow_in = a_beat[64*group_idx[1:0]+:64];
    wire [127:0] y;
    wire [63:0] narrow_out;
    // Reduction uses the low FP16 lane of slice 0, including its aligner,
    // adder and rounding path. Track the unrounded sum across input banks.
    // Inf/NaN flags cannot share this register: cancellation is still legal.
    logic [56:0] sum_q;
    logic [15:0] extremum;
    logic [2:0] exceptions;
    logic [5:0] index_q;
    wire fold = active && reduce;
    wire end_block = fold && 8'(index_q)+8'd1 == elements[issue];
    wire [15:0] item = a_buf[issue][index_q[5:4]][16*index_q[3:0]+:16];
    wire nonfinite = &item[14:10];
    wire [2:0] status = exceptions | {nonfinite && |item[9:0],
        item == 16'h7c00, item == 16'hfc00};
    wire [15:0] operand = (op_q == HRSUM && nonfinite) ? 16'd0 : item;
    wire [15:0] folded = (op_q != HRSUM || !(|status)) ? y[15:0] :
        status[2] || &status[1:0] ? 16'h7e00 : {status[0],15'h7c00};
    wire [56:0] sums [4];
    wire [4:0] slice_op = op_q == HSUB_SCALAR ? HSUB : op_q == HMUL_SCALAR ? HMUL :
                          op_q == HADD_SCALAR ? HADD : op_q;
    for (genvar i=0; i<4; i++) begin : slices
        wire [31:0] vec_a = hout && !hin ? {16'b0,narrow_in[16*i+:16]} : x[32*i+:32];
        wire [31:0] vec_b = scalar ? {2{params_q[15:0]}} :
                            binary_op(op_q) ? z[32*i+:32] : 32'b0;
        vae_slice #(.REDUCE(i==0)) arithmetic (
            .op(slice_op), .relu(relu_q), .params(params_q),
            .a(reduce ? (i==0 ? {16'd0,operand} : 32'd0) : vec_a),
            .b(reduce ? (i==0 ? {16'd0,extremum} : 32'd0) : vec_b),
            .partial(i==0 ? sum_q : 57'd0), .sum(sums[i]), .y(y[32*i+:32])
        );
        assign narrow_out[16*i+:16] = y[32*i+:16];
    end
    always_ff @(posedge clk) begin
        if (reset || (cmd_ready && cmd_valid)) begin
            index_q <= 0;
            sum_q <= 0;
            exceptions <= 0;
            extremum <= requested == HRMAX ? 16'hfc00 : 16'h7c00;
        end else if (fold) begin
            index_q <= end_block ? 0 : index_q + 1'b1;
            sum_q <= sums[0];
            exceptions <= status;
            extremum <= y[15:0];
        end
    end

    // P3 shares one special-function lane across the four slices. Keep the
    // issue bank until its final result retires. Other banks can fill/drain.
    localparam int SFU_STAGES = 5;
    logic [SFU_STAGES-1:0] sfu_valid;
    logic [6:0] sent;
    logic [5:0] retired;
    wire launch = active && special && 8'(sent) < elements[issue];
    wire retire = active && special && sfu_valid[SFU_STAGES-1];
    wire last_result = retire && 8'(retired)+8'd1 == elements[issue];
    wire [15:0] arg = launch ? a_buf[issue][sent[5:4]][16*sent[3:0]+:16] : 16'd0;
    wire [15:0] value;
`ifdef NPU_RECOVERY_SC
    import "DPI-C" pure function shortint unsigned sc_vae_special(
        input bit reciprocal, input shortint unsigned operand);
    logic [15:0] model_pipe [SFU_STAGES];
    always_ff @(posedge clk) begin
        model_pipe[0] <= sc_vae_special(op_q == HRECIP, arg);
        for (int i=1; i<SFU_STAGES; i++) model_pipe[i] <= model_pipe[i-1];
    end
    assign value = model_pipe[SFU_STAGES-1];
`else
    wire [15:0] exponential, reciprocal;
    queue5_exp exp_unit (.clk, .x(op_q == HEXP ? arg : 16'd0), .y(exponential));
    queue5_recip recip_unit (.clk, .x(op_q == HRECIP ? arg : 16'd0), .y(reciprocal));
    assign value = op_q == HRECIP ? reciprocal : exponential;
`endif
    always_ff @(posedge clk) begin
        if (reset || !active || !special || last_result) begin
            sfu_valid <= 0;
            sent <= 0;
            retired <= 0;
        end else begin
            sfu_valid <= {sfu_valid[SFU_STAGES-2:0], launch};
            if (launch) sent <= sent + 1'b1;
            if (retire) retired <= retired + 1'b1;
        end
    end

    // Mask invalid bytes only on the last beat. The drain owner is locked
    // until both the last handshake and the response have been observed.
    assign wr.req_valid = write_q == W_REQ;
    assign wr.req_addr = out_addr[drain];
    assign wr.req_bytes = 32'(out_bytes[drain]);
    assign wr.tvalid = write_q == W_DATA;
    assign wr.tdata = c_buf[drain][wr_idx];
    wire tail = wr_idx == 2'((out_bytes[drain]-8'd1) >> 5);
    assign wr.tlast = tail;
    assign wr.tkeep = tail ? 32'hffff_ffff >> (5'b0-out_bytes[drain][4:0]) : '1;
    assign wr.rsp_ready = (write_q == W_DATA || write_q == W_RESP) && !rsp_seen;
    wire released = (write_q == W_DATA && wr_ret.tready && wr.tlast && (rsp_seen || rsp_fire))
                 || (write_q == W_RESP && rsp_fire);

    always_ff @(posedge clk) begin
        if (reset || (cmd_ready && cmd_valid)) begin
            loaded <= 0;
            computed <= 0;
            fill <= 0;
            issue <= 0;
            drain <= 0;
            group_idx <= 0;
            wr_idx <= 0;
            rsp_seen <= 0;
            write_q <= W_IDLE;
        end else begin
            if (rd_fire && state_q == A_DATA) a_buf[fill][rd_idx] <= rd_ret.tdata;
            if (rd_fire && state_q == B_DATA) b_buf[fill][rd_idx] <= rd_ret.tdata;
            if (block_read) begin
                loaded[fill] <= 1;
                dst[fill] <= c_q;
                elements[fill] <= chunk[7:0];
                final_block[fill] <= remaining_q == chunk;
                fill <= !fill;
            end
            if (execute) begin
                if (hin && !hout)
                    c_buf[issue][{1'b0,group_idx[2]}][64*group_idx[1:0]+:64] <= narrow_out;
                else
                    c_buf[issue][group_idx[2:1]][128*group_idx[0]+:128] <= y;
                group_idx <= last_group ? 0 : group_idx + 1'b1;
            end
            if (retire)
                c_buf[issue][retired[5:4]][16*retired[3:0]+:16] <= value;
            // No intermediate stores, even for odd numbers of blocks. With
            // no earlier output in flight the writer always starts on bank 0.
            if (end_block) begin
                loaded[issue] <= 0;
                issue <= !issue;
                if (final_block[issue]) begin
                    c_buf[0][0] <= {192'd0,{4{folded}}};
                    out_addr[0] <= dst[issue];
                    out_bytes[0] <= 8;
                    computed[0] <= 1;
                end
            end else if ((execute && last_group) || last_result) begin
                loaded[issue] <= 0;
                computed[issue] <= 1;
                out_bytes[issue] <= elements[issue] << hout;
                out_addr[issue] <= dst[issue];
                issue <= !issue;
            end
            if (rsp_fire) rsp_seen <= 1;
            case (write_q)
                W_IDLE: if (computed[drain] && !fault) begin
                    wr_idx <= 0;
                    rsp_seen <= 0;
                    write_q <= W_REQ;
                end
                W_REQ: if (wr_ret.req_ready) write_q <= W_DATA;
                W_DATA: if (wr_ret.tready) begin
                    if (wr.tlast) write_q <= W_RESP;
                    else wr_idx <= wr_idx + 1'b1;
                end
                W_RESP: ;
            endcase
            if (released) begin
                computed[drain] <= 0;
                drain <= !drain;
                write_q <= W_IDLE;
            end
        end
    end

    always_ff @(posedge clk) begin
        if (reset) begin
            state_q <= IDLE;
            error <= 0;
            op_q <= 0;
            remaining_q <= 0;
            rd_idx <= 0;
        end else begin
            if (fault) error <= 1;
            if (rd_fire) rd_idx <= rd_ret.tlast ? 0 : rd_idx + 1'b1;
            // Never withdraw a pending request on fault. Finish the granted
            // stream, then retire after any outstanding write is acknowledged.
            if (rd_fire && fault) begin
                if (rd_ret.tlast) state_q <= DRAIN;
            end else case (state_q)
                IDLE: if (cmd_valid) begin
                    error <= invalid;
                    op_q <= requested;
                    relu_q <= cmd.flags[0];
                    a_q <= cmd.a_base;
                    b_q <= cmd.b_base;
                    c_q <= cmd.c_base;
                    param_q <= broadcast(requested) ? cmd.b_base : cmd.param_base;
                    params_q <= 0;
                    remaining_q <= cmd.m;
                    state_q <= invalid ? FINISH : (has_params(requested) || broadcast(requested)) ? PARAM_REQ : RESERVE;
                end
                PARAM_REQ: if (rd_ret.req_ready) state_q <= PARAM_DATA;
                PARAM_DATA: if (rd_fire) begin
                    params_q <= scalar ? {176'd0,rd_ret.tdata[15:0]} : rd_ret.tdata[191:0];
                    state_q <= RESERVE;
                end
                RESERVE: if (fault) state_q <= DRAIN;
                         else if (!loaded[fill]) state_q <= A_REQ;
                A_REQ: if (rd_ret.req_ready) state_q <= A_DATA;
                B_REQ: if (rd_ret.req_ready) state_q <= B_DATA;
                A_DATA, B_DATA: if (block_read) begin
                    a_q <= a_q + 64'(nread);
                    b_q <= b_q + 64'(nread);
                    if (!reduce) c_q <= c_q + 64'(nwrite);
                    remaining_q <= remaining_q - chunk;
                    state_q <= remaining_q == chunk ? DRAIN : RESERVE;
                end else if (rd_fire && rd_last) state_q <= B_REQ;
                DRAIN: if (write_q == W_IDLE && (error || (loaded == 0 && computed == 0)))
                    state_q <= FINISH;
                FINISH: state_q <= IDLE;
                default: state_q <= IDLE;
            endcase
        end
    end
endmodule
