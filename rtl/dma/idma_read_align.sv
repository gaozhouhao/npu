// Map a 4-byte-aligned HWC/ADD range onto the aligned read port shared
// with CBUF. There is one request in flight. For an upper-half start, save
// the first half and then form one packed output per accepted input beat.
// The read backend reports the whole transaction's status on its last word.
module idma_read_align (
    input  logic clk, reset,
    input  npu_idma_pkg::rd_cmd_t rd,
    output npu_idma_pkg::rd_ret_t ack,
    output logic req_valid,
    input  logic req_ready,
    output logic [63:0] req_addr,
    output logic [31:0] req_len, // aligned words minus one
    input  logic tvalid,
    output logic tready,
    input  logic [63:0] tdata,
    input  logic tlast,
    input  logic [1:0] resp
);
    typedef enum logic [2:0] {IDLE, DIRECT, FIRST, JOIN_WORDS, FLUSH} state_t;
    state_t state_q;
    logic [31:0] upper_q;
    logic half_q, error_q;

    assign req_addr = {rd.req_addr[63:3], 3'b000};
    assign req_len = ((rd.req_bytes - 1) >> 3) + 32'(rd.req_addr[2] && !rd.req_bytes[2]);
    assign req_valid = state_q == IDLE && rd.req_valid;
    assign ack.req_ready = state_q == IDLE && req_ready;

    assign tready = state_q == FIRST ||
        ((state_q == DIRECT || state_q == JOIN_WORDS) && rd.tready);
    wire out_valid = state_q == FLUSH ||
        ((state_q == DIRECT || state_q == JOIN_WORDS) && tvalid);
    assign ack.tdata = state_q == FLUSH ? {32'b0, upper_q} :
                       state_q == JOIN_WORDS ? {tdata[31:0], upper_q} :
                       half_q && tlast ? {32'b0, tdata[31:0]} : tdata;
    wire out_last = state_q == FLUSH ||
        (tlast && (state_q == DIRECT || (state_q == JOIN_WORDS && !half_q)));
    assign ack.tvalid = out_valid;
    assign ack.tlast = out_last;
    assign ack.error = out_valid && out_last && (state_q == FLUSH ? error_q : |resp);

    always_ff @(posedge clk) begin
        if (reset) begin
            state_q <= IDLE;
            upper_q <= '0;
            half_q <= 0;
            error_q <= 0;
        end else case (state_q)
            IDLE: if (req_valid && req_ready) begin
                half_q <= rd.req_bytes[2];
                state_q <= rd.req_addr[2] ? FIRST : DIRECT;
            end
            DIRECT: if (tvalid && tready && tlast) state_q <= IDLE;
            FIRST, JOIN_WORDS: if (tvalid && tready) begin
                upper_q <= tdata[63:32];
                error_q <= |resp;
                if (tlast) state_q <= half_q ? FLUSH : IDLE;
                else state_q <= JOIN_WORDS;
            end
            FLUSH: if (rd.tready) state_q <= IDLE;
            default: state_q <= IDLE;
        endcase
    end
`ifndef SYNTHESIS
    always @(posedge clk) if (!reset && req_valid && req_ready)
        assert (rd.req_bytes != 0 && rd.req_bytes[1:0] == 0 && rd.req_addr[1:0] == 0);
`endif
endmodule
