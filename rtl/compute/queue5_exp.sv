// Fixed-point port of Arm optimized-routines, math/scalar/ha/expf.c and
// exp2f_data.c. See third_party/arm-optimized-routines for sources and license.
// Copyright (c) 2017-2026, Arm Limited.
// SPDX-License-Identifier: MIT
//
// Binary16 exp, round to nearest even. NaNs are canonicalized to 0x7e00.
// Five registered stages, one operand each rising edge. An input sampled
// on edge 1 yields y immediately after edge 5. The caller tracks validity.
module queue5_exp (
    input  logic clk,
    input  logic [15:0] x,
    output logic [15:0] y
);
    // Stage 1. Capture input.
    logic [15:0] x1;
    always_ff @(posedge clk) x1 <= x;

    // Stage 2. Range reduction and exceptional cases.
    // z = x * 32 * log2(e). Multiply the 11-bit significand by log2(e)
    // in Q28 before applying the exponent. Only -17.34375 < x < 11.09375
    // reaches the normal path, so Q20 z fits in 31 bits including the sign.
    wire [4:0] e = |x1[14:10] ? x1[14:10] : 5'd1;
    wire [10:0] significand = {|x1[14:10], x1[9:0]};
    wire [39:0] scaled = significand * 29'd387270501;
    wire [30:0] magnitude = 31'(scaled >> (5'd27 - e));
    wire [30:0] abs_z = {1'b0, magnitude[30:1]} + 31'(magnitude[0]);
    typedef enum logic [1:0] {FINITE, NAN_RESULT, INF_RESULT, ZERO_RESULT} kind_t;
    kind_t kind2, kind3, kind4;
    logic [30:0] z;
    always_ff @(posedge clk) begin
        z <= x1[15] ? -abs_z : abs_z;
        if (x1[14:0] > 15'h7c00) kind2 <= NAN_RESULT;
        else if (!x1[15] && x1[14:0] >= 15'h498c) kind2 <= INF_RESULT;
        else if (x1[15] && x1[14:0] >= 15'h4c56) kind2 <= ZERO_RESULT;
        else kind2 <= FINITE;
    end

    // Stage 3. Table and reduced polynomial in parallel.
    // k = nearest integer to z. The low bits already encode z - k in
    // two's complement, including when rounding k up or when z is negative.
    wire [10:0] k = z[30:20] + 11'(z[19]);
    wire signed [19:0] r = $signed(z[19:0]);
    wire signed [5:0] power = $signed(k[10:5]);

    // Arm's N=32 table, with its index bias undone, rounded to Q27.
    // The exponent factor 2^power is applied during binary16 packing.
    logic [27:0] scale;
    always_comb begin
        case (k[4:0])
             5'd0: scale = 28'd134217728;
             5'd1: scale = 28'd137156714;
             5'd2: scale = 28'd140160054;
             5'd3: scale = 28'd143229160;
             5'd4: scale = 28'd146365470;
             5'd5: scale = 28'd149570457;
             5'd6: scale = 28'd152845623;
             5'd7: scale = 28'd156192507;
             5'd8: scale = 28'd159612677;
             5'd9: scale = 28'd163107740;
            5'd10: scale = 28'd166679334;
            5'd11: scale = 28'd170329136;
            5'd12: scale = 28'd174058859;
            5'd13: scale = 28'd177870251;
            5'd14: scale = 28'd181765103;
            5'd15: scale = 28'd185745240;
            5'd16: scale = 28'd189812531;
            5'd17: scale = 28'd193968884;
            5'd18: scale = 28'd198216250;
            5'd19: scale = 28'd202556621;
            5'd20: scale = 28'd206992033;
            5'd21: scale = 28'd211524568;
            5'd22: scale = 28'd216156353;
            5'd23: scale = 28'd220889561;
            5'd24: scale = 28'd225726413;
            5'd25: scale = 28'd230669177;
            5'd26: scale = 28'd235720175;
            5'd27: scale = 28'd240881774;
            5'd28: scale = 28'd246156398;
            5'd29: scale = 28'd251546522;
            5'd30: scale = 28'd257054673;
            5'd31: scale = 28'd262683438;
        endcase
    end

    // Evaluate 2^(r * 2^-5) - 1 = c1*r + (c2 + c3*r)*r^2 in Q27.
    // The small curvature term only needs the top 12 bits of r. It runs
    // in parallel with the full-precision linear term.
    wire signed [11:0] h = r[19:8];
    wire signed [20:0] cubic = h * 9'sd227;
    wire [14:0] slope = 15'd31487 + 15'((cubic + 21'sd2048) >>> 12);
    wire [23:0] square = h * h;
    wire [38:0] curvature = slope * square;
    wire [12:0] nonlinear = 13'((curvature + 39'd8388608) >> 24);
    wire signed [42:0] linear = r * 23'sd2907270;
    wire signed [21:0] delta = 22'((linear + 43'sd524288) >>> 20)
                             + $signed({9'd0, nonlinear});
    logic signed [21:0] delta3;
    logic [27:0] scale3;
    logic signed [5:0] power3;
    always_ff @(posedge clk) begin
        kind3 <= kind2;
        power3 <= power;
        delta3 <= delta;
        scale3 <= scale;
    end

    // Stage 4. Multiply the scale by (1 + delta) without rounding.
    wire signed [50:0] adjustment = $signed({1'b0, scale3}) * delta3;
    logic [54:0] product;
    logic signed [5:0] power4;
    always_ff @(posedge clk) begin
        kind4 <= kind3;
        power4 <= power3;
        product <= {scale3, 27'd0} + 55'(adjustment);
    end

    // Stage 5. Normalize and round to binary16.
    // product is in [0.989, 1.979) at scale 2^54. Normalize at most one
    // bit left and keep the discarded bits through the subnormal shift.
    wire [54:0] norm = product[54] ? product : product << 1;
    wire signed [5:0] exponent = power4 - $signed({5'd0, !product[54]});
    wire tiny = exponent < -6'sd14;
    wire [3:0] shift = tiny ? 4'(-6'sd14 - exponent) : 4'd0;
    wire [65:0] aligned = {norm, 11'd0} >> shift;
    wire round_up = aligned[54] && (aligned[55] || |aligned[53:0]);
    // Include the implicit leading one in the add, so rounding can carry
    // directly into the exponent, including the smallest normal number.
    wire [4:0] base = tiny ? 5'd0 : 5'(exponent + 6'sd14);
    always_ff @(posedge clk) begin
        case (kind4)
            NAN_RESULT: y <= 16'h7e00;
            INF_RESULT: y <= 16'h7c00;
            ZERO_RESULT: y <= 16'h0000;
            FINITE: y <= {1'b0, base, 10'd0} + 16'(aligned[65:55]) + 16'(round_up);
        endcase
    end
endmodule
