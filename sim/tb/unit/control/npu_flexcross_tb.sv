`timescale 1ns/1ps

module npu_flexcross_tb #(parameter int PORTS = 5);
    localparam int DEPTH = 4, DATA_WIDTH = 128, IW = $clog2(PORTS);
    logic clk, reset, busy;
    logic [PORTS-1:0] in_valid, in_ready, in_last, out_valid, out_ready, out_last;
    logic [PORTS-1:0][IW-1:0] in_dest, out_src;
    logic [PORTS-1:0][DATA_WIDTH-1:0] in_data, out_data;
    npu_flexcross #(.PORTS(PORTS), .DATA_WIDTH(DATA_WIDTH), .DEPTH(DEPTH)) dut (.*);

    initial clk = 0;
    always #5 clk = ~clk;

    // Per-route reference FIFOs. A grant survives both a stalled first beat
    // and an empty FIFO in the middle of a packet.
    typedef logic [DATA_WIDTH:0] beat_t;
    beat_t expected [PORTS][PORTS][DEPTH];
    int count [PORTS][PORTS];
    int owner [PORTS], cursor [PORTS];
    int pending;

    task automatic offer(input int s, d, input bit last);
        if (in_valid[s]) $fatal(1, "Overwriting stalled input %0d", s);
        if (d < 0 || d >= PORTS) $fatal(1, "Invalid destination %0d", d);
        in_valid[s] = 1;
        in_dest[s] = IW'(d);
        in_data[s] = {$urandom, $urandom, $urandom, $urandom};
        in_last[s] = last;
    endtask

    initial forever begin : scoreboard
        bit active;
        @(posedge clk);
        if (reset) begin
            pending = 0;
            for (int d = 0; d < PORTS; d++) begin
                owner[d] = -1;
                cursor[d] = 0;
                for (int s = 0; s < PORTS; s++) count[s][d] = 0;
            end
        end else begin
            active = pending != 0;
            for (int s = 0; s < PORTS; s++) begin
                active |= owner[s] >= 0;
                if (in_valid[s] && in_ready[s] !== (count[s][in_dest[s]] < DEPTH))
                    $fatal(1, "Incorrect ready on route %0d -> %0d, count=%0d",
                           s, in_dest[s], count[s][in_dest[s]]);
            end
            if (busy !== active) $fatal(1, "busy=%b with %0d queued beats", busy, pending);

            // Use only previously accepted beats. Check the presented head
            // every cycle, including when the sink is not ready.
            for (int d = 0; d < PORTS; d++) begin
                int s;
                s = owner[d];
                for (int i = 0; i < PORTS && s < 0; i++) begin
                    int candidate;
                    candidate = (cursor[d] + i) % PORTS;
                    if (count[candidate][d] != 0) s = candidate;
                end
                if (s < 0 || count[s][d] == 0) begin
                    if (out_valid[d] !== 0) $fatal(1, "Unexpected beat on output %0d", d);
                end else begin
                    if (out_valid[d] !== 1 || out_src[d] !== IW'(s) ||
                        {out_last[d], out_data[d]} !== expected[s][d][0])
                        $fatal(1, "Grant or payload mismatch %0d -> %0d, got src=%0d valid=%b",
                               s, d, out_src[d], out_valid[d]);
                    owner[d] = s;
                    if (out_ready[d]) begin
                        count[s][d]--;
                        for (int i = 0; i < count[s][d]; i++)
                            expected[s][d][i] = expected[s][d][i+1];
                        pending--;
                        if (out_last[d]) begin
                            owner[d] = -1;
                            cursor[d] = (s + 1) % PORTS;
                        end
                    end
                end
            end
            for (int s = 0; s < PORTS; s++)
                if (in_valid[s] && in_ready[s]) begin
                    expected[s][in_dest[s]][count[s][in_dest[s]]] = {in_last[s], in_data[s]};
                    count[s][in_dest[s]]++;
                    pending++;
                end
        end
    end

    task automatic tick;
        logic [PORTS-1:0] accepted;
        @(posedge clk);
        accepted = in_valid & in_ready;
        @(negedge clk);
        // Keep valid, destination and payload unchanged until accepted.
        in_valid &= ~accepted;
    endtask

    initial begin
        int remaining [PORTS];
        reset = 1;
        in_valid = '0;
        in_dest = '0;
        in_last = '0;
        in_data = '0;
        out_ready = '0;
        repeat (2) tick();
        reset = 0;

        // Fill all routes, then hold a fifth beat at each blocked source.
        for (int offset = 0; offset < PORTS; offset++)
            repeat (DEPTH) begin
                for (int s = 0; s < PORTS; s++) offer(s, (s + offset) % PORTS, 1);
                tick();
            end
        for (int s = 0; s < PORTS; s++) offer(s, s, 1);
        repeat (3) tick();
        // Simultaneous grants on all outputs, one turn per contender in each round.
        out_ready = '1;
        repeat (PORTS*DEPTH + 2) tick();
        if (busy || |in_valid) $fatal(1, "Full matrix did not drain at line rate");

        // The last source pauses mid-packet. A competing packet must wait for last.
        offer(PORTS-1, 0, 0);
        repeat (3) tick();
        offer(1, 0, 1);
        repeat (3) tick();
        offer(PORTS-1, 0, 1);
        repeat (4) tick();

        // Flush an open packet, a waiting competitor and a stalled output.
        offer(2, 0, 0);
        repeat (2) tick();
        out_ready = '0;
        offer(1, 0, 1);
        offer(PORTS-1, 2, 1);
        repeat (2) tick();
        reset = 1;
        tick();
        reset = 0;
        tick();

        // Random packets may exceed FIFO depth. Stop starting packets for
        // the final cycles and release every sink to guarantee a full drain.
        remaining = '{default:0};
        for (int cycle = 0; cycle < 1200; cycle++) begin
            out_ready = cycle < 1000 ? PORTS'($urandom) : '1;
            for (int s = 0; s < PORTS; s++) begin
                if (in_valid[s] || (cycle < 1000 && $urandom_range(3) == 0)) continue;
                if (remaining[s] == 0) begin
                    if (cycle >= 1000) continue;
                    remaining[s] = $urandom_range(8, 1);
                    in_dest[s] = IW'($urandom_range(PORTS-1));
                end
                remaining[s]--;
                offer(s, int'(in_dest[s]), remaining[s] == 0);
            end
            tick();
        end
        if (pending != 0 || |in_valid || busy) $fatal(1, "Router did not drain");
        $display("TEST_PASS npu_flexcross_tb");
        $finish;
    end
endmodule
