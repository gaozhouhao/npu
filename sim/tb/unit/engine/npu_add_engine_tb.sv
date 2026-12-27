`timescale 1ns/1ps
// Standalone AXI32 slave. Check the engine side of the width adapter.
module npu_add_engine_tb;
    logic clk, reset, cmd_valid, cmd_ready, busy, done, error;
    logic [63:0] cmd_a_base, cmd_b_base, cmd_c_base, cmd_param_base;
    logic [31:0] cmd_elements;
    logic cmd_relu;
    logic m_axi_arid, m_axi_arvalid, m_axi_arready, m_axi_rid;
    logic m_axi_rlast, m_axi_rvalid, m_axi_rready;
    logic m_axi_awid, m_axi_awvalid, m_axi_awready;
    logic m_axi_wlast, m_axi_wvalid, m_axi_wready, m_axi_bid, m_axi_bvalid, m_axi_bready;
    logic [63:0] m_axi_araddr, m_axi_awaddr;
    logic [7:0] m_axi_arlen, m_axi_awlen;
    logic [2:0] m_axi_arsize, m_axi_awsize;
    logic [1:0] m_axi_arburst, m_axi_awburst, m_axi_rresp, m_axi_bresp;
    logic [31:0] m_axi_rdata, m_axi_wdata;
    logic [3:0] m_axi_wstrb;
    logic [31:0] mem [0:8191], expected [0:63];

    initial begin
        clk = 0;
        forever #5 clk = ~clk;
    end
    npu_add_engine dut (.*);

    // Check that the master holds every request and write beat through stalls.
    assert property (@(posedge clk) disable iff (reset)
        m_axi_arvalid && !m_axi_arready |=> m_axi_arvalid &&
        $stable({m_axi_arid,m_axi_araddr,m_axi_arlen,m_axi_arsize,m_axi_arburst}));
    assert property (@(posedge clk) disable iff (reset)
        m_axi_awvalid && !m_axi_awready |=> m_axi_awvalid &&
        $stable({m_axi_awid,m_axi_awaddr,m_axi_awlen,m_axi_awsize,m_axi_awburst}));
    assert property (@(posedge clk) disable iff (reset)
        m_axi_wvalid && !m_axi_wready |=> m_axi_wvalid &&
        $stable({m_axi_wdata,m_axi_wstrb,m_axi_wlast}));

    // Signed division truncates toward zero. Bias the numerator by half a
    // divisor in the appropriate direction to round ties away from zero.
    function automatic logic [31:0] golden(input logic [31:0] a, b,
                                           input int ma, mb, shift);
        longint total, divisor, q;
        divisor = 64'sd1 <<< shift;
        for (int lane=0; lane<4; lane++) begin
            total = (longint'($signed(a[lane*8 +: 8])) + 11) * ma
                  + (longint'($signed(b[lane*8 +: 8])) - 23) * mb;
            q = (total + (total < 0 ? -divisor/2 : divisor/2)) / divisor - 7;
            if (cmd_relu && q < -7) q = -7;
            if (q > 127) q = 127;
            if (q < -128) q = -128;
            golden[lane*8 +: 8] = q[7:0];
        end
    endfunction

    // AR and AW counts must exactly cover their respective packed arrays.
    // No assumption about which channel's boundary ends a chunk first.
    task automatic run_case(input int test_id);
        int words, ma, mb, shift, first_a, first_b, params;
        int a_words, b_words, p_words, writes, r_left, w_left, beats;
        int read_idx, write_idx, full_a, full_b, full_c, overlap, b_delay;
        bit hold_r, hold_b, b_pending, invalid, expect_error, no_stalls;
        logic [31:0] queued_data;
        bit queued, saw_wvalid, responded;
        int aw_delay;
        words = 48 + test_id % 16;
        if (test_id == 0 || test_id == 28) words = 1;
        if (test_id == 16) words = 64;
        no_stalls = (test_id == 16);
        invalid = test_id inside {[23:25], [35:38]};
        expect_error = test_id inside {[19:25], [29:41]};
        // Vary all page offsets independently, including all five possible
        // splits of the six parameter words. Exercise full 64-bit addresses.
        cmd_param_base = 64'h1_0000_1000;
        cmd_a_base = 64'h1_0000_3000;
        cmd_b_base = 64'h1_0000_5000;
        cmd_c_base = 64'h1_0000_7000;
        if (test_id >= 1 && test_id <= 15) begin
            cmd_param_base -= (1 + 64'(test_id) % 5) * 4;
            cmd_a_base -= 64'(test_id) * 4;
            cmd_b_base -= (1 + (64'(test_id)*7) % 15) * 4;
            cmd_c_base -= 64'(16 - test_id) * 4;
        end
        if (test_id == 17) cmd_c_base = cmd_a_base;
        if (test_id == 18) cmd_c_base = cmd_b_base;
        cmd_elements = words*4;
        if (test_id == 23) cmd_elements = 0;
        if (test_id == 24) cmd_elements -= 1;
        if (test_id == 25) cmd_c_base += 2;
        cmd_relu = test_id[0];
        params = int'(cmd_param_base[14:2]);
        first_a = int'(cmd_a_base[14:2]);
        first_b = int'(cmd_b_base[14:2]);
        ma = 5; mb = 3; shift = 3;
        case (test_id % 6)
            0: shift = 0;
            1: begin ma = 32'h7fffffff; mb = 32'h7ffffffe; shift = 31; end
            2: shift = 62;
            3: shift = 1;
            default: shift = 3;
        endcase
        mem[params] = -11;
        mem[params+1] = 23;
        mem[params+2] = -7;
        mem[params+3] = ma;
        mem[params+4] = mb;
        mem[params+5] = shift;
        for (int i=0; i<words; i++) begin
            mem[first_a+i] = $urandom;
            mem[first_b+i] = $urandom;
            // Cases 4 and 5 hit both signed half ties (+/-20 / 8) and
            // both saturation limits, before and after enabling ReLU.
            if (i == 0 && (test_id == 4 || test_id == 5)) begin
                mem[first_a+i] = 32'h807ff1f9;
                mem[first_b+i] = 32'h807f1717;
            end
            expected[i] = golden(mem[first_a+i],mem[first_b+i],ma,mb,shift);
        end

        case (test_id)
            29: mem[params+3] = -1;
            30: mem[params+4] = -1;
            31: mem[params+5] = 63;
            35: cmd_param_base = -64'd20;
            36: cmd_a_base = -64'd4;
            37: cmd_b_base = -64'd4;
            38: cmd_c_base = -64'd4;
            default: ;
        endcase
        a_words = 0; b_words = 0; p_words = 0; writes = 0;
        full_a = 0; full_b = 0; full_c = 0;
        overlap = 0; b_delay = 0; aw_delay = 0;
        queued = 0; saw_wvalid = 0; responded = 0;
        r_left = 0; w_left = 0; b_pending = 0; hold_r = 0; hold_b = 0;
        read_idx = params; write_idx = int'(cmd_c_base[14:2]);
        cmd_valid = 1;
        do @(posedge clk); while (!cmd_ready);
        @(negedge clk);
        cmd_valid = 0;
        while (!done) begin
            if (!busy || cmd_ready) $fatal(1,"case %0d: idle before done",test_id);
            m_axi_arready = r_left == 0 && (no_stalls || $urandom_range(1) != 0);
            // Make the previous write fail while the next AR is stalled.
            if (test_id == 41 && b_words == 16 && !responded) m_axi_arready = 0;
            m_axi_awready = w_left == 0 && !b_pending && (no_stalls || $urandom_range(1) != 0);
            m_axi_wready = w_left != 0 && (no_stalls || $urandom_range(1) != 0);
            // 27 waits for WVALID before accepting AW and the first W
            // together. 28 buffers the only W beat four clocks before AW.
            if (test_id == 27) begin
                m_axi_awready = m_axi_awready && saw_wvalid;
                if (m_axi_awready && m_axi_awvalid) m_axi_wready = 1;
            end
            if (test_id == 28) begin
                m_axi_wready = !queued && writes == 0;
                m_axi_awready = queued && aw_delay == 0;
            end
            m_axi_rvalid = hold_r || (r_left != 0 && (no_stalls || $urandom_range(2) != 0));
            if (!hold_r) m_axi_rdata = mem[read_idx];
            m_axi_rlast = r_left == 1 || (test_id == 39 && read_idx == first_b+7);
            m_axi_rresp = ((test_id == 19 && read_idx == first_a+7) ||
                           (test_id == 32 && read_idx == first_b+3) ||
                           (test_id == 33 && read_idx == first_b+15) ||
                           (test_id == 34 && read_idx == first_a+18)) ? 2'b10 : 0;
            m_axi_rid = test_id == 20 && read_idx == params+2;
            m_axi_bvalid = hold_b || (b_pending && b_delay == 0 &&
                                      (no_stalls || $urandom_range(2) == 0));
            m_axi_bresp = (test_id == 21 || test_id == 41) ? 2'b10 : 0;
            m_axi_bid = test_id == 22;

            @(posedge clk);
            if (b_delay > 0) b_delay--;
            if (aw_delay > 0) aw_delay--;
            if (m_axi_wvalid) saw_wvalid = 1;
            if (queued && m_axi_wvalid) $fatal(1,"extra W beat while awaiting AW");
            hold_r = m_axi_rvalid && !m_axi_rready;
            hold_b = m_axi_bvalid && !m_axi_bready;
            if (invalid && (m_axi_arvalid || m_axi_awvalid || m_axi_wvalid))
                $fatal(1,"case %0d: AXI traffic on invalid command",test_id);
            if (m_axi_arvalid && m_axi_arready) begin
                beats = int'(m_axi_arlen)+1;
                if (m_axi_arid || m_axi_arsize != 2 || m_axi_arburst != 1 || beats > 16 ||
                    int'(m_axi_araddr[11:0])+beats*4 > 4096)
                    $fatal(1,"case %0d: illegal AR %h beats=%0d",test_id,m_axi_araddr,beats);
                if (m_axi_araddr == cmd_param_base+64'(p_words)*4 && p_words+beats <= 6)
                    p_words += beats;
                else if (m_axi_araddr == cmd_a_base+64'(a_words)*4 && a_words+beats <= words) begin
                    a_words += beats;
                    if (beats == 16) full_a++;
                end else if (m_axi_araddr == cmd_b_base+64'(b_words)*4 && b_words+beats <= words) begin
                    b_words += beats;
                    if (beats == 16) full_b++;
                end else $fatal(1,"case %0d: out of order or excessive AR %h",test_id,m_axi_araddr);
                read_idx = int'(m_axi_araddr[14:2]);
                r_left = beats;
                if (test_id == 40 && m_axi_araddr == cmd_a_base) r_left++; // late RLAST
            end
            if (m_axi_rvalid && m_axi_rready) begin
                // Count simultaneous beat handshakes, not just pending bursts.
                if (read_idx >= first_a && read_idx < first_a+words &&
                    m_axi_wvalid && m_axi_wready) overlap++;
                r_left = m_axi_rlast ? 0 : r_left-1;
                read_idx++;
            end
            if (m_axi_awvalid && m_axi_awready) begin
                beats = int'(m_axi_awlen)+1;
                if (m_axi_awid || m_axi_awsize != 2 || m_axi_awburst != 1 || beats > 16 ||
                    int'(m_axi_awaddr[11:0])+beats*4 > 4096 || writes+beats > words ||
                    m_axi_awaddr != cmd_c_base+64'(writes)*4)
                    $fatal(1,"case %0d: illegal AW %h beats=%0d",test_id,m_axi_awaddr,beats);
                if (beats == 16) full_c++;
                if (queued) begin
                    mem[write_idx] = queued_data;
                    queued = 0;
                    writes++;
                    b_pending = 1;
                end else w_left = beats;
            end
            if (m_axi_wvalid && m_axi_wready) begin
                if (m_axi_wlast !== (w_left == 1 || test_id == 28) || m_axi_wstrb !== 4'hf)
                    $fatal(1,"case %0d: incorrect WLAST or WSTRB",test_id);
                if (!expect_error && m_axi_wdata !== expected[writes])
                    $fatal(1,"case %0d word %0d: got %h expected %h",
                           test_id,writes,m_axi_wdata,expected[writes]);
                if (m_axi_wlast) saw_wvalid = 0;
                if (test_id == 28) begin
                    queued_data = m_axi_wdata;
                    queued = 1;
                    aw_delay = 4;
                end else begin
                    mem[write_idx] = m_axi_wdata;
                    write_idx++;
                    writes++;
                    w_left--;
                    b_pending = m_axi_wlast;
                    // Delay even the final response past the point where
                    // the next read could have finished.
                    if ((test_id == 26 || test_id == 34) && m_axi_wlast) b_delay = 96;
                end
            end
            if (m_axi_bvalid && m_axi_bready) begin
                b_pending = 0;
                responded = 1;
            end
            @(negedge clk);
        end
        if (busy || m_axi_arvalid || m_axi_awvalid || m_axi_wvalid ||
            r_left != 0 || w_left != 0 || queued || b_pending || error !== expect_error)
            $fatal(1,"case %0d: early done or unexpected error=%b",test_id,error);
        if (!expect_error && (p_words != 6 || a_words != words || b_words != words || writes != words))
            $fatal(1,"case %0d: incomplete word counts %0d %0d %0d %0d",
                   test_id,p_words,a_words,b_words,writes);
        if (test_id inside {20, [29:31]} && (p_words != 6 || a_words != 0 || b_words != 0 || writes != 0))
            $fatal(1,"case %0d: operand traffic after bad parameters",test_id);
        if (test_id inside {19,40} && (a_words != 16 || b_words != 0 || writes != 0))
            $fatal(1,"case %0d: continued after first A fault",test_id);
        if (test_id inside {32,33,39} && (a_words != 16 || b_words != 16 || writes != 0))
            $fatal(1,"case %0d: wrote a failed B chunk",test_id);
        if (test_id inside {21,22,34,41} && (a_words != 32 || b_words != 16 || writes != 16))
            $fatal(1,"case %0d: wrong overlap drain counts A=%d B=%d W=%d",test_id,a_words,b_words,writes);
        if (test_id == 16 && (full_a != 4 || full_b != 4 || full_c != 4))
            $fatal(1,"aligned transfer did not use full 16-beat bursts");
        if (test_id == 16) begin
            if (overlap == 0) $fatal(1,"A reads did not overlap C writes");
            $display("Aligned A read/C write overlap: %0d beats",overlap);
        end
        m_axi_rvalid = 0;
        m_axi_bvalid = 0;
    endtask

    initial begin
        reset = 1;
        cmd_valid = 0;
        repeat (3) @(negedge clk);
        reset = 0;
        // Present the next command immediately, including after errors.
        for (int n=0; n<=42; n++) run_case(n);
        $display("TEST_PASS npu_add_engine_tb (43 commands)");
        $finish;
    end
    initial #1000000 $fatal(1,"npu_add_engine_tb timeout");
endmodule
