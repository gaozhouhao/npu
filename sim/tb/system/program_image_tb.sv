`timescale 1ns/1ps
`ifdef NPU_PROGRAM
// Run a compiler-generated memory image and compare a byte range against
// the corresponding addresses in a full reference memory image.
module program_image_tb;
    localparam int MAX_WORDS = 32768;  // 128 KiB
    localparam int TIMEOUT_CYCLES = 2_000_000;
    logic clk=0, reset=1, start=0, busy, done, error;
    always #5 clk = !clk;
    logic [63:0] desc_base;
    logic [15:0] desc_count;
    logic signed [31:0] acc_out [4][4];
    logic m_axi_arid, m_axi_rid, m_axi_awid, m_axi_bid;
    logic [63:0] m_axi_araddr, m_axi_awaddr, m_axi_rdata, m_axi_wdata;
    logic [7:0] m_axi_arlen, m_axi_awlen, m_axi_wstrb;
    logic [2:0] m_axi_arsize, m_axi_awsize;
    logic [1:0] m_axi_arburst, m_axi_awburst, m_axi_rresp, m_axi_bresp;
    logic m_axi_arvalid, m_axi_arready, m_axi_rlast, m_axi_rvalid, m_axi_rready;
    logic m_axi_awvalid, m_axi_awready, m_axi_wlast, m_axi_wvalid, m_axi_wready;
    logic m_axi_bvalid, m_axi_bready;
    npu_top dut (
        .clk, .reset, .start, .desc_base, .desc_count, .busy, .done, .error, .acc_out,
        .m_axi_arid, .m_axi_araddr, .m_axi_arlen, .m_axi_arsize, .m_axi_arburst,
        .m_axi_arvalid, .m_axi_arready, .m_axi_rid, .m_axi_rdata, .m_axi_rresp,
        .m_axi_rlast, .m_axi_rvalid, .m_axi_rready, .m_axi_awid, .m_axi_awaddr,
        .m_axi_awlen, .m_axi_awsize, .m_axi_awburst, .m_axi_awvalid, .m_axi_awready,
        .m_axi_wdata, .m_axi_wstrb, .m_axi_wlast, .m_axi_wvalid, .m_axi_wready,
        .m_axi_bid, .m_axi_bresp, .m_axi_bvalid, .m_axi_bready
    );
    axi_memory_model #(.WORDS(MAX_WORDS), .WRITE_DATA_WIDTH(64)) ram (.*);
    logic [31:0] expected [MAX_WORDS];

    initial begin
        string image_path, expected_path;
        int words, count, out_addr, nbytes, cycles, image_fd, expected_fd;
        if (!$value$plusargs("IMAGE=%s", image_path) ||
            !$value$plusargs("EXPECTED=%s", expected_path) ||
            !$value$plusargs("BASE=%h", desc_base) ||
            !$value$plusargs("COUNT=%d", count) ||
            !$value$plusargs("OUT=%d", out_addr) ||
            !$value$plusargs("BYTES=%d", nbytes) ||
            !$value$plusargs("WORDS=%d", words))
            $fatal(1, "Required +IMAGE +EXPECTED +BASE (hex) +COUNT +OUT +BYTES +WORDS");
        if (words < 1 || words > MAX_WORDS)
            $fatal(1, "Invalid image size %0d words", words);
        if (count < 1 || count > 65535 || desc_base[2:0] != 0 ||
            desc_base > 64'(4*words) || desc_base + 64'(count)*32 > 64'(4*words))
            $fatal(1, "Invalid program base %h count %0d", desc_base, count);
        if (out_addr < 0 || out_addr >= 4*words || nbytes < 1 || nbytes > 4*words-out_addr)
            $fatal(1, "Invalid output address %0d size %0d", out_addr, nbytes);
        desc_count = 16'(count);

        // Refuse truncated inputs even on simulators that zero-fill unread words.
        image_fd = $fopen(image_path, "r");
        expected_fd = $fopen(expected_path, "r");
        if (image_fd == 0 || expected_fd == 0)
            $fatal(1, "Cannot open input files %s and %s", image_path, expected_path);
        for (int i=0; i<words; i++) begin
            if ($fscanf(image_fd, "%h", ram.mem[i]) != 1)
                $fatal(1, "Invalid or missing word %0d in %s", i, image_path);
            if ($fscanf(expected_fd, "%h", expected[i]) != 1)
                $fatal(1, "Invalid or missing word %0d in %s", i, expected_path);
        end
        $fclose(image_fd);
        $fclose(expected_fd);

        repeat (4) @(negedge clk);
        reset = 0;
        start = 1;
        @(negedge clk);
        start = 0;
        cycles = 0;
        while (done !== 1'b1 && cycles < TIMEOUT_CYCLES) begin
            if (error !== 1'b0) $fatal(1, "Program fault at cycle %0d", cycles);
            @(negedge clk);
            cycles++;
        end
        if (done !== 1'b1) $fatal(1, "Program timeout after %0d cycles", cycles);
        if (error !== 1'b0 || busy !== 1'b0 || ram.rd_active || ram.wr_active ||
            m_axi_rvalid || m_axi_bvalid)
            $fatal(1, "Program finished with error or outstanding work at cycle %0d", cycles);

        for (int addr=out_addr; addr<out_addr+nbytes; addr++) begin
            logic [7:0] got, want;
            got = ram.mem[addr/4][8*(addr%4)+:8];
            want = expected[addr/4][8*(addr%4)+:8];
            if (got !== want || $isunknown(want))
                $fatal(1, "Mismatch at byte 0x%h: got %02h expected %02h", addr, got, want);
        end
        $display("TEST_PASS program_image_tb cycles=%0d bytes=%0d", cycles, nbytes);
        $finish;
    end
endmodule
`endif
