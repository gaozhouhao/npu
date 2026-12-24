`timescale 1ns/1ps

// A and B each have two one-beat rows separated by a gap. A first-row
// SLVERR must still let the packer complete its full, padded SRAM tile.
// A last-row SLVERR must not be visible to the next command.
module gemm_read_error_tb;
    localparam logic [63:0] A = 64'h1000, B = 64'h2000;
    logic clk = 0, reset, cmd_valid, cmd_ready, busy, done, error;
    logic [63:0] araddr, fault_addr;
`ifdef NPU_IDMA
    // Internal logical length (words minus one). Physical AXI ARLEN stays 8 bits.
    logic [31:0] arlen;
`else
    logic [7:0] arlen;
`endif
    logic arvalid, rvalid, rready;
    logic [1:0] rresp;
    logic awvalid, awready, wvalid, wready, wlast, bvalid, bready;
    int injected, failures;
    always #5 clk = ~clk;

    npu_gemm_engine #(.K_TILE_SIZE(16), .POOL_LINE_WORDS(16)) dut (
        .clk, .reset, .cmd_valid, .cmd_ready, .busy, .done, .error, .acc_out(),
        .cmd_m(2), .cmd_n(2), .cmd_k(8),
        .cmd_a_base(A), .cmd_b_base(B), .cmd_c_base(64'h3000),
        .cmd_a_stride_bytes(16), .cmd_b_stride_bytes(16), .cmd_c_stride_bytes(8),
        .cmd_conv_mode(0), .conv_buf_m_offset(0), .conv_buf_n_offset(0),
        .cmd_conv_input_h(0), .cmd_conv_input_w(0), .cmd_conv_input_c(0),
        .cmd_conv_kernel_h(0), .cmd_conv_kernel_w(0), .cmd_conv_stride_h(1),
        .cmd_conv_stride_w(1), .cmd_conv_pad_top(0), .cmd_conv_pad_left(0),
        .cmd_conv_output_w(0), .cmd_conv_output_positions(0),
        .cmd_bias_en(0), .cmd_requant_en(0), .cmd_relu_en(0), .cmd_per_channel_en(0),
        .cmd_multi_k_a_reuse(0), .cmd_b_stationary(0), .cmd_fuse_maxpool(0),
        .cmd_pool_config(0), .cmd_param_base(0),
        .operand64_arid(), .operand64_araddr(araddr), .operand64_arlen(arlen),
        .operand64_arsize(), .operand64_arburst(), .operand64_arvalid(arvalid),
        .operand64_arready(!rvalid), .operand64_rid(0), .operand64_rdata({8{8'd1}}),
        .operand64_rresp(rresp), .operand64_rlast(1), .operand64_rvalid(rvalid),
        .operand64_rready(rready),
        .m_axi_arid(), .m_axi_araddr(), .m_axi_arlen(), .m_axi_arsize(), .m_axi_arburst(),
        .m_axi_arvalid(), .m_axi_arready(0), .m_axi_rid(0), .m_axi_rdata(0),
        .m_axi_rresp(0), .m_axi_rlast(0), .m_axi_rvalid(0), .m_axi_rready(),
        .m_axi_awid(), .m_axi_awaddr(), .m_axi_awlen(), .m_axi_awsize(), .m_axi_awburst(),
        .m_axi_wdata(), .m_axi_wstrb(), .m_axi_bid(0), .m_axi_bresp(0),
`ifdef NPU_IDMA
        .m_axi_awvalid(), .m_axi_awready(0), .m_axi_wvalid(), .m_axi_wready(0),
        .m_axi_wlast(), .m_axi_bvalid(0), .m_axi_bready(),
        .result64_awid(), .result64_awaddr(), .result64_awlen(), .result64_awsize(),
        .result64_awburst(), .result64_wdata(), .result64_wstrb(), .result64_bid(0),
        .result64_bresp(0), .result64_awvalid(awvalid), .result64_awready(awready),
        .result64_wvalid(wvalid), .result64_wready(wready), .result64_wlast(wlast),
        .result64_bvalid(bvalid), .result64_bready(bready)
`else
        .m_axi_awvalid(awvalid), .m_axi_awready(awready), .m_axi_wvalid(wvalid),
        .m_axi_wready(wready), .m_axi_wlast(wlast), .m_axi_bvalid(bvalid), .m_axi_bready(bready)
`endif
    );

    assign awready = !wready && !bvalid;
    always_ff @(posedge clk) begin
        if (reset) begin
            rvalid <= 0;
            rresp <= 0;
            wready <= 0;
            bvalid <= 0;
            injected <= 0;
        end else begin
            if (cmd_valid && cmd_ready) injected <= 0;
            if (arvalid && !rvalid) begin
                if (arlen != 0) $fatal(1, "Expected a single-beat row");
                rvalid <= 1;
                rresp <= araddr == fault_addr ? 2'b10 : 2'b00;
            end
            if (rvalid && rready) begin
                rvalid <= 0;
                if (rresp != 0) injected <= injected + 1;
            end
            if (awvalid && awready) wready <= 1;
            if (wvalid && wready && wlast) begin
                wready <= 0;
                bvalid <= 1;
            end
            if (bvalid && bready) bvalid <= 0;
        end
    end

    task automatic run(input logic [63:0] bad_addr);
        int cycles;
        if (!cmd_ready) $fatal(1, "Command not accepted");
        fault_addr = bad_addr;
        cmd_valid = 1;
        @(negedge clk);
        cmd_valid = 0;
        cycles = 0;
        while (!done && cycles < 500) begin
            @(negedge clk);
            cycles++;
        end
        if (injected != int'(bad_addr != 0)) $fatal(1, "Unexpected number of SLVERRs");
        if (!done) $fatal(1, "GEMM timeout after SLVERR at %h, busy=%b", bad_addr, busy);
        if (arvalid || rvalid || awvalid || wvalid || wready || bvalid)
            $fatal(1, "GEMM completed with outstanding AXI traffic");
        if (error !== (bad_addr != 0)) begin
            $display("Wrong GEMM status: SLVERRs=%0d error=%b", injected, error);
            failures++;
        end
        @(negedge clk);
    endtask

    initial begin
        reset = 1; cmd_valid = 0; failures = 0;
        repeat (4) @(negedge clk);
        reset = 0;
        run(0);
        run(A + 16);
        run(0);
        run(A);
        run(0);
        run(B);
        run(0);
        if (failures != 0) $fatal(1, "Incorrect error flag on %0d commands", failures);
        $display("PASS gemm_read_error_tb");
        $finish;
    end
endmodule
