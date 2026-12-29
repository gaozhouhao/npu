`timescale 1ns/1ps

module idma_pool_engine_tb;
    logic clk;
    initial clk = 0;
    always #5 clk = ~clk;

    logic reset, cmd_valid, cmd_ready, cmd_global_avg;
    logic [63:0] cmd_input_base, cmd_output_base;
    logic [31:0] cmd_input_h, cmd_input_w, cmd_channels;
    logic [31:0] cmd_pool_config, cmd_pool_padding;
    logic busy, done, error;
    logic rd_req_valid, rd_req_ready, rd_tvalid, rd_tready, rd_tlast, rd_error;
    logic [63:0] rd_req_addr, rd_tdata;
    logic [31:0] rd_req_bytes;
`ifdef NPU_FLEXCROSS
    npu_idma_pkg::tensor_shape_t rd_shape;
    logic [31:0] reuse_bytes;
    logic [63:0] output_last;
    int task_rows, task_planes;
    assert property (@(posedge clk) disable iff (reset)
        rd_req_valid && !rd_req_ready |=> $stable(rd_shape));
`endif
    logic wr_req_valid, wr_req_ready, wr_tvalid, wr_tready, wr_tlast;
    logic [63:0] wr_req_addr, wr_tdata;
    logic [31:0] wr_req_bytes;
    logic [7:0] wr_tkeep;
    logic wr_rsp_valid, wr_rsp_ready, wr_rsp_error;

    idma_pool_engine dut (.*);

    typedef enum {OK, REJECT, READ_ERROR, EARLY_LAST, LATE_LAST, WRITE_ERROR} fault_t;
    int reads, writes, read_beats, write_beats;
    bit negative_only;
    int h, w, channels, kh, kw, sh, sw, pt, pl, pb, pr, out_w;

    assert property (@(posedge clk) disable iff (reset)
        rd_req_valid && !rd_req_ready |=>
        rd_req_valid && $stable({rd_req_addr, rd_req_bytes}));
    assert property (@(posedge clk) disable iff (reset)
        wr_req_valid && !wr_req_ready |=>
        wr_req_valid && $stable({wr_req_addr, wr_req_bytes}));
    assert property (@(posedge clk) disable iff (reset)
        wr_tvalid && !wr_tready |=>
        wr_tvalid && $stable({wr_tdata, wr_tkeep, wr_tlast}));
    assert property (@(posedge clk) disable iff (reset)
        $onehot({cmd_ready, busy, done}));
    assert property (@(posedge clk) disable iff (reset)
        $onehot0({rd_req_valid, rd_tready, wr_req_valid, wr_tvalid, wr_rsp_ready}));

    // Include endpoints, ties of both signs, and spatially varying lanes.
    function automatic int sample_at(input int offset);
        int pixel, channel, mix;
        pixel = offset / channels;
        channel = offset % channels;
        mix = (pixel * 53 + channel * 31 + pixel * channel * 3) & 255;
        if (negative_only) return -1 - (mix & 127);
        case (channel % 8)
            0: return -128;
            1: return 127;
            2: return (pixel & 1) - 1;
            3: return (pixel & 1);
            default: return mix - 128;
        endcase
    endfunction

    // Scalar reference uses literal kernel coordinates and omits padding.
    function automatic int reference(input int oy, ox, channel);
        int y, x, value, total, peak;
        peak = -128;
        total = 0;
        for (int ky = 0; ky < kh; ky++) begin
            y = oy * sh + ky - pt;
            for (int kx = 0; kx < kw; kx++) begin
                x = ox * sw + kx - pl;
                if (y < 0 || y >= h || x < 0 || x >= w) continue;
                value = sample_at((y * w + x) * channels + channel);
                total += value;
                if (value > peak) peak = value;
            end
        end
        if (!cmd_global_avg) return peak;
        if (total < 0) return -((-total + h*w/2) / (h*w));
        return (total + h*w/2) / (h*w);
    endfunction

    task automatic send_read(input int offset, bytes, input fault_t fault);
        int beats;
`ifdef NPU_FLEXCROSS
        int segment_beats, segment_idx, segment_offset, byte_idx;
`endif
        while (!rd_req_valid) @(negedge clk);
`ifdef NPU_FLEXCROSS
        if (rd_shape.rows !== task_rows || rd_shape.planes !== task_planes ||
            rd_shape.stride !== 64'(channels) || rd_shape.plane_stride !== 64'(w*channels))
            $fatal(1, "Wrong tensor shape at offset %0d", offset);
`endif
        if (rd_req_addr !== cmd_input_base + 64'(offset) ||
            rd_req_bytes !== bytes || rd_req_addr[1:0] != 0 ||
            rd_req_bytes[1:0] != 0 || bytes <= 0 || offset + bytes > h*w*channels)
            $fatal(1, "read %0d got %h +%0d expected offset %0d +%0d",
                   reads, rd_req_addr, rd_req_bytes, offset, bytes);
        repeat ((reads + 1) % 3) @(negedge clk);
        rd_req_ready = 1;
        @(negedge clk);
        rd_req_ready = 0;
        reads++;
        beats = (bytes + 7) / 8;
`ifdef NPU_FLEXCROSS
        segment_beats = beats;
        beats *= task_rows * task_planes;
`endif
        if (fault == EARLY_LAST) beats--;
        if (fault == LATE_LAST) beats++;
        for (int b = 0; b < beats; b++) begin
            if (read_beats % 5 == 0) @(negedge clk);
            rd_tdata = 64'ha5a5_a5a5_a5a5_a5a5;
`ifdef NPU_FLEXCROSS
            segment_idx = b / segment_beats;
            segment_offset = offset + (segment_idx / task_rows * w + segment_idx % task_rows) * channels;
            byte_idx = 8 * (b % segment_beats);
            for (int lane = 0; lane < 8; lane++)
                if (byte_idx + lane < bytes && segment_idx < task_rows * task_planes)
                    rd_tdata[lane*8 +: 8] = 8'(sample_at(segment_offset + byte_idx + lane));
`else
            for (int lane = 0; lane < 8; lane++)
                if (8*b + lane < bytes)
                    rd_tdata[lane*8 +: 8] = 8'(sample_at(offset + 8*b + lane));
`endif
            rd_tlast = b == beats - 1;
            // The transport only specifies rd_error on the final beat.
            rd_error = !rd_tlast || fault == READ_ERROR;
            rd_tvalid = 1;
            if (!rd_tready || !busy) $fatal(1, "read stream not drained");
            @(negedge clk);
            rd_tvalid = 0;
            rd_tlast = 0;
            rd_error = 0;
            read_beats++;
        end
    endtask

    task automatic check_write(input int oy, ox, channel, bytes, input fault_t fault);
        int offset, expected;
        offset = (oy * out_w + ox) * channels + channel;
        while (!wr_req_valid) @(negedge clk);
        if (wr_req_addr !== cmd_output_base + 64'(offset) || wr_req_bytes !== bytes)
            $fatal(1, "write %0d got %h +%0d expected offset %0d +%0d",
                   writes, wr_req_addr, wr_req_bytes, offset, bytes);
        repeat ((writes + 1) % 4) @(negedge clk);
        wr_req_ready = 1;
        @(negedge clk);
        wr_req_ready = 0;
        writes++;
        for (int b = 0; b < bytes; b += 8) begin
            while (!wr_tvalid) @(negedge clk);
            if (write_beats % 3 == 0) repeat (2) @(negedge clk);
            if (wr_tlast !== (b + 8 >= bytes) ||
                wr_tkeep !== (b + 8 > bytes ? 8'h0f : 8'hff))
                $fatal(1, "write framing error at offset %0d", offset + b);
            for (int lane = 0; lane < 8 && b + lane < bytes; lane++) begin
                expected = reference(oy, ox, channel + b + lane);
                if (wr_tdata[8*lane +: 8] !== 8'(expected))
                    $fatal(1, "output [%0d,%0d,%0d] expected %0d got %0d",
                           oy, ox, channel+b+lane, expected, $signed(wr_tdata[8*lane +: 8]));
            end
            wr_tready = 1;
            @(negedge clk);
            wr_tready = 0;
            write_beats++;
        end
        repeat (1 + writes % 3) begin
            if (!busy || done) $fatal(1, "completion before write response");
            @(negedge clk);
        end
        wr_rsp_error = fault == WRITE_ERROR;
        wr_rsp_valid = 1;
        if (!wr_rsp_ready) $fatal(1, "write response not accepted");
        @(negedge clk);
        wr_rsp_valid = 0;
        wr_rsp_error = 0;
    endtask

    task automatic run(input int test_id, input fault_t fault);
        int out_h, y, x, end_x, pixels, bytes;
        reads = 0;
        writes = 0;
        read_beats = 0;
        write_beats = 0;
        if (!cmd_ready) $fatal(1, "command not accepted");
        cmd_input_h = h;
        cmd_input_w = w;
        cmd_channels = channels;
        cmd_valid = 1;
        @(negedge clk);
        cmd_valid = 0;
`ifdef NPU_FLEXCROSS
        // Only cases 0 and 2 can reuse a disjoint input. Both start at +4.
        if (reuse_bytes !== ((test_id == 0 || test_id == 2) ? ((h*w*channels+11) & ~7) : 0))
            $fatal(1, "case %0d wrong aligned reuse span %0d", test_id, reuse_bytes);
`endif
        if (fault != REJECT && (!busy || error)) $fatal(1, "command failed to start");
        if (fault != REJECT) begin : operation
            kh = cmd_global_avg ? h : cmd_pool_config == 0 ? 2 : int'(cmd_pool_config[7:0]);
            kw = cmd_global_avg ? w : cmd_pool_config == 0 ? 2 : int'(cmd_pool_config[15:8]);
            sh = cmd_pool_config == 0 ? 2 : int'(cmd_pool_config[23:16]);
            sw = cmd_pool_config == 0 ? 2 : int'(cmd_pool_config[31:24]);
            pt = int'(cmd_pool_padding[7:0]);
            pl = int'(cmd_pool_padding[15:8]);
            pb = int'(cmd_pool_padding[23:16]);
            pr = int'(cmd_pool_padding[31:24]);
            out_h = (h + pt + pb - kh) / sh + 1;
            out_w = (w + pl + pr - kw) / sw + 1;
`ifdef NPU_FLEXCROSS
            if (output_last !== cmd_output_base + 64'(out_h)*out_w*channels - 1)
                $fatal(1, "case %0d wrong output range", test_id);
`endif
            for (int oy = 0; oy < out_h; oy++)
                for (int ox = 0; ox < out_w; ox++)
                    for (int c = 0; c < channels; c += 64) begin
                        bytes = channels - c > 64 ? 64 : channels - c;
`ifdef NPU_FLEXCROSS
                        y = oy * sh - pt;
                        x = ox * sw - pl;
                        end_x = x + kw > w ? w : x + kw;
                        task_planes = y + kh > h ? h : y + kh;
                        if (x < 0) x = 0;
                        if (y < 0) y = 0;
                        task_planes -= y;
                        pixels = channels <= 64 && channels % 8 == 0 ? end_x - x : 1;
                        task_rows = (end_x - x) / pixels;
                        send_read((y*w + x)*channels + c, pixels*bytes, fault);
                        if (fault inside {READ_ERROR, EARLY_LAST, LATE_LAST}) disable operation;
`else
                        for (int ky = 0; ky < kh; ky++) begin
                            y = oy * sh + ky - pt;
                            if (y < 0 || y >= h) continue;
                            x = ox * sw - pl;
                            end_x = x + kw;
                            if (end_x > w) end_x = w;
                            if (x < 0) x = 0;
                            while (x < end_x) begin
                                pixels = channels <= 64 && channels % 8 == 0 ? end_x - x : 1;
                                if (pixels > 32) pixels = 32;
                                send_read((y*w + x)*channels + c, pixels*bytes, fault);
                                if (fault inside {READ_ERROR, EARLY_LAST, LATE_LAST})
                                    disable operation;
                                x += pixels;
                            end
                        end
`endif
                        check_write(oy, ox, c, bytes, fault);
                        if (fault == WRITE_ERROR) disable operation;
                    end
        end
        if (!done || error !== (fault != OK))
            $fatal(1, "case %0d done=%b error=%b", test_id, done, error);
`ifdef NPU_FLEXCROSS
        if (fault == OK && reads != writes)
            $fatal(1, "Expected one tensor per window and channel block");
        if (test_id == 0 && reads != 3136 || test_id == 1 && reads != 32)
            $fatal(1, "Unexpected tensor count %0d", reads);
`else
        if (test_id == 0 && (reads != 9352 || writes != 3136))
            $fatal(1, "expected one read per valid window row");
        if (test_id == 1 && (reads != 1568 || writes != 32))
            $fatal(1, "expected 64-byte channel blocks");
`endif
        $display("pool case %0d PASS reads=%0d writes=%0d beats=%0d/%0d", test_id,
                 reads, writes, read_beats, write_beats);
        @(negedge clk);
        if (!cmd_ready || done || error !== (fault != OK))
            $fatal(1, "unexpected idle status");
    endtask

    initial begin
        repeat (1_000_000) @(posedge clk);
        $fatal(1, "idma_pool_engine_tb timeout");
    end

    initial begin
        fault_t fault;
        reset = 1;
        cmd_valid = 0;
        rd_req_ready = 0;
        rd_tvalid = 0;
        rd_tdata = 0;
        rd_tlast = 0;
        rd_error = 0;
        wr_req_ready = 0;
        wr_tready = 0;
        wr_rsp_valid = 0;
        wr_rsp_error = 0;
        repeat (4) @(negedge clk);
        reset = 0;
        for (int test_id = 0; test_id <= 23; test_id++) begin
            // Both logical streams start in the upper half of an AXI beat
            // and the first long transfers straddle a 4 KiB page boundary.
            cmd_input_base = 64'h0000_0001_0000_0ffc;
            cmd_output_base = 64'h0000_0002_0000_0fec;
            h = 4;
            w = 6;
            channels = 64;
            cmd_global_avg = 0;
            cmd_pool_config = 0;
            cmd_pool_padding = 0;
            negative_only = 0;
            fault = OK;
            case (test_id)
                0: begin
                    h = 112; w = 112;
                    cmd_pool_config = 32'h0202_0303;
                    cmd_pool_padding = 32'h0101_0101;
                    negative_only = 1;
                end
                1: begin cmd_global_avg = 1; h = 7; w = 7; channels = 2048; end
                2: begin
                    channels = 76;
                    cmd_pool_config = 32'h0201_0302;
                    cmd_pool_padding = 32'h0100_0201;
                    negative_only = 1;
                end
                3: begin cmd_global_avg = 1; channels = 132; end
                4: begin cmd_global_avg = 1; channels = 24; w = 65; end
                5: begin channels = 4; cmd_input_base = 0; cmd_output_base = 1024; end
                6: begin
                    h = 1; w = 1; channels = 12;
                    cmd_pool_config = 32'h0101_0303;
                    cmd_pool_padding = 32'h0101_0101;
                end
                7: fault = READ_ERROR;
                8: fault = EARLY_LAST;
                9: fault = LATE_LAST;
                10: fault = WRITE_ERROR;
                11: begin fault = REJECT; h = 0; end
                12: begin fault = REJECT; channels = 6; end
                13: begin fault = REJECT; cmd_input_base = 2; end
                14: begin fault = REJECT; cmd_output_base = 1; end
                15: begin fault = REJECT; cmd_pool_config = 32'h0002_0202; end
                16: begin fault = REJECT; cmd_pool_padding = 32'h0200_0000; end
                17: begin fault = REJECT; cmd_input_base = 64'hffff_ffff_ffff_fffc; end
                18: begin fault = REJECT; cmd_output_base = 64'hffff_ffff_ffff_fffc; end
                19: begin fault = REJECT; cmd_global_avg = 1; h = 4096; w = 4096; end
                20: begin fault = REJECT; cmd_global_avg = 1; cmd_pool_config = 32'h0202_0202; end
                21: begin fault = REJECT; cmd_global_avg = 1; cmd_pool_padding = 1; end
                22: begin cmd_global_avg = 1; h = 1; w = 2; channels = 4; end
                23: begin
                    cmd_pool_config = 32'h0101_0303;
                    cmd_output_base = cmd_input_base + 8;
                end
                default: $fatal(1, "unknown test");
            endcase
            run(test_id, fault);
        end
        $display("IDMA POOL ENGINE PASS");
        $finish;
    end
endmodule
