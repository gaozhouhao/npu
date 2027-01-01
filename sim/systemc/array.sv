// The array model advances on the same edge as the operand and result SRAMs.
// Only lane zero's input reaches the first PE without a register.
module gemm_array #(
    parameter int ROWS = 4, COLS = 4, DATA_WIDTH = 8, ACC_WIDTH = 32
) (
    input logic clk, reset, clear,
    input logic signed [DATA_WIDTH-1:0] a_in [ROWS],
    input logic a_valid_in [ROWS],
    input logic signed [DATA_WIDTH-1:0] b_in [COLS],
    input logic b_valid_in [COLS],
    output logic signed [ACC_WIDTH-1:0] acc_out [ROWS][COLS]
);
    initial if (ROWS != 4 || COLS != 4 || DATA_WIDTH != 8 || ACC_WIDTH != 32)
        $fatal(1, "SystemC array requires 4x4 INT8 with INT32 accumulation");

    import "DPI-C" function void sc_array_tick(
        input bit rst, clear_i,
        input int unsigned a_i, b_i, av_i, bv_i,
        output int unsigned av_o, bv_o,
        output bit [511:0] sums_o
    );

    logic [31:0] a, b;
    logic [3:0] av, bv;
    logic [19:0] av_q, bv_q;
    logic array_a_valid [ROWS][COLS+1];
    logic array_b_valid [ROWS+1][COLS];
    logic [511:0] sums_q;
    for (genvar i=0; i<4; i++) begin
        assign a[8*i+:8] = a_in[i];
        assign b[8*i+:8] = b_in[i];
        assign av[i] = a_valid_in[i];
        assign bv[i] = b_valid_in[i];
        for (genvar j=0; j<=4; j++) begin
            assign array_a_valid[i][j] = (i==0 && j==0) ? av[0] : av_q[5*i+j];
            assign array_b_valid[j][i] = (i==0 && j==0) ? bv[0] : bv_q[5*i+j];
        end
        for (genvar j=0; j<4; j++)
            assign acc_out[i][j] = sums_q[32*(4*i+j)+:32];
    end

    always @(posedge clk) begin
        bit [511:0] sums;
        int unsigned a_mask, b_mask;
        sc_array_tick(reset, clear, a, b, 32'(av), 32'(bv), a_mask, b_mask, sums);
        av_q <= a_mask[19:0];
        bv_q <= b_mask[19:0];
        sums_q <= sums;
    end

`ifdef NPU_SC_LOCKSTEP
    logic signed [31:0] r_acc [4][4];
    rtl_gemm_array reference (.acc_out(r_acc), .*);
    always @(posedge clk) if (!reset)
        for (int r=0; r<4; r++) for (int c=0; c<4; c++)
            if ({acc_out[r][c],array_a_valid[r][c],array_b_valid[r][c]} !==
                {r_acc[r][c],reference.array_a_valid[r][c],reference.array_b_valid[r][c]})
                $fatal(1, "SystemC PE mismatch (%0d,%0d) at %t", r,c,$time);
`endif
endmodule
