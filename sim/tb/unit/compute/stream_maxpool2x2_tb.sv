`timescale 1ns/1ps

module stream_maxpool2x2_tb #(
    parameter int unsigned COLS = 8,
    parameter int unsigned OUTPUT_FIFO_DEPTH = 16
);
    parameter int unsigned LINE_WORDS = 64*(COLS/4);
    logic clk = 1'b0;
    always #5 clk = ~clk;
    logic reset, start;
    logic [31:0] cfg_input_h, cfg_input_w, cfg_channels, cfg_pool_config;
    logic [63:0] cfg_output_base;
    logic in_valid, in_ready;
    logic [COLS*8-1:0] in_data;
    logic [31:0] in_spatial_index, in_channel_base;
    logic busy, error;
    logic [0:0] awid, bid;
    logic [63:0] awaddr;
    logic [7:0] awlen;
    logic [2:0] awsize;
    logic [1:0] awburst, bresp;
    logic awvalid, awready, wvalid, wready, wlast, bvalid, bready;
`ifdef NPU_IDMA
    localparam logic [2:0] AXI_SIZE = 3;
    npu_idma_pkg::wr_cmd_t wr;
    npu_idma_pkg::wr_ret_t ack;
`else
    localparam logic [2:0] AXI_SIZE = 2;
`endif
    localparam int AXI_BYTES = 1 << AXI_SIZE;
    logic [AXI_BYTES*8-1:0] wdata;
    logic [AXI_BYTES-1:0] wstrb;

    integer cycle_q, response_delay_q, writes_q;
    logic address_pending_q, response_pending_q;
    logic [63:0] address_q;
    logic previous_aw_stall_q, previous_w_stall_q;
    logic [77:0] previous_aw_q;
    logic [AXI_BYTES*9:0] previous_w_q;
    integer test_h, test_w, test_channels, test_seed, expected_words;
    logic [63:0] expected_output_base;
    bit hold_write_responses;
    integer accepted_inputs_q, accepted_while_held_q, held_stall_cycles_q;
    logic [31:0] expected [0:1023];
    logic seen [0:1023];

    stream_maxpool2x2 #(
        .COLS(COLS), .LINE_WORDS(LINE_WORDS),
        .OUTPUT_FIFO_DEPTH(OUTPUT_FIFO_DEPTH)
    ) dut (.*,
`ifdef NPU_IDMA
        .wr, .ack
    );

    npu_idma_write writer (
        .clk, .reset,
        .req_valid(wr.req_valid), .req_ready(ack.req_ready),
        .req_addr(wr.req_addr), .req_bytes(wr.req_bytes),
        .tdata(wr.tdata), .tkeep(wr.tkeep), .tlast(wr.tlast),
        .tvalid(wr.tvalid), .tready(ack.tready),
        .rsp_valid(ack.rsp_valid), .rsp_error(ack.rsp_error), .rsp_ready(wr.rsp_ready),
`endif
        .m_axi_awid(awid), .m_axi_awaddr(awaddr), .m_axi_awlen(awlen),
        .m_axi_awsize(awsize), .m_axi_awburst(awburst),
        .m_axi_awvalid(awvalid), .m_axi_awready(awready),
        .m_axi_wdata(wdata), .m_axi_wstrb(wstrb),
        .m_axi_wlast(wlast), .m_axi_wvalid(wvalid), .m_axi_wready(wready),
        .m_axi_bid(bid), .m_axi_bresp(bresp),
        .m_axi_bvalid(bvalid), .m_axi_bready(bready)
    );

    assign awready = !address_pending_q && !response_pending_q &&
        (cycle_q % 3 != 0);
    assign wready = address_pending_q && (cycle_q % 4 == 1);
    assign bvalid = response_pending_q && response_delay_q == 0 &&
        !hold_write_responses;
    assign bid = '0;
    assign bresp = 2'b00;

    always @(posedge clk) begin : memory_model
        integer word_index;
        logic [63:0] word_addr;
        logic [31:0] word_data;
        if (reset) begin
            cycle_q <= 0;
            response_delay_q <= 0;
            writes_q <= 0;
            accepted_inputs_q <= 0;
            accepted_while_held_q <= 0;
            held_stall_cycles_q <= 0;
            address_pending_q <= 1'b0;
            response_pending_q <= 1'b0;
            address_q <= 0;
            previous_aw_stall_q <= 1'b0;
            previous_w_stall_q <= 1'b0;
        end else begin
            cycle_q <= cycle_q + 1;
            if (in_valid && in_ready)
                accepted_inputs_q <= accepted_inputs_q + 1;
            if (hold_write_responses && response_pending_q) begin
                if (in_valid && in_ready)
                    accepted_while_held_q <= accepted_while_held_q + 1;
                if (in_valid && !in_ready)
                    held_stall_cycles_q <= held_stall_cycles_q + 1;
                else held_stall_cycles_q <= 0;
            end else held_stall_cycles_q <= 0;
            if (previous_aw_stall_q &&
                (!awvalid || {awid, awaddr, awlen, awsize, awburst} !== previous_aw_q))
                $fatal(1, "AW changed under backpressure");
            if (previous_w_stall_q &&
                (!wvalid || {wdata, wstrb, wlast} !== previous_w_q))
                $fatal(1, "W changed under backpressure");
            previous_aw_stall_q <= awvalid && !awready;
            previous_w_stall_q <= wvalid && !wready;
            previous_aw_q <= {awid, awaddr, awlen, awsize, awburst};
            previous_w_q <= {wdata, wstrb, wlast};

`ifdef NPU_IDMA
            if (wr.req_valid && ack.req_ready && (wr.req_bytes !== 4 || wr.req_addr[1:0] !== 0))
                $fatal(1, "Invalid pooled word descriptor");
            if (wr.tvalid && ack.tready && (wr.tkeep !== 8'h0f || !wr.tlast))
                $fatal(1, "Invalid pooled stream word");
            if (ack.rsp_valid && (!busy || !wr.rsp_ready || ack.rsp_error))
                $fatal(1, "Incorrect pooled write completion");
`endif

            if (awvalid && awready) begin
                if (awid !== 0 || awlen !== 0 || awsize !== AXI_SIZE ||
                    awburst !== 1 || awaddr[AXI_SIZE-1:0] !== 0)
                    $fatal(1, "Invalid output AXI address request");
                address_pending_q <= 1'b1;
                address_q <= awaddr;
            end
            if (wvalid && wready) begin
                if (!wlast) $fatal(1, "Missing output AXI WLAST");
`ifdef NPU_IDMA
                // Reconstruct the logical word address from lane strobes.
                case (wstrb)
                    8'h0f: begin word_addr = address_q;     word_data = wdata[31:0]; end
                    8'hf0: begin word_addr = address_q + 4; word_data = wdata[63:32]; end
                    default: $fatal(1, "Invalid output AXI64 strobes %h", wstrb);
                endcase
`else
                if (wstrb !== 4'hf) $fatal(1, "Invalid output AXI32 strobes");
                word_addr = address_q;
                word_data = wdata;
`endif
                if (word_addr < expected_output_base ||
                    word_addr >= expected_output_base + 64'(expected_words)*4)
                    $fatal(1, "Unexpected output address %h", word_addr);
                word_index = int'((word_addr - expected_output_base) >> 2);
                if (seen[word_index])
                    $fatal(1, "Duplicate output word %0d", word_index);
                if (word_data !== expected[word_index])
                    $fatal(1, "Output %0d: got %h expected %h", word_index,
                        word_data, expected[word_index]);
                seen[word_index] = 1'b1;
                writes_q <= writes_q + 1;
                address_pending_q <= 1'b0;
                response_pending_q <= 1'b1;
                response_delay_q <= (word_index == expected_words-1) ? 37 : 2 + writes_q % 5;
            end
            if ((address_pending_q || response_pending_q) && !busy)
                $fatal(1, "Busy dropped before write response completed");
            if (response_pending_q && response_delay_q > 0)
                response_delay_q <= response_delay_q - 1;
            if (bvalid && bready)
                response_pending_q <= 1'b0;
        end
    end

    function automatic integer sample(
        input integer y, x, channel, seed
    );
        if (seed == 1000)
            return -128 + (y*7 + x*3 + channel*11) % 64;
        return (y*37 + x*19 + channel*11 + seed*23) % 256 - 128;
    endfunction

    function automatic logic [31:0] pool_config(
        input integer kh, kw, sh, sw
    );
        return {8'(sw), 8'(sh), 8'(kw), 8'(kh)};
    endfunction

    task automatic configure(input integer height, width, channels,
                             input logic [31:0] pool,
                             input logic [63:0] base);
        @(negedge clk);
        while (busy) @(negedge clk);
        cfg_input_h = height;
        cfg_input_w = width;
        cfg_channels = channels;
        cfg_pool_config = pool;
        cfg_output_base = base;
        expected_output_base = base;
        start = 1'b1;
        @(negedge clk);
        start = 1'b0;
        #1;
    endtask

    task automatic buffered_response_case;
        integer width, previous_writes, previous_inputs, previous_held_inputs;
        // 1x1 pooling makes every input a known output. The first write's B
        // remains blocked until enough later samples fill all elastic storage.
        width = OUTPUT_FIFO_DEPTH + 16;
        if (width*(COLS/4) > LINE_WORDS)
            $fatal(1, "Insufficient line SRAM for output FIFO stress case");
        test_h = 1;
        test_w = width;
        test_channels = COLS;
        test_seed = 31;
        expected_words = width*(COLS/4);
        for (int index = 0; index < 1024; index++) begin
            expected[index] = 0;
            seen[index] = 0;
        end
        for (int spatial = 0; spatial < width; spatial++)
            for (int channel = 0; channel < COLS; channel++)
                expected[spatial*(COLS/4)+channel/4][(channel%4)*8 +: 8] =
                    8'(sample(0, spatial, channel, test_seed));
        previous_writes = writes_q;
        previous_inputs = accepted_inputs_q;
        previous_held_inputs = accepted_while_held_q;
        hold_write_responses = 1;
        configure(1, width, COLS, pool_config(1, 1, 1, 1), 64'h18000);
        fork
            begin
                send_row(0, 0);
                // Begin the remaining stream only after B is pending, so
                // input progress cannot be credited to earlier AXI latency.
                wait (response_pending_q);
                for (int spatial = 1; spatial < width; spatial++)
                    send_row(spatial, 0);
            end
            begin
                wait (response_pending_q);
                // A stray start and changing pins cannot replace a job whose
                // original output still owns an outstanding write response.
                @(negedge clk);
                if (!busy) $fatal(1, "Pool not busy while first B is held");
                cfg_input_h = 0;
                cfg_input_w = 0;
                cfg_channels = COLS*2;
                cfg_pool_config = pool_config(3, 3, 1, 1);
                cfg_output_base = 64'h1c001;
                start = 1;
                repeat (3) @(negedge clk);
                start = 0;
                // Temporary reducer stalls do not satisfy this condition:
                // with no B response, input must eventually remain blocked.
                wait (held_stall_cycles_q >= 100);
                @(negedge clk);
                if (accepted_inputs_q-previous_inputs < 2 ||
                    accepted_while_held_q == previous_held_inputs)
                    $fatal(1, "Pool input made no progress behind held B: total=%0d held=%0d",
                        accepted_inputs_q-previous_inputs,
                        accepted_while_held_q-previous_held_inputs);
                if (writes_q-previous_writes != 1 || !in_valid || in_ready ||
                    !busy || error)
                    $fatal(1, "Unsafe full-FIFO stall or busy-start corruption");
                repeat (20) begin
                    @(negedge clk);
                    if (in_ready || !busy || error)
                        $fatal(1, "Full output storage failed to backpressure input");
                end
                $display("POOL_FIFO_BACKPRESSURE_PASS depth=%0d accepted=%0d accepted_while_B_held=%0d stalled_cycles=%0d",
                    OUTPUT_FIFO_DEPTH, accepted_inputs_q-previous_inputs,
                    accepted_while_held_q-previous_held_inputs, held_stall_cycles_q);
                hold_write_responses = 0;
            end
        join
        while (busy) @(negedge clk);
        if (error || writes_q-previous_writes != expected_words)
            $fatal(1, "Buffered pool drain lost words or configuration");
        for (int index = 0; index < expected_words; index++)
            if (!seen[index]) $fatal(1, "Buffered pool missing word %0d", index);
        $display("POOL_BUFFERED_RESPONSE_PASS words=%0d busy_start_ignored=1", expected_words);
    endtask

    task automatic send_row(input integer spatial, channel);
        @(negedge clk);
        in_spatial_index = spatial;
        in_channel_base = channel;
        for (int lane = 0; lane < COLS; lane++)
            in_data[lane*8 +: 8] = 8'(sample(
                spatial/test_w, spatial%test_w, channel+lane, test_seed));
        in_valid = 1'b1;
        do @(posedge clk); while (!in_ready);
        @(negedge clk);
        in_valid = 1'b0;
        if (spatial % 3 == 0) repeat (2) @(negedge clk);
    endtask

    task automatic run_case(input integer h, width, channels, seed, ordering,
                            input integer kh, kw, sh, sw, legacy,
                            input logic [63:0] base);
        integer maximum, candidate, word_index, previous_writes, oh, ow;
        integer full_line_words, tile_line_words;
        test_h = h;
        test_w = width;
        test_channels = channels;
        test_seed = seed;
        oh = (h-kh)/sh+1;
        ow = (width-kw)/sw+1;
        full_line_words = kh*width*(channels/4);
        tile_line_words = kh*width*(COLS/4);
        expected_words = oh*ow*(channels/4);
        for (int index = 0; index < 1024; index++) begin
            expected[index] = 0;
            seen[index] = 1'b0;
        end
        for (int y = 0; y < oh; y++)
            for (int x = 0; x < ow; x++)
                for (int c = 0; c < channels; c++) begin
                    maximum = -128;
                    for (int dy = 0; dy < kh; dy++)
                        for (int dx = 0; dx < kw; dx++) begin
                            candidate = sample(sh*y+dy, sw*x+dx, c, seed);
                            if (candidate > maximum) maximum = candidate;
                        end
                    word_index = ((y*ow+x)*channels+c)/4;
                    expected[word_index][(c%4)*8 +: 8] = 8'(maximum);
                end
        previous_writes = writes_q;
        configure(h, width, channels,
            legacy != 0 ? 32'd0 : pool_config(kh, kw, sh, sw), base);
        if (error || !in_ready)
            $fatal(1, "Valid configuration was rejected");
        if (full_line_words > LINE_WORDS && ordering != 1)
            $fatal(1, "Capacity-limited pooling must use channel-major input");
        if (ordering == 0) begin
            // M -> N: revisit three spatial positions for each channel tile.
            for (int m = 0; m < h*width; m += 3)
                for (int c = 0; c < channels; c += COLS)
                    for (int row = 0; row < 3 && m+row < h*width; row++)
                        send_row(m+row, c);
        end else begin
            // N -> M: finish all positions of one channel tile first.
            for (int c = 0; c < channels; c += COLS)
                for (int spatial = 0; spatial < h*width; spatial++)
                    send_row(spatial, c);
        end
        @(negedge clk);
        while (busy) @(negedge clk);
        if (error || writes_q-previous_writes != expected_words)
            $fatal(1, "Incorrect completion: error=%b words=%0d expected=%0d",
                error, writes_q-previous_writes, expected_words);
        for (int index = 0; index < expected_words; index++)
            if (!seen[index]) $fatal(1, "Missing output word %0d", index);
        $display("POOL_CASE_PASS h=%0d w=%0d c=%0d k=%0dx%0d s=%0dx%0d ordering=%0d words=%0d full_line=%0d tile_line=%0d",
            h, width, channels, kh, kw, sh, sw, ordering, expected_words,
            full_line_words, tile_line_words);
    endtask

    task automatic rejected_config(input integer h, w, channels,
                                   input logic [31:0] pool,
                                   input logic [63:0] base);
        integer previous_writes;
        previous_writes = writes_q;
        configure(h, w, channels, pool, base);
        if (!error || in_ready || busy)
            $fatal(1, "Invalid configuration was accepted");
        in_valid = 1'b1;
        repeat (4) @(negedge clk);
        in_valid = 1'b0;
        if (in_ready || busy || awvalid || wvalid || writes_q != previous_writes)
            $fatal(1, "Rejected configuration consumed input or wrote output");
    endtask

    initial begin
        reset = 1'b1;
        start = 1'b0;
        in_valid = 1'b0;
        in_data = '0;
        in_spatial_index = 0;
        in_channel_base = 0;
        cfg_input_h = 0;
        cfg_input_w = 0;
        cfg_channels = 0;
        cfg_pool_config = 0;
        cfg_output_base = 0;
        expected_output_base = 0;
        hold_write_responses = 0;
        expected_words = 0;
        repeat (4) @(negedge clk);
        reset = 1'b0;

        buffered_response_case();
        run_case(4, 8, COLS*2, 0, 0, 2, 2, 2, 2, 1, 64'h1000);
        run_case(6, 6, COLS*2, 3, 1, 2, 2, 2, 2, 1, 64'h2000);
        run_case(2, 2, COLS, 7, 0, 2, 2, 2, 2, 1, 64'h3000);
        // Overlapping windows reread the same original samples.
        run_case(6, 7, COLS, 2, 0, 3, 3, 1, 1, 0, 64'h6000);
        run_case(7, 8, COLS*2, 4, 1, 3, 3, 3, 5, 0, 64'h7000);
        run_case(7, 7, COLS*2, 5, 0, 3, 2, 2, 3, 0, 64'h8000);
        // Strides larger than kernels leave input rows/columns unused.
        run_case(9, 11, COLS*2, 6, 1, 2, 2, 3, 5, 0, 64'h9000);
        run_case(3, 5, COLS*2, 8, 0, 1, 1, 1, 1, 0, 64'ha000);
        run_case(5, 7, COLS*2, 9, 1, 2, 2, 2, 2, 1, 64'hb000);
        // Taller asymmetric windows wrap ring rows repeatedly.
        run_case(9, 7, COLS, 12, 0, 4, 3, 2, 2, 0, 64'hc000);

        if (LINE_WORDS % (COLS/4) == 0)
            run_case(2, LINE_WORDS/(COLS/4), COLS, 14, 1,
                1, 1, 1, 1, 0, 64'he000);
        if (LINE_WORDS >= 255*(COLS/4))
            run_case(255, 1, COLS, 15, 0,
                255, 1, 255, 255, 0, 64'hf000);
        else
            rejected_config(255, 1, COLS,
                pool_config(255, 1, 255, 255), 64'hf000);
        run_case(255, 1, COLS, 16, 0,
            1, 1, 255, 255, 0, 64'hf000);

        // Full-channel raw inputs exceed SRAM, while one COLS-wide channel tile
        // fits. All channel tiles reuse the same slots; global HWC output
        // addresses and signed maxima must survive that reuse and AXI stalls.
        run_case(7, 8, COLS*4, 21, 1,
            3, 3, 1, 1, 0, 64'h10000);
        run_case(7, 8, COLS*4, 1000, 1,
            3, 3, 1, 1, 0, 64'h11000);
        // Stride gaps and the trailing unused input row must still advance
        // the raster tracker before the next channel tile reuses SRAM.
        run_case(9, 16, COLS*9, 23, 1,
            2, 2, 3, 2, 0, 64'h14000);

        // Use complete COLS-wide channel tiles on both sides of the capacity
        // boundary. When LINE_WORDS is divisible by COLS/4, the first case
        // exactly fills SRAM; otherwise it is the largest full-channel fit.
        configure(1, 1, (LINE_WORDS/(COLS/4))*COLS,
            pool_config(1, 1, 1, 1), 64'h4000);
        if (error || !in_ready || dut.u_input_buffer.channel_tiled)
            $fatal(1, "Full-channel capacity configuration was rejected");
        configure(1, 1, (LINE_WORDS/(COLS/4)+1)*COLS,
            pool_config(1, 1, 1, 1), 64'h4000);
        if (error || !in_ready || !dut.u_input_buffer.channel_tiled)
            $fatal(1, "Channel-tiled configuration was rejected");
        // Even one channel tile cannot fit: no narrower channel partition
        // exists at this interface, so this remains a configuration error.
        rejected_config(4, 2*(LINE_WORDS/(COLS/4)+1), COLS*2,
            0, 64'h4000);
        rejected_config(4, 8, 6, 0, 64'h4000);
        // The interface has no lane mask for a partial final channel tile.
        // In particular, COLS=8 must reject a 12-channel configuration.
        if (COLS > 4)
            rejected_config(4, 8, COLS+4, 0, 64'h4000);
        rejected_config(4, 8, COLS, 0, 64'h4001);
        rejected_config(2, 4, COLS, pool_config(3, 2, 1, 1), 64'h4000);
        rejected_config(4, 2, COLS, pool_config(2, 3, 1, 1), 64'h4000);
        rejected_config(0, 4, COLS, 0, 64'h4000);
        for (int field = 0; field < 4; field++)
            rejected_config(4, 4, COLS,
                pool_config(2, 2, 2, 2) & ~(32'hff << (8*field)), 64'h4000);

        // Consecutive start cycles must replace rejected configuration and
        // leave a valid, idle consumer without clearing the SRAM array.
        @(negedge clk);
        start = 1'b1;
        cfg_input_h = 0;
        @(negedge clk);
        cfg_input_h = 4;
        cfg_input_w = 4;
        cfg_channels = COLS;
        cfg_pool_config = 0;
        @(negedge clk);
        start = 1'b0;
        #1;
        if (error || !in_ready || busy)
            $fatal(1, "Consecutive start cycles failed to recover");

        // Invalid metadata is discarded with a sticky error while input
        // remains drainable. A fresh start clears the error and SRAM state.
        test_h = 4;
        test_w = 4;
        test_seed = 0;
        configure(4, 4, COLS, 0, 64'h4000);
        send_row(16, 0);
        send_row(0, 1);
        send_row(0, COLS);
        if (!error || !in_ready || busy)
            $fatal(1, "Invalid metadata did not report error and drain");

        // In tiled mode, changing channels before completing the current
        // raster would alias live original samples. Reject it without making writes,
        // continue accepting/draining input, then recover on a fresh start.
        test_h = 7;
        test_w = 8;
        test_seed = 21;
        configure(7, 8, COLS*4, pool_config(3, 3, 1, 1), 64'h12000);
        begin
            integer previous_writes;
            previous_writes = writes_q;
            send_row(0, 0);
            send_row(0, COLS);
            send_row(2, 0);
            while (busy) @(negedge clk);
            if (!error || !in_ready || writes_q != previous_writes)
                $fatal(1, "Invalid tiled order did not report error and drain");
        end
        run_case(7, 8, COLS*4, 22, 1,
            3, 3, 1, 1, 0, 64'h13000);
        run_case(4, 4, COLS*2, 11, 0, 2, 2, 2, 2, 1, 64'h5000);
        run_case(3, 3, COLS, 13, 1, 2, 2, 1, 1, 0, 64'hd000);
`ifdef NPU_IDMA
        // First pooled word occupies the upper half just before a 4 KiB boundary.
        run_case(3, 3, COLS, 17, 1, 2, 2, 1, 1, 0, 64'h1_0000_0ffc);
`endif
        $display("PASS stream_maxpool2x2_tb COLS=%0d writes=%0d", COLS, writes_q);
        $finish;
    end

    initial begin
        #20000000;
        $fatal(1, "Timeout in stream_maxpool2x2_tb");
    end
endmodule
