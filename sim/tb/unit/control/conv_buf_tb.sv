`timescale 1ns/1ps
// Each DDR word contains its original address. Exercise an unaligned input,
// a 4 KiB burst boundary, independent stalls and a very short consumer.
module conv_buf_tb;
    logic clk, reset=1, start=0, launch, done, failed, ready;
    logic engine_done=0, s_valid=0, s_ready, s_rready=0, s_rvalid, s_last;
    logic arvalid, arready, rvalid, rready, rlast, s_rid, arid;
    logic [63:0] s_addr, s_data, araddr, rdata;
    logic [7:0] arlen;
`ifdef NPU_IDMA
    logic [31:0] s_len;
`else
    logic [7:0] s_len;
`endif
    logic [63:0] a_base=64'hff4, b_base=64'h2000;
    logic [31:0] tile_h=8;
    int words_issued, prefetch_words;
    logic [1:0] s_resp;
    logic [31:0] m_offset,n_offset,m_count,n_count;
    logic [8:0] left;
    logic [15:0] noise;
    logic [3:0] data_banks=2;
    initial clk=0;
    always #5 clk=~clk;
    conv_buf #(.BANKS(4), .BANK_BYTES(64), .MAX_BEATS(3)) dut (
        .clk,.reset,.start,.enable(1'b1),.weight_outer(1'b1),.data_banks,
        .ih(8),.iw(13),.ic(1),.kh(1),.stride_h(1),.pad_top(0),
        .oh(8),.ow(13),.oc(12),.b_stride(8),.tile_h,.oc_tile(4),
        .a_base,.b_base,.ready,.launch,.done,.failed,
        .engine_ready(1'b1),.engine_done,.engine_error(1'b0),
        .m_offset,.n_offset,.m_count,.n_count,
        .s_addr,.s_len,.s_id(1'b1),.s_valid,.s_rready,.s_ready,.s_rvalid,
        .s_last,.s_data,.s_rid,.s_resp,.araddr,.arlen,.arid,.arvalid,
        .rready,.arready,.rvalid,.rlast,.rid(1'b0),.rdata,.rresp(2'b0),
        .pe_active(1'b0),.report_done(1'b0),.logical_k(1),.mac_fires(0));
    assign arready = left == 0 && noise[0];
    assign rlast = left == 1;
    always_ff @(posedge clk) begin
        if (reset) begin
            left <= 0;
            words_issued <= 0;
            prefetch_words <= 0;
            noise <= 16'hbaca;
            rvalid <= 0;
        end else begin
            noise <= {noise[14:0],noise[15]^noise[13]^noise[12]^noise[10]};
            if (arvalid && arready) begin
`ifndef NPU_IDMA
                assert (arlen < 3);
`endif
                assert (!arid && araddr != 0 && araddr[2:0] == 0);
                assert (32'(araddr[11:0])+(32'(arlen)+1)*8 <= 4096);
                words_issued <= words_issued + 32'(arlen)+1;
                if (dut.prefetching) prefetch_words <= prefetch_words + 32'(arlen)+1;
                left <= 9'(arlen)+1;
                rdata <= araddr;
            end else if (rvalid && rready) begin
                left <= left-1;
                rdata <= rdata+8;
                rvalid <= 0;
            end else if (left != 0 && noise[7]) rvalid <= 1;
        end
    end

    task automatic read_words(input logic [63:0] address, input int words);
        s_addr=address;
        s_len=$bits(s_len)'(words-1);
        s_valid=1;
        do @(posedge clk); while (!s_ready);
        @(negedge clk);
        s_valid=0;
        for (int i=0; i<words; i++) begin
            repeat (2) begin
                assert (s_rvalid && s_data == address+64'(i)*8);
                assert (s_rid && s_resp == 0 && s_last == (i==words-1));
                @(negedge clk);
            end
            s_rready=1;
            @(negedge clk);
            s_rready=0;
        end
    endtask

    task automatic begin_command(input logic [63:0] image, weights, input bit split);
        wait(ready);
        @(negedge clk);
        a_base=image;
        b_base=weights;
        tile_h=split ? 3 : 8;
        data_banks=split ? 1 : 2;
        start=1;
        @(negedge clk); start=0;
    endtask

    // A 64-byte ring retains the overlap between 3, 3 and 2-row tiles.
    // Fetch each image word once per OC group and prefetch groups 1 and 2.
    task automatic check_endpoint(input logic [63:0] image, weights);
        int prev_words, prev_prefetch, tile_words;
        logic [63:0] tile_base;
        prev_words=words_issued;
        prev_prefetch=prefetch_words;
        begin_command(image,weights,1);
        for (int g=0; g<3; g++) for (int t=0; t<3; t++) begin
            wait(launch || done);
            @(negedge clk);
            assert (launch && !failed && n_offset == g*4 && n_count == 4);
            assert (m_offset == t*39 && m_count == (t==2 ? 26 : 39));
            tile_base=image+64'(m_offset);
            tile_words=(32'(tile_base[2:0])+m_count+7)/8;
            @(negedge clk);
            read_words(tile_base & ~64'd7, tile_words);
            read_words(weights+64'(g)*32,4);
            engine_done=1;
            @(negedge clk); engine_done=0;
        end
        wait(done);
        assert (!failed && left == 0 && !arvalid);
        assert (words_issued-prev_words == 3*((32'(image[2:0])+104+7)/8)+12);
        assert (prefetch_words-prev_prefetch == 8);
`ifdef NPU_PERF_ENABLE
        assert (dut.a_payload == 312 && dut.b_payload == 12 && dut.b_beats == 12);
`endif
    endtask

    task automatic check_overflow;
        int prev_words, prev_prefetch;
        prev_words=words_issued;
        prev_prefetch=prefetch_words;
        // Full image exceeds the space by one byte. Reject before any AR.
        begin_command(-64'd103,64'h2000,0);
        wait(done || launch);
        assert (failed && !launch && words_issued == prev_words);
        // Only the third group would wrap. The second group may run, but
        // it must never issue a speculative fill for the invalid group.
        begin_command(64'hff4,-64'd88,0);
        for (int g=0; g<2; g++) begin
            wait(launch || done);
            @(negedge clk);
            assert (launch && !failed && n_offset == g*4);
            @(negedge clk); engine_done=1;
            @(negedge clk); engine_done=0;
        end
        wait(done || launch);
        assert (failed && !launch && words_issued-prev_words == 14+8);
        assert (prefetch_words-prev_prefetch == 4);
    endtask

    initial begin
        repeat(3) @(negedge clk);
        reset=0; start=1;
        @(negedge clk); start=0;
        for (int group=0; group<3; group++) begin
            wait(launch);
            @(negedge clk);
            assert(n_offset == group*4 && n_count == 4 && m_count == 104);
            @(negedge clk);
            // First group finishes before the next weight DMA can retire.
            if (group != 0) begin
                read_words(64'hff0,2);
                read_words(64'h1000,12);
                read_words(64'h2000+64'(group)*32,4);
            end
            engine_done=1;
            @(negedge clk); engine_done=0;
        end
        wait(done);
        assert(!failed && left==0);
        wait(ready);
        @(negedge clk); data_banks=1; start=1;
        @(negedge clk); start=0;
        wait(done);
        assert(failed && !arvalid);
        check_overflow();
        check_endpoint(-64'd104,64'h2000);  // A ends at 2^64.
        check_endpoint(-64'd108,64'h2000);  // A rounds up to 2^64.
        check_endpoint(64'hff4,-64'd96);    // Prefetched B ends at 2^64.
        $display("TEST_PASS conv_buf_tb");
        $finish;
    end
    initial #100000 $fatal(1,"conv_buf timeout");
endmodule
