// Output-stationary PE. Operands advance one cell per clock in both modes.
module gemm_pe #(
    parameter int DATA_WIDTH = 8,
    parameter int ACC_WIDTH = 32,
    parameter int DOT_LANES = 1,
    parameter int PE_STAGES = 1
) (
    input logic clk,
    input logic reset,
    input logic clear,
`ifdef NPU_QUEUE5
    input logic fp16,
    output logic [87:0] fp_sum,
    output logic [2:0] fp_special,
`endif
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
    logic signed [PW-1:0] terms [DOT_LANES];
    logic signed [SW-1:0] dot, addend;
    logic terms_valid, acc_valid;
    wire pair_valid = a_valid_in && b_valid_in;
`ifdef NPU_QUEUE5
    // FP16 always uses three stages, independent of the INT8 pipeline.
    // A subnormal has no hidden bit and the same scale as exponent field 1.
    function automatic logic [5:0] scale(input logic [4:0] e);
        return e == 0 ? 6'd0 : {1'b0,e} - 6'd1;
    endfunction

    function automatic logic [2:0] special(input logic [15:0] a, b);
        logic nan, inf, neg;
        nan = (a[14:0] > 15'h7c00) || (b[14:0] > 15'h7c00);
        inf = (a[14:0] == 15'h7c00) || (b[14:0] == 15'h7c00);
        neg = a[15] ^ b[15];
        if (nan || (inf && (a[14:0] == 0 || b[14:0] == 0))) return 3'b100;
        return {1'b0,inf && !neg,inf && neg};
    endfunction

    wire int_valid = pair_valid && !fp16;
    logic mul_valid_q, aligned_valid_q;
    logic [87:0] expanded [2];
    logic [2:0] flags_q [2];
    always_ff @(posedge clk) begin
        mul_valid_q <= !(reset || clear) && fp16 && pair_valid;
        aligned_valid_q <= !(reset || clear) && mul_valid_q;
    end
`else
    wire int_valid = pair_valid;
`endif

    for (genvar i=0; i<DOT_LANES; i++) begin : gen_mul
        wire signed [DATA_WIDTH-1:0] x = a_in[i*DATA_WIDTH+:DATA_WIDTH];
        wire signed [DATA_WIDTH-1:0] y = b_in[i*DATA_WIDTH+:DATA_WIDTH];
`ifdef NPU_QUEUE5
        if (i < 2) begin : gen_shared
            // One signed multiplier handles an INT8 pair or two unsigned
            // 11-bit significands. The FP sign travels alongside the product.
            wire [15:0] a = a_in[i*16+:16];
            wire [15:0] b = b_in[i*16+:16];
            wire signed [11:0] mx = fp16 ? $signed({1'b0,|a[14:10],a[9:0]}) : 12'(x);
            wire signed [11:0] my = fp16 ? $signed({1'b0,|b[14:10],b[9:0]}) : 12'(y);
            wire [21:0] product = mx * my;
            logic [21:0] product_q;
            logic [5:0] shift_q;
            logic neg_q;
            logic [2:0] special_q;
            wire signed [22:0] magnitude = $signed({1'b0,product_q});
            wire signed [22:0] mant = neg_q ? -magnitude : magnitude;
            // Split the shifter at the pipeline register. The signed
            // 23-bit product shifted by 0..7 fits exactly in 30 bits.
            // Store the remaining shift as a byte offset, then sign
            // extend before placing it on the 2^-48 fixed-point grid.
            logic signed [29:0] shifted_q;
            logic [2:0] byte_shift_q;
            assign expanded[i] = 88'(shifted_q) <<< {byte_shift_q,3'b0};
            always_ff @(posedge clk) begin
                if (pair_valid && (fp16 || PE_STAGES >= 2)) product_q <= product;
                if (pair_valid && fp16) begin
                    shift_q <= scale(a[14:10]) + scale(b[14:10]);
                    neg_q <= a[15] ^ b[15];
                    special_q <= special(a,b);
                end
                if (mul_valid_q) begin
                    shifted_q <= 30'(mant) <<< shift_q[2:0];
                    byte_shift_q <= shift_q[5:3];
                    flags_q[i] <= special_q;
                end
            end
            assign terms[i] = PE_STAGES >= 2 ? product_q[PW-1:0] : product[PW-1:0];
        end else begin : gen_int_only
            wire signed [DATA_WIDTH-1:0] int_x = fp16 ? '0 : x;
            wire signed [DATA_WIDTH-1:0] int_y = fp16 ? '0 : y;
            wire signed [PW-1:0] product = int_x * int_y;
`else
        if (1) begin : gen_int_only
            wire signed [PW-1:0] product = x*y;
`endif
            if (PE_STAGES >= 2) begin : gen_product_reg
                always_ff @(posedge clk) if (int_valid) terms[i] <= product;
            end else begin : gen_product_wire
                assign terms[i] = product;
            end
        end
    end
    if (PE_STAGES >= 2) begin : gen_mul_valid
        always_ff @(posedge clk) terms_valid <= !(reset || clear) && int_valid;
    end else begin : gen_valid_wire
        assign terms_valid = int_valid;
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
`ifdef NPU_QUEUE5
        assert (DOT_LANES == 4 && DATA_WIDTH == 8 && ACC_WIDTH == 32);
`endif
    end
`endif

`ifdef NPU_QUEUE5
    // Three local feedback paths. The complete sum modulo 2^88 is
    // {hi_q,mid_q,acc_out} + (c0_q << 32) + (c1_q << 64). A segment
    // accepts two new words and its prior state, so carry can be 0, 1, 2.
    // Bubbles and the two final drain clocks also propagate pending carries.
    logic [31:0] mid_q;
    logic [23:0] hi_q;
    logic [1:0] c0_q, c1_q;
    wire [87:0] p0 = aligned_valid_q ? expanded[0] : '0;
    wire [87:0] p1 = aligned_valid_q ? expanded[1] : '0;
    wire [31:0] low_term = fp16 ? p0[31:0] : 32'(addend);
    wire [33:0] lo = {2'd0,acc_out} + {2'd0,low_term} + {2'd0,p1[31:0]};
    wire [33:0] mid = {2'd0,mid_q} + {2'd0,p0[63:32]} + {2'd0,p1[63:32]} + 34'(c0_q);
    wire [23:0] hi = hi_q + p0[87:64] + p1[87:64] + 24'(c1_q);
    assign fp_sum = {hi_q,mid_q,acc_out};

    always_ff @(posedge clk) begin
        if (reset || clear) begin
            acc_out <= '0;
            mid_q <= '0;
            hi_q <= '0;
            c0_q <= '0;
            c1_q <= '0;
            fp_special <= '0;
        end else begin
            if (acc_valid || aligned_valid_q) acc_out <= lo[31:0];
            if (fp16 && (aligned_valid_q || |c0_q || |c1_q)) begin
                c0_q <= lo[33:32];
                {c1_q,mid_q} <= mid;
                hi_q <= hi;
            end
            if (aligned_valid_q)
                fp_special <= fp_special | flags_q[0] | flags_q[1];
        end
    end
`else
    always_ff @(posedge clk) begin
        if (reset || clear)
            acc_out <= '0;
        else if (acc_valid)
            acc_out <= acc_out + ACC_WIDTH'(addend);
    end
`endif

    always_ff @(posedge clk) begin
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
