`timescale 1ns/1ps

module npu_command_reader_tb;
    localparam int unsigned DESC_COUNT_WIDTH = 4;
    logic clk;
    logic reset, start, busy, done, error;
    logic [63:0] desc_base;
    logic [DESC_COUNT_WIDTH-1:0] desc_count;
    logic mem_read_req, mem_read_ready, mem_read_valid;
    logic [63:0] mem_read_addr;
    logic [31:0] mem_read_data;
    logic cmd_valid, cmd_ready, exec_done;
    npu_command_pkg::descriptor_t cmd;

    npu_command_reader #(.DESC_COUNT_WIDTH(DESC_COUNT_WIDTH)) dut (
        .clk, .reset, .start, .desc_base, .desc_count, .busy, .done, .error,
        .mem_read_req, .mem_read_addr, .mem_read_ready, .mem_read_valid,
        .mem_read_data, .mem_read_error(1'b0), .cmd, .cmd_valid, .cmd_ready,
        .cmd_reject(1'b0), .exec_done, .exec_error(1'b0)
    );

    initial clk = 0;
    always #5 clk = ~clk;

    // Two raw descriptors. Check their word layout independently of the DUT's struct cast.
    logic [31:0] mem [0:31];
    logic read_pending;
    logic [63:0] read_addr_q;
    assign mem_read_ready = !reset;
    always_ff @(posedge clk) begin
        if (reset) begin
            read_pending <= 0;
            read_addr_q <= '0;
            mem_read_valid <= 0;
            mem_read_data <= '0;
        end else begin
            read_pending <= mem_read_req && mem_read_ready;
            if (mem_read_req && mem_read_ready)
                read_addr_q <= mem_read_addr;

            mem_read_valid <= read_pending;
            if (read_pending) begin
                if (read_addr_q < 64'h1000 || read_addr_q > 64'h107c || read_addr_q[1:0] != 0)
                    $fatal(1, "Invalid descriptor read at 0x%h", read_addr_q);
                mem_read_data <= mem[read_addr_q[6:2]];
            end
        end
    end

    task automatic check_descriptor(input int index);
        int base;
        base = 16 * index;
        if (cmd_valid !== 1'b1)
            $fatal(1, "Descriptor %0d dropped before acceptance", index);
        if ({cmd.flags, cmd.opcode} !== mem[base])
            $fatal(1, "Descriptor %0d opcode/flags mismatch", index);
        if (cmd.m !== mem[base+1] || cmd.n !== mem[base+2] || cmd.k !== mem[base+3])
            $fatal(1, "Descriptor %0d dimensions mismatch", index);
        if (cmd.a_base !== {mem[base+5], mem[base+4]} ||
            cmd.b_base !== {mem[base+7], mem[base+6]} ||
            cmd.c_base !== {mem[base+9], mem[base+8]})
            $fatal(1, "Descriptor %0d base address mismatch", index);
        if (cmd.a_stride !== mem[base+10] || cmd.b_stride !== mem[base+11] ||
            cmd.c_stride !== mem[base+12])
            $fatal(1, "Descriptor %0d stride mismatch", index);
        if (cmd.param_base !== {mem[base+14], mem[base+13]} || cmd.pool_config !== mem[base+15])
            $fatal(1, "Descriptor %0d parameter or pool config mismatch", index);
    endtask

    task automatic execute(input int index, ready_delay, exec_delay);
        wait (cmd_valid === 1'b1);
        #1;
        check_descriptor(index);
        repeat (ready_delay) begin
            @(posedge clk);
            #1;
            check_descriptor(index);
        end
        @(negedge clk);
        cmd_ready = 1;
        @(negedge clk);
        cmd_ready = 0;
        repeat (exec_delay) begin
            @(posedge clk);
            #1;
            if (cmd_valid !== 1'b0 || done !== 1'b0)
                $fatal(1, "Reader advanced before descriptor %0d finished", index);
        end
        @(negedge clk);
        exec_done = 1;
        @(negedge clk);
        exec_done = 0;
    endtask

    initial begin
        reset = 1;
        start = 0;
        cmd_ready = 0;
        exec_done = 0;
        desc_base = 64'h1000;
        desc_count = 2;
        mem = '{
            // Flags/opcode, M/N/K, A/B/C address pairs, strides, parameters, pool config.
            32'h0001_2301, 64, 32, 128, 32'h2000, 0, 32'h3000, 0, 32'h4000, 0,
            128, 32, 128, 32'h1111_1111, 32'h2222_2222, 32'h0301_0203,
            32'h0000_0001, 32, 16, 64, 32'h5000, 0, 32'h6000, 0, 32'h7000, 0,
            64, 16, 64, 32'h3333_3333, 32'h4444_4444, 0
        };
        repeat (3) @(posedge clk);
        @(negedge clk);
        reset = 0;
        @(posedge clk);
        #1;
        if ({busy, done, error} !== 3'b000)
            $fatal(1, "Reader not idle after reset");

        @(negedge clk);
        start = 1;
        @(negedge clk);
        start = 0;
        execute(0, 3, 5);
        execute(1, 0, 3);

        wait (done === 1'b1);
        #1;
        if ({busy, error} !== 2'b00)
            $fatal(1, "Reader still busy or in error at completion");
        @(posedge clk);
        #1;
        if (done !== 1'b0) $fatal(1, "done must be a one-cycle pulse");
        $display("TEST_PASS npu_command_reader_tb");
        $finish;
    end

    initial begin
        #10000;
        $fatal(1, "Descriptor reader timeout");
    end
endmodule
