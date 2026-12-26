// Quantized residual ADD. The stream adapters handle physical AXI alignment
// and burst splitting. A, B and C use matching logical ranges of up to 128 B.
module idma_add_engine #(
    parameter int unsigned ADDR_WIDTH = 64
) (
    input logic clk, reset,
    input logic cmd_valid,
    output logic cmd_ready,
    input logic [ADDR_WIDTH-1:0] cmd_a_base, cmd_b_base, cmd_c_base, cmd_param_base,
    input logic [31:0] cmd_elements,
    input logic cmd_relu,
    output logic busy, done, error,

    output logic rd_req_valid,
    input logic rd_req_ready,
    output logic [ADDR_WIDTH-1:0] rd_req_addr,
    output logic [31:0] rd_req_bytes,
    input logic rd_tvalid,
    output logic rd_tready,
    input logic [63:0] rd_tdata,
    input logic rd_tlast, rd_error,

    output logic wr_req_valid,
    input logic wr_req_ready,
    output logic [ADDR_WIDTH-1:0] wr_req_addr,
    output logic [31:0] wr_req_bytes,
    output logic wr_tvalid,
    input logic wr_tready,
    output logic [63:0] wr_tdata,
    output logic [7:0] wr_tkeep,
    output logic wr_tlast,
    input logic wr_rsp_valid,
    output logic wr_rsp_ready,
    input logic wr_rsp_error
);
    typedef enum logic [3:0] {
        IDLE, PARAM_REQ, PARAM_DATA, A_REQ, A_DATA, B_REQ, B_DATA, DRAIN, DONE
    } state_t;
    typedef enum logic [1:0] {W_IDLE, W_REQ, W_DATA, W_RESP} write_state_t;
    state_t state_q;
    write_state_t write_q;
    logic [ADDR_WIDTH-1:0] a_q, b_q, c_q, param_q;
    logic [31:0] remaining_q;
    logic [3:0] rd_idx_q, wr_idx_q, pair_idx_q;
    logic relu_q, pair_valid_q, rsp_seen_q;
    logic signed [7:0] za_q, zb_q, zc_q;
    logic [31:0] mult_a_q, mult_b_q;
    logic [5:0] shift_q;
    logic [63:0] a_buf [0:15], c_buf [0:15];
    logic [63:0] a_data_q, b_data_q, result;

    // Subtract zero points in nine bits. Round the sum once, with ties
    // away from zero, before adding the output zero point and clipping.
    function automatic logic [7:0] add_lane(input logic signed [7:0] a, b);
        logic signed [8:0] da, db;
        logic signed [63:0] total, quantized;
        logic [63:0] magnitude;
        da = 9'(a) - 9'(za_q);
        db = 9'(b) - 9'(zb_q);
        total = da * $signed({1'b0, mult_a_q}) + db * $signed({1'b0, mult_b_q});
        magnitude = total < 0 ? $unsigned(-total) : $unsigned(total);
        if (shift_q != 0)
            magnitude = (magnitude + (64'd1 << (shift_q - 1'b1))) >> shift_q;
        quantized = (total < 0 ? -$signed(magnitude) : $signed(magnitude)) + 64'(zc_q);
        if (relu_q && quantized < 64'(zc_q))
            quantized = 64'(zc_q);
        if (quantized > 127) return 8'h7f;
        if (quantized < -128) return 8'h80;
        return quantized[7:0];
    endfunction

    for (genvar lane=0; lane<8; lane++) begin : gen_lane
        assign result[lane*8+:8] = add_lane(a_data_q[lane*8+:8], b_data_q[lane*8+:8]);
    end

    wire [31:0] chunk = remaining_q > 128 ? 32'd128 : remaining_q;
    wire rd_fire = rd_tvalid && rd_tready;
    wire rd_last = rd_idx_q == (state_q == PARAM_DATA ? 4'd2 : 4'((chunk-1) >> 3));
    wire rsp_fire = wr_rsp_valid && wr_rsp_ready;
    // Only the final stream beat carries the transaction status.
    wire bad_param = state_q == PARAM_DATA &&
        ((rd_idx_q == 1 && rd_tdata[63]) ||
         (rd_idx_q == 2 && (rd_tdata[31] || rd_tdata[63:32] > 62)));
    wire read_fault = rd_fire && (rd_tlast != rd_last || (rd_tlast && rd_error) || bad_param);
    wire write_fault = rsp_fire && wr_rsp_error;
    assign cmd_ready = state_q == IDLE;
    assign done = state_q == DONE;
    assign busy = !cmd_ready && !done;

    // A can fill while C drains. B produces new C data, so its request
    // waits until the previous chunk releases the output buffer.
    assign rd_req_valid = state_q == PARAM_REQ || state_q == A_REQ ||
                          (state_q == B_REQ && !error && write_q == W_IDLE);
    assign rd_req_addr = state_q == PARAM_REQ ? param_q : state_q == A_REQ ? a_q : b_q;
    assign rd_req_bytes = state_q == PARAM_REQ ? 32'd24 : chunk;
    assign rd_tready = state_q == PARAM_DATA || state_q == A_DATA || state_q == B_DATA;
    assign wr_req_valid = write_q == W_REQ;
    assign wr_tvalid = write_q == W_DATA;
    assign wr_tdata = c_buf[wr_idx_q];
    assign wr_tlast = wr_idx_q == 4'((wr_req_bytes-1) >> 3);
    assign wr_tkeep = wr_tlast && wr_req_bytes[2] ? 8'h0f : 8'hff;
    assign wr_rsp_ready = (write_q == W_DATA || write_q == W_RESP) && !rsp_seen_q;

    // Capture each matched pair for one cycle. The last result is stored
    // during W_REQ, before the first possible data handshake.
    always_ff @(posedge clk) begin
        pair_valid_q <= !reset && rd_fire && state_q == B_DATA;
        if (rd_fire && state_q == A_DATA)
            a_buf[rd_idx_q] <= rd_tdata;
        if (rd_fire && state_q == B_DATA) begin
            a_data_q <= a_buf[rd_idx_q];
            b_data_q <= rd_tdata;
            pair_idx_q <= rd_idx_q;
        end
        if (pair_valid_q)
            c_buf[pair_idx_q] <= result;
    end

    always_ff @(posedge clk) begin
        if (reset) begin
            write_q <= W_IDLE;
            wr_req_addr <= '0;
            wr_req_bytes <= '0;
            wr_idx_q <= '0;
            rsp_seen_q <= 0;
        end else begin
            if (rsp_fire) rsp_seen_q <= 1;
            case (write_q)
                W_IDLE: if (state_q == B_DATA && rd_fire && rd_last && !error && !read_fault) begin
                    wr_req_addr <= c_q;
                    wr_req_bytes <= chunk;
                    wr_idx_q <= 0;
                    rsp_seen_q <= 0;
                    write_q <= W_REQ;
                end
                W_REQ: if (wr_req_ready) write_q <= W_DATA;
                W_DATA: if (wr_tready) begin
                    if (wr_tlast)
                        write_q <= (rsp_seen_q || rsp_fire) ? W_IDLE : W_RESP;
                    else
                        wr_idx_q <= wr_idx_q + 1'b1;
                end
                W_RESP: if (rsp_fire) write_q <= W_IDLE;
            endcase
        end
    end

    always_ff @(posedge clk) begin
        if (reset) begin
            state_q <= IDLE;
            rd_idx_q <= '0;
            remaining_q <= '0;
            error <= 0;
        end else begin
            if (rd_fire)
                rd_idx_q <= rd_tlast ? '0 : rd_idx_q + 1'b1;
            if (read_fault || write_fault) error <= 1;
            // An A request can overlap a failing write response. Keep the
            // request stable and drain both streams before returning DONE.
            if (rd_fire && (error || read_fault || write_fault)) begin
                if (rd_tlast) state_q <= DRAIN;
            end else case (state_q)
                IDLE: if (cmd_valid) begin
                    a_q <= cmd_a_base;
                    b_q <= cmd_b_base;
                    c_q <= cmd_c_base;
                    param_q <= cmd_param_base;
                    remaining_q <= cmd_elements;
                    relu_q <= cmd_relu;
                    error <= 0;
                    if (cmd_elements == 0 || cmd_elements[1:0] != 0 ||
                        cmd_a_base[1:0] != 0 || cmd_b_base[1:0] != 0 ||
                        cmd_c_base[1:0] != 0 || cmd_param_base[1:0] != 0 ||
                        ~cmd_param_base < ADDR_WIDTH'(23) ||
                        ~cmd_a_base < ADDR_WIDTH'(cmd_elements - 1) ||
                        ~cmd_b_base < ADDR_WIDTH'(cmd_elements - 1) ||
                        ~cmd_c_base < ADDR_WIDTH'(cmd_elements - 1)) begin
                        error <= 1;
                        state_q <= DONE;
                    end else state_q <= PARAM_REQ;
                end
                PARAM_REQ: if (rd_req_ready) state_q <= PARAM_DATA;
                PARAM_DATA: if (rd_fire) begin
                    // Six little-endian 32-bit ABI words, two per beat.
                    case (rd_idx_q)
                        0: begin
                            za_q <= rd_tdata[7:0];
                            zb_q <= rd_tdata[39:32];
                        end
                        1: begin
                            zc_q <= rd_tdata[7:0];
                            mult_a_q <= rd_tdata[63:32];
                        end
                        default: begin
                            mult_b_q <= rd_tdata[31:0];
                            shift_q <= rd_tdata[37:32];
                            state_q <= A_REQ;
                        end
                    endcase
                end
                A_REQ: if (rd_req_ready) state_q <= A_DATA;
                A_DATA: if (rd_fire && rd_last) state_q <= B_REQ;
                B_REQ: begin
                    if (error || write_fault) state_q <= DRAIN;
                    else if (rd_req_valid && rd_req_ready) state_q <= B_DATA;
                end
                B_DATA: if (rd_fire && rd_last) begin
                    a_q <= a_q + ADDR_WIDTH'(chunk);
                    b_q <= b_q + ADDR_WIDTH'(chunk);
                    c_q <= c_q + ADDR_WIDTH'(chunk);
                    remaining_q <= remaining_q - chunk;
                    state_q <= remaining_q == chunk ? DRAIN : A_REQ;
                end
                DRAIN: if (write_q == W_IDLE) state_q <= DONE;
                DONE: state_q <= IDLE;
                default: state_q <= IDLE;
            endcase
        end
    end
endmodule
