`timescale 1ns/1ps

// All three implementations see the same SRAM writes and start edge.
// Sample at falling edges, after both the PE and SRAM nonblocking updates.
module queue5_tile_tb;
    import queue5_operand_pkg::*;
    logic clk = 0, reset, start, clear_acc, writeback_en;
    logic [8:0] tile_k_size;
    logic [3:0] c_base_addr, c_raddr, psum_wr_addr;
    logic c_ren, psum_wr_en;
    logic [127:0] psum_wr_data;
    logic wen, a_bank, b_bank;
    logic [1:0] lane;
    logic [2:0] word_addr;
    logic [255:0] a_data, b_data;
    request_t gemv_req;
    logic [2:0] busy, done;
    logic [127:0] c_rdata [3];
    logic signed [31:0] acc [3][4][4];
    always #5 clk = ~clk;

    for (genvar p=0; p<3; p++) begin : gen_pipeline
        gemm_tile_compute #(
            .A_BUFFER_COUNT(2), .B_BUFFER_COUNT(2), .MEM_WORD_WIDTH(256), .PE_STAGES(p+1)
        ) dut (
            .clk, .reset, .gemv_req, .gemv_a_data(), .gemv_b_data(),
            .start, .tile_k_size, .clear_acc, .writeback_en, .busy(busy[p]), .done(done[p]),
            .c_base_addr, .a_wen(wen), .a_wlane(lane), .a_waddr(word_addr), .a_wdata(a_data),
            .a_wbank(a_bank), .a_rbank(a_bank), .b_wen(wen), .b_wlane(lane),
            .b_waddr(word_addr), .b_wdata(b_data), .b_wbank(b_bank), .b_rbank(b_bank),
            .psum_ren(1'b0), .psum_raddr('0), .psum_rdata(),
            .psum_wr_en, .psum_wr_addr, .psum_wr_data,
            .c_ren, .c_raddr, .c_rdata(c_rdata[p]), .acc_out(acc[p])
        );
    end

    byte signed a [4][256], b [4][256];
    int signed expected [4][4];
    logic [127:0] stored [16];
    int tests;
    task automatic run_tile(input int k, input bit clear, wb, input int pattern);
        int latency;
        a_bank = tests[0];
        b_bank = tests[1];
        c_base_addr = {tests[3:2],2'b00};
        tile_k_size = 9'(k);
        clear_acc = clear;
        writeback_en = wb;

        // Transposed B: the SRAM lane is a column. Poison every unused
        // element, including invalid bytes in the last group of four.
        for (int i=0; i<4; i++) begin
            lane = 2'(i);
            for (int w=0; w<(k+31)/32; w++) begin
                word_addr = 3'(w);
                for (int j=0; j<32; j++) begin
                    int t;
                    t = w*32+j;
                    if (t >= k) begin
                        a[i][t] = -93;
                        b[i][t] = 107;
                    end else if (pattern == 0) begin
                        // Includes both +65536 and -65024 DOT4 reductions.
                        a[i][t] = (i < 2) ? -128 : 127;
                        b[i][t] = (i%2 == 0) ? -128 : 127;
                    end else begin
                        a[i][t] = byte'($urandom);
                        b[i][t] = byte'($urandom);
                    end
                    a_data[8*j+:8] = a[i][t];
                    b_data[8*j+:8] = b[i][t];
                end
                wen = 1;
                @(negedge clk);
            end
        end
        wen = 0;
        for (int i=0; i<4; i++) for (int j=0; j<4; j++) begin
            if (clear) expected[i][j] = 0;
            for (int t=0; t<k; t++) expected[i][j] += int'(a[i][t])*int'(b[j][t]);
            if (wb) stored[int'(c_base_addr)+i][32*j+:32] = expected[i][j];
        end

        // Count the accepted start edge as cycle 1. SC uses one start,
        // optional clear, ceil(K/4) requests, one SRAM response tail,
        // six mesh drain clocks, then optionally four C writes.
        latency = (k+3)/4 + 8 + int'(clear) + (wb ? 4 : 0);
        start = 1;
        for (int cycle=1; cycle<=latency+3; cycle++) begin
            @(negedge clk);
            start = 0;
            for (int p=0; p<3; p++) begin
                if (done[p] !== (cycle == latency+p) || busy[p] !== (cycle <= latency+p))
                    $fatal(1, "K=%0d stages=%0d cycle=%0d busy=%b done=%b expected DONE at %0d",
                           k,p+1,cycle,busy[p],done[p],latency+p);
                if (done[p]) for (int i=0; i<4; i++) for (int j=0; j<4; j++)
                    if (acc[p][i][j] !== expected[i][j])
                        $fatal(1, "K=%0d stages=%0d (%0d,%0d) sum=%0d expected=%0d",
                               k,p+1,i,j,acc[p][i][j],expected[i][j]);
            end
        end

        // Include the other slots to catch aliasing, and verify that
        // no-writeback accumulation preserves the old SRAM contents.
        c_ren = 1;
        for (int i=0; i<16; i++) begin
            c_raddr = 4'(i);
            @(negedge clk);
            for (int p=0; p<3; p++) if (c_rdata[p] !== stored[i])
                $fatal(1, "K=%0d stages=%0d C[%0d]=%h expected=%h",
                       k,p+1,i,c_rdata[p],stored[i]);
        end
        c_ren = 0;
        tests++;
    endtask

    initial begin
        reset = 1;
        start = 0;
        wen = 0;
        gemv_req = '0;
        c_ren = 0;
        psum_wr_en = 0;
        tests = 0;
        repeat (3) @(negedge clk);
        reset = 0;
        psum_wr_en = 1;
        for (int i=0; i<16; i++) begin
            psum_wr_addr = 4'(i);
            psum_wr_data = {4{32'hcf00_0000 + i}};
            stored[i] = psum_wr_data;
            @(negedge clk);
        end
        psum_wr_en = 0;
        run_tile(256,1,1,0);
        run_tile(255,1,0,0);
        run_tile(2,0,0,1);
        run_tile(1,0,1,1);
        // Vary clear/writeback independently of the DOT4 tail length.
        for (int k=1; k<=256; k++) run_tile(k,!k[2],!k[3],1);
        $display("TEST_PASS queue5_tile_tb tiles=%0d stages=1,2,3",tests);
        $finish;
    end
endmodule
