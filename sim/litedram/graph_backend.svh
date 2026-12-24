// Included only by graph_model_npu_tb under NPU_LITEDRAM.
// The host owns the same AXI port before START and after the final drain.
// During inference mem is a passive scoreboard, never a source of DUT RDATA.
logic host_mode = 1, dram_reset = 1, dram_ready;
logic h_ar, h_r, h_aw, h_w, h_b, h_last;
logic [63:0] h_addr, h_data;
logic [7:0] h_len;
logic d_arready, d_awready, d_wready, d_rvalid, d_bvalid;
longint unsigned read_requests;
`ifdef NPU_IDMA
// AXI4 has no WID. Pair the two independent streams in acceptance order.
// Leave room for twice the outstanding limit, including 256-beat bursts.
typedef struct packed {
    logic [63:0] addr;
    logic [7:0] len;
} write_address_t;
typedef struct packed {
    logic [63:0] data;
    logic [7:0] strb;
    logic last;
} write_data_t;
write_address_t pending_aw[$];
write_data_t pending_w[$];
assign b_pending_q = write_lasts != b_responses;
`else
logic address_seen_q, address_taken_q;
`endif

assign arready = !host_mode && d_arready;
assign awready = !host_mode && d_awready;
assign wready  = !host_mode && d_wready;
assign rvalid  = !host_mode && d_rvalid;
assign bvalid  = !host_mode && d_bvalid;

npu_litedram dram (
    .clk(clk), .reset(dram_reset), .ready(dram_ready),
    .arid(host_mode ? 1'b0 : arid), .araddr(host_mode ? h_addr : araddr),
    .arlen(host_mode ? h_len : arlen), .arsize(host_mode ? 3'd3 : arsize),
    .arburst(host_mode ? 2'd1 : arburst),
    .arvalid(host_mode ? h_ar : arvalid), .arready(d_arready),
    .rdata(rdata), .rresp(rresp), .rid(rid), .rlast(rlast),
    .rvalid(d_rvalid), .rready(host_mode ? h_r : rready),
    .awid(host_mode ? 1'b0 : awid), .awaddr(host_mode ? h_addr : awaddr),
    .awlen(host_mode ? h_len : awlen), .awsize(host_mode ? 3'd3 : awsize),
    .awburst(host_mode ? 2'd1 : awburst),
    .awvalid(host_mode ? h_aw : awvalid), .awready(d_awready),
    .wdata(host_mode ? h_data : wdata), .wstrb(host_mode ? 8'hff : wstrb),
    .wvalid(host_mode ? h_w : wvalid), .wready(d_wready),
    .wlast(host_mode ? h_last : wlast), .bid(bid), .bresp(bresp),
    .bvalid(d_bvalid), .bready(host_mode ? h_b : bready)
);

// Host bursts start at multiples of 128 bytes and never cross 4 KiB.
task automatic transfer_image(input bit load_image);
    int base, count, beat, idx;
    bit take_aw, take_w;
    logic [63:0] expected;
    begin
        host_mode = 1;
        for (base = 0; base < image_words_cfg; base += 32) begin
            count = (image_words_cfg-base >= 32) ? 16 : ((image_words_cfg-base)/2);
            h_addr = 64'(base)*4;
            h_len = 8'(count-1);
            if (load_image) begin
                h_aw = 1;
                beat = 0;
                while (h_aw || beat < count) begin
                    h_w = beat < count;
                    h_last = beat == count-1;
                    idx = base+2*beat;
                    if (h_w) h_data = {mem[idx+1],mem[idx]};
                    @(posedge clk);
                    take_aw = h_aw && d_awready;
                    take_w = h_w && d_wready;
                    @(negedge clk);
                    if (take_aw) h_aw = 0;
                    if (take_w) beat++;
                end
                h_w = 0;
                h_b = 1;
                do @(posedge clk); while (!d_bvalid);
                if ({bid,bresp} !== 3'd0) $fatal(1,"Preload B error at %h",h_addr);
                @(negedge clk);
                h_b = 0;
            end else begin
                h_ar = 1;
                do @(posedge clk); while (!d_arready);
                @(negedge clk);
                h_ar = 0;
                h_r = 1;
                for (beat=0; beat<count; beat++) begin
                    idx = base+2*beat;
                    expected = {mem[idx+1],mem[idx]};
                    do @(posedge clk); while (!d_rvalid);
                    if ({rid,rresp} !== 3'd0 || rlast !== (beat==count-1) ||
                        $isunknown(rdata) || rdata !== expected)
                        $fatal(1,"DDR readback addr=%h actual=%h expected=%h",idx*4,rdata,expected);
                    @(negedge clk);
                end
                h_r = 0;
            end
        end
        if (load_image) $display("LITEDRAM_PRELOAD PASS bytes=%0d",image_words_cfg*4);
        else $display("LITEDRAM_READBACK PASS bytes=%0d",image_words_cfg*4);
    end
endtask

initial begin : host_timeout
    // Covers boot, preload and readback, in addition to the DUT watchdog.
    longint unsigned remaining;
    @(negedge clk);
    remaining = max_cycles_cfg + 64'(image_words_cfg)*128 + 100000;
    while (remaining != 0) begin
        @(posedge clk);
        remaining--;
    end
    $fatal(1,"LiteDRAM simulation timeout host=%b ready=%b addr=%h",host_mode,dram_ready,h_addr);
end

// Only one read burst may be outstanding. Sample R against the pre-edge
// memory contents before applying any newly matched writes below.
always @(posedge clk) begin
    if (reset) begin
        reads_q <= 0; writes_q <= 0; written_bytes_q <= 0;
        read_requests <= 0;
        rd_active_q <= 0; wr_active_q <= 0; bvalid_q <= 0;
`ifdef NPU_IDMA
        pending_aw.delete();
        pending_w.delete();
`else
        address_seen_q <= 0; address_taken_q <= 0;
        b_pending_q <= 0;
`endif
    end else if (!host_mode) begin
        if (arvalid && arready) begin
            if (rd_active_q || araddr + (64'(arlen)+1)*8 > 64'(image_words_cfg)*4)
                $fatal(1,"Unexpected read burst %h",araddr);
            rd_active_q <= 1;
            rd_id_q <= arid;
            rd_addr_q <= araddr;
            rd_left_q <= {1'b0,arlen}+9'd1;
            read_requests <= read_requests+1;
        end
        if (rvalid && rready) begin
            if (!rd_active_q || rid !== rd_id_q || rresp !== 0 || rlast !== (rd_left_q==1) ||
                rdata !== {mem[int'(rd_addr_q>>2)+1],mem[int'(rd_addr_q>>2)]})
                $fatal(1,"LiteDRAM R mismatch addr=%h data=%h",rd_addr_q,rdata);
            rd_addr_q <= rd_addr_q+8;
            rd_left_q <= rd_left_q-1;
            rd_active_q <= !rlast;
            reads_q <= reads_q+1;
        end
`ifdef NPU_IDMA
        if (awvalid && awready) begin
            if (awaddr + (64'(awlen)+1)*8 > 64'(image_words_cfg)*4)
                $fatal(1,"Unexpected write burst %h",awaddr);
            if (pending_aw.size() >= 2*MAX_WRITES)
                $fatal(1,"LiteDRAM AW scoreboard overflow");
            pending_aw.push_back({awaddr,awlen});
        end
        if (wvalid && wready) begin
            if ($isunknown({wstrb,wlast}))
                $fatal(1,"Unknown LiteDRAM WSTRB or WLAST");
            if (pending_w.size() >= 2*MAX_WRITES*256)
                $fatal(1,"LiteDRAM W scoreboard overflow");
            pending_w.push_back({wdata,wstrb,wlast});
            writes_q <= writes_q+1;
            written_bytes_q <= written_bytes_q+count_strobes(wstrb);
        end
        // A late AW can match several W beats at once. Commit each byte only
        // after both handshakes and check each WLAST against its own AWLEN.
        while (pending_aw.size() != 0 && pending_w.size() != 0) begin
            write_address_t addr;
            write_data_t beat;
            addr = pending_aw[0];
            beat = pending_w.pop_front();
            if (beat.last !== (addr.len == 0))
                $fatal(1,"LiteDRAM WLAST mismatch addr=%h len=%0d last=%b",
                       addr.addr,addr.len,beat.last);
            for (int lane=0; lane<8; lane++)
                if (beat.strb[lane])
                    mem[int'(addr.addr>>2)+lane/4][8*(lane%4)+:8] = beat.data[8*lane+:8];
            if (beat.last)
                void'(pending_aw.pop_front());
            else
                pending_aw[0] = {addr.addr+64'd8,addr.len-8'd1};
        end
        wr_active_q <= pending_aw.size() != 0 || pending_w.size() != 0;
`else
        // The legacy adapter presents AW before W and waits for B before
        // issuing the next AW. W may still be accepted before AW.
        if (awvalid && !address_seen_q) begin
            if (awaddr + (64'(awlen)+1)*8 > 64'(image_words_cfg)*4)
                $fatal(1,"Unexpected write burst %h",awaddr);
            address_seen_q <= 1;
            wr_active_q <= 1;
            wr_addr_q <= awaddr;
            wr_id_q <= awid;
            wr_left_q <= {1'b0,awlen}+9'd1;
        end
        if (awvalid && awready) begin
            if (address_taken_q) $fatal(1,"Two outstanding writes");
            address_taken_q <= 1;
        end
        if (wvalid && wready) begin
            if (!wr_active_q || wlast !== (wr_left_q==1) || $isunknown(wstrb))
                $fatal(1,"Unexpected write beat %h",wr_addr_q);
            for (int lane=0; lane<8; lane++)
                if (wstrb[lane])
                    mem[int'(wr_addr_q>>2)+lane/4][8*(lane%4)+:8] <= wdata[8*lane+:8];
            wr_active_q <= !wlast;
            wr_addr_q <= wr_addr_q+8;
            wr_left_q <= wr_left_q-1;
            b_pending_q <= wlast;
            writes_q <= writes_q+1;
            written_bytes_q <= written_bytes_q+count_strobes(wstrb);
        end
        if (bvalid && bready) begin
            if (!address_taken_q || !b_pending_q || bid !== wr_id_q || bresp !== 0)
                $fatal(1,"Unexpected LiteDRAM B");
            address_taken_q <= 0;
            address_seen_q <= 0;
            b_pending_q <= 0;
        end
`endif
    end
end
