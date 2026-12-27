`timescale 1ns/1ps

// A common 4x4x8 HWC image and 3x3x8 filters exercise standalone Conv and
// each descriptor chain. Every case starts from a fresh reset and DDR image.
module conv2d_npu_tb;
    localparam int MEMORY_WORDS = 8192;
    localparam int INPUT_BASE  = 'h1000;
    localparam int WEIGHT_BASE = 'h2000;
    localparam int CONV_BASE   = 'h3000;
    localparam int POOL_BASE   = 'h3800;
    localparam int AVG_BASE    = 'h3900;
    localparam int PARAM_BASE  = 'h4000;
    localparam int DESC_BASE   = 'h5000;
    localparam int CIN = 8, COUT = 4, K = 3 * 3 * CIN;

    typedef enum {CONV_ONLY, MAX_POOL, PER_CHANNEL, GLOBAL_AVG} scenario_t;
    logic clk;
    initial clk = 0;
    always #5 clk = ~clk;
    logic reset, start, busy, done, error;
    logic [15:0] desc_count;
    logic signed [31:0] acc_out [4][4];
    logic m_axi_arid, m_axi_rid, m_axi_awid, m_axi_bid;
    logic [63:0] m_axi_araddr, m_axi_awaddr, m_axi_rdata, m_axi_wdata;
    logic [7:0] m_axi_arlen, m_axi_awlen, m_axi_wstrb;
    logic [2:0] m_axi_arsize, m_axi_awsize;
    logic [1:0] m_axi_arburst, m_axi_awburst, m_axi_rresp, m_axi_bresp;
    logic m_axi_arvalid, m_axi_arready, m_axi_rlast, m_axi_rvalid, m_axi_rready;
    logic m_axi_awvalid, m_axi_awready, m_axi_wlast, m_axi_wvalid, m_axi_wready;
    logic m_axi_bvalid, m_axi_bready;

    npu_top u_dut (
        .clk, .reset, .start, .desc_base(64'(DESC_BASE)), .desc_count,
        .busy, .done, .error, .acc_out,
        .m_axi_arid, .m_axi_araddr, .m_axi_arlen, .m_axi_arsize, .m_axi_arburst,
        .m_axi_arvalid, .m_axi_arready, .m_axi_rid, .m_axi_rdata, .m_axi_rresp,
        .m_axi_rlast, .m_axi_rvalid, .m_axi_rready,
        .m_axi_awid, .m_axi_awaddr, .m_axi_awlen, .m_axi_awsize, .m_axi_awburst,
        .m_axi_awvalid, .m_axi_awready, .m_axi_wdata, .m_axi_wstrb, .m_axi_wlast,
        .m_axi_wvalid, .m_axi_wready, .m_axi_bid, .m_axi_bresp, .m_axi_bvalid, .m_axi_bready
    );

    // Back-to-back R beats and deterministic AR/AW/W backpressure. RVALID
    // stays asserted even when the master stalls in the middle of a burst.
    logic [31:0] mem [MEMORY_WORDS];
    bit stalls;
    logic [15:0] noise;
    logic rd_active, wr_active;
    logic [63:0] rd_addr, wr_addr;
    logic [8:0] rd_left, wr_left;
    int read_beats, write_beats;

    assign m_axi_arready = !rd_active && (!stalls || noise[0]);
    assign m_axi_rvalid  = rd_active;
    assign m_axi_rdata   = {mem[int'(rd_addr >> 2) + 1], mem[int'(rd_addr >> 2)]};
    assign m_axi_rlast   = rd_left == 1;
    assign m_axi_rresp   = 0;
    assign m_axi_awready = !wr_active && !m_axi_bvalid && (!stalls || noise[3]);
    assign m_axi_wready  = wr_active && (!stalls || noise[7]);
    assign m_axi_bresp   = 0;

    // The case setup also initializes mem while reset is asserted.
    always @(posedge clk) begin
        if (reset) begin
            noise <= 16'hace1;
            rd_active <= 0;
            wr_active <= 0;
            m_axi_bvalid <= 0;
            m_axi_rid <= 0;
            m_axi_bid <= 0;
            rd_addr <= 0;
            wr_addr <= 0;
            rd_left <= 0;
            wr_left <= 0;
            read_beats <= 0;
            write_beats <= 0;
        end else begin
            noise <= {noise[14:0], noise[15]^noise[13]^noise[12]^noise[10]};
            if (m_axi_arvalid && m_axi_arready) begin
                if (m_axi_arsize !== 3'd3 || m_axi_arburst !== 2'b01 ||
                    m_axi_araddr[2:0] !== 0 ||
                    65'(m_axi_araddr) + (65'(m_axi_arlen)+1)*8 > MEMORY_WORDS*4)
                    $fatal(1, "Invalid AXI read request");
                rd_active <= 1;
                rd_addr <= m_axi_araddr;
                rd_left <= {1'b0, m_axi_arlen} + 1'b1;
                m_axi_rid <= m_axi_arid;
            end else if (m_axi_rvalid && m_axi_rready) begin
                read_beats <= read_beats + 1;
                if (m_axi_rlast) rd_active <= 0;
                else begin
                    rd_addr <= rd_addr + 8;
                    rd_left <= rd_left - 1'b1;
                end
            end
            if (m_axi_awvalid && m_axi_awready) begin
                if (m_axi_awsize !== 3'd3 || m_axi_awburst !== 2'b01 ||
                    m_axi_awaddr[2:0] !== 0 ||
                    65'(m_axi_awaddr) + (65'(m_axi_awlen)+1)*8 > MEMORY_WORDS*4)
                    $fatal(1, "Invalid AXI write request");
                wr_active <= 1;
                wr_addr <= m_axi_awaddr;
                wr_left <= {1'b0, m_axi_awlen} + 1'b1;
                m_axi_bid <= m_axi_awid;
            end
            if (m_axi_wvalid && m_axi_wready) begin
                if (m_axi_wlast !== (wr_left == 1)) $fatal(1, "Unexpected WLAST");
                for (int i = 0; i < 8; i++)
                    if (m_axi_wstrb[i])
                        mem[int'(wr_addr >> 2) + i/4][8*(i%4) +: 8] <= m_axi_wdata[8*i +: 8];
                write_beats <= write_beats + 1;
                if (wr_left == 1) begin
                    wr_active <= 0;
                    m_axi_bvalid <= 1;
                end else begin
                    wr_addr <= wr_addr + 8;
                    wr_left <= wr_left - 1'b1;
                end
            end
            if (m_axi_bvalid && m_axi_bready) m_axi_bvalid <= 0;
        end
    end

    function automatic int input_value(input int h, w, c);
        return ((h * 11 + w * 5 + c * 3) % 15) - 7;
    endfunction

    // Use distinct filters in the per-channel case so swapping weight
    // channels changes the output. Keep the common filter in the other cases.
    function automatic int weight_value(input int oc, kh, kw, ci, input bit per_channel);
        return (((per_channel ? oc * 11 : 0) + kh * 5 + kw * 9 + ci * 7) % 13) - 6;
    endfunction

    function automatic int conv_golden(input int oh, ow, oc, input bit per_channel);
        int acc, product, q;
        acc = (oc - 2) * 4;
        for (int kh = 0; kh < 3; kh++)
            for (int kw = 0; kw < 3; kw++)
                for (int ci = 0; ci < CIN; ci++)
                    acc += input_value(oh+kh, ow+kw, ci) * weight_value(oc, kh, kw, ci, per_channel);
        product = acc * (per_channel ? 3 + oc : 3);
        // The descriptor applies ReLU after rounding to nearest and saturation.
        q = product > 0 ? (product + 2) / 4 : 0;
        return q > 127 ? 127 : q;
    endfunction

    task automatic put_byte(input int unsigned addr, input int value);
        if (value < -128 || value > 127 || addr >= MEMORY_WORDS * 4)
            $fatal(1, "Invalid INT8 initialization at %h value=%0d", addr, value);
        mem[addr >> 2][8*addr[1:0] +: 8] = 8'(value);
    endtask

    task automatic run_case(input scenario_t scenario);
        int cycles, expected, best, total;
        bit per_channel;
        per_channel = scenario == PER_CHANNEL;
        reset = 1;
        start = 0;
        desc_count = scenario == CONV_ONLY ? 16'd1 : scenario == GLOBAL_AVG ? 16'd3 : 16'd2;
        for (int i = 0; i < MEMORY_WORDS; i++) mem[i] = '0;

        for (int h = 0; h < 4; h++)
            for (int w = 0; w < 4; w++)
                for (int ci = 0; ci < CIN; ci++)
                    put_byte(INPUT_BASE + (h*4 + w)*CIN + ci, input_value(h, w, ci));

        mem[PARAM_BASE/4] = 3;
        mem[PARAM_BASE/4 + 1] = 2;
        for (int oc = 0; oc < COUT; oc++) begin
            for (int kh = 0; kh < 3; kh++)
                for (int kw = 0; kw < 3; kw++)
                    for (int ci = 0; ci < CIN; ci++)
                        put_byte(WEIGHT_BASE + oc*K + (kh*3 + kw)*CIN + ci,
                                 weight_value(oc, kh, kw, ci, per_channel));
            if (per_channel) begin
                mem[PARAM_BASE/4 + 4 + 3*oc] = (oc - 2) * 4;
                mem[PARAM_BASE/4 + 5 + 3*oc] = 3 + oc;
                mem[PARAM_BASE/4 + 6 + 3*oc] = 2;
            end else
                mem[PARAM_BASE/4 + 4 + oc] = (oc - 2) * 4;
        end

        // Conv + Bias + Requant + ReLU, optionally using full CBUF residency.
        mem[DESC_BASE/4] = per_channel ? 32'h0f02 : 32'h0702;
        if (scenario == CONV_ONLY && $test$plusargs("CONV_BUF"))
            mem[DESC_BASE/4] = 32'ha511_0702;
        mem[DESC_BASE/4 + 1] = 4;
        mem[DESC_BASE/4 + 2] = COUT;
        mem[DESC_BASE/4 + 3] = K;
        mem[DESC_BASE/4 + 4] = INPUT_BASE;
        mem[DESC_BASE/4 + 6] = WEIGHT_BASE;
        mem[DESC_BASE/4 + 8] = CONV_BASE;
        mem[DESC_BASE/4 + 10] = {16'd4, 16'd4};
        mem[DESC_BASE/4 + 11] = {8'd3, 8'd3, 16'(CIN)};
        mem[DESC_BASE/4 + 12] = {8'd0, 8'd0, 8'd1, 8'd1};
        mem[DESC_BASE/4 + 13] = PARAM_BASE;

        // Both MaxPool and global average consume the same Conv result.
        for (int d = 1; d < int'(desc_count); d++) begin
            int base;
            base = DESC_BASE/4 + 16*d;
            mem[base] = d == 1 ? 3 : 4;
            mem[base + 1] = 2;
            mem[base + 2] = 2;
            mem[base + 3] = COUT;
            mem[base + 4] = CONV_BASE;
            mem[base + 8] = d == 1 ? POOL_BASE : AVG_BASE;
        end

        repeat (6) @(negedge clk);
        reset = 0;
        repeat (2) @(negedge clk);
        start = 1;
        @(negedge clk);
        start = 0;
        cycles = 0;
        while (!done && cycles < 250000) begin
            @(negedge clk);
            cycles++;
        end
        if (!done || error) $fatal(1, "%s failed or timed out", scenario.name());
        if (write_beats != 4 + int'(desc_count) - 1)
            $fatal(1, "%s unexpected write count %0d", scenario.name(), write_beats);

        for (int oc = 0; oc < COUT; oc++) begin
            best = -128;
            total = 0;
            for (int oh = 0; oh < 2; oh++) begin
                for (int ow = 0; ow < 2; ow++) begin
                    expected = conv_golden(oh, ow, oc, per_channel);
                    if (mem[CONV_BASE/4 + oh*2 + ow][8*oc +: 8] !== 8'(expected))
                        $fatal(1, "%s Conv mismatch (%0d,%0d,%0d) expected=%0d",
                               scenario.name(), oh, ow, oc, expected);
                    if (expected > best) best = expected;
                    total += expected;
                end
            end
            if (scenario != CONV_ONLY && mem[POOL_BASE/4][8*oc +: 8] !== 8'(best))
                $fatal(1, "%s MaxPool mismatch channel=%0d expected=%0d", scenario.name(), oc, best);
            if (scenario == GLOBAL_AVG && mem[AVG_BASE/4][8*oc +: 8] !== 8'((total + 2)/4))
                $fatal(1, "Global Average mismatch channel=%0d expected=%0d", oc, (total + 2)/4);
        end

        case (scenario)
            CONV_ONLY: $display("Conv2D + Bias + Requant + ReLU + INT8 writeback PASS cycles=%0d busy=%0b acc00=%0d",
                                cycles, busy, acc_out[0][0]);
            MAX_POOL: $display("Conv2D -> MaxPool2D system PASS: cycles=%0d read_beats=%0d write_beats=%0d busy=%0b acc00=%0d",
                               cycles, read_beats, write_beats, busy, acc_out[0][0]);
            PER_CHANNEL: $display("PER-CHANNEL CONV->POOL PASS");
            GLOBAL_AVG: $display("GLOBAL AVG NPU DESCRIPTOR PASS");
        endcase
    endtask

    initial begin
        stalls = $test$plusargs("RANDOM_STALL");
        run_case(CONV_ONLY);
        run_case(MAX_POOL);
        run_case(PER_CHANNEL);
        run_case(GLOBAL_AVG);
        $display("TEST_PASS conv2d_npu_tb");
        $finish;
    end
endmodule
