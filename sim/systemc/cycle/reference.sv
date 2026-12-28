// Offline oracle only. No part of this hierarchy is linked into sc-cycle.
module reference_top (
    input logic clk, reset, start,
    input logic [63:0] desc_base,
    input logic [15:0] desc_count,
    output logic busy, done, error,
    output logic m_axi_arid, m_axi_arvalid, m_axi_rready,
    output logic [63:0] m_axi_araddr,
    output logic [7:0] m_axi_arlen,
    output logic [2:0] m_axi_arsize,
    output logic [1:0] m_axi_arburst,
    input logic m_axi_arready, m_axi_rid, m_axi_rlast, m_axi_rvalid,
    input logic [63:0] m_axi_rdata,
    input logic [1:0] m_axi_rresp,
    output logic m_axi_awid, m_axi_awvalid, m_axi_wvalid, m_axi_wlast, m_axi_bready,
    output logic [63:0] m_axi_awaddr, m_axi_wdata,
    output logic [7:0] m_axi_awlen, m_axi_wstrb,
    output logic [2:0] m_axi_awsize,
    output logic [1:0] m_axi_awburst,
    input logic m_axi_awready, m_axi_wready, m_axi_bid, m_axi_bvalid,
    input logic [1:0] m_axi_bresp,
    output logic [15:0] events,
    output logic [47:0] tile,
    output logic [63:0] rd_addr, wr_addr,
    output logic [31:0] rd_bytes, wr_bytes,
    output logic [7:0] stream
);
    npu_top dut (.acc_out(), .*);
    `define GEMM dut.u_npu_gemm_engine
    assign events = {
        `GEMM.psum_wr_en, `GEMM.psum_rd_en,
        `GEMM.scheduler_b_load_done, `GEMM.scheduler_a_load_done,
        `GEMM.scheduler_b_load_accept, `GEMM.scheduler_a_load_accept,
        `GEMM.result_retired, `GEMM.matrix_done_effective,
        `GEMM.core_done, `GEMM.scheduler_matrix_start,
        `GEMM.scheduler_done, `GEMM.scheduler_start,
        dut.engine_done, dut.buf_launch,
        dut.frontend_exec_done, dut.frontend_cmd_valid
    };
    assign tile = {`GEMM.compute_m_tile_idx, `GEMM.compute_n_tile_idx,
                   `GEMM.u_gemm_tile_scheduler.compute_k_q};
    `undef GEMM
    assign rd_addr = dut.u_conv_buf.req_addr;
    assign rd_bytes = (dut.u_conv_buf.req_len + 1) << 3;
    assign wr_addr = dut.wr.req_addr;
    assign wr_bytes = dut.wr.req_bytes;
    assign stream = {dut.ack.rsp_valid && dut.wr.rsp_ready,
                     dut.wr.tvalid && dut.ack.tready, dut.wr.tvalid,
                     dut.wr.req_valid && dut.ack.req_ready, dut.wr.req_valid,
                     dut.u_conv_buf.tvalid && dut.u_conv_buf.tready,
                     dut.u_conv_buf.req_valid && dut.u_conv_buf.req_ready,
                     dut.u_conv_buf.req_valid};
endmodule
