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
`ifdef NPU_FLEXCROSS
    logic prefetch_ok, next_valid, exec_error, mem_read_error, fail_last;
    logic [63:0] next_addr;
    npu_command_pkg::descriptor_t next_cmd;
`endif

    npu_command_reader #(.DESC_COUNT_WIDTH(DESC_COUNT_WIDTH)) dut (
        .clk, .reset, .start, .desc_base, .desc_count, .busy, .done, .error,
        .mem_read_req, .mem_read_addr, .mem_read_ready, .mem_read_valid,
`ifdef NPU_FLEXCROSS
        .mem_read_data, .mem_read_error, .cmd, .cmd_valid, .cmd_ready,
        .cmd_reject(1'b0), .exec_done, .exec_error,
        .prefetch_ok, .next_addr, .next_cmd, .next_valid
`else
        .mem_read_data, .mem_read_error(1'b0), .cmd, .cmd_valid, .cmd_ready,
        .cmd_reject(1'b0), .exec_done, .exec_error(1'b0)
`endif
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

`ifdef NPU_FLEXCROSS
    int reads;
    logic executing, saw_next;
    npu_command_pkg::descriptor_t issued;
    logic [15:0][31:0] preview;
    assign preview = next_cmd;
    always_ff @(posedge clk) begin
        if (reset || start) begin
            mem_read_error <= 0;
            reads <= 0;
            executing <= 0;
            saw_next <= 0;
        end else begin
            // AXI error arrives one cycle after the last data word.
            mem_read_error <= fail_last && mem_read_valid && read_addr_q == 64'h107c;
            if (mem_read_req && mem_read_ready) begin
                if (mem_read_addr != 64'h1000 + 64'(reads) * 4 || (executing && !prefetch_ok))
                    $fatal(1, "Unexpected descriptor request %0d at %h", reads, mem_read_addr);
                reads <= reads + 1;
            end
            if (cmd_valid && cmd_ready) begin
                executing <= 1;
                issued <= cmd;
            end
            if (executing && (cmd !== issued || cmd_valid || done))
                $fatal(1, "Active descriptor changed or retired early");
            if (exec_done) executing <= 0;
            if (next_valid) begin
                if (!executing || !prefetch_ok || fail_last || next_addr != 64'h1040 || reads != 32)
                    $fatal(1, "Invalid descriptor preview");
                for (int i = 0; i < 16; i++)
                    if (preview[i] !== mem[16+i]) $fatal(1, "Preview word %0d mismatch", i);
                saw_next <= 1;
            end
            if (done && (read_pending || mem_read_valid || mem_read_error))
                $fatal(1, "Descriptor read still outstanding at done");
        end
    end

    task automatic launch(input logic allow_prefetch, inject_error);
        @(negedge clk);
        prefetch_ok = allow_prefetch;
        fail_last = inject_error;
        start = 1;
        @(negedge clk);
        start = 0;
        if (!busy || error || next_valid) $fatal(1, "Reader did not restart cleanly");
    endtask

    task automatic check_done(input logic expect_error, input int expected_reads);
        wait (done);
        #1;
        if (busy || error !== expect_error || reads != expected_reads || cmd_valid || next_valid)
            $fatal(1, "Bad completion, error=%b reads=%0d", error, reads);
    endtask

`endif
    initial begin
        reset = 1;
`ifdef NPU_FLEXCROSS
        prefetch_ok = 1;
        fail_last = 0;
        exec_error = 0;
`endif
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
`ifdef NPU_FLEXCROSS
        // The short first run above retires mid-fetch. Now hold the first
        // job long enough to fill the next slot and check the issue barrier.
        launch(1, 0);
        execute(0, 0, 60);
        if (!saw_next || !cmd_valid) $fatal(1, "Lookahead not available at retirement");
        execute(1, 3, 5);
        check_done(0, 32);

        launch(0, 0);
        execute(0, 0, 60);
        if (reads != 16 || saw_next) $fatal(1, "Unsafe descriptor read before retirement");
        execute(1, 0, 1);
        check_done(0, 32);

        // A failed lookahead never becomes visible. Wait for the current
        // job to retire even when the failing response was the last word.
        launch(1, 1);
        execute(0, 0, 60);
        check_done(1, 32);

        // Fail the running engine while the first lookahead word is in flight.
        launch(1, 0);
        wait (cmd_valid);
        @(negedge clk);
        cmd_ready = 1;
        @(negedge clk);
        cmd_ready = 0;
        wait (read_pending && read_addr_q == 64'h1040);
        @(negedge clk);
        exec_error = 1;
        exec_done = 1;
        @(negedge clk);
        exec_error = 0;
        exec_done = 0;
        if (!mem_read_valid || done) $fatal(1, "Outstanding descriptor read not drained");
        check_done(1, 17);

        launch(1, 0);
        execute(0, 0, 0);
        execute(1, 0, 0);
        check_done(0, 32);
`endif
        $display("TEST_PASS npu_command_reader_tb");
        $finish;
    end

    initial begin
        #10000;
        $fatal(1, "Descriptor reader timeout");
    end
endmodule
