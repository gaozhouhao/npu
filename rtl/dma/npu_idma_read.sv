// The operand/CBUF arbiter accepts a single aligned read at a time. One
// command spans a contiguous range of 64-bit words. Only iDMA splits it
// into physical bursts. Its transfer length is an unsigned 32-bit byte count.
// Return an elastic stream. The last word is not released to the owner until
// the independently handshaken completion token is also accounted for.
module npu_idma_read #(
    localparam int unsigned BUS_BITS = npu_idma_pkg::BUS_BITS,
    localparam int unsigned BUS_BYTES = BUS_BITS/8,
    parameter bit BYTE_COUNT = 0,
    parameter int unsigned ID_WIDTH = 1
) (
    input logic clk, reset,
    input logic req_valid,
    output logic req_ready,
    input logic [63:0] req_addr,
    input logic [31:0] req_len, // 8-B units minus one or exact bytes in BYTE_COUNT mode
    input logic [ID_WIDTH-1:0] req_id,
    output logic tvalid,
    input logic tready,
    output logic [BUS_BITS-1:0] tdata,
`ifdef NPU_BUS256
    output logic [BUS_BYTES-1:0] tkeep,
`endif
    output logic tlast,
    output logic [ID_WIDTH-1:0] stream_id,
    output logic [1:0] stream_resp,

    output logic [63:0] araddr,
    output logic [7:0] arlen,
    output logic [ID_WIDTH-1:0] arid,
    output logic arvalid, rready,
    input logic arready, rvalid, rlast,
    input logic [ID_WIDTH-1:0] rid,
    input logic [BUS_BITS-1:0] rdata,
    input logic [1:0] rresp
);
    logic active, full, got_rsp, failed;
    // iDMA aligns the output stream to byte zero. A request of req_len+1
    // 64-bit words can therefore have one partial beat, always at the end.
    localparam int unsigned WORDS_PER_BEAT = BUS_BITS / 64;
    logic [31:0] remaining;
    logic [BUS_BYTES-1:0] tail_keep;
    wire [BUS_BYTES-1:0] expected_keep = remaining == 0 ? tail_keep : '1;
    logic core_ready, rsp_valid, rsp_error;
    logic [BUS_BITS-1:0] axis_data;
    logic [BUS_BYTES-1:0] axis_keep;
    logic axis_valid, axis_ready, axis_last;
    wire [31:0] req_bytes = BYTE_COUNT ? req_len : (req_len + 32'd1) << 3;
    assign req_ready = !reset && !active && core_ready;
    assign tvalid = full && (!tlast || got_rsp);
    assign axis_ready = active && (!full || (tvalid && tready && !tlast));
    assign stream_resp = tlast && failed ? 2'b10 : 2'b00;

    always_ff @(posedge clk) begin
        if (reset) begin
            active <= 0;
            full <= 0;
            got_rsp <= 0;
            failed <= 0;
            tlast <= 0;
            tdata <= '0;
            remaining <= '0;
            tail_keep <= '1;
`ifdef NPU_BUS256
            tkeep <= '0;
`endif
            stream_id <= '0;
        end else begin
            if (req_valid && req_ready) begin
                active <= 1;
                got_rsp <= 0;
                failed <= 0;
                remaining <= (req_bytes - 1) / BUS_BYTES;
                tail_keep <= {BUS_BYTES{1'b1}} >> (-req_bytes & (BUS_BYTES-1));
                stream_id <= req_id;
            end
            if (rsp_valid) begin
                got_rsp <= 1;
                if (rsp_error) failed <= 1;
            end
            if (rvalid && rready && (rresp != 0 || rid != '0)) failed <= 1;
            if (tvalid && tready) begin
                full <= 0;
                if (tlast) active <= 0;
            end
            if (axis_valid && axis_ready) begin
                full <= 1;
                tdata <= axis_data;
`ifdef NPU_BUS256
                tkeep <= axis_keep;
`endif
                tlast <= remaining == 0;
                remaining <= remaining-1'b1;
                if (axis_keep != expected_keep || axis_last != (remaining == 0)) failed <= 1;
            end
        end
    end

    npu_idma_channel #(.WRITE(0), .ID_WIDTH(ID_WIDTH)) i_rx (
        .clk, .reset, .req_valid(!reset && req_valid && !active), .req_ready(core_ready),
        .req_addr, .req_bytes, .rsp_valid, .rsp_error,
        .in_data('0), .in_keep('0), .in_last(1'b0), .in_valid(1'b0), .in_ready(),
        .out_data(axis_data), .out_keep(axis_keep), .out_last(axis_last),
        .out_valid(axis_valid), .out_ready(axis_ready),
        .arid, .araddr, .arlen, .arvalid, .arready, .rid, .rdata, .rresp, .rlast, .rvalid, .rready,
        .awid(), .awaddr(), .awlen(), .awsize(), .awburst(), .awvalid(), .awready(1'b0),
        .wdata(), .wstrb(), .wlast(), .wvalid(), .wready(1'b0),
        .bid('0), .bresp('0), .bvalid(1'b0), .bready()
    );
`ifndef SYNTHESIS
    always @(posedge clk) if (!reset) begin
        if (req_valid && req_ready) begin
            if (!BYTE_COUNT) assert (req_addr[2:0] == 0);
            assert (req_len < 32'h1fff_ffff);
        end
        if (rsp_valid) assert (active && !got_rsp);
        if (axis_valid && axis_ready) assert (axis_keep == expected_keep && axis_last == (remaining == 0));
    end
`endif
endmodule
