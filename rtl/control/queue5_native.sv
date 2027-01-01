// Reconstructed native Queue5 interconnect. The parent holds the selected
// client through response. Ports 1/2/3 carry no 64-bit slice conversion.
module queue5_native (
    input logic clk, reset,
    input program_pkg::move_t move,
    output logic move_done, move_error,
    input logic [2:0] read_client, write_client,
    input npu_idma_pkg::rd_cmd_t rd,
    output npu_idma_pkg::wide_read_t resp,
    input npu_idma_pkg::wide_write_t wr,
    output npu_idma_pkg::wr_ret_t ack,
    output logic [63:0] araddr, awaddr,
    output logic [7:0] arlen, awlen,
    output logic arid, arvalid, rready,
    input logic arready, rvalid, rlast, rid,
    input logic [255:0] rdata,
    input logic [1:0] rresp,
    output logic awid, awvalid, wvalid, wlast, bready,
    output logic [2:0] awsize,
    output logic [1:0] awburst,
    output logic [255:0] wdata,
    output logic [31:0] wstrb,
    input logic awready, wready, bvalid, bid,
    input logic [1:0] bresp
);
    import npu_idma_pkg::*;
    wide_write_t ddr;
    wr_ret_t reply;
    wire [5:0] iv, il, ir, ov, ol, ore;
    wire [5:0][2:0] dest, src;
    wire [5:0][319:0] tx, rx;
    wire busy, ready;
    npu_flexcross #(.PORTS(6), .DATA_WIDTH(320), .DEPTH(4)) crossbar (
        .clk, .reset, .busy, .in_valid(iv), .in_last(il), .in_ready(ir),
        .in_dest(dest), .in_data(tx), .out_valid(ov), .out_last(ol),
        .out_ready(ore), .out_src(src), .out_data(rx)
    );
    // A 320-bit flit carries 32 bytes of data, 32 strobes and sideband.
    for (genvar p=1; p<=3; p++) begin : compute
        assign iv[p] = write_client==p && wr.tvalid;
        assign il[p] = wr.tlast;
        assign dest[p] = wr.req_addr[63] ? 3'd4 : 3'd0;
        assign tx[p] = {32'd0,wr.tkeep,wr.tdata};
        assign ore[p] = read_client==p && rd.tready;
    end
    assign resp = '{req_ready:ready, tvalid:ov[read_client], tdata:rx[read_client][255:0],
        tkeep:rx[read_client][287:256], tlast:ol[read_client], error:|rx[read_client][290:288]};
    queue5_fabric fabric (
        .clk, .reset, .shared_p4(1'b1), .move, .move_done, .move_error,
        .aux_valid(rd.req_valid), .aux_addr(rd.req_addr), .aux_bytes(rd.req_bytes),
        .read_port(read_client), .fetch_ready(ready), .local_write(wr.req_addr[63]),
        .writer_ready(ir[write_client]), .wr, .ack, .ddr_wr(ddr), .ddr_ack(reply),
        .tx_valid({iv[5:4],iv[0]}), .tx_last({il[5:4],il[0]}),
        .tx_dest({dest[5:4],dest[0]}), .tx_data({tx[5:4],tx[0]}),
        .tx_ready({ir[5:4],ir[0]}), .rx_ready({ore[5:4],ore[0]}),
        .rx_valid({ov[5:4],ov[0]}), .rx_last({ol[5:4],ol[0]}),
        .rx_data({rx[5:4],rx[0]}), .araddr, .arlen, .arid, .arvalid, .arready,
        .rready, .rvalid, .rlast, .rid, .rdata, .rresp
    );
`ifdef NPU_SC_FAST_MEM
    assign {awid,awaddr,awlen,awsize,awburst,awvalid,wdata,wstrb,wlast,wvalid,bready} = '0;
    queue5_fast_write writer (.clk, .reset, .wr(ddr), .ack(reply));
`else
    npu_idma_write writer (
        .clk, .reset, .req_valid(ddr.req_valid), .req_addr(ddr.req_addr),
        .req_bytes(ddr.req_bytes), .req_ready(reply.req_ready),
        .tvalid(ddr.tvalid), .tdata(ddr.tdata), .tkeep(ddr.tkeep), .tlast(ddr.tlast),
        .tready(reply.tready), .rsp_ready(ddr.rsp_ready), .rsp_valid(reply.rsp_valid),
        .rsp_error(reply.rsp_error), .m_axi_awid(awid), .m_axi_awaddr(awaddr),
        .m_axi_awlen(awlen), .m_axi_awsize(awsize), .m_axi_awburst(awburst),
        .m_axi_awvalid(awvalid), .m_axi_awready(awready), .m_axi_wdata(wdata),
        .m_axi_wstrb(wstrb), .m_axi_wlast(wlast), .m_axi_wvalid(wvalid),
        .m_axi_wready(wready), .m_axi_bid(bid), .m_axi_bresp(bresp),
        .m_axi_bvalid(bvalid), .m_axi_bready(bready)
    );
`endif
endmodule
