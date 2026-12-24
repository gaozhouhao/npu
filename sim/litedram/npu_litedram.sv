// DDR3 simulation target for the aligned, full-width AXI4 subset of npu_top.
// The generated simulation CRG provides its own power-on reset. Use one run
// per simulator invocation. Reset here only gates the bus during startup.
module npu_litedram (
    input  logic        clk,
    input  logic        reset,
    output logic        ready,

    input  logic        arid,
    input  logic [63:0] araddr,
    input  logic  [7:0] arlen,
    input  logic  [2:0] arsize,
    input  logic  [1:0] arburst,
    input  logic        arvalid,
    output logic        arready,
    output logic        rid,
    output logic [63:0] rdata,
    output logic  [1:0] rresp,
    output logic        rlast,
    output logic        rvalid,
    input  logic        rready,

    input  logic        awid,
    input  logic [63:0] awaddr,
    input  logic  [7:0] awlen,
    input  logic  [2:0] awsize,
    input  logic  [1:0] awburst,
    input  logic        awvalid,
    output logic        awready,
    input  logic [63:0] wdata,
    input  logic  [7:0] wstrb,
    input  logic        wlast,
    input  logic        wvalid,
    output logic        wready,
    output logic        bid,
    output logic  [1:0] bresp,
    output logic        bvalid,
    input  logic        bready
);

    logic user_rst, init_error;
    logic ar_ready_i, aw_ready_i, w_ready_i, r_valid_i, b_valid_i;
    logic [2:0] startup_q;

    // A CPU-less --sim core does not run the CSR initialization sequence.
    // Its AXI port is enabled in ddr3.yml. Let the power-on reset settle.
    always_ff @(posedge clk) begin
        if (reset || user_rst)
            startup_q <= '0;
        else
            startup_q <= {startup_q[1:0], 1'b1};
    end

    assign ready   = !reset && !user_rst && (&startup_q);
    assign arready = ready && ar_ready_i;
    assign awready = ready && aw_ready_i;
    assign wready  = ready && w_ready_i;
    assign rvalid  = ready && r_valid_i;
    assign bvalid  = ready && b_valid_i;

    // For this 256 MiB part the end of the device is also a 4 KiB
    // boundary. Checking the starting address and page covers the burst.
    function automatic logic legal_burst(
        input logic [63:0] addr, input logic [7:0] len,
        input logic [2:0] size, input logic [1:0] burst
    );
        return addr[63:28] == 0 && addr[2:0] == 0 &&
               size == 3'd3 && burst == 2'b01 &&
               ({1'b0,addr[11:3]} + {2'b0,len} < 10'd512);
    endfunction

    always @(posedge clk) begin
        if (!reset && init_error)
            $fatal(1, "LiteDRAM init_error asserted");
        if (arvalid && arready && !legal_burst(araddr, arlen, arsize, arburst))
            $fatal(1, "Invalid LiteDRAM AR address=%h len=%d", araddr, arlen);
        if (awvalid && awready && !legal_burst(awaddr, awlen, awsize, awburst))
            $fatal(1, "Invalid LiteDRAM AW address=%h len=%d", awaddr, awlen);
    end

    litedram_core u_core (
        .clk(clk),
        .user_clk(), .user_rst(user_rst),
        .init_done(), .init_error(init_error),
        .sim_trace(1'b0),
        // Disable the unused control master.
        .wb_ctrl_adr(30'b0), .wb_ctrl_dat_w(32'b0), .wb_ctrl_dat_r(),
        .wb_ctrl_cyc(1'b0), .wb_ctrl_stb(1'b0), .wb_ctrl_we(1'b0),
        .wb_ctrl_sel(4'b0), .wb_ctrl_cti(3'b0), .wb_ctrl_bte(2'b0),
        .wb_ctrl_ack(), .wb_ctrl_err(),

        .user_port_npu_arid(arid), .user_port_npu_araddr(araddr[27:0]),
        .user_port_npu_arlen(arlen), .user_port_npu_arsize(arsize),
        .user_port_npu_arburst(arburst), .user_port_npu_arvalid(ready && arvalid),
        .user_port_npu_arready(ar_ready_i),
        .user_port_npu_rid(rid), .user_port_npu_rdata(rdata),
        .user_port_npu_rresp(rresp), .user_port_npu_rlast(rlast),
        .user_port_npu_rvalid(r_valid_i), .user_port_npu_rready(ready && rready),

        .user_port_npu_awid(awid), .user_port_npu_awaddr(awaddr[27:0]),
        .user_port_npu_awlen(awlen), .user_port_npu_awsize(awsize),
        .user_port_npu_awburst(awburst), .user_port_npu_awvalid(ready && awvalid),
        .user_port_npu_awready(aw_ready_i),
        .user_port_npu_wdata(wdata), .user_port_npu_wstrb(wstrb),
        .user_port_npu_wlast(wlast), .user_port_npu_wvalid(ready && wvalid),
        .user_port_npu_wready(w_ready_i),
        .user_port_npu_bid(bid), .user_port_npu_bresp(bresp),
        .user_port_npu_bvalid(b_valid_i), .user_port_npu_bready(ready && bready)
    );
endmodule
