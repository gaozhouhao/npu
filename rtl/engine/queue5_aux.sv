// Queue 5 P2 pooling and P1 GEMV. The dispatcher holds the selected
// command and mode through completion. GEMV mode 1 fills the two matrix
// SRAMs directly from 256-bit beats. The other consumers take 8 bytes per
// cycle. A command boundary never shares a packet with the next command.
module queue5_aux (
    input logic clk, reset, start, gemv, dot_wide_mode,
    input npu_command_pkg::descriptor_t cmd,
    output logic done, error,
    output npu_idma_pkg::rd_cmd_t rd,
    input npu_idma_pkg::wide_read_t resp,
    output npu_idma_pkg::wide_write_t wr,
    input npu_idma_pkg::wr_ret_t ack,
    output queue5_operand_pkg::request_t gemv_req,
    input logic [127:0] gemv_a_data, gemv_b_data
);
    import npu_idma_pkg::*;
    wire wide = gemv && dot_wide_mode;
    wire done8, done16, done_pool, error8, error16, error_pool;
    wire dot_wide;
    rd_cmd_t rd8, rd16, window, pool_rd;
    rd_ret_t window_data, narrow;
    wr_cmd_t wr8, wr16, pool_wr;
    wr_ret_t narrow_ack;
    tensor_shape_t shape;
    assign done = !gemv ? done_pool : wide ? done16 : done8;
    assign error = !gemv ? error_pool : wide ? error16 : error8;

    queue5_gemv dot16 (
        .clk, .reset, .cmd_valid(start && wide), .cmd_ready(), .busy(),
        .done(done16), .error(error16), .cmd, .rd(rd16), .rd_ack(narrow),
        .wr(wr16), .wr_ack(narrow_ack), .p1_beat({resp.tkeep,resp.tdata}),
        .dot_wide, .gemv_req, .gemv_a_data, .gemv_b_data
    );
    flexcross_gemv dot8 (
        .clk, .reset, .cmd_valid(start && gemv && !wide), .cmd_ready(), .busy(),
        .done(done8), .error(error8), .cmd, .rd(rd8), .rd_ack(narrow),
        .wr(wr8), .wr_ack(narrow_ack)
    );
    idma_pool_engine pool (
        .clk, .reset, .cmd_valid(start && !gemv), .cmd_ready(),
        .cmd_global_avg(cmd.opcode==npu_command_pkg::OP_GLOBAL_AVGPOOL),
        .cmd_input_base(cmd.a_base), .cmd_output_base(cmd.c_base),
        .cmd_input_h(cmd.m), .cmd_input_w(cmd.n), .cmd_channels(cmd.k),
        .cmd_pool_config(cmd.pool_config), .cmd_pool_padding(cmd.a_stride),
        .busy(), .done(done_pool), .error(error_pool),
        .rd_req_valid(window.req_valid), .rd_req_ready(window_data.req_ready),
        .rd_req_addr(window.req_addr), .rd_req_bytes(window.req_bytes),
        .rd_shape(shape), .reuse_bytes(), .output_last(),
        .rd_tvalid(window_data.tvalid), .rd_tready(window.tready),
        .rd_tdata(window_data.tdata), .rd_tlast(window_data.tlast),
        .rd_error(window_data.error),
        .wr_req_valid(pool_wr.req_valid), .wr_req_ready(narrow_ack.req_ready),
        .wr_req_addr(pool_wr.req_addr), .wr_req_bytes(pool_wr.req_bytes),
        .wr_tvalid(pool_wr.tvalid), .wr_tready(narrow_ack.tready),
        .wr_tdata(pool_wr.tdata), .wr_tkeep(pool_wr.tkeep),
        .wr_tlast(pool_wr.tlast), .wr_rsp_valid(narrow_ack.rsp_valid),
        .wr_rsp_ready(pool_wr.rsp_ready), .wr_rsp_error(narrow_ack.rsp_error)
    );
    flexcross_tensor_reader tensor (
        .clk, .reset, .job(window), .shape, .job_dest(npu_command_pkg::P_POOL),
        .result(window_data), .segment(pool_rd), .response(narrow),
        .dest(), .busy()
    );

    // Hold the physical beat at the head of the switch until its final
    // valid slice is consumed, including 4-byte tails in pool and FC params.
    wire rd_cmd_t selected_rd = !gemv ? pool_rd : wide ? rd16 : rd8;
    logic [1:0] read_index;
    wire [3:0] present = {resp.tkeep[24],resp.tkeep[16],resp.tkeep[8],resp.tkeep[0]};
    wire final_slice = dot_wide || 3'(read_index)+3'd1 >= 3'($countones(present));
    assign rd.req_valid = selected_rd.req_valid;
    assign rd.req_addr = selected_rd.req_addr;
    assign rd.req_bytes = selected_rd.req_bytes;
    assign rd.tready = selected_rd.tready && final_slice;
    assign narrow = '{req_ready:resp.req_ready, tvalid:resp.tvalid,
        tdata:resp.tdata[64*read_index+:64], tlast:final_slice && resp.tlast,
        error:resp.error};
    always_ff @(posedge clk)
        if (reset) read_index <= 0;
        else if (selected_rd.tready && resp.tvalid)
            read_index <= final_slice ? 0 : read_index+1'b1;

    // Accumulate a prefix of at most three words. Forward the fourth
    // (or short tail) only when the physical port accepts the whole beat.
    wire wr_cmd_t selected_wr = !gemv ? pool_wr : wide ? wr16 : wr8;
    logic [1:0] write_index;
    logic [191:0] prefix;
    wire emit_beat = selected_wr.tlast || &write_index;
    assign narrow_ack = '{req_ready:ack.req_ready, tready:!emit_beat || ack.tready,
                          rsp_valid:ack.rsp_valid, rsp_error:ack.rsp_error};
    assign wr.req_valid = selected_wr.req_valid;
    assign wr.req_addr = selected_wr.req_addr;
    assign wr.req_bytes = selected_wr.req_bytes;
    assign wr.rsp_ready = selected_wr.rsp_ready;
    assign wr.tvalid = selected_wr.tvalid && emit_beat;
    assign wr.tlast = selected_wr.tlast;
    always_comb begin
        wr.tdata = {64'd0,prefix};
        wr.tdata[64*write_index+:64] = selected_wr.tdata;
        wr.tkeep = (32'hffff_ffff >> (32-8*write_index)) |
                   (32'(selected_wr.tkeep) << (8*write_index));
    end
    always_ff @(posedge clk)
        if (reset) write_index <= 0;
        else if (selected_wr.tvalid && narrow_ack.tready) begin
            if (!emit_beat) prefix[64*write_index+:64] <= selected_wr.tdata;
            write_index <= emit_beat ? 0 : write_index+1'b1;
        end
`ifndef SYNTHESIS
    always @(posedge clk) if (!reset) begin
        if (start || done) assert (read_index==0 && write_index==0);
        if (selected_wr.tvalid && !selected_wr.tlast) assert (&selected_wr.tkeep);
        if (dot_wide) assert (wide && read_index==0);
    end
`endif
endmodule
