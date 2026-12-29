// Standalone HWC pooling. The iDMA ports carry compact, low-lane-first
// streams. The transport handles 4-byte offsets and splits at AXI boundaries.
module idma_pool_engine #(
    parameter int unsigned ADDR_WIDTH = 64
) (
    input logic clk,
    input logic reset,

    input logic cmd_valid,
    output logic cmd_ready,

    // 0: configurable MaxPool with explicit padding
    // 1: Global Average Pooling
    input logic cmd_global_avg,

    input logic [ADDR_WIDTH-1:0] cmd_input_base,
    input logic [ADDR_WIDTH-1:0] cmd_output_base,
    input logic [31:0] cmd_input_h,
    input logic [31:0] cmd_input_w,
    input logic [31:0] cmd_channels,
    // Zero preserves 2x2, stride 2. Otherwise: {SW, SH, KW, KH}.
    input logic [31:0] cmd_pool_config,
    // Descriptor word 10: {right, bottom, left, top}, one byte per side.
    // Padding is geometry only; out-of-input samples never issue reads.
    input logic [31:0] cmd_pool_padding,

    output logic busy,
    output logic done,
    output logic error,

    output logic rd_req_valid,
    input  logic rd_req_ready,
    output logic [ADDR_WIDTH-1:0] rd_req_addr,
    output logic [31:0] rd_req_bytes,
`ifdef NPU_FLEXCROSS
    output npu_idma_pkg::tensor_shape_t rd_shape,
    output logic [31:0] reuse_bytes,
    output logic [63:0] output_last,
`endif
    input  logic rd_tvalid,
    output logic rd_tready,
    input  logic [63:0] rd_tdata,
    input  logic rd_tlast,
    input  logic rd_error,

    output logic wr_req_valid,
    input  logic wr_req_ready,
    output logic [ADDR_WIDTH-1:0] wr_req_addr,
    output logic [31:0] wr_req_bytes,
    output logic wr_tvalid,
    input  logic wr_tready,
    output logic [63:0] wr_tdata,
    output logic [7:0] wr_tkeep,
    output logic wr_tlast,
    input  logic wr_rsp_valid,
    output logic wr_rsp_ready,
    input  logic wr_rsp_error
);

    typedef enum logic [3:0] {
        ST_IDLE, ST_WINDOW, ST_RD_REQ, ST_RD_DATA, ST_RD_DRAIN,
        ST_WR_REQ, ST_WR_DATA, ST_WR_RSP, ST_DONE
    } state_t;
    state_t state_q;

    // Keep the descriptor ABI and overflow checks of npu_pool_engine.
    logic [7:0] command_kernel_h, command_kernel_w;
    logic [7:0] command_stride_h, command_stride_w;
    logic [7:0] command_pad_top, command_pad_left;
    logic [7:0] command_pad_bottom, command_pad_right;
    logic command_geometry_valid, command_pool_valid;
    logic [63:0] command_padded_h, command_padded_w;
    logic [63:0] command_out_h_calc, command_out_w_calc;
    logic [31:0] command_out_h, command_out_w;
    logic [63:0] command_pixel_count;
    logic [95:0] command_input_bytes, command_output_bytes;
    logic [96:0] command_input_last, command_output_last;
    logic command_addresses_valid, command_valid;

    assign command_pixel_count =
        64'(cmd_input_h) * 64'(cmd_input_w);

    assign command_kernel_h =
        (cmd_pool_config == 32'd0) ? 8'd2 : cmd_pool_config[7:0];
    assign command_kernel_w =
        (cmd_pool_config == 32'd0) ? 8'd2 : cmd_pool_config[15:8];
    assign command_stride_h =
        (cmd_pool_config == 32'd0) ? 8'd2 : cmd_pool_config[23:16];
    assign command_stride_w =
        (cmd_pool_config == 32'd0) ? 8'd2 : cmd_pool_config[31:24];
    assign command_pad_top = cmd_pool_padding[7:0];
    assign command_pad_left = cmd_pool_padding[15:8];
    assign command_pad_bottom = cmd_pool_padding[23:16];
    assign command_pad_right = cmd_pool_padding[31:24];
    assign command_padded_h = 64'(cmd_input_h) +
        64'(command_pad_top) + 64'(command_pad_bottom);
    assign command_padded_w = 64'(cmd_input_w) +
        64'(command_pad_left) + 64'(command_pad_right);
    // Each window must overlap the real input. Requiring padding < kernel
    // prevents wholly padded windows, including with input < kernel.
    assign command_geometry_valid =
        (cmd_input_h != 32'd0) && (cmd_input_w != 32'd0) &&
        (command_kernel_h != 8'd0) &&
        (command_kernel_w != 8'd0) &&
        (command_stride_h != 8'd0) &&
        (command_stride_w != 8'd0) &&
        (command_pad_top < command_kernel_h) &&
        (command_pad_bottom < command_kernel_h) &&
        (command_pad_left < command_kernel_w) &&
        (command_pad_right < command_kernel_w) &&
        (command_padded_h >= 64'(command_kernel_h)) &&
        (command_padded_w >= 64'(command_kernel_w));
    // Guard malformed commands before subtracting or dividing.
    assign command_out_h_calc = command_geometry_valid ?
        ((command_padded_h - 64'(command_kernel_h)) /
         64'(command_stride_h)) + 64'd1 : 64'd0;
    assign command_out_w_calc = command_geometry_valid ?
        ((command_padded_w - 64'(command_kernel_w)) /
         64'(command_stride_w)) + 64'd1 : 64'd0;
    assign command_pool_valid = command_geometry_valid &&
        command_out_h_calc <= 64'hffff_ffff &&
        command_out_w_calc <= 64'hffff_ffff;
    assign command_out_h = 32'(command_out_h_calc);
    assign command_out_w = 32'(command_out_w_calc);

    // The HWC tensor span can require 96 bits even though each dimension
    // is only 32 bits. Check before narrowing addresses for the iDMA port.
    assign command_input_bytes =
        96'(cmd_input_h) * 96'(cmd_input_w) * 96'(cmd_channels);
    assign command_output_bytes = cmd_global_avg ? 96'(cmd_channels) :
        96'(command_out_h) * 96'(command_out_w) * 96'(cmd_channels);
    assign command_input_last = 97'(cmd_input_base) +
        97'(command_input_bytes) - 97'd1;
    assign command_output_last = 97'(cmd_output_base) +
        97'(command_output_bytes) - 97'd1;
    assign command_addresses_valid =
        ((command_input_last >> ADDR_WIDTH) == 97'd0) &&
        ((command_output_last >> ADDR_WIDTH) == 97'd0);

    assign command_valid = cmd_input_h != 0 && cmd_input_w != 0 &&
        cmd_channels != 0 && cmd_channels[1:0] == 0 &&
        cmd_input_base[1:0] == 0 && cmd_output_base[1:0] == 0 &&
        command_addresses_valid &&
        (cmd_global_avg ? (cmd_pool_config == 0 && cmd_pool_padding == 0 &&
                           command_pixel_count <= 64'd16_777_215)
                        : command_pool_valid);

`ifdef NPU_FLEXCROSS
    assign output_last = command_output_last[63:0];
    // Offer the aligned HWC input span only for overlapping MaxPool windows.
    // For in-place operations preserve the original read/write ordering.
    wire [95:0] aligned_bytes =
        (command_input_bytes + 96'(cmd_input_base[2:0]) + 96'd7) & ~96'd7;
    wire reuse_input = command_valid && !cmd_global_avg &&
        (command_input_last < 97'(cmd_output_base) || command_output_last < 97'(cmd_input_base)) &&
        command_stride_h <= command_kernel_h && command_stride_w <= command_kernel_w &&
        ((command_stride_h < command_kernel_h && command_out_h > 1) ||
         (command_stride_w < command_kernel_w && command_out_w > 1));
    always_ff @(posedge clk) begin
        if (reset || done) reuse_bytes <= 0;
        else if (cmd_valid && cmd_ready)
            reuse_bytes <= reuse_input && aligned_bytes[95:32] == 0 ? aligned_bytes[31:0] : 0;
    end
`endif

    logic global_avg_q;
    logic [ADDR_WIDTH-1:0] input_base_q, output_base_q;
    logic [31:0] input_h_q, input_w_q, channels_q, pixel_count_q;
    logic [31:0] out_h_q, out_w_q, oh_q, ow_q, channel_q;
    logic [7:0] kernel_h_q, kernel_w_q, stride_h_q, stride_w_q;
    logic [7:0] pad_top_q, pad_left_q;

    // Clip the window against the real image before forming any address.
    // Padding < kernel guarantees positive exclusive upper bounds.
    logic [63:0] padded_y, padded_x, limit_y, limit_x;
    logic [31:0] first_y, first_x, stop_y, stop_x;
    logic [31:0] y_q, x_q, first_x_q, stop_y_q, stop_x_q;
    assign padded_y = 64'(oh_q) * 64'(stride_h_q);
    assign padded_x = 64'(ow_q) * 64'(stride_w_q);
    assign limit_y = padded_y + 64'(kernel_h_q) - 64'(pad_top_q);
    assign limit_x = padded_x + 64'(kernel_w_q) - 64'(pad_left_q);
    assign first_y = global_avg_q || padded_y < 64'(pad_top_q) ?
        0 : 32'(padded_y - 64'(pad_top_q));
    assign first_x = global_avg_q || padded_x < 64'(pad_left_q) ?
        0 : 32'(padded_x - 64'(pad_left_q));
    assign stop_y = global_avg_q || limit_y > 64'(input_h_q) ?
        input_h_q : 32'(limit_y);
    assign stop_x = global_avg_q || limit_x > 64'(input_w_q) ?
        input_w_q : 32'(limit_x);

    logic [31:0] channels_left, block_bytes, row_left, run_pixels;
`ifdef NPU_FLEXCROSS
    // One tensor read per clipped window and 64-byte channel block.
    // A whole-beat pixel can share a segment with its neighbors. Otherwise
    // the aligner returns a separate, possibly half-full tail for each pixel.
    logic merge_row, row_end, window_end;
`else
    // One block holds up to 64 adjacent channels. If complete pixels fit
    // and are whole beats, fetch up to 32 pixels from this row together.
    // Thus a 3x3 window at C=64 needs three logical reads in the interior.
    logic [31:0] rd_bytes_left_q;
`endif
    logic [2:0] beat_q;
    logic last_beat, first_pixel_q;
    assign channels_left = channels_q - channel_q;
    assign block_bytes = channels_left > 64 ? 32'd64 : channels_left;
    assign row_left = stop_x_q - x_q;
`ifdef NPU_FLEXCROSS
    // At most (2^24 - 1) * 64 bytes per GAP segment, or 255 * 64 for MaxPool.
    assign merge_row = channels_q <= 64 && channels_q[2:0] == 0;
    assign run_pixels = merge_row ? row_left : 32'd1;
    assign rd_shape.rows = merge_row ? 32'd1 : row_left;
    assign rd_shape.stride = 64'(channels_q);
    assign rd_shape.planes = stop_y_q - y_q;
    assign rd_shape.plane_stride = 64'(input_w_q) * 64'(channels_q);
    assign row_end = row_left == 1;
    assign window_end = row_end && y_q + 32'd1 == stop_y_q;
`else
    assign run_pixels = channels_q <= 64 && channels_q[2:0] == 0 ?
        (row_left > 32 ? 32'd32 : row_left) : 32'd1;
`endif
    assign last_beat = beat_q == 3'((block_bytes - 1) >> 3);

    assign rd_req_valid = state_q == ST_RD_REQ;
    assign rd_req_addr = input_base_q + ADDR_WIDTH'(
        (64'(y_q) * 64'(input_w_q) + 64'(x_q)) * 64'(channels_q) +
        64'(channel_q));
    assign rd_req_bytes = run_pixels * block_bytes;
    assign rd_tready = state_q == ST_RD_DATA || state_q == ST_RD_DRAIN;

    assign wr_req_valid = state_q == ST_WR_REQ;
    assign wr_req_addr = output_base_q + ADDR_WIDTH'(
        (64'(oh_q) * 64'(out_w_q) + 64'(ow_q)) * 64'(channels_q) +
        64'(channel_q));
    assign wr_req_bytes = block_bytes;
    assign wr_tvalid = state_q == ST_WR_DATA;
    assign wr_tlast = wr_tvalid && last_beat;
    assign wr_tkeep = wr_tlast && block_bytes[2] ? 8'h0f : 8'hff;
    assign wr_rsp_ready = state_q == ST_WR_RSP;

    // The pixel limit keeps each signed sum in 32 bits. Unsigned magnitude
    // allows adding the rounding bias even when the sum is near INT32_MIN.
    function automatic logic [7:0] rounded_average(
        input logic signed [31:0] total,
        input logic [31:0] count
    );
        logic [31:0] magnitude;
        logic [7:0] quotient;
        magnitude = total < 0 ? -$unsigned(total) : $unsigned(total);
        quotient = count == 0 ? 0 : 8'((magnitude + (count >> 1)) / count);
        return total < 0 ? -quotient : quotient;
    endfunction

    // The first real pixel of each block initializes every accumulator.
    // Each following pixel updates eight independent signed lanes per cycle.
    logic signed [31:0] accum_q [0:7][0:7];
    always_ff @(posedge clk) begin
        if (state_q == ST_RD_DATA && rd_tvalid) begin
            for (int lane = 0; lane < 8; lane++) begin
                logic signed [31:0] sample;
                sample = 32'($signed(rd_tdata[8*lane +: 8]));
                if (first_pixel_q)
                    accum_q[beat_q][lane] <= sample;
                else if (global_avg_q)
                    accum_q[beat_q][lane] <= accum_q[beat_q][lane] + sample;
                else if (sample > accum_q[beat_q][lane])
                    accum_q[beat_q][lane] <= sample;
            end
        end
    end

    always_comb begin
        wr_tdata = '0;
        for (int lane = 0; lane < 8; lane++) begin
            if (wr_tvalid && wr_tkeep[lane])
                wr_tdata[8*lane +: 8] = global_avg_q ?
                    rounded_average(accum_q[beat_q][lane], pixel_count_q) :
                    accum_q[beat_q][lane][7:0];
        end
    end

    assign cmd_ready = state_q == ST_IDLE;
    assign done = state_q == ST_DONE;
    assign busy = !cmd_ready && !done;

    always_ff @(posedge clk) begin
        if (reset) begin
            state_q <= ST_IDLE;
            error <= 1'b0;
        end else begin
            case (state_q)
                ST_IDLE: if (cmd_valid) begin
                    error <= !command_valid;
                    if (!command_valid) begin
                        state_q <= ST_DONE;
                    end else begin
                        global_avg_q <= cmd_global_avg;
                        input_base_q <= cmd_input_base;
                        output_base_q <= cmd_output_base;
                        input_h_q <= cmd_input_h;
                        input_w_q <= cmd_input_w;
                        channels_q <= cmd_channels;
                        pixel_count_q <= command_pixel_count[31:0];
                        out_h_q <= command_out_h;
                        out_w_q <= command_out_w;
                        kernel_h_q <= command_kernel_h;
                        kernel_w_q <= command_kernel_w;
                        stride_h_q <= command_stride_h;
                        stride_w_q <= command_stride_w;
                        pad_top_q <= command_pad_top;
                        pad_left_q <= command_pad_left;
                        oh_q <= 0;
                        ow_q <= 0;
                        channel_q <= 0;
                        state_q <= ST_WINDOW;
                    end
                end

                ST_WINDOW: begin
                    y_q <= first_y;
                    x_q <= first_x;
                    first_x_q <= first_x;
                    stop_y_q <= stop_y;
                    stop_x_q <= stop_x;
                    first_pixel_q <= 1'b1;
                    beat_q <= 0;
                    state_q <= ST_RD_REQ;
                end

                ST_RD_REQ: if (rd_req_ready) begin
`ifndef NPU_FLEXCROSS
                    rd_bytes_left_q <= rd_req_bytes;
`endif
                    state_q <= ST_RD_DATA;
                end

                ST_RD_DATA: if (rd_tvalid) begin
`ifdef NPU_FLEXCROSS
                    // Only the final beat of the final real pixel ends the
                    // task. An early error tail must never trigger writeback.
                    if ((rd_tlast && rd_error) || rd_tlast != (last_beat && window_end)) begin
`else
                    if (rd_tlast != (rd_bytes_left_q <= 8) ||
                        (rd_tlast && rd_error)) begin
`endif
                        error <= 1'b1;
                        state_q <= rd_tlast ? ST_DONE : ST_RD_DRAIN;
                    end else begin
                        beat_q <= last_beat ? 0 : beat_q + 3'd1;
                        if (last_beat)
                            first_pixel_q <= 1'b0;
`ifdef NPU_FLEXCROSS
                        if (rd_tlast) begin
                            state_q <= ST_WR_REQ;
                        end else if (last_beat) begin
                            if (row_end) begin
                                x_q <= first_x_q;
                                y_q <= y_q + 32'd1;
                            end else begin
                                x_q <= x_q + 32'd1;
                            end
                        end
`else
                        if (!rd_tlast) begin
                            rd_bytes_left_q <= rd_bytes_left_q - 8;
                        end else if (run_pixels < row_left) begin
                            x_q <= x_q + run_pixels;
                            state_q <= ST_RD_REQ;
                        end else if (y_q + 1 < stop_y_q) begin
                            y_q <= y_q + 1;
                            x_q <= first_x_q;
                            state_q <= ST_RD_REQ;
                        end else begin
                            state_q <= ST_WR_REQ;
                        end
`endif
                    end
                end

                // If the expected final beat lacked TLAST, release the
                // client only once the transport has finished the request.
                ST_RD_DRAIN: if (rd_tvalid && rd_tlast)
                    state_q <= ST_DONE;

                ST_WR_REQ: if (wr_req_ready)
                    state_q <= ST_WR_DATA;

                ST_WR_DATA: if (wr_tready) begin
                    if (last_beat)
                        state_q <= ST_WR_RSP;
                    else
                        beat_q <= beat_q + 3'd1;
                end

                ST_WR_RSP: if (wr_rsp_valid) begin
                    if (wr_rsp_error) begin
                        error <= 1'b1;
                        state_q <= ST_DONE;
                    end else if (channels_left > block_bytes) begin
                        channel_q <= channel_q + block_bytes;
                        state_q <= ST_WINDOW;
                    end else if (!global_avg_q && ow_q + 1 < out_w_q) begin
                        channel_q <= 0;
                        ow_q <= ow_q + 1;
                        state_q <= ST_WINDOW;
                    end else if (!global_avg_q && oh_q + 1 < out_h_q) begin
                        channel_q <= 0;
                        ow_q <= 0;
                        oh_q <= oh_q + 1;
                        state_q <= ST_WINDOW;
                    end else begin
                        state_q <= ST_DONE;
                    end
                end

                ST_DONE: state_q <= ST_IDLE;
                default: state_q <= ST_IDLE;
            endcase
        end
    end
endmodule
