module npu_add_engine #(
    parameter int unsigned ADDR_WIDTH = 64,
    parameter int unsigned ID_WIDTH = 1
) (
    input logic clk,
    input logic reset,
    input logic cmd_valid,
    output logic cmd_ready,
    input logic [ADDR_WIDTH-1:0] cmd_a_base,
    input logic [ADDR_WIDTH-1:0] cmd_b_base,
    input logic [ADDR_WIDTH-1:0] cmd_c_base,
    input logic [ADDR_WIDTH-1:0] cmd_param_base,
    input logic [31:0] cmd_elements,
    input logic cmd_relu,
    output logic busy,
    output logic done,
    output logic error,
    output logic [ID_WIDTH-1:0] m_axi_arid,
    output logic [ADDR_WIDTH-1:0] m_axi_araddr,
    output logic [7:0] m_axi_arlen,
    output logic [2:0] m_axi_arsize,
    output logic [1:0] m_axi_arburst,
    output logic m_axi_arvalid,
    input logic m_axi_arready,
    input logic [ID_WIDTH-1:0] m_axi_rid,
    input logic [31:0] m_axi_rdata,
    input logic [1:0] m_axi_rresp,
    input logic m_axi_rlast,
    input logic m_axi_rvalid,
    output logic m_axi_rready,
    output logic [ID_WIDTH-1:0] m_axi_awid,
    output logic [ADDR_WIDTH-1:0] m_axi_awaddr,
    output logic [7:0] m_axi_awlen,
    output logic [2:0] m_axi_awsize,
    output logic [1:0] m_axi_awburst,
    output logic m_axi_awvalid,
    input logic m_axi_awready,
    output logic [31:0] m_axi_wdata,
    output logic [3:0] m_axi_wstrb,
    output logic m_axi_wlast,
    output logic m_axi_wvalid,
    input logic m_axi_wready,
    input logic [ID_WIDTH-1:0] m_axi_bid,
    input logic [1:0] m_axi_bresp,
    input logic m_axi_bvalid,
    output logic m_axi_bready
);
    // One outstanding read and one outstanding write. The next A burst can
    // fill a_buf while the previous results drain from c_buf.
    typedef enum logic [3:0] {
        ST_IDLE, ST_PARAM_AR, ST_PARAM_R,
        ST_A_AR, ST_A_R, ST_B_AR, ST_B_R, ST_DRAIN, ST_DONE
    } state_t;
    state_t state_q;

    logic [ADDR_WIDTH-1:0] a_base_q, b_base_q, c_base_q, param_base_q;
    logic [31:0] words_q;
    logic [2:0] param_idx_q;
    logic [3:0] rd_idx_q, rd_last_q, wr_idx_q;
    logic [3:0] param_len, data_len;
    logic [31:0] chunk_words;
    logic [ADDR_WIDTH-1:0] chunk_bytes;
    logic read_fire, read_last, bad_param, read_fault, write_fault, start_write;
    logic write_req_ready, write_data_ready, write_busy, write_done, write_error;
    logic [31:0] a_buf [0:15];
    logic [31:0] c_buf [0:15];
    logic pair_valid_q;
    logic [3:0] pair_idx_q;
    logic relu_q;
    logic signed [7:0] za_q, zb_q, zc_q;
    logic [31:0] mult_a_q, mult_b_q;
    logic [5:0] shift_q;
    logic [31:0] a_data_q, b_data_q;
    logic [31:0] result_word;

    function automatic logic signed [63:0] round_away(
        input logic signed [63:0] x,
        input logic [5:0] shift_amt
    );
        logic [63:0] magnitude;
        logic [63:0] rounded;
        begin
            if (shift_amt == 6'd0) begin
                round_away = x;
            end else begin
                magnitude = (x < 64'sd0) ? $unsigned(-x) : $unsigned(x);
                rounded = (magnitude + (64'd1 << (shift_amt - 6'd1)))
                          >> shift_amt;
                round_away = (x < 64'sd0) ? -$signed(rounded) : $signed(rounded);
            end
        end
    endfunction

    for (genvar lane = 0; lane < 4; lane++) begin : gen_lanes
        logic signed [8:0] da, db;
        logic signed [63:0] wa, wb, total, quantized;
        logic signed [7:0] lane_result;
        logic signed [63:0] zc_ext;
        always_comb begin
            da = $signed({a_data_q[lane*8+7], a_data_q[lane*8 +: 8]}) -
                 $signed({za_q[7], za_q});
            db = $signed({b_data_q[lane*8+7], b_data_q[lane*8 +: 8]}) -
                 $signed({zb_q[7], zb_q});
            wa = 64'($signed(da)) * 64'($signed({1'b0, mult_a_q}));
            wb = 64'($signed(db)) * 64'($signed({1'b0, mult_b_q}));
            total = wa + wb;
            zc_ext = 64'($signed(zc_q));
            quantized = round_away(total, shift_q) + zc_ext;
            if (relu_q && quantized < zc_ext)
                quantized = zc_ext;
            if (quantized > 64'sd127)
                lane_result = 8'sd127;
            else if (quantized < -64'sd128)
                lane_result = -8'sd128;
            else
                lane_result = quantized[7:0];
        end
        assign result_word[lane*8 +: 8] = lane_result;
    end

    // LEN is beats minus one. Only the final 64 bytes of a 4 KiB page
    // can limit an aligned burst of at most sixteen 32-bit words.
    function automatic logic [3:0] page_len(input logic [11:2] word_offset);
        page_len = (&word_offset[11:6]) ? ~word_offset[5:2] : 4'hf;
    endfunction

    function automatic logic [3:0] min_len(input logic [3:0] x, y);
        min_len = (x < y) ? x : y;
    endfunction

    assign param_len = min_len(4'd5 - {1'b0, param_idx_q}, page_len(param_base_q[11:2]));
    // Keep A, B and C on identical element ranges even at different offsets.
    assign data_len = min_len(
        min_len(page_len(a_base_q[11:2]), page_len(b_base_q[11:2])),
        min_len(page_len(c_base_q[11:2]), (words_q >= 16) ? 4'hf : words_q[3:0] - 4'd1));
    assign chunk_words = 32'(rd_last_q) + 32'd1;
    assign chunk_bytes = ADDR_WIDTH'(chunk_words) << 2;

    assign cmd_ready = (state_q == ST_IDLE);
    assign busy = (state_q != ST_IDLE) && (state_q != ST_DONE);
    assign done = (state_q == ST_DONE);

    assign m_axi_arid = '0;
    assign m_axi_araddr = (state_q == ST_PARAM_AR) ? param_base_q :
                          (state_q == ST_A_AR) ? a_base_q : b_base_q;
    assign m_axi_arlen = {4'd0, (state_q == ST_PARAM_AR) ? param_len :
                                 (state_q == ST_A_AR) ? data_len : rd_last_q};
    assign m_axi_arsize = 3'd2;
    assign m_axi_arburst = 2'b01;
    // B generates results, so wait for exclusive ownership of c_buf.
    assign m_axi_arvalid = (state_q == ST_PARAM_AR) || (state_q == ST_A_AR) ||
                           ((state_q == ST_B_AR) && !error && write_req_ready);
    assign m_axi_rready = (state_q == ST_PARAM_R) ||
                          (state_q == ST_A_R) || (state_q == ST_B_R);
    assign read_fire = m_axi_rvalid && m_axi_rready;
    assign read_last = (rd_idx_q == rd_last_q);

    assign bad_param = state_q == ST_PARAM_R &&
        (((param_idx_q == 3 || param_idx_q == 4) && m_axi_rdata[31]) ||
         (param_idx_q == 5 && m_axi_rdata > 32'd62));
    assign read_fault = read_fire && (m_axi_rid != '0 || m_axi_rresp != 0 ||
                                      m_axi_rlast != read_last || bad_param);
    assign write_fault = write_done && write_error;

    // A B-operand burst may claim the writer only after every read succeeded.
    // The final pair needs one more clock to reach c_buf. AW can go ahead.
    assign start_write = state_q == ST_B_R && read_fire && read_last && !error && !read_fault;
    axi_write_master #(
        .ADDR_WIDTH(ADDR_WIDTH), .DATA_WIDTH(32), .ID_WIDTH(ID_WIDTH),
        .REGISTER_RESPONSE(1'b0)
    ) u_writer (
        .clk, .reset,
        .req_valid(start_write), .req_ready(write_req_ready),
        .req_addr(c_base_q), .req_beats(chunk_words),
        .data_valid(!pair_valid_q), .data_ready(write_data_ready), .data(c_buf[wr_idx_q]),
        .busy(write_busy), .done(write_done), .error(write_error),
        .m_axi_awid, .m_axi_awaddr, .m_axi_awlen, .m_axi_awsize, .m_axi_awburst,
        .m_axi_awvalid, .m_axi_awready, .m_axi_wdata, .m_axi_wstrb, .m_axi_wlast,
        .m_axi_wvalid, .m_axi_wready, .m_axi_bid, .m_axi_bresp, .m_axi_bvalid, .m_axi_bready
    );

    always_ff @(posedge clk) begin
        if (reset) begin
            pair_valid_q <= 1'b0;
            pair_idx_q <= '0;
            a_data_q <= '0;
            b_data_q <= '0;
        end else begin
            pair_valid_q <= read_fire && (state_q == ST_B_R);
            if (read_fire && state_q == ST_A_R)
                a_buf[rd_idx_q] <= m_axi_rdata;
            if (read_fire && state_q == ST_B_R) begin
                a_data_q <= a_buf[rd_idx_q];
                b_data_q <= m_axi_rdata;
                pair_idx_q <= rd_idx_q;
            end
            if (pair_valid_q)
                c_buf[pair_idx_q] <= result_word;
        end
    end

    always_ff @(posedge clk) begin
        if (reset || start_write)
            wr_idx_q <= '0;
        else if (write_data_ready && !pair_valid_q)
            wr_idx_q <= wr_idx_q + 1'b1;
    end

    always_ff @(posedge clk) begin
        if (reset) begin
            state_q <= ST_IDLE;
            a_base_q <= '0;
            b_base_q <= '0;
            c_base_q <= '0;
            param_base_q <= '0;
            words_q <= '0;
            rd_idx_q <= '0;
            rd_last_q <= '0;
            param_idx_q <= '0;
            relu_q <= 1'b0;
            za_q <= '0;
            zb_q <= '0;
            zc_q <= '0;
            mult_a_q <= '0;
            mult_b_q <= '0;
            shift_q <= '0;
            error <= 1'b0;
        end else begin
            if (m_axi_arvalid && m_axi_arready) begin
                rd_idx_q <= '0;
                rd_last_q <= m_axi_arlen[3:0];
            end
            if (read_fire)
                rd_idx_q <= rd_idx_q + 4'd1;
            if (read_fault || write_fault)
                error <= 1'b1;

            // Finish a stalled or accepted A request even if the preceding
            // write fails. Drain through the real RLAST, never issue B for it.
            if (read_fire && (error || read_fault || write_fault)) begin
                if (m_axi_rlast) state_q <= ST_DRAIN;
            end else case (state_q)
                ST_IDLE: if (cmd_valid) begin
                    error <= 1'b0;
                    a_base_q <= cmd_a_base;
                    b_base_q <= cmd_b_base;
                    c_base_q <= cmd_c_base;
                    param_base_q <= cmd_param_base;
                    words_q <= cmd_elements >> 2;
                    param_idx_q <= '0;
                    relu_q <= cmd_relu;
                    if ((cmd_elements == 32'd0) ||
                        (cmd_elements[1:0] != 2'b00) ||
                        (cmd_a_base[1:0] != 2'b00) ||
                        (cmd_b_base[1:0] != 2'b00) ||
                        (cmd_c_base[1:0] != 2'b00) ||
                        (cmd_param_base[1:0] != 2'b00) ||
                        (~cmd_param_base < ADDR_WIDTH'(23)) ||
                        (~cmd_a_base < ADDR_WIDTH'(cmd_elements - 32'd1)) ||
                        (~cmd_b_base < ADDR_WIDTH'(cmd_elements - 32'd1)) ||
                        (~cmd_c_base < ADDR_WIDTH'(cmd_elements - 32'd1))) begin
                        error <= 1'b1;
                        state_q <= ST_DONE;
                    end else
                        state_q <= ST_PARAM_AR;
                end
                ST_PARAM_AR: if (m_axi_arvalid && m_axi_arready)
                    state_q <= ST_PARAM_R;
                ST_PARAM_R: if (read_fire) begin
                    param_base_q <= param_base_q + ADDR_WIDTH'(4);
                    case (param_idx_q)
                        3'd0: za_q <= m_axi_rdata[7:0];
                        3'd1: zb_q <= m_axi_rdata[7:0];
                        3'd2: zc_q <= m_axi_rdata[7:0];
                        3'd3: mult_a_q <= m_axi_rdata;
                        3'd4: mult_b_q <= m_axi_rdata;
                        3'd5: shift_q <= m_axi_rdata[5:0];
                        default: error <= 1'b1;
                    endcase
                    if (param_idx_q == 3'd5)
                        state_q <= ST_A_AR;
                    else begin
                        param_idx_q <= param_idx_q + 3'd1;
                        if (read_last)
                            state_q <= ST_PARAM_AR;
                    end
                end
                ST_A_AR: if (m_axi_arvalid && m_axi_arready)
                    state_q <= ST_A_R;
                ST_A_R: if (read_fire && read_last)
                    state_q <= ST_B_AR;
                ST_B_AR: begin
                    if (error || write_fault) state_q <= ST_DRAIN;
                    else if (m_axi_arvalid && m_axi_arready) state_q <= ST_B_R;
                end
                ST_B_R: if (read_fire && read_last) begin
                    a_base_q <= a_base_q + chunk_bytes;
                    b_base_q <= b_base_q + chunk_bytes;
                    c_base_q <= c_base_q + chunk_bytes;
                    words_q <= words_q - chunk_words;
                    state_q <= (words_q == chunk_words) ? ST_DRAIN : ST_A_AR;
                end
                ST_DRAIN: if (!write_busy)
                    state_q <= ST_DONE;
                ST_DONE: state_q <= ST_IDLE;
                default: state_q <= ST_IDLE;
            endcase
        end
    end

    initial begin
        if (ADDR_WIDTH != 64 || ID_WIDTH < 1)
            $fatal(1, "Unsupported npu_add_engine configuration");
    end
endmodule
