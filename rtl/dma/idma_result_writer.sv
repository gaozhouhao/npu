// Write the valid rectangle of a result tile. Issue one byte-addressed
// request per row and stream its packed bytes in request order. The backend
// handles AXI alignment, page splitting and strobes.
module idma_result_writer #(
    parameter int unsigned ADDR_WIDTH = 64,
    parameter int unsigned ROWS = 4,
    parameter int unsigned COLS = 4,
    parameter int unsigned ACC_WIDTH = 32,
    parameter int unsigned ID_WIDTH = 1,
    parameter int unsigned C_ADDR_WIDTH = 8
) (
    input  logic clk,
    input  logic reset,
    input  logic tile_valid,
    output logic tile_accept,
    input  logic [ADDR_WIDTH-1:0] tile_addr,
    input  logic [31:0] tile_stride_bytes,
    input  logic [31:0] tile_valid_rows,
    input  logic [31:0] tile_valid_cols,
    input  logic int8_mode,
    output logic c_ren,
    output logic [C_ADDR_WIDTH-1:0] c_raddr,
    input  logic [COLS*ACC_WIDTH-1:0] c_rdata,
    output logic busy,
    output logic done,
    output logic error,

    output logic [ID_WIDTH-1:0] m_axi_awid,
    output logic [ADDR_WIDTH-1:0] m_axi_awaddr,
    output logic [7:0] m_axi_awlen,
    output logic [2:0] m_axi_awsize,
    output logic [1:0] m_axi_awburst,
    output logic m_axi_awvalid,
    input  logic m_axi_awready,
    output logic [63:0] m_axi_wdata,
    output logic [7:0] m_axi_wstrb,
    output logic m_axi_wlast,
    output logic m_axi_wvalid,
    input  logic m_axi_wready,
    input  logic [ID_WIDTH-1:0] m_axi_bid,
    input  logic [1:0] m_axi_bresp,
    input  logic m_axi_bvalid,
    output logic m_axi_bready
);
    localparam int unsigned ROW_BITS = COLS*ACC_WIDTH;
    localparam int unsigned BYTE_COUNT_WIDTH = $clog2(ROW_BITS/8 + 1);
    localparam int unsigned ROW_COUNT_WIDTH = $clog2(ROWS + 1);
    typedef logic [ROW_COUNT_WIDTH-1:0] row_count_t;
    typedef logic [BYTE_COUNT_WIDTH-1:0] byte_count_t;
    typedef enum logic [1:0] {IDLE, ACTIVE, DONE} state_t;

    state_t state_q;
    row_count_t rows_q, issued_q, sent_q, responses_q;
    row_count_t sent_next, responses_next;
    logic [ADDR_WIDTH-1:0] addr_q;
    logic [31:0] stride_q;
    byte_count_t row_bytes_q, remaining_q;
    logic row_valid_q, read_pending_q;
    logic [ROW_BITS-1:0] row_q, row_data;
    logic req_valid, req_ready, tvalid, tready, tlast;
    logic [63:0] tdata;
    logic [7:0] tkeep;
    logic rsp_valid, rsp_ready, rsp_error;
    logic row_fire, rsp_fire;

    assign tile_accept = (state_q == IDLE) && tile_valid;
    assign busy = (state_q == ACTIVE);
    assign done = (state_q == DONE);

    // Requests run ahead of the stream as far as the backend allows.
    assign req_valid = busy && issued_q < rows_q;
    assign tvalid = row_valid_q && sent_q < issued_q;
    assign tlast = 32'(remaining_q) <= 8;
    assign tkeep = tlast ? (8'hff >> (32'd8 - 32'(remaining_q))) : 8'hff;
    assign row_fire = tvalid && tready && tlast;
    assign sent_next = sent_q + row_count_t'(row_fire);

    // The synchronous read result can transfer immediately. Hold it locally
    // on a stall, and read the next row on the last accepted beat of this one.
    assign c_ren = busy && (!row_valid_q || row_fire) && sent_next < rows_q;
    assign c_raddr = C_ADDR_WIDTH'(sent_next);
    assign row_data = read_pending_q ? c_rdata : row_q;
    assign tdata = 64'(row_data);

    // A response may precede its row's last stream beat. Drain both paths
    // even on error before releasing the result bank to the producer.
    assign rsp_ready = busy && responses_q < rows_q;
    assign rsp_fire = rsp_valid && rsp_ready;
    assign responses_next = responses_q + row_count_t'(rsp_fire);

    always_ff @(posedge clk) begin
        if (reset) begin
            state_q <= IDLE;
            rows_q <= '0;
            issued_q <= '0;
            sent_q <= '0;
            responses_q <= '0;
            addr_q <= '0;
            stride_q <= '0;
            row_bytes_q <= '0;
            remaining_q <= '0;
            row_valid_q <= 1'b0;
            read_pending_q <= 1'b0;
            row_q <= '0;
            error <= 1'b0;
        end else begin
            case (state_q)
                IDLE: if (tile_accept) begin
                    if (tile_valid_rows == 0 || tile_valid_rows > ROWS ||
                        tile_valid_cols == 0 || tile_valid_cols > COLS) begin
                        error <= 1'b1;
                        state_q <= DONE;
                    end else begin
                        rows_q <= row_count_t'(tile_valid_rows);
                        issued_q <= '0;
                        sent_q <= '0;
                        responses_q <= '0;
                        addr_q <= tile_addr;
                        stride_q <= tile_stride_bytes;
                        row_bytes_q <= byte_count_t'(tile_valid_cols *
                            (int8_mode ? 32'd1 : ACC_WIDTH/8));
                        state_q <= ACTIVE;
                    end
                end
                ACTIVE: begin
                    if (req_valid && req_ready) begin
                        issued_q <= issued_q + 1'b1;
                        addr_q <= addr_q + ADDR_WIDTH'(stride_q);
                    end
                    read_pending_q <= c_ren;
                    if (c_ren) begin
                        row_valid_q <= 1'b1;
                        remaining_q <= row_bytes_q;
                    end else if (row_fire) begin
                        row_valid_q <= 1'b0;
                    end else if (tvalid && tready) begin
                        remaining_q <= remaining_q - byte_count_t'(8);
                    end
                    if (tvalid && tready && !tlast)
                        row_q <= row_data >> 64;
                    else if (read_pending_q)
                        row_q <= c_rdata;

                    sent_q <= sent_next;
                    responses_q <= responses_next;
                    if (rsp_fire && rsp_error)
                        error <= 1'b1;
                    if (sent_next == rows_q && responses_next == rows_q)
                        state_q <= DONE;
                end
                DONE: begin
                    error <= 1'b0;
                    state_q <= IDLE;
                end
                default: state_q <= IDLE;
            endcase
        end
    end

    npu_idma_write #(
        .ADDR_WIDTH(ADDR_WIDTH), .ID_WIDTH(ID_WIDTH)
    ) u_backend (
        .clk, .reset,
        .req_valid, .req_ready, .req_addr(addr_q), .req_bytes(32'(row_bytes_q)),
        .tdata, .tkeep, .tvalid, .tready, .tlast,
        .rsp_valid, .rsp_ready, .rsp_error,
        .m_axi_awid, .m_axi_awaddr, .m_axi_awlen, .m_axi_awsize,
        .m_axi_awburst, .m_axi_awvalid, .m_axi_awready,
        .m_axi_wdata, .m_axi_wstrb, .m_axi_wlast, .m_axi_wvalid, .m_axi_wready,
        .m_axi_bid, .m_axi_bresp, .m_axi_bvalid, .m_axi_bready
    );
endmodule
