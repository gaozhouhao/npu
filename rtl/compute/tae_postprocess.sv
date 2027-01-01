// TAE-local output stage. Decode scalar or per-channel records once, then
// pack either contiguous quantized bytes or full accumulator words. The
// FP32 result of DOT2 passes through unchanged with bias and quant disabled.
module tae_postprocess #(
    parameter int unsigned LANES = 4
) (
    input logic bias_en, requant_en, relu_en, per_channel,
    input logic [32*LANES-1:0] sums,
    input logic [96*LANES-1:0] records,
    input logic [63:0] params,
    input logic signed [7:0] output_zero_point,
    output logic [32*LANES-1:0] result
);
    wire signed [31:0] x [LANES], bias [LANES], adjusted [LANES];
    wire [31:0] multiplier [LANES];
    wire [5:0] shift [LANES];
    wire signed [7:0] q [LANES];
    wire [32*LANES-1:0] words;
    wire [8*LANES-1:0] bytes_out;

    for (genvar c=0; c<LANES; c++) begin : channel
        assign x[c] = sums[c*32+:32];
        assign bias[c] = per_channel ? records[c*96+:32] : records[c*32+:32];
        assign multiplier[c] = per_channel ? records[c*96+32+:32] : params[31:0];
        assign shift[c] = per_channel ? records[c*96+64+:6] : params[37:32];
        assign words[c*32+:32] = adjusted[c];
        assign bytes_out[c*8+:8] = q[c];
    end
    gemm_postprocess #(.LANES(LANES)) arithmetic (
        .bias_en, .requant_en, .relu_en, .data_in(x), .bias, .multiplier,
        .shift, .output_zero_point, .data_out_int32(adjusted), .data_out_int8(q)
    );
    assign result = requant_en ? {{24*LANES{1'b0}},bytes_out} : words;
endmodule
