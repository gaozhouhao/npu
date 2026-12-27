`timescale 1ns/1ps

// Vary M/N/K, output format, A/B reuse and AXI write delay at run time.
module gemm_output_tb #(
    parameter int K_TILE_SIZE = 256,
    parameter int PSUM_SLOTS = 4,
    parameter int A_BUFFER_COUNT = 2,
    parameter int B_BUFFER_COUNT = 2
);
    logic clk = 0;
    logic reset;
    always #5 clk = ~clk;
    integer k_size = 260, int8_mode = 0, a_reuse = 0, write_gap = 0;
    integer m_size = 8, n_size = 8, b_stationary = 0;
    integer psum_reads = 0, psum_writes = 0;
    integer a_overlap_writes = 0, b_overlap_writes = 0;
    integer drain_overlap, bank_overlap, psum_grants, bias_grants, collisions;
    bit check_priority, bias_waiting, psum_returning, wrap_seen;
    logic [PSUM_SLOTS-1:0] slots_seen = '0;
    integer ab_stride, c_stride, cycles, start_cycle, expected, actual, address;

    logic m_axi_arid, m_axi_arvalid, m_axi_arready, m_axi_rid, m_axi_rlast, m_axi_rvalid, m_axi_rready;
    logic [63:0] m_axi_araddr, m_axi_rdata;
    logic [7:0] m_axi_arlen;
    logic [2:0] m_axi_arsize;
    logic [1:0] m_axi_arburst, m_axi_rresp;
    logic m_axi_awid, m_axi_awvalid, m_axi_awready, m_axi_wlast, m_axi_wvalid, m_axi_wready;
    logic m_axi_bid, m_axi_bvalid, m_axi_bready;
    logic [63:0] m_axi_awaddr;
    logic [7:0] m_axi_awlen;
    logic [2:0] m_axi_awsize;
    logic [1:0] m_axi_awburst, m_axi_bresp;
    logic [31:0] m_axi_wdata;
    logic [3:0] m_axi_wstrb;
    axi_memory_model memory (.*);

    // Parameters use the executor's separate AXI32 read port.
    logic p_arid, p_arvalid, p_arready, p_rid, p_rlast, p_rvalid, p_rready;
    logic [63:0] p_araddr;
    logic [31:0] p_rdata;
    logic [7:0] p_arlen;
    logic [2:0] p_arsize;
    logic [1:0] p_arburst, p_rresp;
    axi_memory_model #(.READ_DATA_WIDTH(32)) parameter_memory (
        .clk(clk), .reset(reset),
        .m_axi_arid(p_arid), .m_axi_araddr(p_araddr), .m_axi_arlen(p_arlen),
        .m_axi_arsize(p_arsize), .m_axi_arburst(p_arburst), .m_axi_arvalid(p_arvalid),
        .m_axi_arready(p_arready), .m_axi_rid(p_rid), .m_axi_rdata(p_rdata),
        .m_axi_rresp(p_rresp), .m_axi_rlast(p_rlast), .m_axi_rvalid(p_rvalid), .m_axi_rready(p_rready),
        .m_axi_awid(1'b0), .m_axi_awaddr(64'd0), .m_axi_awlen(8'd0),
        .m_axi_awsize(3'd2), .m_axi_awburst(2'b01), .m_axi_awvalid(1'b0), .m_axi_awready(),
        .m_axi_wdata(32'd0), .m_axi_wstrb(4'd0), .m_axi_wlast(1'b0), .m_axi_wvalid(1'b0),
        .m_axi_wready(), .m_axi_bid(), .m_axi_bresp(), .m_axi_bvalid(), .m_axi_bready(1'b1)
    );

    logic cmd_valid, cmd_ready, busy, done, error;
    logic signed [31:0] acc_out [4][4];
    npu_gemm_engine #(
        .K_TILE_SIZE(K_TILE_SIZE), .PSUM_SLOT_COUNT(PSUM_SLOTS),
        .A_REUSE_BLOCK_SIZE(PSUM_SLOTS),
        .A_BUFFER_COUNT(A_BUFFER_COUNT), .B_BUFFER_COUNT(B_BUFFER_COUNT)
    ) dut (
        .clk(clk), .reset(reset), .cmd_valid(cmd_valid), .cmd_ready(cmd_ready),
        .cmd_m(32'(m_size)), .cmd_n(32'(n_size)), .cmd_k(32'(k_size)),
        .cmd_a_base(64'h1000), .cmd_b_base(64'h3000), .cmd_c_base(64'h7000),
        .cmd_a_stride_bytes(32'(ab_stride)), .cmd_b_stride_bytes(32'(ab_stride)),
        .cmd_c_stride_bytes(32'(c_stride)),
        .busy(busy), .done(done), .error(error), .acc_out(acc_out),
        .conv_buf_m_offset('0), .conv_buf_n_offset('0),
        .cmd_conv_mode(1'b0), .cmd_conv_input_h(32'd0), .cmd_conv_input_w(32'd0),
        .cmd_conv_input_c(32'd0), .cmd_conv_kernel_h(32'd0), .cmd_conv_kernel_w(32'd0),
        .cmd_conv_stride_h(32'd1), .cmd_conv_stride_w(32'd1), .cmd_conv_pad_top(32'd0),
        .cmd_conv_pad_left(32'd0), .cmd_conv_output_w(32'd0), .cmd_conv_output_positions(32'd0),
        .cmd_bias_en(int8_mode != 0), .cmd_requant_en(int8_mode != 0),
        .cmd_relu_en(int8_mode != 0), .cmd_per_channel_en(int8_mode != 0),
        .cmd_multi_k_a_reuse(a_reuse != 0), .cmd_b_stationary(b_stationary != 0),
        .cmd_fuse_maxpool(1'b0), .cmd_pool_config(32'd0), .cmd_param_base(64'h5000),
        .operand64_arid(m_axi_arid), .operand64_araddr(m_axi_araddr),
        .operand64_arlen(m_axi_arlen), .operand64_arsize(m_axi_arsize),
        .operand64_arburst(m_axi_arburst), .operand64_arvalid(m_axi_arvalid),
        .operand64_arready(m_axi_arready), .operand64_rid(m_axi_rid),
        .operand64_rdata(m_axi_rdata), .operand64_rresp(m_axi_rresp),
        .operand64_rlast(m_axi_rlast), .operand64_rvalid(m_axi_rvalid), .operand64_rready(m_axi_rready),
        .m_axi_arid(p_arid), .m_axi_araddr(p_araddr), .m_axi_arlen(p_arlen),
        .m_axi_arsize(p_arsize), .m_axi_arburst(p_arburst), .m_axi_arvalid(p_arvalid),
        .m_axi_arready(p_arready), .m_axi_rid(p_rid), .m_axi_rdata(p_rdata),
        .m_axi_rresp(p_rresp), .m_axi_rlast(p_rlast), .m_axi_rvalid(p_rvalid), .m_axi_rready(p_rready),
        .m_axi_awid(m_axi_awid), .m_axi_awaddr(m_axi_awaddr), .m_axi_awlen(m_axi_awlen),
        .m_axi_awsize(m_axi_awsize), .m_axi_awburst(m_axi_awburst),
        .m_axi_awvalid(m_axi_awvalid), .m_axi_awready(m_axi_awready),
        .m_axi_wdata(m_axi_wdata), .m_axi_wstrb(m_axi_wstrb), .m_axi_wlast(m_axi_wlast),
        .m_axi_wvalid(m_axi_wvalid), .m_axi_wready(m_axi_wready), .m_axi_bid(m_axi_bid),
        .m_axi_bresp(m_axi_bresp), .m_axi_bvalid(m_axi_bvalid), .m_axi_bready(m_axi_bready)
    );

    function automatic integer a_value(input integer row, k);
        return row - 4 + (k % 3) - 1;
    endfunction
    function automatic integer b_value(input integer col, k);
        return col - 3 - (k % 5) + 2;
    endfunction
    function automatic integer shift_value(input integer col);
        // Keep large products below saturation so a stale channel tag is visible.
        return check_priority ? 7 + col%4 : 2;
    endfunction

    always @(posedge clk) begin
        if (reset) cycles <= 0;
        else cycles <= cycles + 1;
    end

    always @(posedge clk) if (!reset) begin
        // An accepted request may still be waiting for a bank. Count actual
        // SRAM writes during compute, and protect the bank feeding the PE.
        if (dut.core_busy && dut.a_wen) begin
            if (A_BUFFER_COUNT == 1 || dut.a_wbank === dut.a_compute_bank)
                $fatal(1, "A load overwrote the computing bank");
            a_overlap_writes <= a_overlap_writes + 1;
        end
        if (dut.core_busy && dut.b_wen) begin
            if (B_BUFFER_COUNT == 1 || dut.b_wbank === dut.b_compute_bank)
                $fatal(1, "B load overwrote the computing bank");
            b_overlap_writes <= b_overlap_writes + 1;
        end
        if (dut.u_result_path.psum_rd_en) psum_reads <= psum_reads + 1;
        if (dut.u_result_path.psum_wr_en) begin
            psum_writes <= psum_writes + 1;
            slots_seen[dut.u_result_path.psum_wr_slot] <= 1'b1;
        end
    end

    always @(posedge clk) begin
        if (reset) begin
            drain_overlap <= 0;
            bank_overlap <= 0;
            psum_grants <= 0;
            bias_grants <= 0;
            collisions <= 0;
            bias_waiting <= 0;
            psum_returning <= 0;
            wrap_seen <= 0;
        end else if (dut.use_psum_path) begin
            if (dut.u_result_path.c_ren &&
                (dut.u_result_path.psum_rd_en || dut.u_result_path.psum_wr_en))
                bank_overlap <= bank_overlap + 1;
            if (dut.u_result_path.drain_active_q) begin
                if (dut.core_busy) drain_overlap <= drain_overlap + 1;
                if (dut.core_done && dut.psum_target_slot == dut.u_result_path.drain_slot_q)
                    wrap_seen <= 1'b1;
                if ((dut.u_result_path.psum_rd_en &&
                     dut.u_result_path.psum_rd_slot == dut.u_result_path.drain_slot_q) ||
                    (dut.u_result_path.psum_wr_en &&
                     dut.u_result_path.psum_wr_slot == dut.u_result_path.drain_slot_q))
                    $fatal(1, "PSUM accessed active drain slot %0d", dut.u_result_path.drain_slot_q);
            end
            // Every synchronous PSUM return must be added immediately, including
            // cycles with a pending Bias row. The latter must wait for its turn.
            psum_returning <= dut.u_result_path.psum_rd_en;
            if (psum_returning !== dut.u_result_path.psum_alu_use)
                $fatal(1, "PSUM did not receive the adder on its return cycle");
            if (dut.u_result_path.psum_alu_use) begin
                if (!dut.u_result_path.psum_wr_en || dut.u_result_path.bias_grant)
                    $fatal(1, "PSUM did not have exclusive adder access");
                psum_grants <= psum_grants + 1;
                if (dut.u_result_path.bias_req) collisions <= collisions + 1;
            end
            if (bias_waiting && !dut.u_result_path.bias_req)
                $fatal(1, "Dropped a deferred Bias row");
            bias_waiting <= dut.u_result_path.bias_req && !dut.u_result_path.bias_grant;
            if (dut.u_result_path.bias_grant) bias_grants <= bias_grants + 1;
        end
    end

    initial begin
        check_priority = $test$plusargs("CHECK_PSUM_PRIORITY");
        void'($value$plusargs("M=%d", m_size));
        void'($value$plusargs("N=%d", n_size));
        void'($value$plusargs("B_STATIONARY=%d", b_stationary));
        void'($value$plusargs("K=%d", k_size));
        void'($value$plusargs("INT8=%d", int8_mode));
        void'($value$plusargs("A_REUSE=%d", a_reuse));
        void'($value$plusargs("WRITE_GAP=%d", write_gap));
        ab_stride = ((k_size + 7) / 8) * 8;
        c_stride = int8_mode != 0 ? n_size : 4*n_size;
        if (m_size < 8 || m_size > 20 || m_size%4 != 0 || m_size*ab_stride > 'h2000 ||
            n_size < 8 || n_size > 20 || n_size%4 != 0 ||
            ab_stride > 1024 || n_size*ab_stride > 'h4000)
            $fatal(1, "Test data exceeds AXI memory layout");
        reset = 1; cmd_valid = 0;
        for (int i = 0; i < 8192; i++) begin
            memory.mem[i] = 0;
            parameter_memory.mem[i] = 0;
        end
        for (int word_idx = 0; word_idx < m_size*c_stride/4; word_idx++)
            memory.mem[('h7000>>2) + word_idx] = 32'ha5a5a5a5;
        for (int row = 0; row < m_size; row++)
            for (int k = 0; k < k_size; k++) begin
                address = 'h1000 + row*ab_stride + k;
                memory.mem[address>>2][(address%4)*8 +: 8] = 8'(a_value(row, k));
            end
        for (int row = 0; row < n_size; row++)
            for (int k = 0; k < k_size; k++) begin
                address = 'h3000 + row*ab_stride + k;
                memory.mem[address>>2][(address%4)*8 +: 8] = 8'(b_value(row, k));
            end
        // Per-channel format: global zero points, then bias/multiplier/shift per column.
        for (int col = 0; col < n_size; col++) begin
            parameter_memory.mem[('h5000 + 16 + col*12)>>2] = col*11 - 35;
            parameter_memory.mem[('h5000 + 20 + col*12)>>2] = col%3 + 1;
            parameter_memory.mem[('h5000 + 24 + col*12)>>2] = shift_value(col);
        end
        repeat (4) @(posedge clk);
        @(negedge clk); reset = 0;
        @(negedge clk); cmd_valid = 1;
        wait (cmd_ready === 1'b1);
        @(posedge clk); #1; start_cycle = cycles;
        @(negedge clk); cmd_valid = 0;
        wait (done === 1'b1); #1;
        if (error !== 1'b0) $fatal(1, "Executor error");
        if ($test$plusargs("CHECK_A_PREFETCH") && a_overlap_writes == 0)
            $fatal(1, "No A bank write overlapped computation");
        if ($test$plusargs("CHECK_B_PREFETCH") && b_overlap_writes == 0)
            $fatal(1, "No B bank write overlapped computation");
        if ($test$plusargs("CHECK_PSUM_WRAP") && !wrap_seen)
            $fatal(1, "Missed reuse of a bank still draining the previous group");
        for (int row = 0; row < m_size; row++)
            for (int col = 0; col < n_size; col++) begin
                integer divisor;
                expected = 0;
                for (int k = 0; k < k_size; k++)
                    expected += a_value(row, k) * b_value(col, k);
                address = 'h7000 + row*c_stride + col*(int8_mode != 0 ? 1 : 4);
                if (int8_mode != 0) begin
                    expected = (expected + col*11 - 35) * (col%3 + 1);
                    // Round to nearest, ties away from zero; ReLU then clamp to INT8.
                    divisor = 1 << shift_value(col);
                    if (expected < 0) expected = -((-expected + divisor/2) / divisor);
                    else expected = (expected + divisor/2) / divisor;
                    if (expected < 0) expected = 0;
                    if (expected > 127) expected = 127;
                    actual = 32'($signed(memory.mem[address>>2][(address%4)*8 +: 8]));
                end else actual = $signed(memory.mem[address>>2]);
                if (actual !== expected)
                    $fatal(1, "C[%0d,%0d] got=%0d expected=%0d", row, col, actual, expected);
            end
        // Each tile contributes four rows. First K must never read stale C.
        if ((a_reuse != 0 || b_stationary != 0) && PSUM_SLOTS > 1 && k_size > K_TILE_SIZE) begin
            if (psum_reads != m_size/4*n_size*((k_size-1)/K_TILE_SIZE) ||
                psum_writes != psum_reads + m_size/4*n_size || psum_grants != psum_reads)
                $fatal(1, "Unexpected PSUM reads=%0d writes=%0d adds=%0d", psum_reads, psum_writes, psum_grants);
            for (int s = 0; s < PSUM_SLOTS; s++)
                if (slots_seen[s] !== (s < (b_stationary != 0 ? m_size : n_size)/4))
                    $fatal(1, "Unexpected PSUM slot mask %b", slots_seen);
        end else if (psum_reads != 0 || psum_writes != 0)
            $fatal(1, "Unexpected PSUM access");
        if (check_priority) begin
            $display("DRAIN_OVERLAP=%0d BANK_OVERLAP=%0d PSUM_BIAS_COLLISIONS=%0d BIAS_ROWS=%0d",
                     drain_overlap, bank_overlap, collisions, bias_grants);
            if (drain_overlap == 0 || bank_overlap == 0 || collisions == 0 ||
                bias_waiting || bias_grants != m_size/4*n_size)
                $fatal(1, "Missing PSUM priority coverage or incomplete Bias writeback");
        end
        $display("PERF K=%0d INT8=%0d A_REUSE=%0d WRITE_GAP=%0d cycles=%0d AR=%0d PARAM_AR=%0d AW=%0d W=%0d A_OVERLAP_WRITES=%0d",
                 k_size, int8_mode, a_reuse, write_gap, cycles-start_cycle,
                 memory.read_requests, parameter_memory.read_requests,
                 memory.write_requests, memory.write_beats, a_overlap_writes);
        $display("TEST_PASS gemm_output_tb elements=%0d N=%0d B_STATIONARY=%0d", m_size*n_size, n_size, b_stationary);
        $finish;
    end
    initial begin
        #1000000;
        $fatal(1, "Executor timeout");
    end
endmodule
