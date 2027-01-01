`ifdef NPU_FLEXCROSS
// Single-owner tensor read midend. One segment at a time, no tensor-sized
// storage. The downstream aligner removes the leading/trailing half words
// independently for each segment. A client sees only the final task tail.
module flexcross_tensor_reader (
    input  logic clk, reset,
    input  npu_idma_pkg::rd_cmd_t job,
    input  npu_idma_pkg::tensor_shape_t shape,
    input  logic [1:0] job_dest,
    output npu_idma_pkg::rd_ret_t result,
    output npu_idma_pkg::rd_cmd_t segment,
    input  npu_idma_pkg::rd_ret_t response,
    output logic [1:0] dest,
    output logic busy
);
    typedef enum logic [1:0] {IDLE, ISSUE, RECEIVE, FAULT} state_t;
    state_t state_q;
    logic [1:0] dest_q;
    logic [31:0] bytes_q, rows_q, rows_left, planes_left;
    logic [63:0] stride_q, plane_stride_q, plane_base_q, addr_q;
    logic carry_q;

    assign busy = state_q != IDLE;
    assign dest = busy ? dest_q : job_dest;
    wire first = state_q == IDLE;
    wire final_segment = rows_left == 1 && planes_left == 1;
    wire [63:0] addr = first ? job.req_addr : addr_q;
    wire [31:0] bytes = first ? job.req_bytes : bytes_q;
    // The aligned iDMA byte count must fit 32 bits, even for a start at +4.
    // Check each address before issuing it, including carry across rows.
    wire [64:0] end_addr = {1'b0,addr} + 65'(bytes);
    wire [32:0] aligned_span = 33'(bytes) + (addr[2] ? 33'd4 : 33'd0);
    wire invalid = (first ? (job_dest == 0 || shape.rows == 0 || shape.planes == 0 ||
                             (shape.rows > 1 && |shape.stride[1:0]) ||
                             (shape.planes > 1 && |shape.plane_stride[1:0])) : carry_q) ||
                   bytes == 0 || |addr[1:0] || |bytes[1:0] ||
                   aligned_span > 33'h0_ffff_fff8 || end_addr > (65'd1 << 64);

    // Bypass the idle slot so a one-dimensional read costs no extra cycle.
    // Only the consumer's ready is live after acceptance of the descriptor.
    assign segment.req_valid = !reset && !invalid &&
                               (first ? job.req_valid : state_q == ISSUE);
    assign segment.req_addr = addr;
    assign segment.req_bytes = bytes;
    assign segment.tready = state_q == RECEIVE && job.tready;
    assign result.req_ready = !reset && first && (invalid || response.req_ready);
    assign result.tvalid = state_q == FAULT || (state_q == RECEIVE && response.tvalid);
    assign result.tdata = state_q == FAULT ? '0 : response.tdata;
    assign result.tlast = state_q == FAULT ||
                          (state_q == RECEIVE && response.tlast && (final_segment || response.error));
    assign result.error = state_q == FAULT ||
                          (state_q == RECEIVE && response.tlast && response.error);

    always_ff @(posedge clk) begin
        if (reset) begin
            state_q <= IDLE;
            dest_q <= '0;
            carry_q <= 0;
            addr_q <= 0;
            plane_base_q <= 0;
            bytes_q <= 0;
            stride_q <= 0;
            plane_stride_q <= 0;
            rows_q <= 0;
            rows_left <= 0;
            planes_left <= 0;
        end else case (state_q)
            IDLE: if (job.req_valid && result.req_ready) begin
                state_q <= invalid ? FAULT : RECEIVE;
                dest_q <= job_dest;
                carry_q <= 0;
                addr_q <= job.req_addr;
                plane_base_q <= job.req_addr;
                bytes_q <= job.req_bytes;
                stride_q <= shape.stride;
                plane_stride_q <= shape.plane_stride;
                rows_q <= shape.rows;
                rows_left <= shape.rows;
                planes_left <= shape.planes;
            end
            ISSUE: begin
                if (invalid) state_q <= FAULT;
                else if (response.req_ready) state_q <= RECEIVE;
            end
            RECEIVE: if (response.tvalid && segment.tready && response.tlast) begin
                if (response.error || final_segment) begin
                    state_q <= IDLE;
                end else if (rows_left > 1) begin
                    {carry_q,addr_q} <= 65'(addr_q) + 65'(stride_q);
                    rows_left <= rows_left - 1;
                    state_q <= ISSUE;
                end else begin
                    {carry_q,addr_q} <= 65'(plane_base_q) + 65'(plane_stride_q);
                    plane_base_q <= plane_base_q + plane_stride_q;
                    rows_left <= rows_q;
                    planes_left <= planes_left - 1;
                    state_q <= ISSUE;
                end
            end
            FAULT: if (job.tready) state_q <= IDLE;
            default: state_q <= IDLE;
        endcase
    end
endmodule
`endif
