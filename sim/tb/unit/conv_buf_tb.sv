`timescale 1ns/1ps
// Each DDR word contains its original address. Exercise an unaligned input,
// a 4 KiB burst boundary, independent stalls and a very short consumer.
module conv_buf_tb;
    logic clk=0, reset=1, start=0, launch, done, failed, ready;
    logic engine_done=0, s_valid=0, s_ready, s_rready=0, s_rvalid, s_last;
    logic arvalid, arready, rvalid=0, rready, rlast, s_rid, arid;
    logic [63:0] s_addr, s_data, araddr, rdata;
    logic [7:0] s_len, arlen;
    logic [1:0] s_resp;
    logic [31:0] m_offset,n_offset,m_count,n_count;
    logic [8:0] left;
    logic [15:0] noise;
    logic [3:0] data_banks=2;
    always #5 clk=~clk;
    conv_buf #(.BANKS(4), .BANK_BYTES(64), .MAX_BEATS(3)) dut (
        .clk,.reset,.start,.enable(1'b1),.weight_outer(1'b1),.data_banks,
        .ih(8),.iw(13),.ic(1),.kh(1),.stride_h(1),.pad_top(0),
        .oh(8),.ow(13),.oc(12),.b_stride(8),.tile_h(8),.oc_tile(4),
        .a_base(64'hff4),.b_base(64'h2000),.ready,.launch,.done,.failed,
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
            noise <= 16'hbaca;
            rvalid <= 0;
        end else begin
            noise <= {noise[14:0],noise[15]^noise[13]^noise[12]^noise[10]};
            if (arvalid && arready) begin
                assert (arlen < 3 && 32'(araddr[11:0])+(32'(arlen)+1)*8 <= 4096);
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
        s_len=8'(words-1);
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
        $display("TEST_PASS conv_buf_tb");
        $finish;
    end
    initial #100000 $fatal(1,"conv_buf timeout");
endmodule
