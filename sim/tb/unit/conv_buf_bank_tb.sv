`timescale 1ns/1ps
module conv_buf_bank_tb;
    logic clk=0, reset=1, wen, ren, conflict;
    logic [15:0] waddr, raddr;
    logic [63:0] wdata, rdata;
    always #5 clk=~clk;
    conv_buf_bank dut(.*);
    initial begin
        wen=0; ren=0;
        @(negedge clk); reset=0; wen=1;
        for (int i=0; i<8192; i++) begin
            waddr=16'(i*8); wdata=64'(i+1);
            @(negedge clk);
        end
        wen=0; ren=1;
        for (int i=0; i<8192; i++) begin
            raddr=16'(i*8);
            @(negedge clk);
            assert (rdata === 64'(i+1)) else $fatal;
        end
        wen=1; waddr=8; wdata=123; raddr=0;
        @(negedge clk); assert(conflict && rdata==8192) else $fatal;
        waddr=4096; raddr=8;
        @(negedge clk); assert(!conflict && rdata==123) else $fatal;
        $display("TEST_PASS conv_buf_bank_tb");
        $finish;
    end
endmodule
