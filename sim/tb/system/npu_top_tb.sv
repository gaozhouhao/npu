`timescale 1ns/1ps

// Run the same GEMM three times: raw INT32, biased INT32 and packed INT8
// after Bias + Requant + ReLU. K=260 exercises the short final K block.
module npu_top_tb #(
    parameter int unsigned K_TILE_SIZE = 256,
    parameter int unsigned PSUM_SLOT_COUNT = 4,
    parameter int unsigned A_REUSE_BLOCK_SIZE = 4,
    parameter int unsigned CONV_MAX_REQUEST_BEATS = 64
);
    localparam int M_TOTAL = 8, N_TOTAL = 8, K_TOTAL = 260;
    localparam int ROWS = 4, COLS = 4;
    localparam int DESCRIPTORS = 3;
    localparam int TILES_M = (M_TOTAL + ROWS - 1) / ROWS;
    localparam int TILES_N = (N_TOTAL + COLS - 1) / COLS;
    localparam int TILES_K = (K_TOTAL + K_TILE_SIZE - 1) / K_TILE_SIZE;
    localparam int EXPECTED_OPERAND_AR = DESCRIPTORS * TILES_M * TILES_N * TILES_K * (ROWS + COLS);
    localparam int OUTPUT_ROWS = TILES_M * TILES_N * ROWS;
    localparam int AB_STRIDE_BYTES = ((K_TOTAL + 7) / 8) * 8;
    localparam int MEMORY_WORDS = 8192, TIMEOUT_CYCLES = 30000;

    // All descriptor and AXI addresses are byte offsets into the same DDR.
    localparam int A_BASE     = 'h1000;
    localparam int BT_BASE    = 'h2000;
    localparam int C0_BASE    = 'h3000;
    localparam int C1_BASE    = 'h3400;
    localparam int C2_BASE    = 'h3800;
    localparam int PARAM_BASE = 'h5000;
    localparam int DESC_BASE  = 'h6000;

    logic clk, reset, start, busy, done, error;
    initial clk = 0;
    always #5 clk = ~clk;
    logic signed [31:0] acc_out [ROWS][COLS];
    logic m_axi_arid, m_axi_rid, m_axi_awid, m_axi_bid;
    logic [63:0] m_axi_araddr, m_axi_awaddr, m_axi_rdata, m_axi_wdata;
    logic [7:0] m_axi_arlen, m_axi_awlen, m_axi_wstrb;
    logic [2:0] m_axi_arsize, m_axi_awsize;
    logic [1:0] m_axi_arburst, m_axi_awburst, m_axi_rresp, m_axi_bresp;
    logic m_axi_arvalid, m_axi_arready, m_axi_rlast, m_axi_rvalid, m_axi_rready;
    logic m_axi_awvalid, m_axi_awready, m_axi_wlast, m_axi_wvalid, m_axi_wready;
    logic m_axi_bvalid, m_axi_bready;

    npu_top #(
        .ROWS(ROWS), .COLS(COLS), .K_TILE_SIZE(K_TILE_SIZE),
        .PSUM_SLOT_COUNT(PSUM_SLOT_COUNT), .A_REUSE_BLOCK_SIZE(A_REUSE_BLOCK_SIZE),
        .CONV_MAX_REQUEST_BEATS(CONV_MAX_REQUEST_BEATS)
    ) u_dut (
        .clk, .reset, .start, .desc_base(64'(DESC_BASE)), .desc_count(16'(DESCRIPTORS)),
        .busy, .done, .error, .acc_out,
        .m_axi_arid, .m_axi_araddr, .m_axi_arlen, .m_axi_arsize, .m_axi_arburst,
        .m_axi_arvalid, .m_axi_arready, .m_axi_rid, .m_axi_rdata, .m_axi_rresp,
        .m_axi_rlast, .m_axi_rvalid, .m_axi_rready,
        .m_axi_awid, .m_axi_awaddr, .m_axi_awlen, .m_axi_awsize, .m_axi_awburst,
        .m_axi_awvalid, .m_axi_awready, .m_axi_wdata, .m_axi_wstrb, .m_axi_wlast,
        .m_axi_wvalid, .m_axi_wready, .m_axi_bid, .m_axi_bresp, .m_axi_bvalid, .m_axi_bready
    );
    axi_memory_model #(.WORDS(MEMORY_WORDS), .WRITE_DATA_WIDTH(64)) ram (.*);

    // The shared responder checks bus width, alignment, bounds, burst type
    // and WLAST. Check the workload-specific request shapes independently.
    integer cycle_count, descriptor_ar_count, operand_ar_count;
    integer global_param_ar_count, bias_ar_count, b_count;

    function automatic bit int8_output(input logic [63:0] addr);
        return addr >= 64'(C2_BASE) && addr < 64'(C2_BASE + M_TOTAL*N_TOTAL);
    endfunction

    always @(posedge clk) begin
        if (reset) begin
            cycle_count <= 0;
            descriptor_ar_count <= 0;
            operand_ar_count <= 0;
            global_param_ar_count <= 0;
            bias_ar_count <= 0;
            b_count <= 0;
        end else begin
            cycle_count <= cycle_count + 1;
            if (u_dut.frontend_cmd_valid && u_dut.frontend_cmd_ready)
                $display("DESCRIPTOR opcode=%0h flags=%0h M=%0d N=%0d K=%0d A=%h B=%h C=%h",
                         u_dut.cmd.opcode, u_dut.cmd.flags, u_dut.cmd.m, u_dut.cmd.n, u_dut.cmd.k,
                         u_dut.cmd.a_base, u_dut.cmd.b_base, u_dut.cmd.c_base);
            if (error)
                $fatal(1, "NPU error: unsupported=%b executor=%b read_path=%b",
                       u_dut.cfg.engine == npu_command_pkg::ENGINE_NONE, u_dut.executor_error,
                       u_dut.u_npu_gemm_engine.read_path_error);
            if (m_axi_arvalid && m_axi_arready) begin
                if (m_axi_arid !== 0) $fatal(1, "Unexpected ARID: %0d", m_axi_arid);
                if (m_axi_araddr >= 64'(DESC_BASE) && m_axi_araddr < 64'(DESC_BASE + 64*DESCRIPTORS)) begin
                    descriptor_ar_count <= descriptor_ar_count + 1;
                    if (m_axi_arlen !== 0) $fatal(1, "Descriptor read must be one beat");
                end else if (m_axi_araddr == 64'(PARAM_BASE)) begin
                    global_param_ar_count <= global_param_ar_count + 1;
                    if (m_axi_arlen !== 0) $fatal(1, "Global M/R request must be one beat");
                end else if (m_axi_araddr >= 64'(PARAM_BASE + 16) &&
                             m_axi_araddr < 64'(PARAM_BASE) + 16 + N_TOTAL*4) begin
                    bias_ar_count <= bias_ar_count + 1;
                    if (m_axi_arlen !== 1) $fatal(1, "Bias request must be two beats");
                end else
                    operand_ar_count <= operand_ar_count + 1;
            end
            if (m_axi_awvalid && m_axi_awready) begin
                if (m_axi_awid !== 0) $fatal(1, "Unexpected AWID: %0d", m_axi_awid);
                if (int8_output(m_axi_awaddr)) begin
                    if (m_axi_awlen !== 0) $fatal(1, "INT8 output row must be one beat");
                end else begin
                    if (!((m_axi_awaddr >= 64'(C0_BASE) && m_axi_awaddr < 64'(C0_BASE + M_TOTAL*N_TOTAL*4)) ||
                          (m_axi_awaddr >= 64'(C1_BASE) && m_axi_awaddr < 64'(C1_BASE + M_TOTAL*N_TOTAL*4))))
                        $fatal(1, "Write outside C buffers at %h", m_axi_awaddr);
                    if (m_axi_awlen !== 1) $fatal(1, "INT32 output row must be two beats");
                end
            end
            if (m_axi_wvalid && m_axi_wready) begin
                if (int8_output(ram.wr_addr)) begin
                    if (m_axi_wstrb !== 8'h0f && m_axi_wstrb !== 8'hf0)
                        $fatal(1, "Expected four packed INT8 lanes, got WSTRB=%b", m_axi_wstrb);
                end else if (m_axi_wstrb !== 8'hff)
                    $fatal(1, "Expected two full INT32 words, got WSTRB=%b", m_axi_wstrb);
            end
            if (m_axi_bvalid && m_axi_bready) b_count <= b_count + 1;
        end
    end

    // Upper address words and reserved fields are zero in this fixture.
    task automatic write_descriptor(input int index, input logic [2:0] flags, input int c_base);
        int base;
        base = DESC_BASE/4 + index*16;
        ram.mem[base] = {21'b0, flags, 8'h01};
        ram.mem[base + 1] = M_TOTAL;
        ram.mem[base + 2] = N_TOTAL;
        ram.mem[base + 3] = K_TOTAL;
        ram.mem[base + 4] = A_BASE;
        ram.mem[base + 6] = BT_BASE;
        ram.mem[base + 8] = c_base;
        ram.mem[base + 10] = AB_STRIDE_BYTES;
        ram.mem[base + 11] = AB_STRIDE_BYTES;
        ram.mem[base + 12] = flags[1] ? N_TOTAL : N_TOTAL*4;
        ram.mem[base + 13] = |flags[1:0] ? PARAM_BASE : 0;
    endtask

    // Compare all three outputs at each coordinate. The last descriptor
    // scales by 3/4 and applies ReLU, so negative products clamp to zero.
    task automatic check_matrices;
        int offset, raw, biased, expected;
        logic [7:0] actual;
        for (int row = 0; row < M_TOTAL; row++) begin
            for (int col = 0; col < N_TOTAL; col++) begin
                offset = row*N_TOTAL + col;
                raw = K_TOTAL * (row+1) * (col+1);
                biased = raw - 1000*(col+1);
                if (ram.mem[C0_BASE/4 + offset] !== raw)
                    $fatal(1, "INT32 C[%0d][%0d] got %0d expected %0d",
                           row, col, $signed(ram.mem[C0_BASE/4 + offset]), raw);
                if (ram.mem[C1_BASE/4 + offset] !== biased)
                    $fatal(1, "Bias C[%0d][%0d] got %0d expected %0d",
                           row, col, $signed(ram.mem[C1_BASE/4 + offset]), biased);
                expected = biased > 0 ? (biased*3 + 2)/4 : 0;
                if (expected > 127) expected = 127;
                actual = ram.mem[C2_BASE/4 + offset/4][8*(offset%4) +: 8];
                if (actual !== 8'(expected))
                    $fatal(1, "INT8 C[%0d][%0d] got %0d expected %0d", row, col, actual, expected);
            end
        end
    endtask

    initial begin
        repeat (TIMEOUT_CYCLES) @(posedge clk);
        $fatal(1, "NPU timeout after %0d cycles busy=%b done=%b error=%b AR desc=%0d operands=%0d M/R=%0d bias=%0d",
               cycle_count, busy, done, error, descriptor_ar_count, operand_ar_count,
               global_param_ar_count, bias_ar_count);
    end

    initial begin
        reset = 1;
        start = 0;
        for (int i = 0; i < MEMORY_WORDS; i++) ram.mem[i] = 0;
        for (int i = 0; i < M_TOTAL*N_TOTAL; i++) begin
            ram.mem[C0_BASE/4 + i] = 32'hdead_beef;
            ram.mem[C1_BASE/4 + i] = 32'hdead_beef;
            if (i < M_TOTAL*N_TOTAL/4) ram.mem[C2_BASE/4 + i] = 32'hdead_beef;
        end
        for (int i = 0; i < M_TOTAL; i++)
            for (int w = 0; w < AB_STRIDE_BYTES/4; w++)
                ram.mem[A_BASE/4 + i*(AB_STRIDE_BYTES/4) + w] = {4{8'(i+1)}};
        for (int j = 0; j < N_TOTAL; j++) begin
            for (int w = 0; w < AB_STRIDE_BYTES/4; w++)
                ram.mem[BT_BASE/4 + j*(AB_STRIDE_BYTES/4) + w] = {4{8'(j+1)}};
            ram.mem[PARAM_BASE/4 + 4 + j] = -1000*(j+1);
        end
        ram.mem[PARAM_BASE/4] = 3;
        ram.mem[PARAM_BASE/4 + 1] = 2;

        write_descriptor(0, 3'b000, C0_BASE);
        write_descriptor(1, 3'b001, C1_BASE);
        write_descriptor(2, 3'b111, C2_BASE);
        repeat (4) @(posedge clk);
        @(negedge clk);
        reset = 0;
        @(negedge clk);
        start = 1;
        @(negedge clk);
        start = 0;
        wait (busy === 1'b1);
        wait (done === 1'b1);
        #1;
        if (error) $fatal(1, "NPU reported error");
        check_matrices();
        // PE[0][0] of the final tile holds the unmodified raw C[4][4].
        if (acc_out[0][0] !== 32'sd6500)
            $fatal(1, "RAW accumulator changed by postprocess: got %0d expected 6500", acc_out[0][0]);

        if (descriptor_ar_count != 16*DESCRIPTORS || operand_ar_count != EXPECTED_OPERAND_AR ||
            global_param_ar_count != 1 || bias_ar_count != 8)
            $fatal(1, "Read traffic mismatch desc=%0d operand=%0d M/R=%0d bias=%0d",
                   descriptor_ar_count, operand_ar_count, global_param_ar_count, bias_ar_count);
        if (ram.read_requests != descriptor_ar_count + operand_ar_count + global_param_ar_count + bias_ar_count)
            $fatal(1, "Read request accounting mismatch");
        // Each tile row is two full beats for INT32 or one masked beat for INT8.
        if (ram.write_requests != DESCRIPTORS*OUTPUT_ROWS || b_count != DESCRIPTORS*OUTPUT_ROWS ||
            ram.write_beats != (2+2+1)*OUTPUT_ROWS)
            $fatal(1, "Write traffic mismatch AW=%0d W=%0d B=%0d", ram.write_requests, ram.write_beats, b_count);

        $display("REQUANT NPU TEST PASSED");
        $display("descriptor AR       = %0d", descriptor_ar_count);
        $display("operand AR          = %0d", operand_ar_count);
        $display("M/R loads           = %0d", global_param_ar_count);
        $display("Bias loads          = %0d", bias_ar_count);
        $display("total AR            = %0d", ram.read_requests);
        $display("AW requests         = %0d", ram.write_requests);
        $display("write beats         = %0d", ram.write_beats);
        $display("total cycles        = %0d", cycle_count);
        $display("RAW final C[4][4]   = %0d", acc_out[0][0]);
        $display("pure GEMM INT32            = PASS");
        $display("GEMM + Bias INT32          = PASS");
        $display("Bias + Requant + ReLU INT8 = PASS");
        $display("TEST_PASS npu_top_tb");
        $finish;
    end
endmodule
