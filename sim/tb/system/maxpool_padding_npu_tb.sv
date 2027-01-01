`timescale 1ns/1ps

// Descriptor-to-DDR check of independent MaxPool padding. This intentionally
// runs through the command reader, admission checks and external AXI port.
module maxpool_padding_npu_tb;
`ifdef NPU_IDMA
    // Offset both tensors by half an AXI beat and straddle 4 KiB boundaries.
    localparam int INPUT_BASE = 'h1ffc;
    localparam int OUTPUT_BASE = 'h3ff4;
`else
    localparam int INPUT_BASE = 'h1000;
    localparam int OUTPUT_BASE = 'h3000;
`endif
    localparam int DESC_BASE = 'h6000;
    localparam int MEM_WORDS = 8192;

    logic clk = 0;
    always #5 clk = ~clk;
    logic reset = 1, start = 0, busy, done, error;
    logic signed [31:0] acc_out [4][4];
    logic m_axi_arid, m_axi_rid, m_axi_awid, m_axi_bid;
    logic [63:0] m_axi_araddr, m_axi_awaddr, m_axi_rdata;
    logic [7:0] m_axi_arlen, m_axi_awlen;
    logic [2:0] m_axi_arsize, m_axi_awsize;
    logic [1:0] m_axi_arburst, m_axi_awburst, m_axi_rresp, m_axi_bresp;
    logic m_axi_arvalid, m_axi_arready, m_axi_rlast, m_axi_rvalid, m_axi_rready;
    logic m_axi_awvalid, m_axi_awready, m_axi_wlast, m_axi_wvalid, m_axi_wready;
    logic m_axi_bvalid, m_axi_bready;
    logic [63:0] m_axi_wdata;
    logic [7:0] m_axi_wstrb;

    npu_top #(
`ifdef NPU_FLEXCROSS
        .CONV_BUF_BANK_NUM(4), .CONV_BUF_BANK_SIZE(128),
`endif
        .K_TILE_SIZE(16)
    ) dut (
        .desc_base(64'(DESC_BASE)), .desc_count(16'd1), .*
    );
    bit inject_fill_error;
    logic [1:0] memory_resp;
    axi_memory_model #(.WORDS(MEM_WORDS), .WRITE_DATA_WIDTH(64)) ram (
        .m_axi_rresp(memory_resp), .*);
    // Fail a beat of the second physical burst, before the last fill word.
    assign m_axi_rresp = inject_fill_error && ram.rd_addr == 64'h2000 ? 2'b10 : memory_resp;

    integer input_h, input_w, channels, output_h, output_w;
    integer logical_reads, expected_reads;
    bit reject_command;

`ifdef NPU_IDMA
    wire dma_fire = dut.u_conv_buf.i_read_dma.req_valid && dut.u_conv_buf.i_read_dma.req_ready;
`ifdef NPU_FLEXCROSS
    wire rd_valid = dut.pool_active_q && dut.aux_rd.req_valid;
    wire rd_ready = dut.aux_rd_ack.req_ready;
    wire [63:0] rd_addr = dut.aux_rd.req_addr;
    wire [31:0] rd_bytes = dut.aux_rd.req_bytes;
    bit use_l1m, saw_fill;
    integer fill_beats, replay_left, replay_beats;
    wire [31:0] span_beats = ((INPUT_BASE & 7) + input_h*input_w*channels + 7) >> 3;

    // Count one iDMA job even if the 4 KiB boundary splits it into two AXI
    // bursts. Each accepted window segment then replays its own aligned span.
    always @(posedge clk) begin
        if (reset || start) begin
            saw_fill <= 0;
            fill_beats <= 0;
            replay_left <= 0;
            replay_beats <= 0;
        end else begin
            if (dma_fire && use_l1m) begin
                if (saw_fill || dut.u_conv_buf.i_read_dma.req_addr !== (64'(INPUT_BASE) & ~64'd7) ||
                    dut.u_conv_buf.i_read_dma.req_len !== span_beats-1)
                    $fatal(1,"Duplicate or incorrect Pool L1M fill");
                saw_fill <= 1;
            end
            if (dma_fire && !use_l1m && !(rd_valid && rd_ready))
                $fatal(1,"Unexpected DMA read while Pool bypasses L1M");
            if (dut.rx_valid[4] && dut.rx_ready[4]) begin
                if (!use_l1m || !saw_fill || dut.rx_src[4] !== 0 || fill_beats >= span_beats ||
                    dut.rx_last[4] !== (fill_beats+1 == span_beats))
                    $fatal(1,"Unexpected DMA -> L1M beat %0d",fill_beats);
                fill_beats <= fill_beats + 1;
            end
            if (use_l1m && rd_valid && rd_ready) begin
                if (fill_beats != span_beats || replay_left != 0)
                    $fatal(1,"Pool read before L1M fill or previous replay completed");
                replay_left <= (rd_bytes + 32'(rd_addr[2:0]) + 7) >> 3;
            end
            if (dut.tx_valid[4] && dut.tx_ready[4]) begin
                if (!use_l1m || dut.tx_dest[4] !== 2 || replay_left == 0 ||
                    dut.tx_last[4] !== (replay_left == 1))
                    $fatal(1,"Unexpected L1M -> Pool beat, %0d remaining",replay_left);
                replay_left <= replay_left - 1;
                replay_beats <= replay_beats + 1;
            end
        end
    end
`else
    localparam bit use_l1m = 0;
    wire rd_valid = dut.u_pool.rd_req_valid;
    wire rd_ready = dut.u_pool.rd_req_ready;
    wire [63:0] rd_addr = dut.u_pool.rd_req_addr;
    wire [31:0] rd_bytes = dut.u_pool.rd_req_bytes;
`endif
    wire [63:0] wr_addr = dut.u_pool.wr_req_addr;
    wire [31:0] wr_bytes = dut.u_pool.wr_req_bytes;
    bit fetched [MEM_WORDS], requested [MEM_WORDS], written [MEM_WORDS];
`endif

    // Observe logical addresses before any physical beat rounding. Reuse may
    // remove repeated window reads, but every required input must be fetched.
    always @(posedge clk) begin
        if (reset || start) begin
            logical_reads <= 0;
        end else begin
`ifdef NPU_IDMA
            if (rd_valid) begin
                if (reject_command || rd_addr[1:0] != 0 || rd_bytes[1:0] != 0 || rd_bytes == 0 ||
                    rd_addr < 64'(INPUT_BASE) || rd_addr + 64'(rd_bytes) > 64'(INPUT_BASE+input_h*input_w*channels))
                    $fatal(1,"Invalid logical pool read addr=%h bytes=%0d",rd_addr,rd_bytes);
                if (rd_ready) begin
                    if (!use_l1m && (!dma_fire ||
                        dut.u_conv_buf.i_read_dma.req_addr !== (rd_addr & ~64'd7) ||
                        dut.u_conv_buf.i_read_dma.req_len !== ((rd_bytes+32'(rd_addr[2:0])-1)>>3)))
                        $fatal(1,"Pool read missing or misaligned in shared iDMA");
                    logical_reads <= logical_reads + int'(rd_bytes/4);
                    for (int i=0; i<rd_bytes/4; i++) fetched[int'(rd_addr/4)+i] = 1;
                end
            end
            if (dut.u_pool.wr_req_valid) begin
                if (reject_command || wr_addr[1:0] != 0 || wr_bytes[1:0] != 0 || wr_bytes == 0 ||
                    wr_addr < 64'(OUTPUT_BASE) || wr_addr + 64'(wr_bytes) > 64'(OUTPUT_BASE+output_h*output_w*channels))
                    $fatal(1,"Invalid logical pool write addr=%h bytes=%0d",wr_addr,wr_bytes);
                if (dut.u_pool.wr_req_ready) begin
                    if (!dut.u_idma_write.req_valid || !dut.u_idma_write.req_ready ||
                        dut.u_idma_write.req_addr !== wr_addr || dut.u_idma_write.req_bytes !== wr_bytes)
                        $fatal(1,"Pool write missing or changed in shared iDMA");
                    for (int i=0; i<wr_bytes/4; i++) begin
                        if (requested[int'(wr_addr/4)+i]) $fatal(1,"Duplicate logical pool write");
                        requested[int'(wr_addr/4)+i] = 1;
                    end
                end
            end
            if (m_axi_arvalid && m_axi_arready &&
                64'(m_axi_araddr[11:0]) + (64'(m_axi_arlen)+1)*8 > 4096)
                $fatal(1,"AXI pool read crossed a page");
            if (m_axi_wvalid && m_axi_wready) begin
                if (m_axi_wstrb == 0) $fatal(1,"Empty pool write beat");
                for (int half=0; half<2; half++) begin
                    int word_index;
                    word_index = int'(ram.wr_addr/4)+half;
                    if (m_axi_wstrb[4*half+:4] != 0) begin
                        if (m_axi_wstrb[4*half+:4] !== 4'hf || !requested[word_index] || written[word_index])
                            $fatal(1,"Partial, duplicate or unrequested pool word at %h",4*word_index);
                        written[word_index] = 1;
                    end
                end
            end
`else
            if (dut.u_pool.u_rd.req_valid) begin
                if (reject_command ||
                    dut.u_pool.u_rd.req_addr < INPUT_BASE ||
                    dut.u_pool.u_rd.req_addr+4 > INPUT_BASE+input_h*input_w*channels)
                    $fatal(1, "Invalid logical pooling read address");
                if (dut.u_pool.u_rd.req_ready)
                    logical_reads <= logical_reads + 1;
            end
`endif
            if (m_axi_awvalid && reject_command)
                $fatal(1, "Rejected command issued a pooling write");
            if (m_axi_wvalid && m_axi_wready)
                for (int lane = 0; lane < 8; lane++)
                    if (m_axi_wstrb[lane] &&
                        (ram.wr_addr + 64'(lane) < 64'(OUTPUT_BASE) ||
                         ram.wr_addr + 64'(lane) >= 64'(OUTPUT_BASE + output_h*output_w*channels)))
                        $fatal(1, "Invalid pooling output address");
        end
    end

    function automatic integer input_value(input integer y, x, c, salt);
        return -1-((y*23+x*9+c*5+salt)%128);
    endfunction

    task automatic run_case(
        input string name,
        input integer h, w, c, kh, kw, sh, sw, pt, pl, pb, pr,
        input bit expect_error = 0,
        input logic [31:0] reserved_word11 = 0,
        input logic [7:0] opcode = 3,
        input bit buffered = 0, restart = 0, fill_fault = 0
    );
        integer index, expected, actual, iy, ix, d, salt;
        @(negedge clk);
        reset = !restart;
        salt = restart ? 37 : 0;
        start = 0;
        input_h = h;
        input_w = w;
        channels = c;
        output_h = (h+pt+pb-kh)/sh+1;
        output_w = (w+pl+pr-kw)/sw+1;
        reject_command = expect_error;
        inject_fill_error = fill_fault;
`ifdef NPU_FLEXCROSS
        use_l1m = buffered;
`endif
        expected_reads = 0;
        for (int i = 0; i < MEM_WORDS; i++) begin
            ram.mem[i] = 32'h55555555;
`ifdef NPU_IDMA
            fetched[i] = 0;
            requested[i] = 0;
            written[i] = 0;
`endif
        end
        for (int y = 0; y < h; y++)
            for (int x = 0; x < w; x++)
                for (int ch = 0; ch < c; ch++) begin
                    index = INPUT_BASE+(y*w+x)*c+ch;
                    ram.mem[index/4][8*(index%4) +: 8] = 8'(input_value(y,x,ch,salt));
                end
        d = DESC_BASE/4;
        for (int i = 0; i < 16; i++) ram.mem[d+i] = 0;
        ram.mem[d+0] = {24'd0,opcode};
        ram.mem[d+1] = h;
        ram.mem[d+2] = w;
        ram.mem[d+3] = c;
        ram.mem[d+4] = INPUT_BASE;
        ram.mem[d+8] = OUTPUT_BASE;
        ram.mem[d+10] = {8'(pr),8'(pb),8'(pl),8'(pt)};
        ram.mem[d+11] = reserved_word11;
        ram.mem[d+15] = opcode == 4 ? 0 : {8'(sw),8'(sh),8'(kw),8'(kh)};
        repeat (4) @(negedge clk);
        reset = 0;
        @(negedge clk);
        start = 1;
        @(negedge clk);
        start = 0;
        wait (done);
        if (error !== (expect_error || fill_fault))
            $fatal(1, "%s error=%b expected=%b", name, error, expect_error || fill_fault);
        @(negedge clk);
        if (ram.wr_active || m_axi_bvalid || ram.rd_active || m_axi_rvalid)
            $fatal(1,"%s completed with AXI traffic pending",name);
`ifdef NPU_FLEXCROSS
        if (saw_fill != use_l1m || fill_beats != (use_l1m ? span_beats : 0) || replay_left != 0)
            $fatal(1,"%s incorrect L1M traffic fill=%0d replay_left=%0d",name,fill_beats,replay_left);
        if (use_l1m)
            $display("L1M %s fill=%0d replay=%0d", name, fill_beats, replay_beats);
`endif
        if (fill_fault) begin
            if (logical_reads == 0 || ram.write_beats != 0)
                $fatal(1, "%s failed to retire the read cleanly", name);
        end else if (expect_error) begin
            if (logical_reads != 0 || ram.write_beats != 0)
                $fatal(1, "%s rejected command touched tensors", name);
        end else begin
            for (int oy = 0; oy < output_h; oy++)
                for (int ox = 0; ox < output_w; ox++)
                    for (int ch = 0; ch < c; ch++) begin
                        expected = -128;
                        for (int ky = 0; ky < kh; ky++)
                            for (int kx = 0; kx < kw; kx++) begin
                                iy = oy*sh+ky-pt;
                                ix = ox*sw+kx-pl;
                                if (iy >= 0 && iy < h && ix >= 0 && ix < w) begin
                                    actual = input_value(iy,ix,ch,salt);
                                    if (actual > expected) expected = actual;
`ifdef NPU_IDMA
                                    if (!fetched[(INPUT_BASE+(iy*w+ix)*c+ch)/4])
                                        $fatal(1,"%s missing input (%0d,%0d,%0d)",name,iy,ix,ch);
`endif
                                    if (ch%4 == 0) expected_reads++;
                                end
                            end
                        index = OUTPUT_BASE+(oy*output_w+ox)*c+ch;
`ifdef NPU_IDMA
                        if (!written[index/4]) $fatal(1,"%s missing pool write at %h",name,index);
`endif
                        actual = int'($signed(ram.mem[index/4][8*(index%4) +: 8]));
                        if (actual != expected)
                            $fatal(1, "%s at (%0d,%0d,%0d): %0d != %0d",
                                   name,oy,ox,ch,actual,expected);
                    end
`ifdef NPU_IDMA
            if (logical_reads > expected_reads)
                $fatal(1,"%s excess window reads %0d > %0d",name,logical_reads,expected_reads);
`else
            if (logical_reads != expected_reads ||
                ram.write_beats != output_h*output_w*(c/4))
                $fatal(1, "%s wrong transaction count reads=%0d/%0d writes=%0d/%0d",
                       name,logical_reads,expected_reads,ram.write_beats,
                       output_h*output_w*(c/4));
`endif
        end
        if (ram.mem[OUTPUT_BASE/4+output_h*output_w*(c/4)] !== 32'h55555555)
            $fatal(1, "%s wrote beyond output tensor", name);
        $display("MAXPOOL PADDING SYSTEM %s PASS",name);
    endtask

    initial begin
        #10000000;
        $fatal(1,"MaxPool padding system TIMEOUT");
    end

    initial begin
        run_case("ResNet-style bottom/right",8,8,8,3,3,2,2,0,0,1,1);
        run_case("top/left with negative first valid sample",4,5,8,3,3,1,2,1,1,0,0,.buffered(1));
        run_case("all sides and small input",1,1,4,3,3,1,1,1,1,1,1);
`ifdef NPU_IDMA
        run_case("channel block plus four-byte tail",3,4,68,2,2,1,2,0,0,0,0);
        run_case("multiword channels and partial final beat",5,5,12,3,3,1,1,0,0,0,0,.buffered(1));
`ifdef NPU_FLEXCROSS
        // 508 tensor bytes plus the four-byte prefix fill all four banks.
        // The 8x8x8 case above needs 520 aligned bytes and must bypass L1M.
        run_case("exact L1M fit",1,127,4,1,3,1,1,0,0,0,0,.buffered(1));
        run_case("refill without reset",1,127,4,1,3,1,1,0,0,0,0,.buffered(1),.restart(1));
        run_case("L1M fill error",4,5,8,3,3,1,2,1,1,0,0,.buffered(1),.fill_fault(1));
        run_case("L1M recovery",4,5,8,3,3,1,2,1,1,0,0,.buffered(1),.restart(1));
        run_case("vertical overlap with horizontal gaps",5,7,8,3,2,1,3,0,0,0,0);
`endif
`endif
        run_case("legacy zero padding",4,6,4,2,2,2,2,0,0,0,0);
        run_case("reject padding equal to kernel",4,6,4,3,3,2,2,3,0,0,0,1);
        run_case("reject reserved word11",4,6,4,3,3,2,2,0,0,1,1,1,32'd1);
        run_case("reject global average padding",4,6,4,3,3,2,2,0,0,1,1,1,0,4);
        run_case("recovery after rejection",3,4,4,3,3,1,2,1,1,1,1,.buffered(1));
        $display("MAXPOOL PADDING DESCRIPTOR SYSTEM REGRESSION PASS");
        $finish;
    end
endmodule
