`timescale 1ns/1ps

// Descriptor -> residual ADD -> optional global average pool -> AXI64.
// Start each range at a different page offset, including upper-half beats.
// The result oracle uses the original inputs even for in-place ADD.
module idma_aux_npu_tb;
    localparam int A = 'h0ffc, B = 'h2fdc, C = 'h4fd4, GAP = 'h5ffc;
    localparam int PARAM = 'h6ff4, DESC = 'h7800, WORDS = 8192;
    logic clk = 0, reset = 1, start = 0, busy, done, error;
    always #5 clk = !clk;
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
    npu_top #(.K_TILE_SIZE(16)) dut (.desc_base(64'(DESC)), .*);
    axi_memory_model #(.WORDS(WORDS), .WRITE_DATA_WIDTH(64)) ram (.*);

    int elements, output_base, channels, written;
    bit relu, reject;
    function automatic int sample_a(input int i);
        return (i*73+19)%256-128;
    endfunction
    function automatic int sample_b(input int i);
        return (i*37+57)%256-128;
    endfunction
    function automatic int sum_ref(input int i);
        int s, q;
        s = 5*(sample_a(i)+5) + 3*(sample_b(i)-4);
        q = (s + (s < 0 ? -2 : 2))/4 - 3;
        if (relu && q < -3) q = -3;
        return q < -128 ? -128 : q > 127 ? 127 : q;
    endfunction
    function automatic int average_ref(input int ch);
        int s, pixels;
        s = 0;
        pixels = elements/channels;
        for (int i=ch; i<elements; i+=channels) s += sum_ref(i);
        return (s + (s < 0 ? -pixels/2 : pixels/2))/pixels;
    endfunction
    function automatic logic [7:0] byte_at(input int address);
        return ram.mem[address/4][8*(address%4)+:8];
    endfunction

`ifdef NPU_IDMA
    // Observe both clients and the actual shared request ports. Physical
    // page splits must not change the logical ranges or retire extra rows.
`ifdef NPU_FLEXCROSS
    // Each accepted segment, before the aligner rounds it to AXI beats.
    wire segment_fire = dut.aux_rd.req_valid && dut.aux_rd_ack.req_ready;
    wire add_rd = segment_fire && dut.add_active_q;
    wire gap_rd = segment_fire && dut.pool_active_q;
    wire [63:0] rd_addr = dut.aux_rd.req_addr;
    wire [31:0] rd_bytes = dut.aux_rd.req_bytes;
`else
    wire add_rd = dut.u_residual_add.rd_req_valid && dut.u_residual_add.rd_req_ready;
    wire gap_rd = dut.u_pool.rd_req_valid && dut.u_pool.rd_req_ready;
    wire [63:0] rd_addr = add_rd ? dut.u_residual_add.rd_req_addr : dut.u_pool.rd_req_addr;
    wire [31:0] rd_bytes = add_rd ? dut.u_residual_add.rd_req_bytes : dut.u_pool.rd_req_bytes;
`endif
    wire add_wr = dut.u_residual_add.wr_req_valid && dut.u_residual_add.wr_req_ready;
    wire gap_wr = dut.u_pool.wr_req_valid && dut.u_pool.wr_req_ready;
    wire [63:0] wr_addr = add_wr ? dut.u_residual_add.wr_req_addr : dut.u_pool.wr_req_addr;
    wire [31:0] wr_bytes = add_wr ? dut.u_residual_add.wr_req_bytes : dut.u_pool.wr_req_bytes;
    int a_bytes, b_bytes, param_bytes, result_bytes, gap_bytes, requests, responses;
    bit [127:0] gap_input;
    always @(posedge clk) if (!reset) begin
        if (add_rd || gap_rd) begin
            if (reject || (add_rd && gap_rd) || rd_addr[1:0] != 0 || rd_bytes == 0 || rd_bytes[1:0] != 0)
                $fatal(1,"Unexpected client read addr=%h bytes=%0d",rd_addr,rd_bytes);
            if (!dut.u_conv_buf.i_read_dma.req_valid || !dut.u_conv_buf.i_read_dma.req_ready ||
                dut.u_conv_buf.i_read_dma.req_addr !== (rd_addr & ~64'd7) ||
                dut.u_conv_buf.i_read_dma.req_len !== ((rd_bytes+32'(rd_addr[2:0])-1)>>3))
                $fatal(1,"Incorrect shared iDMA read for addr=%h bytes=%0d",rd_addr,rd_bytes);
            if (gap_rd) begin
                if (channels == 0 || rd_addr < 64'(output_base) ||
                    rd_addr + 64'(rd_bytes) > 64'(output_base+elements))
                    $fatal(1,"GAP read outside ADD result");
                for (int i=0; i<rd_bytes/4; i++) begin
                    int word_index;
                    word_index = (int'(rd_addr)-output_base)/4+i;
                    if (gap_input[word_index]) $fatal(1,"Duplicate GAP input %0d",word_index);
                    gap_input[word_index] = 1;
                end
            end else if (rd_addr == 64'(PARAM+param_bytes)) param_bytes += rd_bytes;
            else if (rd_addr == 64'(A+a_bytes)) a_bytes += rd_bytes;
            else if (rd_addr == 64'(B+b_bytes)) b_bytes += rd_bytes;
            else $fatal(1,"Non-contiguous ADD read at %h",rd_addr);
        end
        if ((add_wr || gap_wr) !== (dut.u_idma_write.req_valid && dut.u_idma_write.req_ready))
            $fatal(1,"Client and shared iDMA write handshakes disagree");
        if (add_wr || gap_wr) begin
            if (reject || (add_wr && gap_wr) || wr_bytes == 0 || wr_bytes[1:0] != 0 ||
                wr_addr !== 64'(add_wr ? output_base+result_bytes : GAP+gap_bytes) ||
                dut.u_idma_write.req_addr !== wr_addr || dut.u_idma_write.req_bytes !== wr_bytes)
                $fatal(1,"Unexpected iDMA write at %h bytes=%0d",wr_addr,wr_bytes);
            if (add_wr) result_bytes += wr_bytes;
            else gap_bytes += wr_bytes;
            requests++;
        end
        if (dut.u_idma_write.rsp_valid && dut.u_idma_write.rsp_ready) begin
            if (dut.u_idma_write.rsp_error || responses >= requests) $fatal(1,"Bad iDMA response");
            responses++;
        end
    end
`endif

    always @(posedge clk) if (!reset) begin
        if (m_axi_arvalid && m_axi_arready) begin
            if (64'(m_axi_araddr[11:0]) + (64'(m_axi_arlen)+1)*8 > 4096)
                $fatal(1,"Read crosses AXI page at %h",m_axi_araddr);
            if (reject && (m_axi_araddr < DESC || m_axi_araddr + (64'(m_axi_arlen)+1)*8 > DESC+64))
                $fatal(1,"Rejected descriptor read tensor data");
        end
        if (m_axi_wvalid && m_axi_wready) begin
            if (reject || m_axi_wstrb == 0) $fatal(1,"Unexpected AXI write");
            for (int lane=0; lane<8; lane++) if (m_axi_wstrb[lane]) begin
                int address;
                address = written < elements ? output_base+written : GAP+(written-elements);
                if (written >= elements+channels || ram.wr_addr+64'(lane) !== 64'(address))
                    $fatal(1,"Incorrect AXI write address %h lane %0d expected %h",ram.wr_addr,lane,address);
                written++;
            end
        end
    end

    task automatic run_case(input int n, dst, gap_channels, input bit use_relu);
        int d;
        @(negedge clk);
        elements=n; output_base=dst; channels=gap_channels; relu=use_relu;
        reject=n%4 != 0;
        desc_count=channels == 0 ? 1 : 2;
        written=0;
`ifdef NPU_IDMA
        a_bytes=0; b_bytes=0; param_bytes=0; result_bytes=0; gap_bytes=0;
        requests=0; responses=0; gap_input='0;
`endif
        for (int i=0; i<WORDS; i++) ram.mem[i]=32'ha5a5_a5a5;
        for (int i=0; i<n; i++) begin
            ram.mem[(A+i)/4][8*((A+i)%4)+:8]=8'(sample_a(i));
            ram.mem[(B+i)/4][8*((B+i)%4)+:8]=8'(sample_b(i));
        end
        ram.mem[PARAM/4]=-5; ram.mem[PARAM/4+1]=4; ram.mem[PARAM/4+2]=-3;
        ram.mem[PARAM/4+3]=5; ram.mem[PARAM/4+4]=3; ram.mem[PARAM/4+5]=2;
        d=DESC/4;
        for (int i=0; i<32; i++) ram.mem[d+i]=0;
        ram.mem[d]=use_relu ? 32'h105 : 32'h5;
        ram.mem[d+1]=n; ram.mem[d+4]=A; ram.mem[d+6]=B;
        ram.mem[d+8]=dst; ram.mem[d+13]=PARAM;
        if (channels != 0) begin
            d+=16;
            ram.mem[d]=4; ram.mem[d+1]=1; ram.mem[d+2]=n/channels;
            ram.mem[d+3]=channels; ram.mem[d+4]=dst; ram.mem[d+8]=GAP;
        end
        start=1;
        @(negedge clk);
        start=0;
        do @(negedge clk); while (!done);
        if (error !== reject || ram.wr_active || m_axi_bvalid || ram.rd_active || m_axi_rvalid)
            $fatal(1,"ADD completion mismatch n=%0d error=%b reject=%b",n,error,reject);
        if (written != (reject ? 0 : n+channels)) $fatal(1,"Incorrect write byte total %0d",written);
`ifdef NPU_IDMA
        if (!reject && (param_bytes != 24 || a_bytes != n || b_bytes != n ||
            result_bytes != n || gap_bytes != channels || requests != responses ||
            $countones(gap_input) != (channels != 0 ? n/4 : 0)))
            $fatal(1,"Incomplete iDMA coverage for ADD n=%0d GAP channels=%0d",n,channels);
`endif
        if (!reject) begin
            for (int i=0; i<n; i++)
                if (byte_at(dst+i) !== 8'(sum_ref(i)))
                    $fatal(1,"ADD byte %0d got %0d expected %0d",i,$signed(byte_at(dst+i)),sum_ref(i));
            for (int i=0; i<channels; i++)
                if (byte_at(GAP+i) !== 8'(average_ref(i)))
                    $fatal(1,"GAP channel %0d mismatch",i);
            if (byte_at(dst-1) !== 8'ha5 || byte_at(dst+n) !== 8'ha5 ||
                byte_at(GAP-1) !== 8'ha5 || byte_at(GAP+channels) !== 8'ha5)
                $fatal(1,"ADD/GAP output guard corrupted");
        end
        $display("AUX CASE PASS n=%0d dst=%h relu=%b GAP=%0d rejected=%b",n,dst,relu,channels,reject);
    endtask

    initial begin
        repeat (5) @(negedge clk);
        reset=0;
        run_case(4, C, 0, 0);
        run_case(128, C, 0, 1);
        run_case(260, A, 0, 0);
        run_case(132, B, 0, 1);
        run_case(6, C, 0, 0);    // Unsupported byte count, followed by recovery.
        run_case(180, C, 12, 0); // Half-beat tail on every GAP pixel.
        run_case(136, C, 68, 0); // One full channel block plus a four-byte tail.
        run_case(264, C, 8, 1);  // More than 32 contiguous pixels.
        $display("ADD and global average pool descriptor system PASS");
        $finish;
    end
    initial begin
        #10000000;
        $fatal(1,"ADD/GAP system timeout");
    end
endmodule
