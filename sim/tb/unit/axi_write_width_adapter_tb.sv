`timescale 1ns/1ps
module axi_write_width_adapter_tb;
    logic clk;
    logic reset;
    logic [1:0] s_awid, m_awid, s_bid, m_bid;
    logic [63:0] s_awaddr, m_awaddr;
    logic [7:0] s_awlen, m_awlen;
    logic [2:0] s_awsize, m_awsize;
    logic [1:0] s_awburst, m_awburst;
    logic s_awvalid, s_awready, m_awvalid, m_awready;
    logic [31:0] s_wdata;
    logic [3:0] s_wstrb;
    logic [63:0] m_wdata;
    logic [7:0] m_wstrb;
    logic s_wlast, s_wvalid, s_wready, m_wlast, m_wvalid, m_wready;
    logic [1:0] s_bresp, m_bresp;
    logic s_bvalid, s_bready, m_bvalid, m_bready;

    axi_write_width_adapter #(.ID_WIDTH(2)) dut (.*);
    always #5 clk = !clk;

    int transactions, total_words, total_beats, total_cycles;
    logic [31:0] words [0:255];
    logic [3:0] strobes [0:255];
    logic [63:0] expected_data [0:128];
    logic [7:0] expected_mask [0:128];

    // Mode 0 is stall-free. Mode 1 waits for WVALID before AWREADY.
    // Mode 2 accepts every W before AW. Mode 3 presents W before AWVALID.
    task automatic run_write(input logic [63:0] addr, input int count, input int mode);
        int nin, nout, beats, cycles, lane, response_delay;
        logic [7:0] index;
        logic sent, accepted, finished, hold_aw, hold_w;
        logic [78:0] held_aw;
        logic [72:0] held_w;
        logic [1:0] id;
        logic [63:0] base, byte_addr;
        begin
            base = addr & ~64'd7;
            beats = 1 + int'(((addr + 64'(4*count-1)) - base) / 8);
            id = 2'(transactions);
            for (int i = 0; i < beats; i++) begin
                expected_data[i] = 0;
                expected_mask[i] = 0;
            end
            for (int i = 0; i < count; i++) begin
                words[i] = $urandom;
                strobes[i] = mode == 0 ? 4'hf : 4'($urandom);
                // Reference uses the address of each byte, independent of packing state.
                for (int j = 0; j < 4; j++) begin
                    byte_addr = addr + 64'(4*i+j);
                    index = 8'((byte_addr-base) / 8);
                    lane = int'(byte_addr[2:0]);
                    expected_data[index][lane*8 +: 8] = words[i][j*8 +: 8];
                    expected_mask[index][lane] = strobes[i][j];
                end
            end
            nin = 0;
            nout = 0;
            cycles = 0;
            response_delay = 0;
            sent = 0;
            accepted = 0;
            finished = 0;
            hold_aw = 0;
            hold_w = 0;
            while (!finished) begin
                @(negedge clk);
                s_awvalid = !sent && (mode != 3 || cycles >= 3);
                s_awid = sent ? ~id : id;
                s_awaddr = sent ? ~addr : addr;
                s_awlen = sent ? 8'd0 : 8'(count-1);
                s_awsize = 3'd2;
                s_awburst = 2'b01;
                if (!s_wvalid && nin < count &&
                    (mode == 0 || mode == 3 || $urandom_range(3,0) != 0)) begin
                    s_wvalid = 1;
                    s_wdata = words[nin];
                    s_wstrb = strobes[nin];
                    s_wlast = nin == count-1;
                end
                m_wready = mode == 0 || $urandom_range(2,0) != 0;
                // WVALID is independent of AWREADY. Use a full cycle of delay
                // for this target to register seeing the first WVALID.
                case (mode)
                    0: m_awready = 1;
                    1: m_awready = hold_w || nout != 0;
                    2: m_awready = nout == beats;
                    default: m_awready = $urandom_range(2,0) != 0;
                endcase
                m_bid = id;
                m_bresp = mode == 0 ? 2'b00 : (id[0] ? 2'b10 : 2'b11);
                m_bvalid = accepted && nout == beats;
                s_bready = mode == 0 || response_delay >= 3;
                if (m_bvalid) response_delay++;
                @(posedge clk);
                cycles++;
                if (cycles > 4096)
                    $fatal(1, "Timeout addr=%h words=%0d mode=%0d", addr, count, mode);
                if (hold_aw && (!m_awvalid ||
                    {m_awid,m_awaddr,m_awlen,m_awsize,m_awburst} !== held_aw))
                    $fatal(1, "AW changed under backpressure");
                if (hold_w && (!m_wvalid || {m_wdata,m_wstrb,m_wlast} !== held_w))
                    $fatal(1, "W changed under backpressure");
                hold_aw = m_awvalid && !m_awready;
                hold_w = m_wvalid && !m_wready;
                held_aw = {m_awid,m_awaddr,m_awlen,m_awsize,m_awburst};
                held_w = {m_wdata,m_wstrb,m_wlast};
                if (sent && s_awready) $fatal(1, "More than one outstanding AW");
                if (s_awvalid && s_awready) sent = 1;
                if (m_awvalid) begin
                    if (accepted || m_awid !== id || m_awaddr !== base ||
                        m_awlen !== 8'(beats-1) || m_awsize !== 3'd3 || m_awburst !== 2'b01)
                        $fatal(1, "Bad AW for addr=%h words=%0d", addr, count);
                    if (m_awready) accepted = 1;
                end
                if (m_wvalid) begin
                    if (nout >= beats || m_wstrb !== expected_mask[nout] ||
                        m_wdata !== expected_data[nout] || m_wlast !== (nout == beats-1))
                        $fatal(1, "Bad W addr=%h words=%0d out=%0d", addr, count, nout);
                    if (m_wready) nout++;
                end
                if (s_bvalid !== m_bvalid || (s_bvalid && (s_bid !== id ||
                    s_bresp !== m_bresp || m_bready !== s_bready)))
                    $fatal(1, "Bad B response or backpressure");
                if (s_bvalid && s_bready) begin
                    if (!sent || !accepted || nin != count || nout != beats)
                        $fatal(1, "Premature B response");
                    finished = 1;
                end
                if (s_wvalid && s_wready) begin
                    nin++;
                    // Change source payload only after the DUT has sampled it.
                    #1 s_wvalid = 0;
                end
            end
            if (mode == 0 && cycles != count+2)
                $fatal(1, "Stall-free AW-to-B latency changed");
            if (mode == 0)
                $display("AXI64_WRITE addr=%h words=%0d beats=%0d cycles=%0d",addr,count,beats,cycles);
            total_cycles += cycles;
            total_words += nin;
            total_beats += nout;
            transactions++;
        end
    endtask

    initial begin
        clk = 0;
        reset = 1;
        s_awvalid = 0;
        s_wvalid = 0;
        m_bvalid = 0;
        m_awready = 0;
        m_wready = 0;
        s_bready = 0;
        transactions = 0;
        total_words = 0;
        total_beats = 0;
        total_cycles = 0;
        repeat (3) @(posedge clk);
        @(negedge clk);
        reset = 0;
        run_write(64'h1000, 1, 0);
        run_write(64'h1004, 1, 0);
        run_write(64'h1000, 16, 0);
        run_write(64'h1004, 16, 0);
        run_write(64'h1ffc, 1, 1);
        run_write(64'h1ff4, 3, 2);
        for (int n = 1; n <= 256; n++) begin
            run_write(64'h1_0000_1000, n, 1 + (n % 3));
            run_write(64'h1_0000_1004, n, 1 + ((n+1) % 3));
        end
        $display("PASS axi_write_width_adapter_tb bursts=%0d words=%0d beats=%0d cycles=%0d",
                 transactions, total_words, total_beats, total_cycles);
        $finish;
    end
endmodule
