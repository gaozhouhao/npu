`ifdef NPU_PROGRAM
// Same-cycle bus adapter. SystemC owns both state machines and the only
// copy of the SRAM. Keep the original write probes visible to the graph TB.
module program_l1m #(
    parameter int BANKS = 16, BANK_BYTES = 4096,
    localparam int AW = $clog2(BANKS*BANK_BYTES),
    localparam int ROW_BITS = $clog2(BANK_BYTES/8)
) (
    input logic clk, reset,
    input npu_idma_pkg::rd_cmd_t rd,
    output npu_idma_pkg::rd_ret_t rd_ack,
    input npu_idma_pkg::wr_cmd_t wr,
    output npu_idma_pkg::wr_ret_t wr_ack
);
    import "DPI-C" function void sc_l1m_tick(
        input bit rst, input int unsigned words,
        input bit r_start, r_invalid, r_ready, input int unsigned r_word, r_bytes,
        input bit w_start, w_invalid, w_accept, w_bad_beat, w_last, rsp_ready,
        input int unsigned w_addr, w_bytes, input bit wen,
        input longint unsigned data_in, data_hi, input byte unsigned mask_lo, mask_hi,
        output int unsigned status_out, next_out, output longint unsigned rdata_out,
        output int unsigned word_out, left_out, output longint unsigned carry_out);

    function automatic logic invalid(input logic [63:0] base, input logic [31:0] count);
        return count == 0 || 65'(base) + 65'(count) > 65'(BANKS)*BANK_BYTES;
    endfunction
    typedef logic [AW-4:0] word_t;
    word_t rd_next, wword;
    logic [31:0] wr_left;
    logic [63:0] rdata, carry_data;
    logic reading, rd_bad, tail, writing, flush, responding, wr_bad;
    logic [2:0] offset;
    logic [7:0] carry_mask;
    wire rd_start = !reset && !reading && rd.req_valid;
    wire rd_invalid = invalid(rd.req_addr,rd.req_bytes) || |rd.req_addr[2:0] || |rd.req_bytes[2:0];
    wire read_en = rd_start ? !rd_invalid : !reset && reading && rd.tready && !tail && !rd_bad;
    wire word_t rword = rd_start ? rd.req_addr[AW-1:3] : rd_next;
    wire conflict = read_en && (rword >> ROW_BITS) == (wword >> ROW_BITS);
    assign rd_ack = '{req_ready:!reset && !reading, tvalid:reading, tdata:rdata,
                      tlast:reading && tail, error:reading && tail && rd_bad};
    assign wr_ack = '{req_ready:!reset && !writing && !flush && !responding,
                      tready:!reset && writing && (wr_bad || !conflict),
                      rsp_valid:responding, rsp_error:responding && wr_bad};

    wire accept = wr_ack.tready && wr.tvalid;
    wire [7:0] expected_keep = wr_left >= 8 ? '1 : 8'hff >> (8-wr_left);
    wire bad_beat = wr.tlast != (wr_left <= 8) || wr.tkeep != expected_keep;
    wire [127:0] shifted = {64'd0,wr.tdata} << {offset,3'b000};
    wire [15:0] mask = {8'd0,wr.tkeep} << offset;
    wire [63:0] wdata = carry_data | (flush ? '0 : shifted[63:0]);
    wire [7:0] enables = carry_mask | (flush ? '0 : mask[7:0]);
    wire write_en = !reset && ((flush && !conflict) || (accept && !wr_bad && !bad_beat));

    always @(posedge clk) begin
        int unsigned status, next_word, word_out, left_out;
        longint unsigned data_out, carry_out;
        sc_l1m_tick(reset, BANKS*BANK_BYTES/8,
            rd_start, rd_invalid, rd.tready, 32'(rword), rd.req_bytes,
            wr_ack.req_ready && wr.req_valid, invalid(wr.req_addr,wr.req_bytes),
            accept, bad_beat, wr.tlast, wr.rsp_ready, wr.req_addr[31:0], wr.req_bytes,
            write_en, wdata, shifted[127:64], enables, mask[15:8],
            status, next_word, data_out, word_out, left_out, carry_out);
        {carry_mask,offset,wr_bad,responding,flush,writing,tail,rd_bad,reading} <= status[17:0];
        rd_next <= word_t'(next_word);
        rdata <= data_out;
        wword <= word_t'(word_out);
        wr_left <= left_out;
        carry_data <= carry_out;
    end

`ifdef NPU_SC_LOCKSTEP
    npu_idma_pkg::rd_ret_t r_read;
    npu_idma_pkg::wr_ret_t r_write;
    rtl_program_l1m #(.BANKS(BANKS),.BANK_BYTES(BANK_BYTES)) reference (
        .rd_ack(r_read), .wr_ack(r_write), .*);
    always @(posedge clk) if (!reset) begin
        if (wr_ack !== r_write || rd_ack.req_ready !== r_read.req_ready ||
            rd_ack.tvalid !== r_read.tvalid || (rd_ack.tvalid && rd_ack !== r_read))
            $fatal(1, "SystemC memory interface mismatch at %t", $time);
        if (write_en !== reference.write_en ||
            (write_en && {wword,enables,wdata} !== {reference.wword,reference.enables,reference.wdata}))
            $fatal(1, "SystemC SRAM write mismatch at %t", $time);
    end
`endif
endmodule
`endif
