`timescale 1ns/1ps

// The second command always reads the first command's output. Only its
// descriptor and independent weights may be read before completion.
module flexcross_prefetch_npu_tb;
    import npu_command_pkg::*;
    localparam int DESC='h100, PARAM='h300, A='h1000, B='h2000, W='h3000;
    localparam int SUM='h4000, N=4096, INPUT_BASE=SUM+64, OUT='h6000;
    logic clk=0, reset=1, start=0, busy, done, error;
    always #5 clk = !clk;
    logic [63:0] desc_base;
    logic signed [31:0] acc_out [4][4];
    logic m_axi_arid, m_axi_rid, m_axi_awid, m_axi_bid;
    logic [63:0] m_axi_araddr, m_axi_awaddr, m_axi_rdata, m_axi_wdata;
    logic [7:0] m_axi_arlen, m_axi_awlen, m_axi_wstrb;
    logic [2:0] m_axi_arsize, m_axi_awsize;
    logic [1:0] m_axi_arburst, m_axi_awburst, m_axi_rresp, m_axi_bresp;
    logic m_axi_arvalid, m_axi_arready, m_axi_rlast, m_axi_rvalid, m_axi_rready;
    logic m_axi_awvalid, m_axi_awready, m_axi_wlast, m_axi_wvalid, m_axi_wready;
    logic m_axi_bvalid, m_axi_bready;
    npu_top #(.K_TILE_SIZE(16)) dut (
        .clk, .reset, .start, .desc_base, .desc_count(16'd2), .busy, .done, .error, .acc_out,
        .m_axi_arid, .m_axi_araddr, .m_axi_arlen, .m_axi_arsize, .m_axi_arburst,
        .m_axi_arvalid, .m_axi_arready, .m_axi_rid, .m_axi_rdata, .m_axi_rresp,
        .m_axi_rlast, .m_axi_rvalid, .m_axi_rready, .m_axi_awid, .m_axi_awaddr,
        .m_axi_awlen, .m_axi_awsize, .m_axi_awburst, .m_axi_awvalid, .m_axi_awready,
        .m_axi_wdata, .m_axi_wstrb, .m_axi_wlast, .m_axi_wvalid, .m_axi_wready,
        .m_axi_bid, .m_axi_bresp, .m_axi_bvalid, .m_axi_bready
    );
    typedef enum {INDEPENDENT, WEIGHTS_ALIAS, DESC_ALIAS, B_FAULT, FREE_BANK, BUSY_BANK,
                  POOL_LATE, POOL_FAULT} test_t;
    test_t scenario;
    logic [1:0] ram_rresp, ram_bresp;
    logic ram_rvalid;
    // Hold the final weight beat until the resident MaxPool has completed.
    wire hold_tail = scenario == POOL_LATE && ram.rd_addr == 64'(W)+24 && dut.pool_busy;
    axi_memory_model #(.WRITE_DATA_WIDTH(64)) ram (
        .m_axi_rresp(ram_rresp), .m_axi_bresp(ram_bresp), .m_axi_rvalid(ram_rvalid),
        .m_axi_rready(m_axi_rready && !hold_tail), .*
    );
    assign m_axi_rvalid = ram_rvalid && !hold_tail;
    assign m_axi_bresp = scenario == POOL_FAULT && ram.wr_addr == 64'(SUM)+127*8 ? 2'b10 : ram_bresp;
    // SLVERR on the second beat, propagated by iDMA on the transfer tail.
    assign m_axi_rresp = scenario == B_FAULT && ram.rd_addr == 64'(W)+8 ? 2'b10 : ram_rresp;
    wire first_active = dut.add_busy || dut.pool_busy || (dut.executor_busy && dut.cmd.c_base == 64'(SUM));
    wire first_compute = dut.add_busy || dut.pool_busy || (dut.engine_busy && dut.cmd.c_base == 64'(SUM));
    int weight_base, weight_beats, early_fills;
    bit early_desc, early_weights, injected;
    always @(posedge clk) begin
        if (reset || start) begin
            weight_beats <= 0;
            early_fills <= 0;
            early_desc <= 0;
            early_weights <= 0;
            injected <= 0;
        end else begin
            if (m_axi_rvalid && m_axi_rready && m_axi_rresp != 0) injected <= 1;
            if (m_axi_bvalid && m_axi_bready && m_axi_bresp != 0) injected <= 1;
            if (scenario inside {B_FAULT, POOL_FAULT} && m_axi_awvalid && m_axi_awaddr >= 64'(OUT))
                $fatal(1,"Conv write after failed prefetch");
            if (scenario == POOL_LATE && dut.pool_done && (!dut.bg_busy || dut.task_completion.valid))
                $fatal(1,"Did not wait for the last P4 beat");
            if (m_axi_arvalid && m_axi_arready) begin
                if (m_axi_araddr >= desc_base+64 && m_axi_araddr < desc_base+128 && first_active)
                    early_desc <= 1;
                if (m_axi_araddr >= 64'(weight_base) && m_axi_araddr < 64'(weight_base)+32) begin
                    weight_beats <= weight_beats + int'(m_axi_arlen) + 1;
                    if (first_active) early_weights <= 1;
                end
                if (m_axi_araddr == 64'(INPUT_BASE) && first_active)
                    $fatal(1,"Conv consumed previous output before completion");
            end
            if (first_compute && dut.rx_valid[4] && dut.rx_ready[4] && dut.rx_data[4][127])
                early_fills <= early_fills+1;
        end
    end

    function automatic int signed at_byte(input int address);
        return int'($signed(ram.mem[address/4][8*(address%4)+:8]));
    endfunction

    task automatic run_case(input test_t which);
        descriptor_t first_cmd, conv_cmd;
        bit first_conv, first_pool, expect_load, fault;
        int d, expected, cycles;
        scenario = which;
        first_conv = which == FREE_BANK || which == BUSY_BANK;
        first_pool = which inside {POOL_LATE, POOL_FAULT};
        expect_load = first_pool || which inside {INDEPENDENT, B_FAULT, FREE_BANK};
        fault = which inside {B_FAULT, POOL_FAULT};
        d = which == DESC_ALIAS ? SUM+N-128 : DESC;
        desc_base = 64'(d);
        weight_base = which == WEIGHTS_ALIAS ? SUM+N-32 : W;
        for (int i=0; i<N; i++) begin
            ram.mem[(A+i)/4][8*(i%4)+:8] = 8'(i%13-6);
            ram.mem[(B+i)/4][8*(i%4)+:8] = 8'(i%7-3);
        end
        for (int i=0; i<32; i++) ram.mem[(W+i)/4][8*(i%4)+:8] = 8'(i%9-4);
        for (int i=0; i<6; i++) ram.mem[PARAM/4+i] = (i==3 || i==4) ? 1 : 0;
        for (int i=0; i<N/4; i++) ram.mem[SUM/4+i] = 'ha5a5_a5a5;
        for (int i=0; i<16; i++) ram.mem[OUT/4+i] = 'ha5a5_a5a5;
        first_cmd = '0;
        first_cmd.opcode=OP_ADD; first_cmd.m=N;
        first_cmd.a_base=64'(A); first_cmd.b_base=64'(B);
        first_cmd.c_base=64'(SUM); first_cmd.param_base=64'(PARAM);
        if (first_pool) begin
            first_cmd.opcode=OP_MAXPOOL; first_cmd.m=1; first_cmd.n=128; first_cmd.k=8;
            first_cmd.pool_config='h0101_0201;
            first_cmd.b_base=0; first_cmd.param_base=0;
        end else if (first_conv) begin
            // Identity Conv keeps A in bank 0 and B in bank 1 for 128 pixels.
            first_cmd.opcode=OP_CONV; first_cmd.flags=24'ha51102;
            first_cmd.m=128; first_cmd.n=8; first_cmd.k=8;
            first_cmd.a_stride='h0080_0001; first_cmd.b_stride='h0101_0008; first_cmd.c_stride='h0101;
            ram.mem[PARAM/4]=1;
            for (int i=0; i<64; i++) ram.mem[(B+i)/4][8*(i%4)+:8] = 8'(i/8 == i%8);
        end
        // Buffered 1x1 Conv over four pixels, eight inputs and four outputs.
        conv_cmd = '0;
        conv_cmd.opcode=OP_CONV; conv_cmd.flags=which == FREE_BANK ? 24'ha52100 : 24'ha51100;
        conv_cmd.m=4; conv_cmd.n=4; conv_cmd.k=8;
        conv_cmd.a_base=64'(INPUT_BASE); conv_cmd.b_base=64'(weight_base); conv_cmd.c_base=64'(OUT);
        conv_cmd.a_stride='h0004_0001; conv_cmd.b_stride='h0101_0008; conv_cmd.c_stride='h0101;
        for (int i=0; i<16; i++) begin
            ram.mem[d/4+i] = first_cmd[i*32+:32];
            if (which == DESC_ALIAS) begin
                // ADD generates the next descriptor in its final 64 bytes.
                ram.mem[(A+N-64)/4+i] = conv_cmd[i*32+:32];
                ram.mem[(B+N-64)/4+i] = 0;
            end else ram.mem[d/4+16+i] = conv_cmd[i*32+:32];
        end
        start = 1;
        @(negedge clk);
        start = 0;
        cycles = 0;
        while (!done) begin
            @(negedge clk);
            cycles++;
        end
        if (busy || error !== fault || injected != fault || ram.rd_active || ram.wr_active || m_axi_bvalid)
            $fatal(1,"Bad completion in %s",which.name());
        if (early_desc != (which != DESC_ALIAS) || early_weights != expect_load ||
            weight_beats != 4 || early_fills != (which == POOL_LATE ? 3 : early_weights ? 4 : 0))
            $fatal(1,"%s mismatch early_desc=%b early_weights=%b B_beats=%0d early_P4=%0d",
                   which.name(),early_desc,early_weights,weight_beats,early_fills);
        for (int i=0; i<(first_pool ? 127*8 : first_conv ? 128*8 : N); i++) begin
            expected = at_byte(A+i);
            if (first_pool) begin
                if (at_byte(A+i+8) > expected) expected = at_byte(A+i+8);
            end else if (!first_conv) expected += at_byte(B+i);
            if (at_byte(SUM+i) !== expected) $fatal(1,"Bad first result byte %0d in %s",i,which.name());
        end
        for (int m=0; m<4; m++) for (int n=0; n<4; n++) begin
            expected=0;
            for (int k=0; k<8; k++)
                expected += at_byte(INPUT_BASE+m*8+k)*at_byte(weight_base+n*8+k);
            if (ram.mem[OUT/4+m*4+n] !== (fault ? 32'ha5a5_a5a5 : expected))
                $fatal(1,"Bad Conv result (%0d,%0d) in %s",m,n,which.name());
        end
        $display("Prefetch PASS %s early_P4=%0d cycles=%0d",which.name(),early_fills,cycles);
    endtask

    initial begin
        repeat (5) @(negedge clk);
        reset=0;
        run_case(WEIGHTS_ALIAS);
        run_case(DESC_ALIAS);
        run_case(B_FAULT);
        run_case(INDEPENDENT); // Same addresses, no reset after SLVERR.
        run_case(FREE_BANK);
        run_case(BUSY_BANK);
        run_case(POOL_FAULT);
        run_case(POOL_LATE); // Restart on done and retire the LOAD after compute.
        $finish;
    end
    initial #10000000 $fatal(1,"Prefetch timeout");
endmodule
