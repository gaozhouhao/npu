// Simulation-only P1 binding. Mode zero uses the unchanged DOT8 module.
// DOT4 owns the same tensor reader and writer for the lifetime of its task.
module flexcross_gemv (
    input logic clk, reset, cmd_valid,
    output logic cmd_ready, busy, done, error,
    input npu_command_pkg::descriptor_t cmd,
    output npu_idma_pkg::rd_cmd_t rd,
    input npu_idma_pkg::rd_ret_t rd_ack,
    output npu_idma_pkg::wr_cmd_t wr,
    input npu_idma_pkg::wr_ret_t wr_ack
);
    import npu_command_pkg::*;
    import npu_idma_pkg::*;
    wire use4 = sc_gemv::dot4;
    logic ready8, busy8, done8, error8, ready4, busy4, done4, error4;
    rd_cmd_t rd4, rd8;
    wr_cmd_t wr4, wr8;
    rtl_flexcross_gemv baseline (
        .clk, .reset, .cmd, .cmd_valid(cmd_valid && !use4), .cmd_ready(ready8),
        .busy(busy8), .done(done8), .error(error8),
        .rd(rd8), .rd_ack, .wr(wr8), .wr_ack
    );
    assign rd = use4 ? rd4 : rd8;
    assign wr = use4 ? wr4 : wr8;
    assign {cmd_ready,busy,done,error} = use4 ? {ready4,busy4,done4,error4}
                                              : {ready8,busy8,done8,error8};

    // Feed the same combinational quantizer as DOT8. Its registered inputs
    // are published with each completed channel sum by the SC pipeline.
    logic signed [31:0] sums[1], biases[1], unused[1];
    logic [31:0] multipliers[1];
    logic [5:0] shifts[1];
    logic signed [7:0] zp, quantized[1];
    gemm_postprocess #(.LANES(1)) post (
        .bias_en(1'b1), .requant_en(1'b1), .relu_en(cmd.flags[RELU]),
        .data_in(sums), .bias(biases), .multiplier(multipliers), .shift(shifts),
        .output_zero_point(zp), .data_out_int32(unused), .data_out_int8(quantized)
    );

    import "DPI-C" function void sc_dot4_tick(
        input bit rst, issue, input bit [511:0] command,
        input bit req_ready, valid, last, fault, input longint unsigned data,
`ifdef NPU_SC_256
        input bit [287:0] bus_beat,
`endif
        input bit wready, accept, response, response_error, input byte unsigned result,
        output int unsigned flags, bytes_to_read, output longint unsigned addr, dst, packed_data,
        output int unsigned sum, bias, multiplier, shift, zero_point);

    always @(posedge clk) begin
        if (!reset) begin
            assert (use4 ? ready8 : ready4);
            if (use4 && cmd_valid) assert (gemv_eligible(cmd));
        end
        if (reset || !ready4 || (use4 && cmd_valid)) begin
            int unsigned f, count, acc, bias, mult, shift, zero;
            longint unsigned addr, dst, data;
            sc_dot4_tick(reset, use4 && cmd_valid, cmd,
                rd_ack.req_ready, rd_ack.tvalid, rd_ack.tlast, rd_ack.error, rd_ack.tdata,
`ifdef NPU_SC_256
                sc_ports::p1_beat,
`endif
                wr_ack.req_ready, wr_ack.tready, wr_ack.rsp_valid, wr_ack.rsp_error, quantized[0],
                f, count, addr, dst, data, acc, bias, mult, shift, zero);
`ifdef NPU_SC_256
            sc_ports::dot_wide <= f[13];
`endif
            {error4,done4,busy4,ready4} <= f[3:0];
            rd4 <= '{req_valid:f[4], req_addr:addr, req_bytes:count, tready:f[5]};
            wr4 <= '{req_valid:f[6], req_addr:dst, req_bytes:32'(f[12:9]),
                     tvalid:f[7], tdata:data, tkeep:8'hff >> (4'd8 - f[12:9]),
                     tlast:1'b1, rsp_ready:f[8]};
            sums[0] <= acc;
            biases[0] <= bias;
            multipliers[0] <= mult;
            shifts[0] <= shift[5:0];
            zp <= zero[7:0];
        end
    end
endmodule
