// Dense and HWC convolution MATRIX path for QUEUE 5. Uses the scheduled SRAM
// grants even when loading the next operand during the current tile.
module queue5_matrix (
    input logic clk, reset, start,
    input npu_command_pkg::descriptor_t cmd,
    input logic [95:0] plan,
    input queue5_operand_pkg::request_t gemv_req,
    output logic [127:0] gemv_a_data, gemv_b_data,
    output logic done, error,
    output npu_idma_pkg::rd_cmd_t rd,
    input npu_idma_pkg::wide_read_t resp,
    output npu_idma_pkg::wide_write_t wr,
    input npu_idma_pkg::wr_ret_t ack
);
    import npu_command_pkg::*;
    wire bias_en = cmd.flags[BIAS], per_channel = cmd.flags[PER_CHANNEL];
    wire conv = cmd.opcode==OP_CONV;
    wire fp16 = cmd.flags[8];
    wire quant = cmd.flags[1];
    wire [15:0] lm, ln, lk, cm, cn;
    wire [8:0] load_bytes, compute_bytes;
    wire [1:0] request, grant, bank, loaded, claim, taken, owner, finished, release_slot;
    wire launch, first_k, final_k, tile_done, summed, stored;
    wire header_fire;
    wire bad_params = header_fire &&
        (resp.error || resp.tdata[31] || resp.tdata[63:32]>62 ||
         (per_channel && (resp.tdata[95:64]!=32'($signed(resp.tdata[71:64])) ||
                          resp.tdata[127:96]!=32'($signed(resp.tdata[103:96])))));
    logic param_error, complete;
    assign done = complete || param_error;
    wire schedule = start && !quant || header_fire && !bad_params;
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

    // One iDMA reader arbitrates scalar setup, channel records and bank
    // fills. A retained B tile also retains its last four channel records.
    typedef enum logic [3:0] {IDLE, HEADER, CONFIG, RECORD, COEFF, ASK, FILL,
                              PATCH, GATHER, FLUSH, PAD} read_t;
    read_t reader;
    wire pending_params = (reader==HEADER || reader==CONFIG) && !per_channel;
    assign header_fire = reader==CONFIG && resp.tvalid;
    logic weight, coeff_pending, coeff_valid, second;
    logic [15:0] coeff_n;
    logic [1:0] lane;
    logic [2:0] beat;
    logic [8:0] amount;
    logic [63:0] address;
    logic [31:0] stride;
    logic [2:0] lanes;
    logic [63:0] params;
    logic [7:0] input_zp, output_zp;
    logic [383:0] records;
    wire [31:0] cols = cmd.n-32'(cn)*4;
    wire [31:0] channels_out = cols>=4 ? 4 : cols;
    wire need_records = bias_en || per_channel;
    wire coeff_ready = !need_records || (coeff_valid && coeff_n==cn);
    wire need_coeff = coeff_pending || (launch && final_k && !coeff_ready);
    wire [31:0] record_size = per_channel ? 12 : 4;
    wire [383:0] next_records = second ? {resp.tdata[127:0],records[255:0]} :
                                                {128'd0,resp.tdata};
    logic bad_record;
    always_comb begin
        bad_record = 0;
        for (int i=0; i<4; i++)
            if (i<channels_out && per_channel)
                bad_record |= next_records[96*i+63] || next_records[96*i+64+:32]>62;
    end

    // In Conv, word 10..12 encode HWC, kernel, stride and top/left pad.
    // Each contiguous run stops at a kernel-row or padding boundary. The
    // logical K cursor is byte-addressed, including the 3-channel stem.
    wire [31:0] ih = 32'(cmd.a_stride[15:0]), iw = 32'(cmd.a_stride[31:16]);
    wire [31:0] ic = 32'(cmd.b_stride[15:0]), kw = 32'(cmd.b_stride[31:24]);
    wire [31:0] sh = 32'(cmd.c_stride[7:0]), sw = 32'(cmd.c_stride[15:8]);
    wire [31:0] top = 32'(cmd.c_stride[23:16]), pad = 32'(cmd.c_stride[31:24]);
    wire [31:0] ow = conv_extent(iw,kw,sw,pad,cmd.flags[SAME]);
    wire [31:0] row_bytes = kw*ic;
    logic [31:0] position, k_base;
    logic [8:0] cursor, segment;
    logic [1:0] skip;
    logic [255:0] partial;
    wire [31:0] flat_k = k_base+32'(cursor);
    wire [31:0] oy = position/(ow==0 ? 1 : ow);
    wire [31:0] ox = position-oy*ow;
    wire [31:0] ky = flat_k/(row_bytes==0 ? 1 : row_bytes);
    wire [31:0] col_byte = flat_k-ky*row_bytes;
    wire [31:0] yy = oy*sh+ky;
    wire [31:0] xx = ox*sw*ic+col_byte;
    wire [31:0] x0 = pad*ic, x1 = (pad+iw)*ic;
    wire pad_row = yy<top || yy>=top+ih;
    wire padding = pad_row || xx<x0 || xx>=x1;
    wire [31:0] to_edge = pad_row || xx>=x1 ? row_bytes-col_byte :
                          xx<x0 ? x0-xx : x1-xx;
    wire [31:0] span = to_edge<row_bytes-col_byte ? to_edge : row_bytes-col_byte;
    wire [8:0] remaining = amount-cursor;
    wire [8:0] run_bytes = span<32'(remaining) ? span[8:0] : remaining;
    wire [63:0] src = cmd.a_base+64'(yy-top)*iw*ic+64'(xx-x0);
    // P4 is word-aligned. Never fold adjacent bytes into the logical patch.
    wire [1:0] prefix = src[63] ? src[1:0] : 0;
    wire [31:0] patch_bytes = src[63] ? (32'(run_bytes)+32'(prefix)+3)&~32'd3 :
                                       32'(run_bytes);
    wire zeros = reader==PATCH && padding;
    wire gather = zeros || (reader==GATHER && resp.tvalid);
    wire [8:0] available = zeros ? 9'd32 : 9'd32-9'(skip);
    wire [8:0] wanted = zeros ? run_bytes : segment;
    wire [8:0] step = wanted<available ? wanted : available;
    wire [5:0] count = 6'(cursor[4:0])+step[5:0];
    wire [255:0] aligned = zeros ? {32{input_zp}} : resp.tdata >> (8*skip);
    wire [255:0] clean = aligned & ({256{1'b1}} >> (8*(32-32'(step))));
    wire [511:0] joined = 512'(partial) | (512'(clean) << (8*cursor[4:0]));
    wire patch_tail = gather && step==remaining;
    wire receive = reader==FILL && resp.tvalid;
    wire last = reader==PAD || (receive && resp.tlast) || reader==FLUSH ||
                (patch_tail && count<=32);
    wire filled = last && &lane;
    assign loaded = {filled && weight, filled && !weight};
    for (genvar i=0; i<2; i++) begin : banks
        queue5_bank_controller #(.BUFFER_COUNT(2)) control (
            .clk, .reset, .planned(1'b1),
            .load_req(reader==IDLE && !need_coeff && request[i] && (i==0 || !grant[0])),
            .load_grant(grant[i]), .load_bank(bank[i]), .load_done(loaded[i]),
            .compute_req(claim[i]), .compute_grant(taken[i]), .compute_bank(owner[i]),
            .compute_done(finished[i]), .release_bank(release_slot[i])
        );
    end
    always_comb begin
        rd = '0;
        rd.req_valid = reader==ASK || reader==HEADER || reader==RECORD ||
                       (reader==PATCH && !padding);
        rd.tready = reader==FILL || reader==GATHER || reader==COEFF || reader==CONFIG;
        case (reader)
            HEADER: begin
                rd.req_addr = cmd.param_base;
                rd.req_bytes = per_channel ? 16 : 8;
            end
            RECORD: begin
                rd.req_addr = cmd.param_base+16+64'(cn)*4*record_size;
                rd.req_bytes = record_size*channels_out;
            end
            PATCH: begin
                rd.req_addr = src-64'(prefix);
                rd.req_bytes = patch_bytes;
            end
            default: begin
                rd.req_addr = address;
                rd.req_bytes = (32'(amount)+7)&~32'd7;
            end
        endcase
    end
    wire [31:0] row = 32'(grant[1] ? ln : lm)*4;
    wire [31:0] pitch = grant[1] ? (conv ? (cmd.k+7)&~32'd7 : cmd.b_stride) : cmd.a_stride;
    wire [31:0] left = (grant[1] ? cmd.n : cmd.m)-row;
    always_ff @(posedge clk) begin
        if (reset || start) begin
            error <= 0;
            reader <= start && quant ? HEADER : IDLE;
            coeff_valid <= 0;
            coeff_pending <= 0;
            input_zp <= 0;
            output_zp <= 0;
        end else begin
            if ((rd.tready && resp.tvalid && resp.error) || (ack.rsp_valid && ack.rsp_error))
                error <= 1;
            if (launch && final_k && !coeff_ready) coeff_pending <= 1;
            case (reader)
                HEADER: if (resp.req_ready) reader <= CONFIG;
                CONFIG: if (resp.tvalid) begin
                    params <= resp.tdata[63:0];
                    if (bad_params) error <= 1;
                    if (per_channel) begin
                        input_zp <= resp.tdata[71:64];
                        output_zp <= resp.tdata[103:96];
                    end
                    reader <= IDLE;
                end
                RECORD: if (resp.req_ready) begin
                    second <= 0;
                    reader <= COEFF;
                end
                COEFF: if (resp.tvalid) begin
                    records <= next_records;
                    second <= 1;
                    if (resp.tlast) begin
                        if (bad_record) error <= 1;
                        coeff_valid <= 1;
                        coeff_n <= cn;
                        reader <= IDLE;
                    end
                end
                IDLE: if (need_coeff) begin
                    coeff_pending <= 0;
                    reader <= RECORD;
                end else if (|grant) begin
                    address <= (grant[1] ? cmd.b_base : cmd.a_base)+64'(row)*pitch+64'(lk)*256;
                    position <= row;
                    k_base <= 32'(lk)*256;
                    weight <= grant[1];
                    amount <= load_bytes;
                    stride <= pitch;
                    lanes <= left>=4 ? 4 : left[2:0];
                    lane <= 0;
                    beat <= 0;
                    cursor <= 0;
                    partial <= 0;
                    reader <= conv && grant[0] ? PATCH : ASK;
                end
                ASK: if (resp.req_ready) reader <= FILL;
                PATCH, GATHER, FILL, FLUSH, PAD: begin
                    if (last) begin
                        address <= address+64'(stride);
                        position <= position+1'b1;
                        lane <= lane+1'b1;
                        beat <= 0;
                        cursor <= 0;
                        partial <= 0;
                        reader <= filled ? IDLE : 3'(lane)+1'b1>=lanes ? PAD :
                                  conv && !weight ? PATCH : ASK;
                    end else if (receive) beat <= beat+1'b1;
                    else if (gather) begin
                        cursor <= cursor+step;
                        skip <= 0;
                        segment <= segment-step;
                        if (count>=32) beat <= beat+1'b1;
                        partial <= count>=32 ? joined[511:256] : joined[255:0];
                        if (patch_tail) reader <= FLUSH;
                        else if (zeros || resp.tlast) reader <= PATCH;
                    end else if (reader==PATCH && resp.req_ready) begin
                        segment <= run_bytes;
                        skip <= prefix;
                        reader <= GATHER;
                    end
                end
                default: reader <= IDLE;
            endcase
        end
    end
    // Invalid rows/columns are never written to DDR. Mask K tails inside
    // the tile, before mesh skew, including the last single FP16 lane.
    wire put = receive || (gather && (count>=32 || patch_tail)) || reader==FLUSH;
    wire [255:0] operand_data = receive ? resp.tdata :
                                reader==FLUSH ? partial : joined[255:0];
    wire [127:0] tile_row;
    logic [1:0] capture;
    logic [1:0] row_q;
    logic capturing, add;
    gemm_tile_compute #(.MEM_WORD_WIDTH(256), .A_BUFFER_COUNT(2), .B_BUFFER_COUNT(2)) tile (
        .clk, .reset, .fp16, .gemv_req, .gemv_a_data, .gemv_b_data,
        .start(launch), .tile_k_size(compute_bytes), .clear_acc(1'b1),
        .writeback_en(1'b1), .busy(), .done(tile_done), .c_base_addr('0),
        .a_wen(put && !weight), .a_wlane(lane), .a_waddr(beat), .a_wdata(operand_data),
        .a_wbank(bank[0]), .a_rbank(owner[0]),
        .b_wen(put && weight), .b_wlane(lane), .b_waddr(beat), .b_wdata(operand_data),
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
    wire signed [31:0] x [4], bias [4];
    wire signed [31:0] adjusted [4];
    wire [127:0] int32_result;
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
        assign bias[c] = per_channel ? records[c*96+:32] : records[c*32+:32];
        assign multiplier[c] = per_channel ? records[c*96+32+:32] : params[31:0];
        assign shift[c] = per_channel ? records[c*96+64+:6] : params[37:32];
        assign int32_result[c*32+:32] = adjusted[c];
        assign quantized[c*8+:8] = q[c];
    end
    gemm_postprocess post (.bias_en, .requant_en(quant), .relu_en(cmd.flags[2]),
        .data_in(x), .bias, .multiplier, .shift, .output_zero_point(output_zp),
        .data_out_int32(adjusted), .data_out_int8(q));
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
    wire [31:0] bytes = (cols>4 ? 4 : cols)*(quant ? 1 : 4);
    wire [31:0] y = 32'(cm)*4+32'(out_row);
    wire [31:0] c_pitch = conv ? cmd.n*(quant ? 1 : 4) : cmd.c_stride;
    wire [63:0] dest = cmd.c_base+64'(y)*c_pitch+64'(cn)*(quant ? 4 : 16);
    wire final_row = &out_row || y+1==cmd.m;
    assign stored = writer==RESPONSE && ack.rsp_valid && final_row;
    assign wr = '{req_valid:writer==RESERVE && coeff_ready, req_addr:dest, req_bytes:bytes,
        tvalid:writer==SEND, tdata:quant ? 256'(quantized) : 256'(int32_result),
        tkeep:32'hffff_ffff >> (32-bytes), tlast:1'b1, rsp_ready:writer==RESPONSE};
    always_ff @(posedge clk)
        if (reset) writer <= WAITING;
        else case (writer)
            WAITING: if (summed && final_k) begin
                out_row <= 0;
                writer <= RESERVE;
            end
            RESERVE: if (coeff_ready && ack.req_ready) writer <= SEND;
            SEND: if (ack.tready) writer <= RESPONSE;
            RESPONSE: if (ack.rsp_valid) begin
                out_row <= out_row+1'b1;
                writer <= final_row ? WAITING : RESERVE;
            end
        endcase
endmodule
