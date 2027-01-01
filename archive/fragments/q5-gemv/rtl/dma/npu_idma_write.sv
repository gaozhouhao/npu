// Packed AXI-Stream to AXI. The writer supplies a nonempty descriptor per
// row. iDMA splits unaligned/page-crossing rows and generates WSTRB from the
// address and byte count. Ordered ID zero responses retire one row at a time.
module npu_idma_write #(
    localparam int unsigned BUS_BITS = npu_idma_pkg::BUS_BITS,
    localparam int unsigned BUS_BYTES = BUS_BITS/8,
    parameter int unsigned ADDR_WIDTH = 64, ID_WIDTH = 1,
`ifdef NPU_IDMA_OUTSTANDING
    parameter int unsigned OUTSTANDING = `NPU_IDMA_OUTSTANDING
`else
    parameter int unsigned OUTSTANDING = 4
`endif
) (
    input logic clk, reset,
    input logic req_valid,
    output logic req_ready,
    input logic [ADDR_WIDTH-1:0] req_addr,
    input logic [31:0] req_bytes,
    input logic [BUS_BITS-1:0] tdata,
    input logic [BUS_BYTES-1:0] tkeep,
    input logic tlast, tvalid,
    output logic tready,
    output logic rsp_valid, rsp_error,
    input logic rsp_ready,

    output logic [ID_WIDTH-1:0] m_axi_awid,
    output logic [ADDR_WIDTH-1:0] m_axi_awaddr,
    output logic [7:0] m_axi_awlen,
    output logic [2:0] m_axi_awsize,
    output logic [1:0] m_axi_awburst,
    output logic m_axi_awvalid,
    input logic m_axi_awready,
    output logic [BUS_BITS-1:0] m_axi_wdata,
    output logic [BUS_BYTES-1:0] m_axi_wstrb,
    output logic m_axi_wlast, m_axi_wvalid,
    input logic m_axi_wready,
    input logic [ID_WIDTH-1:0] m_axi_bid,
    input logic [1:0] m_axi_bresp,
    input logic m_axi_bvalid,
    output logic m_axi_bready
);
    localparam int unsigned CW = $clog2(OUTSTANDING+1);
    logic [CW-1:0] pending;
    logic core_ready, core_valid, core_error, core_bready;
    logic burst_error;
    wire space = pending < CW'(OUTSTANDING);
    assign req_ready = !reset && space && core_ready;
    wire issue = req_valid && req_ready;
    wire retire = rsp_valid && rsp_ready;
    // Quiesce the AXI response input while the single response slot is full.
    // The backend has a fall-through B channel and its response sink is
    // always ready. Only the last B of a split row produces core_valid.
    wire accept_b = !rsp_valid || rsp_ready;
    assign m_axi_bready = core_bready && accept_b;
    wire b_fire = m_axi_bvalid && m_axi_bready;
    wire bad_b = b_fire && (m_axi_bid != '0 || m_axi_bresp != 0);

    always_ff @(posedge clk) begin
        if (reset) begin
            pending <= '0;
            rsp_valid <= 0;
            rsp_error <= 0;
            burst_error <= 0;
        end else begin
            if (issue != retire) pending <= issue ? pending+1'b1 : pending-1'b1;
            if (retire) rsp_valid <= 0;
            if (bad_b) burst_error <= 1;
            if (core_valid) begin
                rsp_valid <= 1;
                rsp_error <= burst_error || bad_b || core_error;
                burst_error <= 0;
            end
        end
    end

    npu_idma_channel #(.WRITE(1), .ADDR_WIDTH(ADDR_WIDTH), .ID_WIDTH(ID_WIDTH),
                       .DEPTH(OUTSTANDING)) i_tx (
        .clk, .reset, .req_valid(!reset && req_valid && space), .req_ready(core_ready),
        .req_addr, .req_bytes, .rsp_valid(core_valid), .rsp_error(core_error),
        .in_data(tdata), .in_keep(tkeep), .in_last(tlast), .in_valid(tvalid), .in_ready(tready),
        .out_data(), .out_keep(), .out_last(), .out_valid(), .out_ready(1'b0),
        .arid(), .araddr(), .arlen(), .arvalid(), .arready(1'b0),
        .rid('0), .rdata('0), .rresp('0), .rlast(1'b0), .rvalid(1'b0), .rready(),
        .awid(m_axi_awid), .awaddr(m_axi_awaddr), .awlen(m_axi_awlen),
        .awsize(m_axi_awsize), .awburst(m_axi_awburst),
        .awvalid(m_axi_awvalid), .awready(m_axi_awready),
        .wdata(m_axi_wdata), .wstrb(m_axi_wstrb), .wlast(m_axi_wlast),
        .wvalid(m_axi_wvalid), .wready(m_axi_wready),
        .bid(m_axi_bid), .bresp(m_axi_bresp), .bvalid(m_axi_bvalid && accept_b),
        .bready(core_bready)
    );
`ifndef SYNTHESIS
    initial assert (OUTSTANDING > 0 && OUTSTANDING <= 16);
    always @(posedge clk) if (!reset) begin
        if (core_valid) assert (pending != 0 && accept_b && b_fire);
        if (tvalid && tready) assert (tkeep != 0 && (tlast || &tkeep));
    end
`endif
endmodule
