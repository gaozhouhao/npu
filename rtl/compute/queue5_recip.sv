// Binary16 reciprocal with a fixed numerator and round-to-nearest-even.
// Ported from John R. Hauser's Berkeley SoftFloat Release 3e, f16_div.c
// and s_approxRecip_1Ks.c. See third_party/berkeley-softfloat-3/README.md.
/*
Copyright 2011, 2012, 2013, 2014, 2015, 2016 The Regents of the University of
California.  All rights reserved.

Redistribution and use in source and binary forms, with or without
modification, are permitted provided that the following conditions are met:

 1. Redistributions of source code must retain the above copyright notice,
    this list of conditions, and the following disclaimer.

 2. Redistributions in binary form must reproduce the above copyright notice,
    this list of conditions, and the following disclaimer in the documentation
    and/or other materials provided with the distribution.

 3. Neither the name of the University nor the names of its contributors may
    be used to endorse or promote products derived from this software without
    specific prior written permission.

THIS SOFTWARE IS PROVIDED BY THE REGENTS AND CONTRIBUTORS "AS IS", AND ANY
EXPRESS OR IMPLIED WARRANTIES, INCLUDING, BUT NOT LIMITED TO, THE IMPLIED
WARRANTIES OF MERCHANTABILITY AND FITNESS FOR A PARTICULAR PURPOSE, ARE
DISCLAIMED.  IN NO EVENT SHALL THE REGENTS OR CONTRIBUTORS BE LIABLE FOR ANY
DIRECT, INDIRECT, INCIDENTAL, SPECIAL, EXEMPLARY, OR CONSEQUENTIAL DAMAGES
(INCLUDING, BUT NOT LIMITED TO, PROCUREMENT OF SUBSTITUTE GOODS OR SERVICES;
LOSS OF USE, DATA, OR PROFITS; OR BUSINESS INTERRUPTION) HOWEVER CAUSED AND
ON ANY THEORY OF LIABILITY, WHETHER IN CONTRACT, STRICT LIABILITY, OR TORT
(INCLUDING NEGLIGENCE OR OTHERWISE) ARISING IN ANY WAY OUT OF THE USE OF THIS
SOFTWARE, EVEN IF ADVISED OF THE POSSIBILITY OF SUCH DAMAGE.
*/
// Five rising edges from input capture to registered output, II=1.
// The caller tracks validity. All stages advance unconditionally.
module queue5_recip (
    input  logic        clk,
    input  logic [15:0] x,
    output logic [15:0] y
);
    typedef struct packed {
        logic bypass;
        logic nan;
        logic [5:0] sign_exp;
    } format_t;
    format_t fmt1, fmt2, fmt3, fmt4;

    // Stage 1: normalize, handle exceptional encodings and fetch the line.
    wire [4:0] exp_in = x[14:10];
    wire [9:0] frac = x[9:0];

    // Only subnormals above 2^-16 can have a finite reciprocal. They
    // need at most two shifts. The hidden bit is added back at packing.
    wire [10:0] d = |exp_in ? {1'b1, frac} :
                    frac[9] ? {frac, 1'b0} : {frac[8:0], 2'b0};
    wire [4:0] base = exp_in == 0 ? (frac[9] ? 5'd28 : 5'd29) :
                      exp_in >= 28 ? 5'd0 : 5'd28 - exp_in;

    // SoftFloat's 16 intercepts and slopes, indexed by the high four
    // fraction bits. The remaining six bits select a point on the line.
    logic [15:0] k0, k1;
    always_comb begin
        case (d[9:6])
            4'h0: {k0,k1} = 32'hffc4_f0f1;
            4'h1: {k0,k1} = 32'hf0be_d62c;
            4'h2: {k0,k1} = 32'he363_bfa1;
            4'h3: {k0,k1} = 32'hd76f_ac77;
            4'h4: {k0,k1} = 32'hccad_9c0a;
            4'h5: {k0,k1} = 32'hc2f0_8ddb;
            4'h6: {k0,k1} = 32'hba16_8185;
            4'h7: {k0,k1} = 32'hb201_76ba;
            4'h8: {k0,k1} = 32'haa97_6d3b;
            4'h9: {k0,k1} = 32'ha3c6_64d4;
            4'ha: {k0,k1} = 32'h9d7a_5d5c;
            4'hb: {k0,k1} = 32'h97a6_56b1;
            4'hc: {k0,k1} = 32'h923c_50b6;
            4'hd: {k0,k1} = 32'h8d32_4b55;
            4'he: {k0,k1} = 32'h887e_4679;
            4'hf: {k0,k1} = 32'h8417_4211;
        endcase
    end

    logic [10:0] d1, d2, d3;
    logic [15:0] k0_1, k1_1;
    logic [1:0] shift1;
    always_ff @(posedge clk) begin
        d1 <= d;
        k0_1 <= k0;
        k1_1 <= k1;
        shift1 <= exp_in == 30 ? 2'd2 : exp_in == 29 ? 2'd1 : 2'd0;
        if (&exp_in) begin
            fmt1.bypass <= 1'b1;
            fmt1.nan <= |frac;
            fmt1.sign_exp <= |frac ? 6'h1f : {x[15], 5'd0};
        end else if (x[14:0] <= 15'h0100) begin
            fmt1 <= {2'b10, x[15], 5'h1f};
        end else begin
            fmt1 <= {2'b00, x[15], base};
        end
    end

    // Stage 2: interpolate. For all 1024 d, 0 <= 2^26/d - seed <= 60.
    // Center this error (+30) and round at bit 5 (+16). Account for
    // subnormal outputs before the correction to avoid double rounding.
    wire [15:0] seed = k0_1 - 16'((22'(k1_1) * d1[5:0]) >> 10);
    wire [10:0] biased = 11'((seed + 16'd46) >> 5);
    logic [10:0] q2, q3;
    always_ff @(posedge clk) begin
        fmt2 <= fmt1;
        d2 <= d1;
        q2 <= biased >> shift1;
    end

    // Stage 3: q is within 1.5 ulp. The signed remainder N - q*d fits
    // in 13 bits, and N (2^21, 2^20 or 2^19) has zero low bits.
    logic signed [12:0] rem3;
    always_ff @(posedge clk) begin
        fmt3 <= fmt2;
        d3 <= d2;
        q3 <= q2;
        rem3 <= -13'(q2 * d2);
    end

    // Stage 4: correct by at most one unit, with ties to even.
    wire signed [13:0] twice = {rem3, 1'b0};
    wire signed [13:0] den = {3'd0, d3};
    wire inc = twice > den || (twice == den && q3[0]);
    wire dec = twice < -den || (twice == -den && q3[0]);
    logic [11:0] rounded4;
    always_ff @(posedge clk) begin
        fmt4 <= fmt3;
        rounded4 <= {1'b0, q3} + (inc ? 12'd1 : dec ? 12'hfff : 12'd0);
    end

    // Stage 5: the hidden bit and any carry increment the exponent.
    always_ff @(posedge clk) begin
        if (fmt4.bypass) y <= {fmt4.sign_exp, fmt4.nan, 9'd0};
        else y <= {fmt4.sign_exp, 10'd0} + 16'(rounded4);
    end
endmodule
