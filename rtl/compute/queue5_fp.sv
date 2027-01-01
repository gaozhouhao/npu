// Shared by a row of four PE results, never in the per-group feedback loop.
// Finite binary16 products are integral multiples of 2^-48. A 128-term
// block fits in signed 88 bits. Its nonzero FP32 encoding is always normal.
module queue5_fp_pack (
    input  logic [87:0] fixed_sum,
    input  logic [2:0] special, // NaN, positive infinity, negative infinity
    output logic [31:0] bits
);
    wire sign = fixed_sum[87];
    wire [87:0] magnitude = sign ? -fixed_sum : fixed_sum;
    // Binary leading-zero search. Keep all low bits until the final
    // alignment so a large cancellation never discards a small product.
    logic [87:0] aligned;
    logic [6:0] zeros;
    always_comb begin
        aligned = magnitude;
        zeros = 0;
        for (int i=6; i>=0; i--) begin
            if ((aligned >> (88-(1<<i))) == 0) begin
                aligned = aligned << (1<<i);
                zeros[i] = 1'b1;
            end
        end
    end
    wire round_up = aligned[63] && (aligned[64] || |aligned[62:0]);
    wire [7:0] exponent = 8'd166 - 8'(zeros); // 127 + 87 - 48
    always_comb begin
        if (special[2] || &special[1:0]) bits = 32'h7fc00000;
        else if (|special[1:0]) bits = {special[0], 8'hff, 23'd0};
        else if (magnitude == 0) bits = '0;
        else bits = {sign, exponent, aligned[86:64]} + 32'(round_up);
    end
endmodule

// Binary32 partial-sum adder, round to nearest ties to even. Only four
// instances for the array. The first K block bypasses the adder.
module queue5_fp_add (
    input logic [31:0] x, y,
    output logic [31:0] bits
);
    wire swap = x[30:0] < y[30:0];
    wire [31:0] a = swap ? y : x;
    wire [31:0] b = swap ? x : y;
    wire subtract = a[31] ^ b[31];
    wire [7:0] ea = |a[30:23] ? a[30:23] : 8'd1;
    wire [7:0] eb = |b[30:23] ? b[30:23] : 8'd1;
    wire [7:0] delta = ea-eb;
    wire [4:0] shift = delta >= 27 ? 5'd27 : delta[4:0];
    wire [26:0] ma = {|a[30:23],a[22:0],3'b0};
    wire [26:0] mb = {|b[30:23],b[22:0],3'b0};
    wire [53:0] shifted = {mb,27'd0} >> shift;
    wire [26:0] small_aligned = {shifted[53:28], |shifted[27:0]};
    wire [27:0] mag = subtract ? 28'(ma)-28'(small_aligned) :
                                 28'(ma)+28'(small_aligned);
    logic [26:0] normalized;
    logic [8:0] exponent;
    logic round_up;
    always_comb begin
        normalized = mag[26:0];
        exponent = 9'(ea);
        if (mag[27]) begin
            normalized = {mag[27:2], |mag[1:0]};
            exponent = exponent+1'b1;
        end else begin
            for (int i=4; i>=0; i--)
                if ((normalized >> (27-(1<<i))) == 0 && exponent > 9'(1<<i)) begin
                    normalized = normalized << (1<<i);
                    exponent = exponent - 9'(1<<i);
                end
            if (!normalized[26]) exponent = 0;
        end
        round_up = normalized[2] && (normalized[3] || |normalized[1:0]);
        if (&a[30:23]) begin
            if ((|a[22:0]) || (subtract && &b[30:23])) bits = 32'h7fc00000;
            else bits = a;
        end else if (mag == 0) bits = {a[31] & b[31],31'b0};
        else if (exponent>=255) bits = {a[31],8'hff,23'd0};
        else bits = {a[31],exponent[7:0],normalized[25:3]} + 32'(round_up);
    end
endmodule
