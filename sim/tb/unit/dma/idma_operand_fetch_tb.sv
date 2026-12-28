`timescale 1ns/1ps

// Logical requests between the operand readers and conv_buf. The physical
// AXI bursts are private to iDMA and are exercised in npu_idma_read_tb.
module idma_operand_fetch_tb;
    localparam logic [63:0] A = 64'h2ffb, B = 64'h4ff8;
    logic clk, reset, busy, error;
    logic a_load_req, a_load_accept, a_load_done, a_load_error;
    logic b_load_req, b_load_accept, b_load_done, b_load_error;
    logic a_wen, b_wen;
    logic [1:0] b_wlane;
    logic [8:0] a_waddr, b_waddr;
    logic [63:0] a_wdata, b_wdata;
    logic [63:0] araddr, rdata;
    logic [31:0] arlen;
    logic arvalid, arready, rvalid, rready, rlast;
    logic [1:0] rresp;
    logic fail_a, fail_b;
`ifdef NPU_FLEXCROSS
    // The last pass has an eight-byte gap between the two real B rows.
    // Return the same logical payload to the packer for both layouts.
    wire strided = !fail_a && !fail_b;
    wire [31:0] b_pitch = strided ? 1040 : 1032;
    logic [31:0] tensor_rows, tensor_stride;
    assert property (@(posedge clk) disable iff (reset)
        arvalid && !arready |=> arvalid && $stable({araddr,arlen,tensor_rows,tensor_stride}));
`endif
    int a_words, b_words, a_done, b_done;
    always #5 clk = ~clk;

    // A uses 2092 input bytes, four bytes of right padding and nine bytes
    // of the second row. B coalesces two rows and pads a third lane locally.
    operand_fetch #(.A_LANE_COUNT(1), .B_LANE_COUNT(3), .K_DEPTH(4096)) dut (
        .clk, .reset, .busy, .error,
        .conv_mode(1), .conv_input_base(A), .conv_input_h(2), .conv_input_w(523),
        .conv_input_c(4), .conv_kernel_h(2), .conv_kernel_w(524),
        .conv_stride_h(1), .conv_stride_w(1), .conv_pad_top(0), .conv_pad_left(0),
        .conv_pad_zero_point(8'ha5), .conv_output_w(1), .conv_output_positions(1),
        .conv_m_start(0), .conv_k_start(0),
        .a_load_req, .a_load_accept, .a_load_done, .a_load_error,
        .a_base_addr(A), .a_stride_bytes(0), .a_load_size(2105), .a_valid_lanes(1),
        .b_load_req, .b_load_accept, .b_load_done, .b_load_error,
`ifdef NPU_FLEXCROSS
        .tensor_rows, .tensor_stride, .b_stride_bytes(b_pitch),
`else
        .b_stride_bytes(1032),
`endif
        .b_base_addr(B), .b_load_size(1032), .b_valid_lanes(2),
        .a_bank_load_req(), .a_bank_load_grant(1), .a_bank_load_bank(0), .a_bank_load_done(),
        .b_bank_load_req(), .b_bank_load_grant(1), .b_bank_load_bank(0), .b_bank_load_done(),
        .a_wen, .a_wbank(), .a_wlane(), .a_waddr, .a_wdata,
        .b_wen, .b_wbank(), .b_wlane, .b_waddr, .b_wdata,
        .m_axi_arid(), .m_axi_araddr(araddr), .m_axi_arlen(arlen),
        .m_axi_arsize(), .m_axi_arburst(), .m_axi_arvalid(arvalid), .m_axi_arready(arready),
        .m_axi_rid(0), .m_axi_rdata(rdata), .m_axi_rresp(rresp),
        .m_axi_rlast(rlast), .m_axi_rvalid(rvalid), .m_axi_rready(rready)
    );

    function automatic logic [7:0] sample(input logic [63:0] addr);
        return 8'(addr ^ (addr >> 8));
    endfunction

    always @(posedge clk) begin
        if (reset || (b_load_req && b_load_accept)) begin
            a_words <= 0; b_words <= 0; a_done <= 0; b_done <= 0;
        end else begin
            if (a_wen) begin
                if (int'(a_waddr) != a_words) $fatal(1, "Wrong A index");
                for (int i=0; i<8; i++) begin
                    int k;
                    logic [7:0] expected;
                    k = a_words*8+i;
                    expected = k < 2092 ? sample(A+64'(k)) : k < 2096 ? 8'ha5 :
                               k < 2105 ? sample(A+64'(k)-4) : 0;
                    if (a_wdata[8*i+:8] !== expected) $fatal(1, "Wrong A byte %0d", k);
                end
                a_words <= a_words + 1;
            end
            if (b_wen) begin
                if (int'(b_wlane) != b_words/129 || int'(b_waddr) != b_words%129)
                    $fatal(1, "Wrong B index");
                for (int i=0; i<8; i++)
                    if (b_wdata[8*i+:8] !== (b_words < 258 ? sample(B+64'(b_words)*8+64'(i)) : 0))
                        $fatal(1, "Wrong B word %0d", b_words);
                b_words <= b_words + 1;
            end
            if (a_load_done) begin
                if (a_load_error !== fail_a || error !== fail_a || a_words != 264)
                    $fatal(1, "Wrong A completion");
                a_done <= a_done + 1;
            end
            if (b_load_done) begin
                if (b_load_error !== fail_b || error !== fail_b || b_words != 387)
                    $fatal(1, "Wrong B completion");
                b_done <= b_done + 1;
            end
        end
    end

    task automatic respond(input logic [63:0] base, input int beats, bad_beat);
        while (!arvalid) @(negedge clk);
`ifdef NPU_FLEXCROSS
        if (tensor_rows !== (base == B && strided ? 2 : 1) ||
            tensor_stride !== (base == B ? b_pitch : 0) ||
            araddr !== base || (arlen + 1) * tensor_rows !== beats)
`else
        if (araddr !== base || arlen !== beats-1)
`endif
            $fatal(1, "Wrong logical request %h len=%0d", araddr, arlen);
        arready = 1;
        @(negedge clk);
        arready = 0;
        for (int beat=0; beat<beats; beat++) begin
            if (beat%11 == 0) @(negedge clk);
            for (int i=0; i<8; i++) rdata[8*i+:8] = sample(base+64'(beat)*8+64'(i));
            rresp = beat == bad_beat ? 2'b10 : 0;
            rlast = beat == beats-1;
            rvalid = 1;
            do @(posedge clk); while (!rready);
            @(negedge clk);
            rvalid = 0;
        end
    endtask

    initial begin
        clk = 0; reset = 1; a_load_req = 0; b_load_req = 0;
        arready = 0; rvalid = 0; rlast = 0; rresp = 0; rdata = 0;
        repeat (4) @(negedge clk);
        reset = 0;
        for (int pass=0; pass<3; pass++) begin
            fail_b = pass == 0;
            fail_a = pass == 1;
            b_load_req = 1;
            @(posedge clk);
            if (!b_load_accept) $fatal(1, "B not accepted");
            @(negedge clk);
            b_load_req = 0;
            while (!arvalid) @(negedge clk);
            // A joins the arbitration after B has been presented on a stall.
            a_load_req = 1;
            @(posedge clk);
            if (!a_load_accept) $fatal(1, "A not accepted");
            @(negedge clk);
            a_load_req = 0;
            repeat (8) begin
`ifdef NPU_FLEXCROSS
                if (!arvalid || araddr !== B || arlen !== (strided ? 128 : 257))
                    $fatal(1, "B changed on stall");
`else
                if (!arvalid || araddr !== B || arlen !== 257) $fatal(1, "B changed on stall");
`endif
                @(negedge clk);
            end
            respond(B, 258, fail_b ? 2 : -1);
            respond(A & ~64'd7, 262, -1);
            respond((A+2092) & ~64'd7, 2, fail_a ? 1 : -1);
            while (busy || a_done == 0 || b_done == 0) @(negedge clk);
            if (a_done != 1 || b_done != 1 || error || arvalid) $fatal(1, "Bad retirement");
        end
        $display("PASS idma_operand_fetch_tb");
        $finish;
    end

    initial #50000 $fatal(1, "Operand read timeout");
endmodule
