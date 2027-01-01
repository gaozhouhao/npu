`timescale 1ns/1ps

// Exercise the real CBUF -> iDMA request boundary. Only the AXI slave and
// the engine consuming the filled SRAM are modeled here.
module conv_buf_idma_tb;
    logic clk, reset, start, weight_outer, ready, launch, done, failed, engine_done;
    logic [31:0] iw, ic, oc, oc_tile, m_offset, n_offset, m_count, n_count;
    logic [63:0] a_base, b_base;
    logic [63:0] s_addr, s_data, araddr, rdata;
    logic [31:0] s_len;
    logic s_id, s_valid, s_ready, s_rvalid, s_rready, s_last, s_rid;
    logic [1:0] s_resp;
    logic [7:0] arlen;
    logic arid, arvalid, arready, rvalid, rready, rlast;
`ifdef NPU_FLEXCROSS
    // Loop back the L1M port in this unit test. The system tests
    // exercise the same tagged packets through the real crossbar.
    logic [2:0] dest;
    logic [127:0] data;
    logic valid, last, fill_ready;
    logic bg_busy, bg_error;
    always @(posedge clk) if (!reset) assert (!bg_busy && !bg_error);
    always @(posedge clk) if (!reset && valid)
        assert (dest == 3'd4 && data[127]);
`endif

    always #5 clk = !clk;
    conv_buf #(.BANKS(8), .BANK_BYTES(4096), .MAX_BEATS(64)) dut (
        .clk, .reset, .enable(1'b1), .start, .weight_outer,
        .pe_active(1'b0), .report_done(1'b0), .data_banks(4'd2),
        .logical_k(ic), .mac_fires('0), .ih(1), .iw, .ic, .kh(1),
        .stride_h(1), .pad_top(0), .oh(1), .ow(iw), .oc, .b_stride(ic),
        .tile_h(1), .oc_tile, .a_base, .b_base, .ready, .launch, .done, .failed,
        .engine_ready(1'b1), .engine_done, .engine_error(1'b0),
        .m_offset, .n_offset, .m_count, .n_count,
        .s_addr, .s_len, .s_id, .s_valid, .s_rready, .s_ready, .s_rvalid,
        .s_last, .s_data, .s_rid, .s_resp,
`ifdef NPU_FLEXCROSS
        .staged(1'b0), .stage_bytes('0),
        .bg_clear(1'b0), .bg_valid(1'b0), .bg_busy, .bg_error,
        .bg_base('0), .bg_bytes('0), .bg_banks('0),
        .fc_req_dest(3'd4), .fc_rd_dest(dest),
        .fc_rd_valid(valid), .fc_rd_ready(fill_ready), .fc_rd_data(data), .fc_rd_last(last),
        .fc_fill_valid(valid), .fc_fill_ready(fill_ready), .fc_fill_data(data), .fc_fill_last(last),
`endif
        .araddr, .arlen, .arid, .arvalid, .rready, .arready, .rvalid, .rlast,
        .rid(1'b0), .rdata, .rresp(2'b00)
    );

    // Descriptor 1 fills A and B. Descriptor 2 fills adjacent 5 KiB regions
    // for A, the current weight group and the prefetched weight group.
    localparam logic [63:0] BASE [5] = '{'h700, 'h1800, 'h2f00, 'h4300, 'h5700};
    localparam int WORDS [5] = '{128, 1, 640, 640, 640};
    localparam int FIRST_AR [5] = '{0, 2, 3, 7, 10};
    // AXI64 uses naturally aligned 2 KiB pages. In particular, the single
    // 1024-byte request at 0x700 must issue exactly 256 + 768 bytes.
    localparam logic [63:0] AR_ADDR [14] = '{
        'h700, 'h800, 'h1800,
        'h2f00, 'h3000, 'h3800, 'h4000,
        'h4300, 'h4800, 'h5000,
        'h5700, 'h5800, 'h6000, 'h6800
    };
    localparam int AR_WORDS [14] = '{
        32, 96, 1, 32, 256, 256, 96, 160, 256, 224, 32, 256, 256, 96
    };
    function automatic logic [63:0] sample(input logic [63:0] addr);
        return 64'h95ac_0137_e8fa_624b ^ {addr[31:0],addr[63:32]} ^ addr;
    endfunction

    int cycles, requests, bursts, beats, bus_left, stream_left;
    logic [63:0] bus_addr, stream_addr;
    logic stalled, overlap;
    logic [72:0] held_ar;
    assign arready = !reset && bus_left == 0 && cycles%5 >= 2;
    assign rdata = sample(bus_addr);
    assign rlast = bus_left == 1;

    always @(posedge clk) begin
        if (reset) begin
            cycles <= 0; requests <= 0; bursts <= 0; beats <= 0;
            bus_left <= 0; stream_left <= 0; rvalid <= 0;
            stalled <= 0; overlap <= 0;
        end else begin
            cycles <= cycles+1;
            if (cycles > 15000 || failed)
                $fatal(1,"CBUF timeout or error requests=%0d bursts=%0d beats=%0d",
                       requests,bursts,beats);
            if (dut.req_valid && dut.req_ready) begin
                if (requests >= 5 || dut.req_addr !== BASE[requests] ||
                    dut.req_len !== WORDS[requests]-1 || dut.req_id !== 0 ||
                    bursts != FIRST_AR[requests] || bus_left != 0 || stream_left != 0 ||
                    dut.prefetching !== (requests == 4))
                    $fatal(1,"Bad fill %0d addr=%h len=%0d bursts=%0d",
                           requests,dut.req_addr,dut.req_len,bursts);
                stream_addr <= BASE[requests];
                stream_left <= WORDS[requests];
                requests <= requests+1;
            end
            if (dut.tvalid && dut.tready) begin
                if (stream_left == 0 || dut.tdata !== sample(stream_addr) ||
                    dut.tlast !== (stream_left == 1) || {dut.stream_id,dut.stream_resp} !== 3'd0)
                    $fatal(1,"Bad fill stream addr=%h left=%0d",stream_addr,stream_left);
                stream_addr <= stream_addr+8;
                stream_left <= stream_left-1;
                if (dut.prefetching && s_rvalid && s_rready) overlap <= 1;
            end

            // One physical burst at a time. Insert AR and R gaps and keep
            // each response stable until the corresponding R handshake.
            if (stalled && (!arvalid || {arid,araddr,arlen} !== held_ar))
                $fatal(1,"AR changed under backpressure");
            stalled <= arvalid && !arready;
            held_ar <= {arid,araddr,arlen};
            if (arvalid && arready) begin
                if (bursts >= 14 || arid !== 0 || araddr !== AR_ADDR[bursts] ||
                    32'(arlen)+1 != AR_WORDS[bursts] ||
                    32'(araddr[11:0])+(32'(arlen)+1)*8 > 4096)
                    $fatal(1,"Bad AR %0d addr=%h len=%0d",bursts,araddr,arlen);
                bus_addr <= araddr;
                bus_left <= 32'(arlen)+1;
                bursts <= bursts+1;
            end
            if (rvalid && rready) begin
                bus_addr <= bus_addr+8;
                bus_left <= bus_left-1;
                beats <= beats+1;
                rvalid <= !rlast && cycles%4 != 0;
            end else if (!rvalid && bus_left != 0)
                rvalid <= 1;
        end
    end

    task automatic begin_command(input bit large_fill);
        if (!ready) $fatal(1,"CBUF not ready");
        weight_outer = large_fill;
        a_base = large_fill ? BASE[2] : BASE[0];
        b_base = large_fill ? BASE[3] : BASE[1];
        iw = large_fill ? 4 : 128;
        ic = large_fill ? 1280 : 8;
        oc = large_fill ? 8 : 1;
        oc_tile = large_fill ? 4 : 1;
        start = 1;
        @(negedge clk);
        start = 0;
    endtask

    task automatic check_launch(input int fills, group_offset);
        while (!launch) @(negedge clk);
        if (requests != fills || stream_left != 0 || bus_left != 0 ||
            m_offset != 0 || m_count != iw || n_offset != group_offset || n_count != oc_tile)
            $fatal(1,"Unexpected launch requests=%0d n_offset=%0d",requests,n_offset);
        @(negedge clk);
    endtask

    // Read every stored word, including across SRAM bank boundaries. Hold
    // RREADY low periodically and check data and LAST on stalled cycles too.
    task automatic read_local(input int index);
        int word_index;
        s_addr = BASE[index];
        s_len = WORDS[index]-1;
        s_id = index[0];
        s_valid = 1;
        do @(posedge clk); while (!s_ready);
        @(negedge clk);
        s_valid = 0;
        word_index = 0;
        while (word_index < WORDS[index]) begin
            s_rready = cycles%11 != 0;
            @(posedge clk);
            if (!s_rvalid || s_data !== sample(BASE[index]+64'(word_index)*8) ||
                s_rid !== s_id || s_resp !== 0 || s_last !== (word_index == WORDS[index]-1))
                $fatal(1,"Bad local read fill=%0d beat=%0d data=%h",index,word_index,s_data);
            if (s_rready) word_index++;
            @(negedge clk);
        end
        s_rready = 0;
        if (s_rvalid) $fatal(1,"Extra local response");
    endtask

    task automatic finish_tile;
        engine_done = 1;
        @(negedge clk);
        engine_done = 0;
    endtask

    initial begin
        clk = 0; reset = 1; start = 0; engine_done = 0;
        s_valid = 0; s_rready = 0; s_addr = 0; s_len = 0; s_id = 0;
        repeat (4) @(negedge clk);
        reset = 0;
        begin_command(0);
        check_launch(2,0);
        read_local(0);
        read_local(1);
        finish_tile();
        if (!done || requests != 2 || bursts != 3 || beats != 129)
            $fatal(1,"Unexpected traffic for first descriptor");
        @(negedge clk);

        begin_command(1);
        check_launch(4,0);
        read_local(3);
        if (!dut.prefetching || !overlap) $fatal(1,"Missing prefetch overlap");
        finish_tile(); // Retire before prefetch finishes. CBUF must drain it.
        check_launch(5,4);
        read_local(2);
        read_local(4);
        finish_tile();
        if (!done || failed || requests != 5 || bursts != 14 || beats != 2049 ||
            bus_left != 0 || stream_left != 0 || arvalid || rvalid || dut.req_valid)
            $fatal(1,"Unexpected final traffic or missing completion");
        $display("PASS conv_buf_idma_tb requests=%0d bursts=%0d beats=%0d overlap=%b",
                 requests,bursts,beats,overlap);
        $finish;
    end
endmodule
