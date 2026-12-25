`timescale 1ns/1ps

module idma_read_align_tb;
    localparam int SIZES [0:9] = '{4, 8, 12, 24, 64, 68, 128, 2048, 2052, 4100};
    localparam int CASES = 8 * $size(SIZES);
    logic clk, reset, req_valid, req_ready, tvalid, tready, tlast;
    logic [63:0] req_addr, tdata;
    logic [31:0] req_len;
    logic [1:0] resp;
    npu_idma_pkg::rd_cmd_t rd;
    npu_idma_pkg::rd_ret_t ack;
    idma_read_align dut (.*);

    initial begin
        clk = 0;
        forever #5 clk = ~clk;
    end

    assert property (@(posedge clk) disable iff (reset)
        req_valid && !req_ready |=> req_valid && $stable({req_addr,req_len}));
    assert property (@(posedge clk) disable iff (reset)
        ack.tvalid && !rd.tready |=> ack.tvalid && $stable({ack.tdata,ack.tlast,ack.error}));

    // Distinct byte patterns across page boundaries and successive requests.
    function automatic logic [7:0] sample(input logic [63:0] addr);
        return 8'(addr ^ (addr >> 8) ^ (addr >> 16) ^ (addr >> 32));
    endfunction

    initial begin
        int issued, retired, beats, received, bytes, sent, stall_last;
        logic [63:0] base, aligned, expected;
        bit active, fail, randomize_stalls, hold;
        reset = 1; rd = '0; req_ready = 0;
        tvalid = 0; tlast = 0; tdata = 0; resp = 0;
        issued = 0; retired = 0; active = 0; hold = 0;
        repeat (4) @(negedge clk);
        reset = 0;
        while (retired < CASES) begin
            // Present the next logical command immediately, including while
            // the previous command is returning a buffered upper half.
            rd.req_valid = issued < CASES;
            rd.req_addr = 64'h1_0000_0ff8 + 64'(issued)*8192 + (issued[0] ? 4 : 0);
            rd.req_bytes = SIZES[(issued/8) % $size(SIZES)];
            req_ready = !issued[2] || $urandom_range(1) != 0;
            rd.tready = !active || !randomize_stalls ||
                        ((sent+8 < bytes || stall_last == 0) && $urandom_range(2) != 0);
            if (!hold) begin
                tvalid = active && received < beats &&
                         (!randomize_stalls || $urandom_range(2) != 0);
                tlast = tvalid && received == beats-1;
                resp = tlast && fail ? 2'b10 : 2'b00;
                for (int lane=0; lane<8; lane++)
                    tdata[8*lane+:8] = tvalid ? sample(aligned+64'(received)*8+64'(lane)) : 8'hde;
            end

            @(posedge clk);
            if (req_valid !== (!active && rd.req_valid) || ack.req_ready !== (!active && req_ready))
                $fatal(1, "Bad request ownership at %0d", issued);
            if (req_valid && req_ready) begin
                base = rd.req_addr;
                bytes = rd.req_bytes;
                aligned = base & ~64'd7;
                beats = (int'(base[2:0])+bytes+7)/8;
                if (req_addr !== aligned || req_len !== beats-1)
                    $fatal(1, "Request %0d: got %h len=%0d expected %h len=%0d",
                           issued, req_addr, req_len, aligned, beats-1);
                fail = issued[1];
                randomize_stalls = issued[2];
                stall_last = 3;
                received = 0; sent = 0;
                active = 1;
                issued++;
            end
            hold = tvalid && !tready;
            if (tvalid && tready) received++;
            if (ack.error && !ack.tvalid) $fatal(1, "Error outside output stream");
            if (ack.tvalid) begin
                if (!active || sent >= bytes) $fatal(1, "Unrequested output word");
                expected = 0;
                for (int lane=0; lane<8; lane++)
                    if (sent+lane < bytes)
                        expected[8*lane+:8] = sample(base+64'(sent)+64'(lane));
                if (ack.tdata !== expected || ack.tlast !== (sent+8 >= bytes) ||
                    ack.error !== (fail && sent+8 >= bytes))
                    $fatal(1, "Request %0d byte %0d: data=%h expected=%h last=%b error=%b",
                           retired, sent, ack.tdata, expected, ack.tlast, ack.error);
                if (rd.tready) begin
                    sent += 8;
                    if (ack.tlast) begin
                        if (received != beats) $fatal(1, "Incomplete aligned read");
                        retired++;
                        active = 0;
                    end
                end else if (ack.tlast && stall_last > 0) stall_last--;
            end
            @(negedge clk);
        end
        rd = '0; tvalid = 0; req_ready = 1;
        @(posedge clk);
        if (!ack.req_ready || ack.tvalid || req_valid) $fatal(1, "Unexpected final state");
        $display("PASS idma_read_align_tb (%0d requests)", retired);
        $finish;
    end
    initial #1000000 $fatal(1, "Read aligner timeout");
endmodule
