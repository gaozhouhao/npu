// Byte offsets are word aligned. Backpressure preserves the registered bank
// selection as well as the synchronous SRAM output.
module conv_buf_bank #(
    parameter int BANKS = 16, BANK_BYTES = 4096, WIDTH = 64,
    localparam int AW = $clog2(BANKS*BANK_BYTES),
    localparam int B = $clog2(BANK_BYTES),
    localparam int L = $clog2(WIDTH/8)
) (
    input logic clk, reset, wen, ren,
    input logic [AW-1:0] waddr, raddr,
    input logic [WIDTH-1:0] wdata,
    output logic [WIDTH-1:0] rdata,
    output logic conflict
);
    logic [AW-B-1:0] bank_q;
    logic [WIDTH-1:0] data [BANKS];
    assign conflict = wen && ren && waddr[AW-1:B] == raddr[AW-1:B];
    always_ff @(posedge clk)
        if (reset) bank_q <= '0;
        else if (ren && !conflict) bank_q <= raddr[AW-1:B];
    assign rdata = data[bank_q];
`ifndef SYNTHESIS
    always @(posedge clk) if (!reset) begin
        if (wen) assert (waddr[L-1:0] == '0);
        if (ren) assert (raddr[L-1:0] == '0);
    end
`else
    wire _unused_byte_offset = &{1'b0, waddr[L-1:0], raddr[L-1:0]};
`endif
    for (genvar i=0; i<BANKS; i++) begin : banks
        sync_sram #(.DATA_WIDTH(WIDTH), .DEPTH(BANK_BYTES/(WIDTH/8))) ram (
            .clk, .wen(wen && waddr[AW-1:B] == i), .waddr(waddr[B-1:L]), .wdata,
            .ren(ren && !conflict && raddr[AW-1:B] == i),
            .raddr(raddr[B-1:L]), .rdata(data[i]));
    end
endmodule
