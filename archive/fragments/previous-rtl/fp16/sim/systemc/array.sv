// The array model advances on the same edge as the operand and result SRAMs.
// Only lane zero's input reaches the first PE without a register.
module gemm_array #(
    parameter int ROWS = 4, COLS = 4, DATA_WIDTH = 8, ACC_WIDTH = 32
) (
    input logic clk, reset, clear,
`ifdef NPU_SC_DOT4
    input logic [2:0] valid_bytes,
    input logic fp16,
`endif
    input logic signed [DATA_WIDTH-1:0] a_in [ROWS],
    input logic a_valid_in [ROWS],
    input logic signed [DATA_WIDTH-1:0] b_in [COLS],
    input logic b_valid_in [COLS],
    output logic signed [ACC_WIDTH-1:0] acc_out [ROWS][COLS]
);
`ifdef NPU_SC_DOT4
    localparam int PE_BITS = 32;
`else
    localparam int PE_BITS = 8;
    wire [2:0] valid_bytes = 1;
    wire fp16 = 1'b0;
`endif
    localparam int VEC = ROWS*DATA_WIDTH, MASK = ROWS*32, TILE = ROWS*COLS*32;
    initial if (ROWS != `SC_PE_SIZE || COLS != ROWS || DATA_WIDTH != PE_BITS || ACC_WIDTH != 32)
        $fatal(1, "SC array geometry disagrees with build target");

    import "DPI-C" function void sc_array_tick(
        input bit rst, clear_i, fp_i,
        input bit [VEC-1:0] a_i, b_i, input int unsigned av_i, bv_i, bytes_i,
        output bit [MASK-1:0] av_o, bv_o,
        output bit [TILE-1:0] sums_o
    );

    logic [VEC-1:0] a, b;
    logic [ROWS-1:0] av, bv;
    logic [MASK-1:0] av_q, bv_q;
    logic array_a_valid [ROWS][COLS+1];
    logic array_b_valid [ROWS+1][COLS];
    logic [TILE-1:0] sums_q;
    for (genvar i=0; i<ROWS; i++) begin
        assign a[DATA_WIDTH*i+:DATA_WIDTH] = a_in[i];
        assign b[DATA_WIDTH*i+:DATA_WIDTH] = b_in[i];
        assign av[i] = a_valid_in[i];
        assign bv[i] = b_valid_in[i];
        for (genvar j=0; j<=COLS; j++) begin
            assign array_a_valid[i][j] = (i==0 && j==0) ? av[0] : av_q[32*i+j];
            assign array_b_valid[j][i] = (i==0 && j==0) ? bv[0] : bv_q[32*i+j];
        end
        for (genvar j=0; j<COLS; j++)
            assign acc_out[i][j] = sums_q[32*(COLS*i+j)+:32];
    end

    always @(posedge clk) begin
        bit [TILE-1:0] sums;
        bit [MASK-1:0] a_mask, b_mask;
        sc_array_tick(reset, clear, fp16, a, b, 32'(av), 32'(bv), 32'(valid_bytes), a_mask, b_mask, sums);
        av_q <= a_mask;
        bv_q <= b_mask;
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
