`timescale 1ns/1ps

// AXI64 operand fetch -> single-bank scratchpads -> 4x4 compute and C SRAM.
// K=6 exercises two padding bytes per row, signed inputs and transposed B.
module gemm_dma_integration_tb;
    localparam int A_WORD_BASE = 'h100 / 4, BT_WORD_BASE = 'h200 / 4;
    localparam int DEPTH = 256;
    localparam int WORD_ADDR_WIDTH = $clog2(DEPTH / 8);
    localparam logic [$clog2(DEPTH + 1)-1:0] K = 6;
    localparam int EXPECTED [16] = '{
        17, 18, 16, 20,
        47, 54, 52, 68,
         0,  5,  0,  7,
         7, 12, 16, 20
    };

    logic clk, reset;
    logic a_load_req, a_load_accept, a_load_done, a_load_error;
    logic b_load_req, b_load_accept, b_load_done, b_load_error;
    logic a_bank_load_req, a_bank_load_done, b_bank_load_req, b_bank_load_done;
    logic a_bank_done_seen, b_bank_done_seen, read_path_busy, read_path_error;
    logic a_wen, a_wbank, b_wen, b_wbank;
    logic [1:0] a_wlane, b_wlane;
    logic [WORD_ADDR_WIDTH-1:0] a_waddr, b_waddr;
    logic [63:0] a_wdata, b_wdata;
    logic gemm_start, gemm_busy, gemm_done, c_ren;
    logic [3:0] c_raddr;
    logic [127:0] c_rdata, unused_psum_rdata;
    logic signed [31:0] acc_out [4][4];

    logic m_axi_arid, m_axi_arvalid, m_axi_arready, m_axi_rid, m_axi_rlast, m_axi_rvalid, m_axi_rready;
    logic [63:0] m_axi_araddr, m_axi_rdata;
    logic [7:0] m_axi_arlen;
    logic [2:0] m_axi_arsize;
    logic [1:0] m_axi_arburst, m_axi_rresp;
    logic unused_awready, unused_wready, unused_bid, unused_bvalid;
    logic [1:0] unused_bresp;

    initial clk = 0;
    always #5 clk = ~clk;

    // Only the read port is exercised. The shared model checks beat size,
    // alignment, burst type and bounds, and holds read data during stalls.
    axi_memory_model #(.WORDS(1024)) memory (
        .m_axi_awid('0), .m_axi_awaddr('0), .m_axi_awlen('0), .m_axi_awsize('0),
        .m_axi_awburst('0), .m_axi_awvalid('0), .m_axi_awready(unused_awready),
        .m_axi_wdata('0), .m_axi_wstrb('0), .m_axi_wlast('0), .m_axi_wvalid('0),
        .m_axi_wready(unused_wready), .m_axi_bid(unused_bid), .m_axi_bresp(unused_bresp),
        .m_axi_bvalid(unused_bvalid), .m_axi_bready(1'b1), .*
    );

    operand_fetch #(
        .K_DEPTH(DEPTH), .MEM_WORD_WIDTH(64), .A_BUFFER_COUNT(1), .B_BUFFER_COUNT(1)
    ) u_read_path (
        .a_base_addr(64'(A_WORD_BASE)*4), .b_base_addr(64'(BT_WORD_BASE)*4),
        .a_stride_bytes(8), .b_stride_bytes(8), .a_load_size(K), .b_load_size(K),
        .a_valid_lanes(4), .b_valid_lanes(4),
        .a_bank_load_grant(a_bank_load_req), .a_bank_load_bank(1'b0),
        .b_bank_load_grant(b_bank_load_req), .b_bank_load_bank(1'b0),
        .conv_mode(1'b0), .conv_input_base('0), .conv_input_h('0), .conv_input_w('0),
        .conv_input_c('0), .conv_kernel_h('0), .conv_kernel_w('0),
        .conv_stride_h(1), .conv_stride_w(1), .conv_pad_top('0), .conv_pad_left('0),
        .conv_pad_zero_point('0), .conv_output_w('0), .conv_output_positions('0),
        .conv_m_start('0), .conv_k_start('0),
        .busy(read_path_busy), .error(read_path_error), .*
    );

    gemm_tile_compute #(
        .DEPTH(DEPTH), .MEM_WORD_WIDTH(64), .A_BUFFER_COUNT(1), .B_BUFFER_COUNT(1)
    ) u_gemm_tile_compute (
        .start(gemm_start), .tile_k_size(K), .clear_acc(1'b1), .writeback_en(1'b1),
        .busy(gemm_busy), .done(gemm_done), .c_base_addr('0),
        .a_rbank(1'b0), .b_rbank(1'b0),
        .psum_wr_en(1'b0), .psum_wr_addr('0), .psum_wr_data('0),
        .psum_ren(1'b0), .psum_raddr('0), .psum_rdata(unused_psum_rdata), .*
    );

    always @(posedge clk) begin
        if (reset) begin
            a_bank_done_seen <= 0;
            b_bank_done_seen <= 0;
        end else begin
            if (a_bank_load_done) a_bank_done_seen <= 1;
            if (b_bank_load_done) b_bank_done_seen <= 1;
            if (m_axi_arvalid && m_axi_arready && m_axi_arid !== 1'b0)
                $fatal(1, "Unexpected AXI ARID at %h", m_axi_araddr);
            if (a_load_error || b_load_error || read_path_error)
                $fatal(1, "DMA error A=%b B=%b path=%b", a_load_error, b_load_error, read_path_error);
        end
    end

    initial begin
        reset = 1;
        a_load_req = 0; b_load_req = 0;
        gemm_start = 0; c_ren = 0; c_raddr = 0;
        // Little-endian backing words, two per physical row.
        memory.mem[A_WORD_BASE+0] = 32'h0403_0201; memory.mem[A_WORD_BASE+1] = 32'h0000_0605;
        memory.mem[A_WORD_BASE+2] = 32'h0a09_0807; memory.mem[A_WORD_BASE+3] = 32'h0000_0c0b;
        memory.mem[A_WORD_BASE+4] = 32'hfe02_ff01; memory.mem[A_WORD_BASE+5] = 32'h0000_fd03;
        memory.mem[A_WORD_BASE+6] = 32'h02ff_0004; memory.mem[A_WORD_BASE+7] = 32'h0000_0301;
        memory.mem[BT_WORD_BASE+0] = 32'h0102_0001; memory.mem[BT_WORD_BASE+1] = 32'h0000_0100;
        memory.mem[BT_WORD_BASE+2] = 32'h0100_0102; memory.mem[BT_WORD_BASE+3] = 32'h0000_0002;
        memory.mem[BT_WORD_BASE+4] = 32'h0101_0003; memory.mem[BT_WORD_BASE+5] = 32'h0000_0100;
        memory.mem[BT_WORD_BASE+6] = 32'h0100_0104; memory.mem[BT_WORD_BASE+7] = 32'h0000_0002;

        repeat (4) @(posedge clk);
        @(negedge clk); reset = 0;
        @(negedge clk); a_load_req = 1; b_load_req = 1;
        // Acceptance and completion can occur in either order across streams.
        fork
            begin
                wait (a_load_accept === 1'b1);
                @(negedge clk); a_load_req = 0;
                wait (a_load_done === 1'b1);
            end
            begin
                wait (b_load_accept === 1'b1);
                @(negedge clk); b_load_req = 0;
                wait (b_load_done === 1'b1);
            end
        join
        #1;
        if (a_bank_done_seen !== 1'b1 || b_bank_done_seen !== 1'b1)
            $fatal(1, "Missing bank completion A=%b B=%b", a_bank_done_seen, b_bank_done_seen);
        wait (read_path_busy === 1'b0);

        @(negedge clk); gemm_start = 1;
        @(negedge clk); gemm_start = 0;
        wait (gemm_busy === 1'b1);
        wait (gemm_done === 1'b1);
        #1;
        for (int row = 0; row < 4; row++) begin
            @(negedge clk); c_ren = 1; c_raddr = 4'(row);
            @(posedge clk); #1;
            for (int col = 0; col < 4; col++) begin
                if (acc_out[row][col] !== EXPECTED[row*4+col])
                    $fatal(1, "ACC[%0d,%0d]=%0d expected=%0d", row, col,
                           acc_out[row][col], EXPECTED[row*4+col]);
                if ($signed(c_rdata[col*32 +: 32]) !== EXPECTED[row*4+col])
                    $fatal(1, "C[%0d,%0d]=%0d expected=%0d", row, col,
                           $signed(c_rdata[col*32 +: 32]), EXPECTED[row*4+col]);
            end
            @(negedge clk); c_ren = 0;
        end
        $display("TEST_PASS gemm_dma_integration_tb elements=16");
        $finish;
    end

    initial begin
        repeat (2000) @(posedge clk);
        $fatal(1, "DMA/GEMM timeout: A/B banks done=%b/%b read busy=%b GEMM busy/done=%b/%b",
               a_bank_done_seen, b_bank_done_seen, read_path_busy, gemm_busy, gemm_done);
    end
endmodule
