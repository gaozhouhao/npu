`timescale 1ns/1ps

// End-to-end tile writes through npu_idma_write. The first row starts five
// bytes before a page boundary. The odd stride changes the lane offset per row.
module idma_result_writer_tb;
    localparam int ROWS = 5, COLS = 13, STRIDE = 61;
    localparam logic [63:0] BASE = 64'h1_0000_0ffb;

    logic clk, reset, tile_valid, tile_accept, int8_mode;
    logic [63:0] tile_addr;
    logic [31:0] tile_stride_bytes, tile_valid_rows, tile_valid_cols;
    logic c_ren, c_rvalid, delayed_q, busy, done, error;
    logic [$clog2(ROWS)-1:0] delayed_row_q;
    logic [$clog2(ROWS)-1:0] c_raddr;
    logic [COLS*32-1:0] c_rdata;
    logic m_axi_awid, m_axi_awvalid, m_axi_awready;
    logic [63:0] m_axi_awaddr, m_axi_wdata;
    logic [7:0] m_axi_awlen, m_axi_wstrb;
    logic [2:0] m_axi_awsize;
    logic [1:0] m_axi_awburst, m_axi_bresp;
    logic m_axi_wlast, m_axi_wvalid, m_axi_wready;
    logic m_axi_bid, m_axi_bvalid, m_axi_bready;

    npu_idma_pkg::wr_cmd_t wr;
    npu_idma_pkg::wr_ret_t ack;
    npu_idma_write u_idma_write (
        .req_valid(wr.req_valid), .req_ready(ack.req_ready),
        .req_addr(wr.req_addr), .req_bytes(wr.req_bytes),
        .tdata(wr.tdata), .tkeep(wr.tkeep), .tlast(wr.tlast),
        .tvalid(wr.tvalid), .tready(ack.tready),
        .rsp_valid(ack.rsp_valid), .rsp_ready(wr.rsp_ready), .rsp_error(ack.rsp_error),
        .*
    );

    idma_result_writer #(
        .ROWS(ROWS), .COLS(COLS), .C_ADDR_WIDTH($clog2(ROWS))
    ) dut (.*);

    function automatic logic [7:0] payload(input int row, offset);
        return 8'(row*71 + offset*13 + 3);
    endfunction

    // A competing PSUM wins the response cycle of every even row.
    // Poison the data whenever the shared postprocessor has no response.
    always_ff @(posedge clk) begin
        if (reset) begin
            delayed_q <= 0;
            c_rvalid <= 0;
        end else begin
            assert (!(delayed_q && c_ren));
            delayed_q <= c_ren && !c_raddr[0];
            if (c_ren) delayed_row_q <= c_raddr;
            c_rvalid <= delayed_q || (c_ren && c_raddr[0]);
            if (delayed_q || (c_ren && c_raddr[0])) begin
                for (int lane=0; lane<COLS*4; lane++)
                    c_rdata[8*lane+:8] <= payload(int'(delayed_q ? delayed_row_q : c_raddr), lane);
            end else
                c_rdata <= '1;
        end
    end

    always #5 clk = !clk;

    task automatic run(input int rows, cols, input bit packed8, fail_first);
        int reads, row, bytes, left, bursts, responses, cycles;
        logic [63:0] start, addr, offset;
        bit invalid;
        invalid = rows < 1 || rows > ROWS || cols < 1 || cols > COLS;
        bytes = cols * (packed8 ? 1 : 4);
        start = BASE;
        addr = start & ~64'd7;
        reads = 0; row = 0; left = 0; bursts = 0; responses = 0; cycles = 0;
        tile_valid = 1;
        tile_addr = BASE;
        tile_stride_bytes = STRIDE;
        tile_valid_rows = rows;
        tile_valid_cols = cols;
        int8_mode = packed8;
        @(posedge clk);
        if (!tile_accept) $fatal(1, "Tile not accepted");
        @(negedge clk);
        tile_valid = 0;
        tile_addr = 0;
        tile_stride_bytes = 0;
        tile_valid_rows = 0;
        tile_valid_cols = 0;
        int8_mode = !packed8;

        // Accept one burst of data at a time. Delay B independently of W
        // and inject an error into the first half of a split row.
        while (!done) begin
            cycles++;
            if (invalid || !busy || cycles > 1000) $fatal(1, "Invalid tile state or timeout");
            m_axi_awready = left == 0;
            m_axi_wready = left != 0 && cycles%5 != 2;
            m_axi_bvalid = bursts > responses && cycles >= 20;
            m_axi_bresp = fail_first && responses == 0 ? 2'b10 : 2'b00;
            @(posedge clk);
            if (c_ren) begin
                if (reads >= rows || int'(c_raddr) != reads) $fatal(1, "Wrong SRAM row");
                reads++;
            end
            if (m_axi_awvalid && m_axi_awready) begin
                left = int'(m_axi_awlen) + 1;
                if (row >= rows || m_axi_awaddr !== addr || m_axi_awid != 0 ||
                    m_axi_awsize != 3 || m_axi_awburst != 1 || int'(addr[11:0])+left*8 > 4096)
                    $fatal(1, "Bad AW row=%0d got=%h expected=%h", row, m_axi_awaddr, addr);
            end
            if (m_axi_wvalid && m_axi_wready) begin
                if (m_axi_wlast !== (left == 1)) $fatal(1, "Bad WLAST");
                for (int lane=0; lane<8; lane++) begin
                    offset = addr + 64'(lane) - start;
                    if (m_axi_wstrb[lane] !== (offset < 64'(bytes)))
                        $fatal(1, "Bad strobe row=%0d addr=%h lane=%0d", row, addr, lane);
                    if (m_axi_wstrb[lane] && m_axi_wdata[8*lane+:8] !== payload(row, int'(offset)))
                        $fatal(1, "Bad result row=%0d offset=%0d", row, offset);
                end
                left--;
                if (m_axi_wlast) bursts++;
                addr += 8;
                if (addr >= start + 64'(bytes)) begin
                    if (!m_axi_wlast) $fatal(1, "Burst overran valid columns");
                    row++;
                    start += 64'(STRIDE);
                    addr = start & ~64'd7;
                end
            end
            if (m_axi_bvalid && m_axi_bready) responses++;
            @(negedge clk);
        end
        if (busy || error !== (invalid || fail_first) || responses != bursts || left != 0 ||
            reads != (invalid ? 0 : rows) || row != reads || m_axi_awvalid || m_axi_wvalid)
            $fatal(1, "Bad completion reads=%0d rows=%0d b=%0d/%0d error=%b", reads,row,responses,bursts,error);
        m_axi_awready = 0; m_axi_wready = 0; m_axi_bvalid = 0;
        @(negedge clk);
        if (done || busy || error) $fatal(1, "Tile state leaked into next request");
    endtask

    initial begin
        clk = 0; reset = 1; tile_valid = 0;
        m_axi_awready = 0; m_axi_wready = 0;
        m_axi_bid = 0; m_axi_bvalid = 0; m_axi_bresp = 0;
        repeat (4) @(negedge clk);
        reset = 0;
        run(4, 11, 1, 0);
        run(3, 9, 0, 0);
        run(ROWS, COLS, 0, 1);
        run(0, 1, 1, 0);
        run(1, COLS+1, 0, 0);
        run(1, 1, 1, 0);
        $display("PASS idma_result_writer_tb");
        $finish;
    end
endmodule
