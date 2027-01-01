`timescale 1ns/1ps
`ifdef NPU_PROGRAM
module program_l1m_tb;
    logic clk, reset;
    initial clk = 0;
    npu_idma_pkg::rd_cmd_t rd;
    npu_idma_pkg::rd_ret_t rd_ack;
    npu_idma_pkg::wr_cmd_t wr;
    npu_idma_pkg::wr_ret_t wr_ack;
    program_l1m #(.BANKS(2), .BANK_BYTES(32)) dut (.*);
    always #5 clk = ~clk;
    logic [7:0] expected [64];

    assert property (@(posedge clk) disable iff (reset)
        rd_ack.tvalid && !rd.tready |=> rd_ack.tvalid &&
        $stable({rd_ack.tdata,rd_ack.tlast,rd_ack.error}));
    assert property (@(posedge clk) disable iff (reset)
        wr_ack.rsp_valid && !wr.rsp_ready |=> wr_ack.rsp_valid && $stable(wr_ack.rsp_error));

    typedef enum {OK, RANGE, KEEP, EARLY, LATE} fault_t;
    task automatic write_bytes(input logic [63:0] addr, input int bytes, seed,
                               input fault_t fault = OK);
        int beats;
        beats = (bytes+7)/8 + (fault == LATE ? 1 : fault == EARLY ? -1 : 0);
        @(negedge clk);
        wr.req_valid = 1;
        wr.req_addr = addr;
        wr.req_bytes = bytes;
        do @(posedge clk); while (!wr_ack.req_ready);
        for (int i=0; i<beats; i++) begin
            @(negedge clk);
            wr.req_valid = 0;
            wr.tvalid = 1;
            wr.tlast = i+1 == beats;
            for (int k=0; k<8; k++) begin
                wr.tdata[k*8+:8] = 8'(seed + i*8+k);
                wr.tkeep[k] = (i*8+k < bytes || fault == LATE) && !(fault == KEEP && k == 3);
            end
            do @(posedge clk); while (!wr_ack.tready);
        end
        @(negedge clk);
        wr = '0;
        do @(posedge clk); while (!wr_ack.rsp_valid);
        if (wr_ack.rsp_error !== (fault != OK)) $fatal(1,"Bad write status at %h",addr);
        if (fault == OK)
            for (int i=0; i<bytes; i++) expected[int'(addr)+i] = 8'(seed+i);
        repeat (2) @(negedge clk);
        wr.rsp_ready = 1;
        @(negedge clk);
        wr = '0;
    endtask

    task automatic read_bytes(input logic [63:0] addr, input int bytes, input bit fail = 0);
        @(negedge clk);
        rd.req_valid = 1;
        rd.req_addr = addr;
        rd.req_bytes = bytes;
        do @(posedge clk); while (!rd_ack.req_ready);
        for (int i=0; i<bytes; i+=8) begin
            @(negedge clk);
            rd = '0;
            repeat (2) @(negedge clk);
            rd.tready = 1;
            @(posedge clk);
            if (!rd_ack.tvalid || rd_ack.tlast !== (i+8 >= bytes) ||
                rd_ack.error !== (fail && i+8 >= bytes))
                $fatal(1,"Bad read status at %h + %0d",addr,i);
            for (int k=0; k<8; k++)
                if (rd_ack.tdata[8*k+:8] !== (fail ? 8'd0 : expected[int'(addr)+i+k]))
                    $fatal(1,"Bad read data at %h + %0d",addr,i+k);
        end
        @(negedge clk);
        rd = '0;
    endtask

    initial begin
        reset = 1;
        rd = '0;
        wr = '0;
        repeat (3) @(negedge clk);
        reset = 0;
        write_bytes(0,64,10);
        for (int j=0; j<8; j++) begin
            write_bytes(64'(16+j),17+j,77+j);
            read_bytes(0,64);
        end
        // Delay the read to coincide with the first write, then the flush.
        for (int delay=1; delay<=2; delay++) begin
            fork
                begin write_bytes(20,8,111+delay); end
                begin repeat (delay) @(negedge clk); read_bytes(0,16); end
            join
            read_bytes(0,64);
        end
        write_bytes(61,3,199);
        write_bytes(61,4,0,RANGE);
        write_bytes(-64'd4,8,0,RANGE);
        write_bytes(8,8,0,KEEP);
        write_bytes(16,16,0,EARLY);
        write_bytes(32,8,0,LATE);
        read_bytes(56,16,1);
        read_bytes(-64'd8,16,1);
        read_bytes(4,8,1);
        read_bytes(0,64);
        $display("TEST_PASS program_l1m_tb");
        $finish;
    end
    initial #50000 $fatal(1,"Program L1M timeout");
endmodule
`endif
