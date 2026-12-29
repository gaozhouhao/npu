`timescale 1ns/1ps
`ifdef NPU_PROGRAM
module program_reader_tb;
    import program_pkg::*;
    localparam logic [63:0] BASE = 64'hff8, CFG = 64'h4000, LIMIT = 64'h8000_0000_0000_0000;
    logic clk, reset=1, start=0, busy, done, error;
    logic [63:0] desc_base, mem_read_addr, src, dst;
    logic [15:0] desc_count;
    logic mem_read_req, mem_read_ready=0, mem_read_valid=0, mem_read_last=0;
    logic mem_read_done=0, mem_read_error=0, fault=0;
    logic [31:0] mem_read_beats, mem_read_data, nbytes;
    logic issue_valid, issue_ready=0, issue_reject=0;
    logic [7:0] opcode, mode;
    logic [3:0] pending=0;
    npu_command_pkg::descriptor_t config_cmd;
    program_reader dut (.*);
    initial clk = 0;
    always #5 clk = !clk;

    function automatic logic [511:0] packet(input logic [7:0] op,
        input logic [31:0] arg=0, input logic [63:0] a=0, b=0,
        input logic [31:0] size=0);
        return {256'b0,32'b0,size,b,a,arg,24'h4e5001,op};
    endfunction

    task automatic launch(input logic [15:0] length, input logic [63:0] addr=BASE);
        if (busy) $fatal(1, "Previous program still busy");
        desc_base=addr; desc_count=length; start=1;
        @(negedge clk);
        start=0;
    endtask

    task automatic respond(input logic [63:0] addr, input logic [511:0] data,
        input int beats=8, input bit read_fault=0, engine_fault=0);
        while (!mem_read_req) @(negedge clk);
        repeat (2) begin
            if (!busy || done || !mem_read_req || mem_read_addr !== addr ||
                mem_read_beats !== beats) $fatal(1, "Unexpected fetch at %h",mem_read_addr);
            @(negedge clk);
        end
        mem_read_ready=1;
        @(negedge clk); mem_read_ready=0;
        for (int i=0; i<beats; i++) begin
            if (!busy || done || issue_valid || mem_read_req) $fatal(1,"Read did not drain");
            fault = engine_fault && i==2;
            mem_read_valid=1;
            mem_read_data=data[32*i+:32];
            mem_read_last=i==beats-1;
            @(negedge clk);
        end
        mem_read_valid=0; mem_read_last=0;
        if (!busy || done || issue_valid) $fatal(1,"Advanced before AXI status");
        mem_read_done=1; mem_read_error=read_fault;
        @(negedge clk); mem_read_done=0; mem_read_error=0;
    endtask

    task automatic accept(input logic [7:0] op, input bit reject=0);
        while (!issue_valid) @(negedge clk);
        repeat (2) begin
            if (!issue_valid || opcode !== op || mem_read_req) $fatal(1,"Lost issue under stall");
            @(negedge clk);
        end
        issue_reject=reject; issue_ready=1;
        @(negedge clk); issue_reject=0; issue_ready=0;
    endtask

    task automatic finish_run(input bit failed);
        while (!done) begin
            if (!busy || issue_valid || mem_read_req) $fatal(1,"Unexpected work after stop");
            @(negedge clk);
        end
        if (busy || error !== failed) $fatal(1,"Bad completion");
    endtask

    task automatic reject_packet(input logic [511:0] data);
        launch(2);
        respond(BASE,data);
        finish_run(1);
    endtask

    initial begin
        repeat(3) @(negedge clk);
        reset=0;
        // WAIT only fences its selected engine. END must drain every engine.
        launch(4);
        respond(BASE,packet(I_LOAD,0,LIMIT-8,65528,8));
        accept(I_LOAD);
        if ({src,dst,nbytes} !== {LIMIT-8,64'd65528,32'd8}) $fatal(1,"Fields out of order");
        pending=4'b1001;
        respond(BASE+32,packet(I_WAIT,1));
        repeat (4) begin
            @(negedge clk);
            if (!busy || mem_read_req || issue_valid) $fatal(1,"Passed WAIT too early");
        end
        pending=4'b1000;
        respond(BASE+64,packet(I_TRANS,2,0,32,32));
        accept(I_TRANS);
        if (mode != 2) $fatal(1,"Incorrect TRANS mode");
        respond(BASE+96,packet(I_END));
        repeat(4) begin
            @(negedge clk);
            if (!busy || done) $fatal(1,"END did not fence outstanding compute");
        end
        pending=0;
        finish_run(0);

        // Back-to-back restart. Short, early and missing END are invalid.
        launch(0); finish_run(1);
        launch(2,LIMIT-32); finish_run(1);
        launch(1); respond(BASE,packet(I_WAIT,1)); finish_run(1);
        reject_packet(packet(I_END));
        reject_packet(packet(I_WAIT,16));
        reject_packet(packet(I_STORE,0,0,BASE+32,8));
        reject_packet(packet(I_LOAD,0,LIMIT-8,0,16));
        reject_packet(packet(I_LOAD,0,0,65528,16));
        reject_packet(packet(I_TRANS,1,0,32,64));
        reject_packet(packet(I_TRANS,1,0,64,32));
        reject_packet(packet(I_MATRIX,0,LIMIT-32));

        // The 16-word operand record is independently fetched and checked.
        launch(2);
        respond(BASE,packet(I_MATRIX,0,CFG));
        respond(CFG,{16{32'h01234567}},16);
        if (config_cmd !== {16{32'h01234567}}) $fatal(1,"Incomplete compute config");
        accept(I_MATRIX,1); finish_run(1);
        launch(2);
        respond(BASE,packet(I_POOL,0,CFG));
        respond(CFG,'0,16,1);
        finish_run(1);

        // An execution fault must not abandon the accepted lookahead fetch.
        launch(2);
        respond(BASE,packet(I_STORE,0,0,64'h2000,64));
        accept(I_STORE);
        pending=2;
        respond(BASE+32,packet(I_END),8,0,1);
        repeat (3) begin
            @(negedge clk);
            if (!busy || !error || done) $fatal(1,"Did not drain engine fault");
        end
        pending=0;
        finish_run(1);
        launch(1,LIMIT-32);
        respond(LIMIT-32,packet(I_END));
        finish_run(0);
        $display("TEST_PASS program_reader_tb");
        $finish;
    end
    initial #20000 $fatal(1,"program reader timeout");
endmodule
`endif
