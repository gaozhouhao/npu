// One direction per instance so that a read feeding the compute array can
// progress while the previous tile is being written. All addresses and lengths
// are in bytes. The stream is packed starting at lane zero on every request.
module npu_idma_channel #(
    localparam int unsigned BUS_BITS = npu_idma_pkg::BUS_BITS,
    localparam int unsigned BUS_BYTES = BUS_BITS/8,
    parameter bit WRITE = 0,
    parameter int unsigned ADDR_WIDTH = 64, ID_WIDTH = 1, DEPTH = 4
) (
    input logic clk, reset,
    input logic req_valid,
    output logic req_ready,
    input logic [ADDR_WIDTH-1:0] req_addr,
    input logic [31:0] req_bytes,
    output logic rsp_valid, rsp_error,

    input logic [BUS_BITS-1:0] in_data,
    input logic [BUS_BYTES-1:0] in_keep,
    input logic in_last, in_valid,
    output logic in_ready,
    output logic [BUS_BITS-1:0] out_data,
    output logic [BUS_BYTES-1:0] out_keep,
    output logic out_last, out_valid,
    input logic out_ready,

    output logic [ID_WIDTH-1:0] arid,
    output logic [ADDR_WIDTH-1:0] araddr,
    output logic [7:0] arlen,
    output logic arvalid,
    input logic arready,
    input logic [ID_WIDTH-1:0] rid,
    input logic [BUS_BITS-1:0] rdata,
    input logic [1:0] rresp,
    input logic rlast, rvalid,
    output logic rready,

    output logic [ID_WIDTH-1:0] awid,
    output logic [ADDR_WIDTH-1:0] awaddr,
    output logic [7:0] awlen,
    output logic [2:0] awsize,
    output logic [1:0] awburst,
    output logic awvalid,
    input logic awready,
    output logic [BUS_BITS-1:0] wdata,
    output logic [BUS_BYTES-1:0] wstrb,
    output logic wlast, wvalid,
    input logic wready,
    input logic [ID_WIDTH-1:0] bid,
    input logic [1:0] bresp,
    input logic bvalid,
    output logic bready
);
    logic [2:0] arsize;
    logic [1:0] arburst;
    // v0.7.4 supports the built-in error handler for AXI-to-AXI only.
    // The direction-specific wrappers check AXI responses and IDs themselves.
    // Keeping rsp_ready high avoids backpressuring either data path when the
    // last stream word and the completion token arrive in different cycles.
    idma_backend_synth_rw_axi_rw_axis #(
        .DataWidth(BUS_BITS), .AddrWidth(ADDR_WIDTH), .AxiIdWidth(ID_WIDTH),
        .TFLenWidth(32), .BufferDepth(3), .NumAxInFlight(DEPTH < 2 ? 2 : DEPTH),
        .ErrorHandling(1'b0), .EnableCompute(1'b0)
    ) i_backend (
        .clk_i(clk), .rst_ni(!reset),
        .req_valid_i(req_valid), .req_ready_o(req_ready),
        .req_length_i(req_bytes),
        .req_src_addr_i(WRITE ? '0 : req_addr),
        .req_dst_addr_i(WRITE ? req_addr : '0),
        .req_src_protocol_i(WRITE ? idma_pkg::AXI_STREAM : idma_pkg::AXI),
        .req_dst_protocol_i(WRITE ? idma_pkg::AXI : idma_pkg::AXI_STREAM),
        .req_axi_id_i('0),
        .req_src_burst_i(axi_pkg::BURST_INCR), .req_dst_burst_i(axi_pkg::BURST_INCR),
        .req_src_cache_i('0), .req_src_lock_i('0), .req_src_prot_i('0),
        .req_src_qos_i('0), .req_src_region_i('0),
        .req_dst_cache_i('0), .req_dst_lock_i('0), .req_dst_prot_i('0),
        .req_dst_qos_i('0), .req_dst_region_i('0),
        .req_decouple_aw_i(1'b1), .req_decouple_rw_i(1'b1),
        .req_src_max_llen_i('0), .req_dst_max_llen_i('0),
        .req_src_reduce_len_i(1'b0), .req_dst_reduce_len_i(1'b0),
        .req_last_i(1'b1), .req_compute_enable_i(1'b0),
        .req_compute_op_i(idma_pkg::COMPUTE_NONE), .req_compute_params_i('0),
        .req_scale_addr_i('0), .eh_req_valid_i(1'b0), .eh_req_i('0), .eh_req_ready_o(),
        .rsp_valid_o(rsp_valid), .rsp_ready_i(1'b1), .rsp_error_o(rsp_error),
        .rsp_cause_o(), .rsp_err_type_o(), .rsp_burst_addr_o(), .rsp_last_o(),
        .idma_busy_o(),

        .axis_read_data_i(in_data), .axis_read_strb_i(in_keep),
        .axis_read_keep_i(in_keep), .axis_read_last_i(in_last),
        .axis_read_id_i('0), .axis_read_dest_i('0), .axis_read_user_i('0),
        .axis_read_tvalid_i(in_valid), .axis_read_tready_o(in_ready),
        .axis_write_data_o(out_data), .axis_write_keep_o(out_keep),
        .axis_write_last_o(out_last), .axis_write_tvalid_o(out_valid),
        .axis_write_tready_i(out_ready), .axis_write_strb_o(),
        .axis_write_id_o(), .axis_write_dest_o(), .axis_write_user_o(),

        .axi_ar_id_o(arid), .axi_ar_addr_o(araddr), .axi_ar_len_o(arlen),
        .axi_ar_size_o(arsize), .axi_ar_burst_o(arburst), .axi_ar_valid_o(arvalid),
        .axi_ar_ready_i(arready), .axi_ar_lock_o(), .axi_ar_cache_o(),
        .axi_ar_prot_o(), .axi_ar_qos_o(), .axi_ar_region_o(), .axi_ar_user_o(),
        .axi_r_id_i(rid), .axi_r_data_i(rdata), .axi_r_resp_i(rresp),
        .axi_r_last_i(rlast), .axi_r_valid_i(rvalid), .axi_r_ready_o(rready),
        .axi_r_user_i('0),

        .axi_aw_id_o(awid), .axi_aw_addr_o(awaddr), .axi_aw_len_o(awlen),
        .axi_aw_size_o(awsize), .axi_aw_burst_o(awburst), .axi_aw_valid_o(awvalid),
        .axi_aw_ready_i(awready), .axi_aw_lock_o(), .axi_aw_cache_o(),
        .axi_aw_prot_o(), .axi_aw_qos_o(), .axi_aw_region_o(), .axi_aw_atop_o(),
        .axi_aw_user_o(), .axi_w_data_o(wdata), .axi_w_strb_o(wstrb),
        .axi_w_last_o(wlast), .axi_w_valid_o(wvalid), .axi_w_ready_i(wready),
        .axi_w_user_o(), .axi_b_id_i(bid), .axi_b_resp_i(bresp),
        .axi_b_valid_i(bvalid), .axi_b_ready_o(bready), .axi_b_user_i('0)
    );

`ifndef SYNTHESIS
    always @(posedge clk) if (!reset) begin
        if (req_valid && req_ready) assert (req_bytes != 0);
        if (arvalid) assert (!WRITE && arsize == 3'($clog2(BUS_BYTES)) && arburst == 1);
        if (awvalid) assert (WRITE && awsize == 3'($clog2(BUS_BYTES)) && awburst == 1);
    end
`endif
endmodule
