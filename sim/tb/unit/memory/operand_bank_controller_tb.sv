`timescale 1ns/1ps

module operand_bank_controller_tb;
    logic clk;
    logic s_reset, s_load_req, s_load_grant, s_load_bank, s_load_done;
    logic s_compute_req, s_compute_grant, s_compute_bank, s_compute_done, s_release_bank;
    logic d_reset, d_load_req, d_load_grant, d_load_bank, d_load_done;
    logic d_compute_req, d_compute_grant, d_compute_bank, d_compute_done, d_release_bank;

    operand_bank_controller #(.BUFFER_COUNT(1)) dut_single (
        .clk, .reset(s_reset), .load_req(s_load_req), .load_grant(s_load_grant),
        .load_bank(s_load_bank), .load_done(s_load_done), .compute_req(s_compute_req),
        .compute_grant(s_compute_grant), .compute_bank(s_compute_bank),
        .compute_done(s_compute_done), .release_bank(s_release_bank)
    );

    operand_bank_controller #(.BUFFER_COUNT(2)) dut_double (
        .clk, .reset(d_reset), .load_req(d_load_req), .load_grant(d_load_grant),
        .load_bank(d_load_bank), .load_done(d_load_done), .compute_req(d_compute_req),
        .compute_grant(d_compute_grant), .compute_bank(d_compute_bank),
        .compute_done(d_compute_done), .release_bank(d_release_bank)
    );

    initial clk = 0;
    always #5 clk = ~clk;

    task automatic check_ping_pong(input logic compute_bank);
        @(negedge clk);
        d_load_done = 0;
        d_compute_done = 0;
        d_compute_req = 1;
        d_load_req = 1;
        #1;
        if (d_compute_grant !== 1'b1 || d_compute_bank !== compute_bank ||
            d_load_grant !== 1'b1 || d_load_bank !== !compute_bank)
            $fatal(1, "Double buffer expected compute bank %b, load bank %b",
                   compute_bank, !compute_bank);

        @(negedge clk);
        d_compute_req = 0;
        d_load_req = 0;
        #1;
        if (d_compute_bank !== compute_bank || d_load_bank !== !compute_bank)
            $fatal(1, "Double buffer changed active banks");
    endtask

    initial begin
        s_reset = 1;
        s_load_req = 0;
        s_load_done = 0;
        s_compute_req = 0;
        s_compute_done = 0;
        s_release_bank = 1;
        d_reset = 1;
        d_load_req = 0;
        d_load_done = 0;
        d_compute_req = 0;
        d_compute_done = 0;
        d_release_bank = 1;
        repeat (3) @(posedge clk);

        @(negedge clk);
        s_reset = 0;
        #1;
        if ({s_load_grant, s_compute_grant, s_load_bank, s_compute_bank} !== 4'b0000)
            $fatal(1, "Single buffer not idle after reset");

        // A single bank must serialize loading and computing in both directions.
        @(negedge clk);
        s_load_req = 1;
        #1;
        if (s_load_grant !== 1'b1 || s_load_bank !== 1'b0)
            $fatal(1, "Single buffer did not grant bank 0 for load");
        @(negedge clk);
        s_load_req = 0;
        s_compute_req = 1;
        #1;
        if (s_compute_grant !== 1'b0)
            $fatal(1, "Single buffer started compute while loading");
        @(negedge clk);
        s_compute_req = 0;
        s_load_done = 1;
        @(negedge clk);
        s_load_done = 0;
        s_compute_req = 1;
        #1;
        if (s_compute_grant !== 1'b1 || s_compute_bank !== 1'b0)
            $fatal(1, "Single buffer did not grant the newly loaded tile");

        @(negedge clk);
        s_compute_req = 0;
        s_load_req = 1;
        #1;
        if (s_load_grant !== 1'b0)
            $fatal(1, "Single buffer started a load during compute");

        // Retain once, reuse, then release the tile.
        @(negedge clk);
        s_load_req = 0;
        s_compute_done = 1;
        s_release_bank = 0;
        @(negedge clk);
        s_compute_done = 0;
        s_compute_req = 1;
        #1;
        if (s_compute_grant !== 1'b1 || s_compute_bank !== 1'b0)
            $fatal(1, "Single buffer could not reuse retained tile");
        @(negedge clk);
        s_compute_req = 0;
        s_compute_done = 1;
        s_release_bank = 1;
        @(negedge clk);
        s_compute_done = 0;
        s_load_req = 1;
        #1;
        if (s_load_grant !== 1'b1 || s_load_bank !== 1'b0)
            $fatal(1, "Single buffer did not release bank 0");
        s_load_req = 0;

        repeat (2) @(posedge clk);
        @(negedge clk);
        d_reset = 0;
        @(negedge clk);
        d_load_req = 1;
        #1;
        if (d_load_grant !== 1'b1 || d_load_bank !== 1'b0)
            $fatal(1, "Double buffer did not grant bank 0 for first load");
        @(negedge clk);
        d_load_req = 0;
        d_load_done = 1;

        // Load bank 1 while consuming bank 0, with staggered completions.
        check_ping_pong(0);
        @(negedge clk);
        d_load_done = 1;
        @(negedge clk);
        d_load_done = 0;
        d_compute_done = 1;

        // Reverse roles, then complete both operations together.
        check_ping_pong(1);
        d_load_done = 1;
        d_compute_done = 1;
        @(posedge clk);
        #1;
        d_load_done = 0;
        d_compute_done = 0;
        $display("TEST_PASS operand_bank_controller_tb");
        #20;
        $finish;
    end

    initial begin
        #20000;
        $fatal(1, "Timeout: operand_bank_controller test did not finish");
    end

    initial begin
        $dumpfile("operand_bank_controller_tb.vcd");
        $dumpvars(0, operand_bank_controller_tb);
    end
endmodule
