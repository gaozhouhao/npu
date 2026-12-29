`ifdef NPU_PROGRAM
// P4 program endpoint. Both request ports use local byte offsets. The read
// aligner outside P4 consumes whole words, while writers send packed bytes.
module program_l1m #(
    parameter int BANKS = 16, BANK_BYTES = 4096,
    localparam int AW = $clog2(BANKS*BANK_BYTES),
    localparam int ROW_BITS = $clog2(BANK_BYTES/8),
    localparam int BANK_BITS = BANKS > 1 ? $clog2(BANKS) : 1
) (
    input logic clk, reset,
    input npu_idma_pkg::rd_cmd_t rd,
    output npu_idma_pkg::rd_ret_t rd_ack,
    input npu_idma_pkg::wr_cmd_t wr,
    output npu_idma_pkg::wr_ret_t wr_ack
);
    typedef logic [AW-4:0] word_t;
    typedef logic [BANK_BITS-1:0] bank_t;
    function automatic logic invalid(input logic [63:0] base, input logic [31:0] bytes);
        return bytes == 0 || 65'(base) + 65'(bytes) > 65'(BANKS)*BANK_BYTES;
    endfunction

    // One synchronous read per accepted request or consumed non-tail word.
    // Invalid spans return the requested beat count without touching SRAM.
    logic reading, rd_bad;
    logic [28:0] rd_left;
    word_t rd_next;
    bank_t rd_bank_q;
    logic [63:0] bank_data [BANKS];
    wire rd_start = !reset && !reading && rd.req_valid;
    wire rd_invalid = invalid(rd.req_addr, rd.req_bytes) ||
                      rd.req_addr[2:0] != 0 || rd.req_bytes[2:0] != 0;
    wire read_en = rd_start ? !rd_invalid :
        !reset && reading && rd.tready && rd_left != 0 && !rd_bad;
    wire word_t rword = rd_start ? rd.req_addr[AW-1:3] : rd_next;
    wire bank_t rbank = bank_t'(rword >> ROW_BITS);
    assign rd_ack.req_ready = !reset && !reading;
    assign rd_ack.tvalid = reading;
    assign rd_ack.tdata = rd_bad ? '0 : bank_data[rd_bank_q];
    assign rd_ack.tlast = reading && rd_left == 0;
    assign rd_ack.error = reading && rd_left == 0 && rd_bad;
    always_ff @(posedge clk) begin
        if (reset) begin
            reading <= 0;
            rd_bad <= 0;
            rd_left <= 0;
            rd_next <= 0;
            rd_bank_q <= 0;
        end else begin
            if (rd_start) begin
                reading <= 1;
                rd_bad <= rd_invalid;
                rd_left <= rd.req_bytes == 0 ? 0 : 29'((rd.req_bytes - 1) >> 3);
            end else if (reading && rd.tready) begin
                if (rd_left == 0) reading <= 0;
                else rd_left <= rd_left - 1'b1;
            end
            if (read_en) begin
                rd_bank_q <= rbank;
                rd_next <= rword + 1'b1;
            end
        end
    end

    // A misaligned packet carries the high bytes into the next physical
    // word. Only a tail with leftover bytes needs one extra SRAM access.
    logic writing, flush, responding, wr_bad;
    logic [31:0] wr_left;
    logic [2:0] offset;
    word_t wword;
    logic [63:0] carry_data;
    logic [7:0] carry_mask;
    wire bank_t wbank = bank_t'(wword >> ROW_BITS);
    wire conflict = read_en && rbank == wbank;
    wire wr_ready = !reset && writing && (wr_bad || !conflict);
    wire accept = wr_ready && wr.tvalid;
    wire [7:0] expected_keep = wr_left >= 8 ? '1 : 8'hff >> (8-wr_left);
    wire bad_beat = wr.tlast != (wr_left <= 8) || wr.tkeep != expected_keep;
    wire [127:0] shifted = {64'd0,wr.tdata} << {offset,3'b000};
    wire [15:0] mask = {8'd0,wr.tkeep} << offset;
    wire [63:0] wdata = carry_data | (flush ? '0 : shifted[63:0]);
    wire [7:0] enables = carry_mask | (flush ? '0 : mask[7:0]);
    wire write_en = !reset && ((flush && !conflict) || (accept && !wr_bad && !bad_beat));
    wire req_ready = !reset && !writing && !flush && !responding;
    assign wr_ack.req_ready = req_ready;
    assign wr_ack.tready = wr_ready;
    assign wr_ack.rsp_valid = responding;
    assign wr_ack.rsp_error = responding && wr_bad;
    always_ff @(posedge clk) begin
        if (reset) begin
            writing <= 0;
            responding <= 0;
            flush <= 0;
            wr_bad <= 0;
            wr_left <= 0;
            offset <= 0;
            wword <= 0;
            carry_data <= 0;
            carry_mask <= 0;
        end else if (req_ready && wr.req_valid) begin
            writing <= 1;
            wr_bad <= invalid(wr.req_addr, wr.req_bytes);
            wr_left <= wr.req_bytes;
            offset <= wr.req_addr[2:0];
            wword <= wr.req_addr[AW-1:3];
            carry_data <= 0;
            carry_mask <= 0;
        end else if (accept) begin
            wr_bad <= wr_bad || bad_beat;
            if (wr_left >= 8) wr_left <= wr_left - 8;
            wword <= wword + 1'b1;
            carry_data <= shifted[127:64];
            carry_mask <= mask[15:8];
            if (wr.tlast) begin
                writing <= 0;
                if (write_en && |mask[15:8]) flush <= 1;
                else responding <= 1;
            end
        end else if (flush && !conflict) begin
            flush <= 0;
            responding <= 1;
        end else if (responding && wr.rsp_ready) responding <= 0;
    end

    // Eight byte enables per bank, one copy of the data. Read priority
    // stalls both regular writes and carry flushes on a same-bank access.
    for (genvar b=0; b<BANKS; b++) begin : banks
        for (genvar lane=0; lane<8; lane++) begin : lanes
            sync_sram #(.DATA_WIDTH(8), .DEPTH(BANK_BYTES/8)) ram (
                .clk, .ren(read_en && rbank == bank_t'(b)), .raddr(rword[ROW_BITS-1:0]),
                .rdata(bank_data[b][8*lane+:8]),
                .wen(write_en && wbank == bank_t'(b) && enables[lane]),
                .waddr(wword[ROW_BITS-1:0]), .wdata(wdata[8*lane+:8])
            );
        end
    end
`ifndef SYNTHESIS
    initial assert (BANKS > 0 && BANK_BYTES >= 16 && (BANK_BYTES & (BANK_BYTES-1)) == 0);
    always @(posedge clk) if (!reset) begin
        assert (!(write_en && conflict));
        assert ($onehot0({writing, flush, responding}));
    end
`endif
endmodule
`endif
