// Real iDMA reads: independent address/return gaps, stream backpressure,
// split transfers, early completion and sticky AXI error propagation.
module npu_idma_read_tb;
    logic clk=0, reset=1;
    always #5 clk=~clk;
    logic req_valid=0, req_ready, req_id;
    logic [63:0] req_addr, tdata, araddr, rdata;
    logic [31:0] req_len;
    logic [7:0] arlen;
    logic tvalid, tready, tlast, stream_id, arid, arvalid, arready;
    logic rready, rvalid, rlast, rid;
    logic [1:0] stream_resp, rresp;
    int cycles=0, tests=0, bursts=0, words=0, stalled=0, early=0;
    int ax_left, ax_words, got, inject;
    logic [63:0] next_addr, bus_addr;
    logic hold, addr_hold;
    logic [67:0] saved;
    logic [71:0] saved_addr;

    npu_idma_read dut (.*);

    function automatic logic [63:0] sample(input logic [63:0] addr);
        return {addr[31:0],addr[63:32]} ^ addr ^ 64'h830fc5a4b1e0d902;
    endfunction

    // The surrounding arbiter allows one physical burst at a time.
    assign arready = !reset && ax_left == 0 && cycles % 5 >= 2;
    assign tready = !reset && cycles % 9 >= 5;
    assign rdata = sample(bus_addr);
    assign rlast = ax_left == 1;
    assign rresp = (inject == 1 && ax_words == 0) ? 2'b10 : 2'b00;
    assign rid = (inject == 2 && rlast);

    always @(posedge clk) begin
        cycles <= cycles+1;
        if (cycles>100000) $fatal(1,"read timeout, case %0d",tests);
        if (reset) begin
            ax_left<=0; rvalid<=0; got<=0; ax_words<=0; hold<=0; addr_hold<=0;
        end else begin
            if (hold && (!tvalid || {stream_resp,stream_id,tlast,tdata} !== saved))
                $fatal(1,"stream payload changed under backpressure");
            hold <= tvalid && !tready;
            saved <= {stream_resp,stream_id,tlast,tdata};
            if (addr_hold && (!arvalid || {araddr,arlen} !== saved_addr))
                $fatal(1,"AR payload changed under backpressure");
            addr_hold <= arvalid && !arready;
            saved_addr <= {araddr,arlen};
            if (tvalid && !tready) stalled<=stalled+1;
            // Check against actual R arrivals, before the output holding register.
            if (dut.rsp_valid && ax_words + int'(rvalid && rready) < req_len+1)
                early<=early+1;
            if (req_valid && req_ready) begin
                next_addr<=req_addr; ax_words<=0; got<=0;
            end
            if (arvalid && arready) begin
                int page_words, expected_words;
                page_words = 256 - 32'(next_addr[10:3]);
                expected_words = req_len + 1 - ax_words;
                if (expected_words > page_words) expected_words = page_words;
                if (32'(arlen)+1 != expected_words)
                    $fatal(1,"wrong burst size at %h expected=%0d actual=%0d",
                           araddr, expected_words, 32'(arlen)+1);
                if (araddr !== next_addr || arid !== 0 || araddr[2:0] != 0 ||
                    32'(araddr[11:0])+8*(32'(arlen)+1)>4096)
                    $fatal(1,"misplaced AR addr=%h len=%0d",araddr,arlen);
                bursts<=bursts+1;
                ax_left<=32'(arlen)+1;
                bus_addr<=araddr;
                next_addr<=araddr+(64'(arlen)+1)*8;
            end
            if (rvalid && rready) begin
                ax_left<=ax_left-1;
                ax_words<=ax_words+1;
                bus_addr<=bus_addr+8;
                rvalid<=!rlast && cycles%3!=0;
            end else if (!rvalid && ax_left != 0 && cycles%4 != 0)
                rvalid<=1;
            if (tvalid && tready) begin
                if (tdata !== sample(req_addr+64'(got)*8) || stream_id !== req_id ||
                    tlast !== (got==32'(req_len)) || stream_resp !== ((tlast && inject!=0)?2'b10:2'b00))
                    $fatal(1,"bad read case=%0d beat=%0d data=%h last=%b resp=%b",tests,got,tdata,tlast,stream_resp);
                if (tlast && (ax_left!=0 || ax_words!=32'(req_len)+1 || !dut.got_rsp))
                    $fatal(1,"premature completion");
                got<=got+1; words<=words+1;
            end
        end
    end

    task automatic transfer(input logic [63:0] addr, input int count, input int fault);
        @(negedge clk);
        req_addr=addr;
        req_len=count-1;
        req_id=tests[0];
        req_valid=1;
        inject=fault;
        do @(posedge clk); while (!req_ready);
        @(negedge clk);
        req_valid=0;
        do @(posedge clk); while (!(tvalid && tready && tlast));
        tests++;
    endtask

    initial begin
        repeat(4) @(negedge clk);
        reset=0;
        transfer(64'h100,1,0);
        transfer(64'h1234_5678_0000_0ff8,7,1);
        transfer(64'h7f8,256,2);
        transfer(64'h1000,256,0);
        // Contiguous descriptors cross the former 64/256-word limits,
        // multiple 4 KiB boundaries, and the largest default CBUF slot.
        transfer(64'h700,128,0);
        transfer(64'h800,257,0);
        transfer(64'hff8,1025,1);
        transfer(64'h8000_07f8,8192,0);
        for (int i=1; i<=68; i++) transfer(64'h1f00 + 64'(i)*8, i, i%3);
        repeat(4) @(negedge clk);
        if (bursts<=tests || stalled==0 || early==0 || dut.active || tvalid || arvalid)
            $fatal(1,"incomplete coverage");
        $display("NPU_IDMA_READ PASS transfers=%0d bursts=%0d words=%0d stalls=%0d early_rsp=%0d",
                 tests,bursts,words,stalled,early);
        $finish;
    end
endmodule
