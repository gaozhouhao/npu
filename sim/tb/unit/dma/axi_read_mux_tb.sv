`timescale 1ns/1ps
// AR stalls may overlap a higher-priority arrival. Check the complete request,
// then keep a losing master pending across both R stalls and a stalled RLAST.
module axi_read_mux_tb #(
    parameter int unsigned DATA_WIDTH = 64
);
    logic clk, reset;
    initial clk = 0;
    always #5 clk = ~clk;

    logic [1:0] desc_arid, gemm_arid, m_axi_arid;
    logic [63:0] desc_araddr, gemm_araddr, m_axi_araddr;
    logic [7:0] desc_arlen, gemm_arlen, m_axi_arlen;
    logic [2:0] desc_arsize, gemm_arsize, m_axi_arsize;
    logic [1:0] desc_arburst, gemm_arburst, m_axi_arburst;
    logic desc_arvalid, gemm_arvalid, m_axi_arvalid;
    logic desc_arready, gemm_arready, m_axi_arready;
    logic [1:0] desc_rid, gemm_rid, m_axi_rid;
    logic [DATA_WIDTH-1:0] desc_rdata, gemm_rdata, m_axi_rdata;
    logic [1:0] desc_rresp, gemm_rresp, m_axi_rresp;
    logic desc_rlast, gemm_rlast, m_axi_rlast;
    logic desc_rvalid, gemm_rvalid, m_axi_rvalid;
    logic desc_rready, gemm_rready, m_axi_rready;

    axi_read_mux #(.ID_WIDTH(2), .DATA_WIDTH(DATA_WIDTH)) dut (.*);

    task automatic address(input bit descriptor, input bit ready);
        m_axi_arready = ready;
        #1;
        if (m_axi_arvalid !== 1 || m_axi_rready !== 0 ||
            desc_arready !== (ready && descriptor) ||
            gemm_arready !== (ready && !descriptor))
            $fatal(1, "Wrong address grant descriptor=%b ready=%b", descriptor, ready);
        if ({m_axi_arid,m_axi_araddr,m_axi_arlen,m_axi_arsize,m_axi_arburst} !==
            (descriptor ? {desc_arid,desc_araddr,desc_arlen,desc_arsize,desc_arburst}
                        : {gemm_arid,gemm_araddr,gemm_arlen,gemm_arsize,gemm_arburst}))
            $fatal(1, "AR payload changed, expected descriptor=%b", descriptor);
        @(negedge clk);
    endtask

    task automatic response(input bit descriptor, input bit last, input bit ready);
        m_axi_arready = 1;
        m_axi_rvalid = 1;
        m_axi_rid = descriptor ? desc_arid : gemm_arid;
        m_axi_rdata = DATA_WIDTH'(64'hf0ba_2369_45ea_0180) | DATA_WIDTH'(last);
        m_axi_rresp = last ? 2'b10 : 2'b00;
        m_axi_rlast = last;
        desc_rready = descriptor ? ready : !ready;
        gemm_rready = descriptor ? !ready : ready;
        #1;
        if ({m_axi_arvalid,desc_arready,gemm_arready} !== 3'b000 ||
            m_axi_rready !== ready || desc_rvalid !== descriptor ||
            gemm_rvalid !== !descriptor)
            $fatal(1, "Wrong read owner descriptor=%b ready=%b", descriptor, ready);
        if ((descriptor ? {desc_rid,desc_rdata,desc_rresp,desc_rlast}
                        : {gemm_rid,gemm_rdata,gemm_rresp,gemm_rlast}) !==
            {m_axi_rid,m_axi_rdata,m_axi_rresp,m_axi_rlast})
            $fatal(1, "Response data/ID/status mismatch");
        @(negedge clk);
        m_axi_rvalid = 0;
    endtask

    initial begin
        reset = 1;
        desc_arvalid = 0; gemm_arvalid = 0; m_axi_arready = 0;
        desc_rready = 0; gemm_rready = 0; m_axi_rvalid = 0;
        m_axi_rlast = 0; m_axi_rid = 0; m_axi_rdata = 0; m_axi_rresp = 0;
        desc_arid = 1; desc_araddr = 64'h1_0000_0040; desc_arlen = 0;
        desc_arsize = 2; desc_arburst = 0;
        gemm_arid = 2; gemm_araddr = 64'h2_cafe_1000; gemm_arlen = 1;
        gemm_arsize = 3'($clog2(DATA_WIDTH/8)); gemm_arburst = 1;
        repeat (3) @(negedge clk);
        reset = 0;

        // A stalled GEMM address must not be preempted by a late descriptor.
        gemm_arvalid = 1;
        address(0, 0);
        desc_arvalid = 1;
        repeat (3) address(0, 0);
        address(0, 1);
        gemm_arvalid = 0;
        response(0, 0, 0);
        response(0, 0, 1);
        repeat (3) response(0, 1, 0);
        response(0, 1, 1);

        // Both request the next free cycle. Descriptor wins without a bubble.
        gemm_arvalid = 1;
        address(1, 1);
        desc_arvalid = 0;
        response(1, 1, 0);
        response(1, 1, 1);
        address(0, 1);
        gemm_arvalid = 0;
        response(0, 0, 1);
        response(0, 1, 1);

        // The descriptor arrives on the very cycle the slave raises ARREADY.
        gemm_arvalid = 1;
        address(0, 0);
        desc_arvalid = 1;
        address(0, 1);
        gemm_arvalid = 0;
        response(0, 0, 1);
        response(0, 1, 1);

        // GEMM also waits if a descriptor was presented first and stalls.
        address(1, 0);
        gemm_arvalid = 1;
        address(1, 0);
        address(1, 1);
        desc_arvalid = 0;
        response(1, 1, 1);

        // Reset discards a stalled grant. The new descriptor starts immediately.
        gemm_arvalid = 1;
        address(0, 0);
        reset = 1; gemm_arvalid = 0;
        @(negedge clk);
        reset = 0; desc_arvalid = 1;
        address(1, 1);
        desc_arvalid = 0;
        response(1, 1, 1);
        #1;
        if ({m_axi_arvalid,m_axi_rready,desc_rvalid,gemm_rvalid} !== 4'b0)
            $fatal(1, "Mux did not return to idle");
        $display("TEST_PASS axi_read_mux_tb width=%0d", DATA_WIDTH);
        $finish;
    end
endmodule
