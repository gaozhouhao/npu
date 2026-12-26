// AXI32 requests must retire exactly ARLEN+1 words, even on a malformed AXI64 burst.
module axi_read_width_adapter_tb;
    localparam logic [1:0] OKAY = 0, SLVERR = 2, DECERR = 3;
    localparam logic [1:0] ID = 2;
    logic clk, reset;
    initial clk = 0;
    always #5 clk = ~clk;

    logic [1:0] s_arid, m_arid, s_rid, m_rid;
    logic [63:0] s_araddr, m_araddr;
    logic [7:0] s_arlen, m_arlen;
    logic [2:0] s_arsize, m_arsize;
    logic [1:0] s_arburst, m_arburst;
    logic s_arvalid, s_arready, m_arvalid, m_arready;
    logic [31:0] s_rdata;
    logic [63:0] m_rdata;
    logic [1:0] s_rresp, m_rresp;
    logic s_rvalid, s_rready, s_rlast, m_rvalid, m_rready, m_rlast;

    axi_read_width_adapter #(.ID_WIDTH(2)) dut (.*);

    logic expect_ar;
    always @(posedge clk)
        if (!reset && m_arvalid !== expect_ar)
            $fatal(1, "Unexpected M_ARVALID=%b at addr=%h", m_arvalid, s_araddr);

    task automatic request(input logic [63:0] addr, input logic [7:0] len,
                           input logic [2:0] size = 2, input logic [1:0] burst = 1);
        s_arid = ID; s_araddr = addr; s_arlen = len;
        s_arsize = size; s_arburst = burst; s_arvalid = 1;
        #1;
        if (!s_arready || s_rvalid) $fatal(1, "Adapter did not return to idle");
        @(negedge clk);
        s_arvalid = 0; s_arid = 0;
        if (addr[1:0] == 0 && size == 2 && burst == 1) begin
            expect_ar = 1;
            for (int i = 0; i < 2; i++) begin
                m_arready = i == 1;
                #1;
                if ({m_arid,m_araddr,m_arlen,m_arsize,m_arburst} !==
                    {ID,addr[63:3],3'b0,8'((int'(len) + int'(addr[2])) >> 1),3'd3,2'b01})
                    $fatal(1, "Bad AXI64 request addr=%h len=%d", m_araddr, m_arlen);
                @(negedge clk);
            end
            m_arready = 0; expect_ar = 0;
        end
    endtask

    task automatic beat(input logic [63:0] data, input bit last, input bit draining = 0);
        m_rdata = data; m_rlast = last; m_rvalid = 1;
        #1;
        if (!m_rready || (draining && (s_rvalid || s_arready)))
            $fatal(1, "Bad AXI64 handshake while draining=%b", draining);
        @(negedge clk);
        m_rvalid = 0;
    endtask

    task automatic word(input logic [31:0] data, input logic [1:0] resp,
                        input bit last, input bit ready = 1);
        s_rready = ready;
        #1;
        if ({s_rvalid,s_rid,s_rresp,s_rlast} !== {1'b1,ID,resp,last} ||
            (resp == OKAY && s_rdata !== data) || s_arready)
            $fatal(1, "Bad AXI32 word valid=%b id=%h data=%h resp=%b last=%b",
                   s_rvalid, s_rid, s_rdata, s_rresp, s_rlast);
        if (m_rvalid && m_rready !== ready)
            $fatal(1, "Upper word stall/refill mismatch");
        @(negedge clk);
        s_rready = 0;
        if (ready) m_rvalid = 0;
    endtask

    initial begin
        reset = 1; expect_ar = 0;
        s_arvalid = 0; s_rready = 0; m_arready = 0;
        m_rvalid = 0; m_rid = ID; m_rresp = OKAY; m_rlast = 0; m_rdata = 0;
        repeat (3) @(negedge clk);
        reset = 0;

        // Unsupported requests stay local. Cover the maximum word count.
        request(64'h102, 8'hff);
        word(0, DECERR, 0, 0);
        repeat (255) word(0, DECERR, 0);
        word(0, DECERR, 1);
        request(64'h100, 1, 3);
        word(0, DECERR, 0);
        word(0, DECERR, 1);
        request(64'h100, 0, 2, 0);
        word(0, DECERR, 1);

        // Early RLAST arrives as the previous upper word retires.
        request(64'h100, 5);
        beat({32'd2,32'd1}, 0);
        word(1, OKAY, 0);
        m_rvalid = 1; m_rdata = {32'd4,32'd3}; m_rlast = 1;
        word(2, OKAY, 0);
        repeat (3) word(0, SLVERR, 0);
        word(0, SLVERR, 1);

        // Late RLAST must release the AXI64 bus before exposing any error.
        request(64'h100, 1);
        beat({32'd2,32'd1}, 0);
        s_rready = 1;
        repeat (2) begin
            if (s_rvalid || s_arready) $fatal(1, "Response before late RLAST");
            @(negedge clk);
        end
        beat(0, 0, 1);
        beat(0, 1, 1);
        word(0, SLVERR, 0);
        word(0, SLVERR, 1);

        // Recover immediately. Start on upper, stall, refill, end on lower.
        request(64'h1_0000_0104, 3);
        beat({32'd2,32'd1}, 0);
        m_rvalid = 1; m_rdata = {32'd4,32'd3}; m_rlast = 0;
        repeat (3) word(2, OKAY, 0, 0);
        word(2, OKAY, 0);
        word(3, OKAY, 0);
        m_rvalid = 1; m_rdata = {32'd6,32'd5}; m_rlast = 1;
        word(4, OKAY, 0);
        word(5, OKAY, 1);
        #1;
        if (!s_arready || s_rvalid || m_rready) $fatal(1, "Expected idle");
        $display("TEST_PASS axi_read_width_adapter_tb");
        $finish;
    end
endmodule
