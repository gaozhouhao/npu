// Optional bridge for a six-port fabric with a 64-bit P3. Request addresses
// and byte counts stay logical. The legacy iDMA aligners still own physical
// alignment and burst splitting. Native 256-bit P3 does not need this module.
module vae_legacy (
    input logic clk, reset, cmd_valid,
    input npu_command_pkg::descriptor_t cmd,
    output logic cmd_ready, busy, done, error,
    output npu_idma_pkg::rd_cmd_t rd,
    input npu_idma_pkg::rd_ret_t rd_ret,
    output npu_idma_pkg::wr_cmd_t wr,
    input npu_idma_pkg::wr_ret_t wr_ret
);
    vae_pkg::rd_ret_t wide_rd_ret;
    vae_pkg::wr_cmd_t wide_wr;
    npu_idma_pkg::wr_ret_t wide_wr_ret;
    vae_engine engine (
        .clk, .reset, .cmd_valid, .cmd, .cmd_ready, .busy, .done, .error,
        .rd, .rd_ret(wide_rd_ret), .wr(wide_wr), .wr_ret(wide_wr_ret)
    );

    // Forward the current word combinationally on a full or partial group.
    // Also check the 64-bit boundary: a short stream ending inside the last
    // group would otherwise be indistinguishable from a complete transfer.
    logic [1:0] rpart, wpart;
    logic [3:0] read_left; // remaining beats minus one, at most 128 bytes
    logic [191:0] partial;
    wire expected_last = read_left == 0;
    assign wide_rd_ret.req_ready = rd_ret.req_ready;
    assign wide_rd_ret.tvalid = rd_ret.tvalid && (rpart == 3 || rd_ret.tlast || expected_last);
    assign wide_rd_ret.tlast = rd_ret.tlast;
    assign wide_rd_ret.error = rd_ret.tlast && (rd_ret.error || !expected_last);
    always_comb begin
        case (rpart)
            0: wide_rd_ret.tdata = {192'b0,rd_ret.tdata};
            1: wide_rd_ret.tdata = {128'b0,rd_ret.tdata,partial[63:0]};
            2: wide_rd_ret.tdata = {64'b0,rd_ret.tdata,partial[127:0]};
            3: wide_rd_ret.tdata = {rd_ret.tdata,partial};
        endcase
    end

    // The engine holds the entire wide beat through all narrow handshakes.
    // Only the last valid word consumes it. tkeep is a contiguous low mask
    // and may end in 0x0f. Responses are independent of data acceptance.
    wire [31:0] keep = wide_wr.tkeep >> (8*wpart);
    wire end_group = !(|keep[31:8]);
    assign wr.req_valid = wide_wr.req_valid;
    assign wr.req_addr = wide_wr.req_addr;
    assign wr.req_bytes = wide_wr.req_bytes;
    assign wr.tvalid = wide_wr.tvalid;
    assign wr.tdata = wide_wr.tdata[64*wpart+:64];
    assign wr.tkeep = keep[7:0];
    assign wr.tlast = wide_wr.tlast && end_group;
    assign wr.rsp_ready = wide_wr.rsp_ready;
    assign wide_wr_ret.req_ready = wr_ret.req_ready;
    assign wide_wr_ret.tready = wr_ret.tready && end_group;
    assign wide_wr_ret.rsp_valid = wr_ret.rsp_valid;
    assign wide_wr_ret.rsp_error = wr_ret.rsp_error;

    always_ff @(posedge clk) begin
        if (reset) begin
            rpart <= 0;
            wpart <= 0;
            read_left <= 0;
        end else begin
            if (rd.req_valid && rd_ret.req_ready) begin
                rpart <= 0;
                read_left <= 4'((rd.req_bytes-1) >> 3);
            end else if (rd_ret.tvalid && rd.tready) begin
                if (rpart != 3) partial[64*rpart+:64] <= rd_ret.tdata;
                if (!expected_last) read_left <= read_left-1'b1;
                rpart <= rd_ret.tlast ? 0 : rpart+1'b1;
            end
            if (wr.tvalid && wr_ret.tready)
                wpart <= end_group ? 0 : wpart+1'b1;
        end
    end
endmodule
