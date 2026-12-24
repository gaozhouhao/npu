`timescale 1ns/1ps

module axi_read_mux_tb;
    logic clk, reset = 1;
    always #5 clk = ~clk;

    localparam bit DESC = 1, GEMM = 0;
    logic desc_arid = 1, gemm_arid = 0, m_axi_arid;
    logic [63:0] desc_araddr = 64'h0000_0011_0000_0040;
    logic [63:0] gemm_araddr = 64'h0000_0022_0000_0800;
    logic [63:0] m_axi_araddr;
    logic [7:0] desc_arlen = 0, gemm_arlen = 1, m_axi_arlen;
    logic [2:0] desc_arsize = 2, gemm_arsize = 3, m_axi_arsize;
    logic [1:0] desc_arburst = 0, gemm_arburst = 1, m_axi_arburst;
    logic desc_arvalid = 0, gemm_arvalid = 0, m_axi_arvalid;
    logic desc_arready, gemm_arready, m_axi_arready = 0;
    logic desc_rid, gemm_rid, m_axi_rid;
    logic [63:0] desc_rdata, gemm_rdata, m_axi_rdata;
    logic [1:0] desc_rresp, gemm_rresp, m_axi_rresp;
    logic desc_rlast, gemm_rlast, m_axi_rlast;
    logic desc_rvalid, gemm_rvalid, m_axi_rvalid = 0;
    logic desc_rready, gemm_rready, m_axi_rready;

    axi_read_mux #(.DATA_WIDTH(64)) dut (.*);

    // Each call checks exactly one cycle, so an extra arbitration bubble
    // or a change of address on the final stalled cycle is also a failure.
    task automatic address(input bit desc, ready);
        m_axi_arready = ready;
        @(posedge clk);
        if (m_axi_arvalid !== 1'b1 ||
            {m_axi_arid,m_axi_araddr,m_axi_arlen,m_axi_arsize,m_axi_arburst} !==
                (desc ? {desc_arid,desc_araddr,desc_arlen,desc_arsize,desc_arburst}
                      : {gemm_arid,gemm_araddr,gemm_arlen,gemm_arsize,gemm_arburst}) ||
            {desc_arready,gemm_arready} !== {desc && ready,!desc && ready})
            $fatal(1,"Wrong AR grant desc=%b ready=%b addr=%h",desc,ready,m_axi_araddr);
        @(negedge clk);
        if (ready) begin
            if (desc) desc_arvalid = 0;
            else gemm_arvalid = 0;
        end
    endtask

    task automatic response(input bit desc, last, ready);
        m_axi_rvalid = 1;
        m_axi_rid = desc;
        m_axi_rdata = {62'h123456789,desc,last};
        m_axi_rresp = last ? 2'b10 : 2'b00;
        m_axi_rlast = last;
        desc_rready = desc ? ready : !ready;
        gemm_rready = desc ? !ready : ready;
        @(posedge clk);
        if ({m_axi_arvalid,desc_arready,gemm_arready} !== 3'b000)
            $fatal(1,"New AR before RLAST handshake");
        if ({desc_rvalid,gemm_rvalid,m_axi_rready} !== {desc,!desc,ready} ||
            (desc ? {desc_rid,desc_rdata,desc_rresp,desc_rlast}
                  : {gemm_rid,gemm_rdata,gemm_rresp,gemm_rlast}) !==
            {m_axi_rid,m_axi_rdata,m_axi_rresp,m_axi_rlast})
            $fatal(1,"Wrong R routing desc=%b last=%b ready=%b",desc,last,ready);
        @(negedge clk);
        m_axi_rvalid = 0;
    endtask

    task automatic gemm_first(input int extra_stalls);
        gemm_arvalid = 1;
        address(GEMM,0);
        desc_arvalid = 1;
        repeat (extra_stalls) address(GEMM,0);
        address(GEMM,1);
        response(GEMM,0,1);
        response(GEMM,1,0);
        response(GEMM,1,1);
        address(DESC,1);
        response(DESC,1,1);
    endtask

    task automatic desc_first;
        desc_arvalid = 1;
        gemm_arvalid = 1;
        address(DESC,1);
        response(DESC,1,0);
        response(DESC,1,1);
        address(GEMM,1);
        response(GEMM,0,1);
        response(GEMM,1,1);
    endtask

    initial begin
        clk = 0;
        repeat (3) @(negedge clk);
        reset = 0;
        gemm_first(2);
        gemm_first(0); // DESC arrives exactly when the slave raises ARREADY.
        desc_first();
        desc_arvalid = 1;
        address(DESC,0);
        gemm_arvalid = 1;
        address(DESC,0);
        desc_first();

        // A reset during an address stall must clear the reservation.
        gemm_arvalid = 1;
        address(GEMM,0);
        reset = 1;
        gemm_arvalid = 0;
        @(negedge clk);
        reset = 0;
        desc_first();
        $display("PASS axi_read_mux_tb");
        $finish;
    end
endmodule
