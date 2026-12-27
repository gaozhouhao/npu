`timescale 1ns/1ps

module operand_packer_tb;
    localparam int unsigned WORD_WIDTH = 32;
    localparam int unsigned DEPTH = 256;
    localparam int unsigned ADDR_WIDTH = $clog2(DEPTH);
    typedef logic [$clog2(DEPTH + 1)-1:0] size_t;

    logic clk;
    logic reset, busy, load_req, load_accept, load_done;
    size_t load_size;
    logic bank_load_req, bank_load_grant, bank_load_bank, bank_load_done;
    logic data_valid, data_ready;
    logic buffer_wen, buffer_wbank, buffer_wlane;
    logic [ADDR_WIDTH-1:0] buffer_waddr;
    logic [WORD_WIDTH-1:0] data, buffer_wdata;

    operand_packer #(
        .ELEM_WIDTH(WORD_WIDTH), .LANE_COUNT(1), .MEM_WORD_WIDTH(WORD_WIDTH),
        .K_DEPTH(DEPTH), .BUFFER_COUNT(2)
    ) dut (
        .clk, .reset, .load_req, .load_accept, .load_size, .load_done, .busy,
        .bank_load_req, .bank_load_grant, .bank_load_bank, .bank_load_done,
        .data_valid, .data, .data_ready, .buffer_wen, .buffer_wlane,
        .buffer_wbank, .buffer_waddr, .buffer_wdata
    );

    initial clk = 0;
    always #5 clk = ~clk;

    task automatic start_load(input size_t size, input logic bank);
        @(negedge clk);
        load_size = size;
        load_req = 1;
        #1;
        if (load_accept !== 1'b1) $fatal(1, "load request was not accepted");
        @(negedge clk);
        load_req = 0;

        wait (bank_load_req === 1'b1);
        @(negedge clk);
        bank_load_bank = bank;
        bank_load_grant = 1;
        @(negedge clk);
        bank_load_grant = 0;
        wait (data_ready === 1'b1);
    endtask

    task automatic send_word(input logic [WORD_WIDTH-1:0] word,
                             input logic [ADDR_WIDTH-1:0] addr, input logic bank);
        @(negedge clk);
        data = word;
        data_valid = 1;
        #1;
        if (buffer_wen !== 1'b1 || buffer_wlane !== 1'b0 ||
            buffer_wbank !== bank || buffer_waddr !== addr || buffer_wdata !== word)
            $fatal(1, "Bank %0b address %0d expected %h, got wen=%b lane=%b bank=%b addr=%0d data=%h",
                   bank, addr, word, buffer_wen, buffer_wlane, buffer_wbank, buffer_waddr, buffer_wdata);
        @(negedge clk);
        data_valid = 0;
    endtask

    task automatic check_done;
        wait (load_done === 1'b1);
        #1;
        if (bank_load_done !== 1'b1) $fatal(1, "bank_load_done missing");
        @(posedge clk);
        #1;
        if ({load_done, bank_load_done} !== 2'b00)
            $fatal(1, "Completion must be a single cycle");
    endtask

    initial begin
        load_req = 0;
        load_size = '0;
        bank_load_grant = 0;
        bank_load_bank = 0;
        data_valid = 0;
        data = '0;
        reset = 1;
        repeat (3) @(posedge clk);
        @(negedge clk);
        reset = 0;
        @(posedge clk);
        #1;
        if (busy !== 1'b0) $fatal(1, "busy must be 0 after reset");

        start_load(4, 0);
        send_word(32'h1111_1111, 0, 0);
        send_word(32'h2222_2222, 1, 0);
        // Data remains invalid after send_word. The next address must not advance.
        repeat (3) begin
            @(negedge clk);
            #1;
            if (buffer_wen !== 1'b0 || buffer_waddr !== 8'd2)
                $fatal(1, "Spurious write or address change during data stall");
        end
        send_word(32'h3333_3333, 2, 0);
        send_word(32'h4444_4444, 3, 0);
        check_done();

        start_load(2, 1);
        send_word(32'hAAAA_0001, 0, 1);
        send_word(32'hAAAA_0002, 1, 1);
        check_done();

        $display("TEST_PASS operand_packer_tb");
        $finish;
    end

    initial begin
        #10000;
        $fatal(1, "operand loader timeout");
    end
endmodule
