// Compare all three INT8 pipeline depths against the same mixed-mode stream.
module queue5_pe_tb (
    input logic clk, reset, clear, fp16, a_valid_in, b_valid_in,
    input logic [31:0] a_in, b_in,
    output logic [87:0] sums [3],
    output logic [1:0] c0 [3], c1 [3],
    output logic [2:0] special [3],
    output logic [31:0] acc [3], a [3], b [3],
    output logic av [3], bv [3]
);
    for (genvar i=0; i<3; i++) begin : gen_stage
        gemm_pe #(.DOT_LANES(4), .PE_STAGES(i+1)) pe (
            .clk, .reset, .clear, .fp16, .a_in, .b_in, .a_valid_in, .b_valid_in,
            .a_out(a[i]), .b_out(b[i]), .a_valid_out(av[i]), .b_valid_out(bv[i]),
            .fp_sum(sums[i]), .fp_special(special[i]), .acc_out(acc[i])
        );
        assign c0[i] = pe.c0_q;
        assign c1[i] = pe.c1_q;
    end
endmodule
