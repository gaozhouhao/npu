// One signed multiply-accumulate cell; operands advance one cell per clock.
module gemm_pe #(
    parameter int DATA_WIDTH = 8,
    parameter int ACC_WIDTH = 32,
    parameter int DOT_LANES = 1,
    parameter int PE_STAGES = 1
) (
    input logic clk,
    input logic reset,
    input logic clear,
    input logic signed [DOT_LANES*DATA_WIDTH-1:0] a_in,
    input logic signed [DOT_LANES*DATA_WIDTH-1:0] b_in,
    input logic a_valid_in,
    input logic b_valid_in,
    output logic signed [DOT_LANES*DATA_WIDTH-1:0] a_out,
    output logic signed [DOT_LANES*DATA_WIDTH-1:0] b_out,
    output logic a_valid_out,
    output logic b_valid_out,
    output logic signed [ACC_WIDTH-1:0] acc_out
);
    // The neighbour always sees the next vector one cycle later. Only the
    // local arithmetic path is pipelined, so the skew remains one per hop.
    localparam int PW = 2*DATA_WIDTH;
    localparam int SW = PW + $clog2(DOT_LANES);
    logic signed [PW-1:0] product [DOT_LANES], terms [DOT_LANES];
    logic signed [SW-1:0] dot, addend;
    logic terms_valid, acc_valid;
    wire pair_valid = a_valid_in && b_valid_in;
    for (genvar i=0; i<DOT_LANES; i++) begin : gen_mul
        wire signed [DATA_WIDTH-1:0] x = a_in[i*DATA_WIDTH+:DATA_WIDTH];
        wire signed [DATA_WIDTH-1:0] y = b_in[i*DATA_WIDTH+:DATA_WIDTH];
        assign product[i] = x*y;
        if (PE_STAGES >= 2) begin : gen_product_reg
            always_ff @(posedge clk) if (pair_valid) terms[i] <= product[i];
        end else begin : gen_product_wire
            assign terms[i] = product[i];
        end
    end
    if (PE_STAGES >= 2) begin : gen_mul_valid
        always_ff @(posedge clk) terms_valid <= !(reset || clear) && pair_valid;
    end else begin : gen_valid_wire
        assign terms_valid = pair_valid;
    end

    if (DOT_LANES == 4) begin : gen_dot4
        // +4 * (-128 * -128) needs 18 signed bits, including the sign.
        wire signed [PW:0] pair0 = terms[0] + terms[1];
        wire signed [PW:0] pair1 = terms[2] + terms[3];
        assign dot = pair0 + pair1;
    end else begin : gen_scalar_wire
        assign dot = terms[0];
    end

    if (PE_STAGES == 3) begin : gen_sum_reg
        always_ff @(posedge clk) begin
            acc_valid <= !(reset || clear) && terms_valid;
            if (terms_valid) addend <= dot;
        end
    end else begin : gen_sum_wire
        assign acc_valid = terms_valid;
        assign addend = dot;
    end
`ifndef SYNTHESIS
    initial begin
        assert (DOT_LANES == 1 || DOT_LANES == 4);
        assert (PE_STAGES >= 1 && PE_STAGES <= 3 && ACC_WIDTH >= SW);
    end
`endif

    always_ff @(posedge clk) begin
        if (reset || clear)
            acc_out <= '0;
        else if (acc_valid)
            acc_out <= acc_out + ACC_WIDTH'(addend);

        if (reset) begin
            a_out <= '0;
            b_out <= '0;
            a_valid_out <= 1'b0;
            b_valid_out <= 1'b0;
        end else begin
            a_out <= a_in;
            b_out <= b_in;
            a_valid_out <= a_valid_in;
            b_valid_out <= b_valid_in;
        end
    end
endmodule
