`ifdef NPU_FLEXCROSS
// One synchronous SRAM reader and one independent fill stream per P4.
// Addresses are aligned byte offsets. A zero wrap limit selects linear
// addressing. A nonzero limit describes a ring starting at byte zero.
module flexcross_l1m #(
    parameter int BANKS = 16, BANK_BYTES = 4096, ID_WIDTH = 1,
    localparam int AW = $clog2(BANKS*BANK_BYTES),
    localparam int BW = $clog2(BANK_BYTES)
) (
    input logic clk, reset,
    input logic wr_start, wr_valid,
    input logic [AW-1:0] wr_first, wr_wrap,
    input logic [63:0] wr_data,
    output logic wr_ready, conflict,

    input logic rd_valid,
    output logic rd_ready,
    input logic [AW-1:0] rd_head, rd_offset, rd_wrap,
    input logic [AW-4:0] rd_len, // beats minus one
    input logic [ID_WIDTH-1:0] rd_id,
    output logic tx_valid, tx_last,
    output logic [ID_WIDTH-1:0] tx_id,
    output logic [63:0] tx_data,
    input logic tx_ready
);
    typedef logic [AW-1:0] addr_t;
    // Keep the carry until after the comparison. A ring can span e.g. 7 banks.
    function automatic addr_t locate(input addr_t origin, delta, wrap_at);
        logic [AW:0] sum;
        sum = {1'b0,origin} + {1'b0,delta};
        if (wrap_at != 0 && sum >= {1'b0,wrap_at}) sum = sum - {1'b0,wrap_at};
        return addr_t'(sum);
    endfunction

    addr_t waddr, raddr, rd_ptr, wrap_q;
    logic [AW-4:0] left;
    assign rd_ready = !tx_valid;
    assign tx_last = left == 0;
    wire accept = rd_valid && rd_ready;
    wire advance = tx_valid && tx_ready && !tx_last;
    wire read_en = accept || advance;
    assign raddr = accept ? locate(rd_head, rd_offset, rd_wrap)
                          : locate(rd_ptr, addr_t'(8), wrap_q);

    // Resolve conflicts before the single-port banks see the enables.
    // A blocked fill stays at the P0 -> P4 queue head, including its last bit.
    assign wr_ready = !(read_en && raddr[AW-1:BW] == waddr[AW-1:BW]);
    assign conflict = wr_valid && !wr_ready;
    wire write_en = wr_valid && wr_ready;
    logic bank_conflict;
    conv_buf_bank #(.BANKS(BANKS), .BANK_BYTES(BANK_BYTES)) storage (
        .clk, .reset, .wen(write_en), .waddr, .wdata(wr_data),
        .ren(read_en), .raddr, .rdata(tx_data), .conflict(bank_conflict)
    );

    always_ff @(posedge clk) begin
        if (reset) begin
            waddr <= 0;
            rd_ptr <= 0;
            wrap_q <= 0;
            tx_valid <= 0;
            tx_id <= 0;
            left <= 0;
        end else begin
            // The fill descriptor holds wr_wrap until the packet drains.
            if (wr_start) waddr <= wr_first;
            else if (write_en) waddr <= locate(waddr, addr_t'(8), wr_wrap);

            // SRAM holds the current word until the crossbar accepts it.
            if (read_en) begin
                rd_ptr <= raddr;
                tx_valid <= 1;
                if (accept) begin
                    wrap_q <= rd_wrap;
                    tx_id <= rd_id;
                    left <= rd_len;
                end else left <= left - 1'b1;
            end else if (tx_ready) tx_valid <= 0;
        end
    end

`ifndef SYNTHESIS
    always @(posedge clk) if (!reset) begin
        assert (!bank_conflict && !(wr_start && wr_valid));
        if (write_en && wr_wrap != 0) assert (waddr < wr_wrap);
        if (accept) begin
            if (rd_wrap != 0) begin
                assert (rd_head < rd_wrap && rd_offset < rd_wrap);
            end else begin
                assert (64'(rd_head) + 64'(rd_offset) + (64'(rd_len)+1)*8 <= 64'(BANKS)*BANK_BYTES);
            end
        end
    end
`else
    wire _unused_conflict = bank_conflict;
`endif
endmodule
`endif
