// One 64-bit binary issue: 32 bits from each source. Two pairs share the
// fixed-point lanes with FP16. Narrowing conversions return two packed bytes,
// widening conversions consume two packed bytes from the low end of A.
module vae_slice #(parameter bit REDUCE = 0) (
    input  logic [4:0] op,
    input  logic relu,
    input  logic [31:0] a, b,
    input  logic [191:0] params,
    input  logic [56:0] partial,
    output logic [56:0] sum,
    output logic [31:0] y
);
    import vae_pkg::*;

    wire signed [7:0] za = params[7:0], zb = params[39:32], zc = params[71:64];
    wire signed [31:0] ma = {1'b0,params[126:96]}, mb = {1'b0,params[158:128]};
    wire [5:0] shift = params[165:160];

    // Validation of full parameter words is done once per command.
    wire unused_params = ^{params[191:166],params[159],params[127],
                           params[95:72],params[63:40],params[31:8]};

    // One guard bit and a sticky reduction suffice even at the transition
    // from a subnormal to a normal half. Large right shifts yield zero.
    function automatic logic [48:0] rounded(
        input logic [48:0] mag,
        input logic signed [7:0] distance,
        input logic truncate, ties_even
    );
        logic [48:0] q;
        logic sticky;
        logic [6:0] drop;
        if (distance <= 0) return mag << (-distance);
        drop = distance[6:0] - 1'b1;
        q = mag >> drop;
        sticky = |(mag & ((49'd1 << drop) - 1'b1));
        return (q >> 1) + 49'(!truncate && q[0] && (!ties_even || q[1] || sticky));
    endfunction

    // Each pair has two integer lanes. Only the first of the two also
    // implements floating-point alignment, normalization and special values.
    function automatic logic [15:0] lane(
        input logic signed [7:0] x, z,
        input logic [15:0] ha, hb,
        input logic fp, primary_lane,
        output logic [56:0] next_sum
    );
        logic signed [8:0] dx, dz, u0, u1;
        logic signed [31:0] v0;
        logic signed [39:0] v1;
        logic signed [40:0] p0;
        logic signed [48:0] p1, left, right, total, out_int;
        logic signed [56:0] extended;
        logic extrema, accumulate;
        logic [48:0] mag, result_mag;
        logic [10:0] sig_a, sig_b;
        logic [4:0] ea, eb;
        logic sa, sb, nan_a, nan_b, inf_a, inf_b, zero_a, zero_b;
        logic to_half, half_product, sign_bit;
        logic signed [7:0] scale, exponent, lead, distance, offset;
        logic [4:0] biased;
        integer i;

        sa = ha[15];
        extrema = REDUCE && primary_lane && (op == HRMAX || op == HRMIN);
        accumulate = REDUCE && primary_lane && op == HRSUM;
        sb = hb[15] ^ (op == HSUB || extrema);
        nan_a = (&ha[14:10]) && (|ha[9:0]);
        nan_b = (&hb[14:10]) && (|hb[9:0]);
        inf_a = ha[14:0] == 15'h7c00;
        inf_b = hb[14:0] == 15'h7c00;
        zero_a = ha[14:0] == 0;
        zero_b = hb[14:0] == 0;
        // For subnormals the effective exponent field is 1 and the hidden
        // bit is 0. The exact magnitude is sig * 2**(effective_exp - 25).
        ea = ha[14:10] == 0 ? 5'd1 : ha[14:10];
        eb = hb[14:10] == 0 ? 5'd1 : hb[14:10];
        sig_a = {|ha[14:10],ha[9:0]};
        sig_b = {|hb[14:10],hb[9:0]};
        half_product = fp && (op == HMUL || op == H2I || op == QUANT);
        to_half = fp && half_out(op);

        // The first multiplier scales A. For quantized MUL its exact
        // 40-bit product is reused by the second multiplier, avoiding
        // intermediate rounding. For half products split sig_a at bit 8.
        dx = 9'(x) - 9'(za);
        dz = 9'(z) - 9'(zb);
        u0 = (op == I2H) ? 9'(x) : dx;
        v0 = (op == I2H) ? 32'sd1 : ma;
        if (half_product) begin
            u0 = $signed({1'b0,sig_a[7:0]});
            if (op == HMUL) v0 = $signed({21'd0,sig_b});
            if (op == H2I) v0 = 32'sd1;
        end
        p0 = u0 * v0;
        u1 = half_product ? $signed({6'd0,sig_a[10:8]}) : dz;
        v1 = (op == MUL) ? $signed(p0[39:0]) : half_product ? 40'(v0) : 40'(mb);
        p1 = u1 * v1;

        left = (op == MUL) ? '0 : 49'(p0);
        right = '0;
        if (op == ADD || op == MUL) right = p1;
        if (op == SUB) right = -p1;
        if (half_product) right = p1 <<< 8;
        // All finite FP16 values are integral multiples of 2^-24. This
        // common binary point keeps cancellation exact in ADD and SUB.
        if (fp && (op == HADD || op == HSUB || extrema || accumulate)) begin
            left = $signed({38'd0,sig_a}) <<< (ea - 1'b1);
            right = $signed({38'd0,sig_b}) <<< (eb - 1'b1);
            if (sa) left = -left;
            if (sb) right = -right;
        end
        // Only lane 0 of slice 0 extends the existing adder by eight bits.
        // 65504 * 65504 * 2^24 fits in 57 signed bits. Keep the full
        // feedback, even if this cycle's rounded projection overflows.
        extended = 57'(left) + (accumulate ? $signed(partial) : 57'(right));
        next_sum = accumulate ? extended : '0;
        total = extended[48:0];
        sign_bit = total < 0;
        mag = $unsigned(sign_bit ? -total : total);
        scale = -$signed({2'b0,shift});
        if (fp) case (op)
            HRMAX, HRMIN: begin
                // The same align/subtract path gives the comparison sign.
                // Infinities sort outside finite values. NaNs propagate.
                if (nan_a || nan_b) return 16'h7e00;
                if (zero_a && zero_b) return op == HRMAX ? ha & hb : ha | hb;
                return (op == HRMAX) == !sign_bit ? ha : hb;
            end
            HRSUM: begin
                if (extended[56:40] != {17{extended[56]}})
                    return {extended[56],15'h7c00};
                scale = -8'sd24;
            end
            HADD, HSUB: begin
                if (nan_a || nan_b || (inf_a && inf_b && (sa != sb))) return 16'h7e00;
                if (inf_a || inf_b) return {inf_a ? sa : sb,15'h7c00};
                if (mag == 0) sign_bit = sa && sb;
                scale = -8'sd24;
            end
            HMUL: begin
                if (nan_a || nan_b || (zero_a && inf_b) || (zero_b && inf_a))
                    return 16'h7e00;
                sign_bit = sa ^ sb;
                if (inf_a || inf_b) return {sign_bit,15'h7c00};
                scale = $signed({3'b0,ea}) + $signed({3'b0,eb}) - 8'sd50;
            end
            H2I, QUANT: begin
                if (nan_a) return {8'd0,op == QUANT ? zc : 8'd0};
                if (inf_a) return sa ? 16'h0080 : 16'h007f;
                sign_bit = sa;
                scale = $signed({3'b0,ea}) - 8'sd25 + (op == QUANT ? scale : 8'sd0);
            end
            I2H: scale = 0;
            default: ;
        endcase

        // Round only once. For a half result keep eleven significant bits
        // or use the fixed subnormal LSB. For integer results round at 2^0.
        lead = 0;
        for (i=0; i<=40; i=i+1)
            if (mag[i]) lead = 8'(i);
        exponent = lead + scale;
        distance = -scale;
        if (to_half)
            distance = exponent < -14 ? -8'sd24 - scale : lead - 8'sd10;
        result_mag = rounded(mag, distance, op == H2I, to_half || op == QUANT);
        if (to_half) begin
            if (mag == 0) return {sign_bit,15'd0};
            if (exponent < -14) return {sign_bit,4'd0,result_mag[10:0]};
            if (result_mag[11]) exponent = exponent + 8'sd1;
            if (exponent > 15) return {sign_bit,15'h7c00};
            biased = exponent[4:0] + 5'd15;
            return {sign_bit,biased,result_mag[9:0]};
        end

        offset = op == H2I ? 8'sd0 : zc;
        out_int = (sign_bit ? -$signed(result_mag) : $signed(result_mag)) + 49'(offset);
        if (relu && out_int < 49'(offset)) out_int = 49'(offset);
        case (op)
            MAXIMUM: return {8'd0,x > z ? x : z};
            MINIMUM: return {8'd0,x < z ? x : z};
            RELU:    return {8'd0,x < 0 ? 8'd0 : x};
            CLAMP:   return {8'd0,x < za ? za : x > zb ? zb : x};
            ABS:     return {8'd0,x == 8'sh80 ? 8'd127 : x < 0 ? -x : x};
            ADD, SUB, MUL, REQUANT, H2I, QUANT: begin
                if (out_int > 127) return 16'h007f;
                if (out_int < -128) return 16'h0080;
                return {8'd0,out_int[7:0]};
            end
            default: return 0;
        endcase
    endfunction

    wire narrow = op == H2I || op == QUANT;
    wire widen = op == I2H || op == DEQUANT;
    wire [31:0] words;
    wire [15:0] bytes_out;
    for (genvar g=0; g<2; g++) begin : gen_pair
        logic [15:0] first;
        logic [7:0] second;
        logic [56:0] wide, unused_wide;
        always_comb begin
            first = lane(widen ? a[8*g+:8] : a[16*g+:8], b[16*g+:8],
                         a[16*g+:16], b[16*g+:16], 1'b1, g==0, wide);
            second = 8'(lane(a[16*g+8+:8], b[16*g+8+:8], 16'd0, 16'd0,
                             1'b0, 1'b0, unused_wide));
        end
        if (g==0) assign sum = wide;
        assign words[16*g+:16] = op >= HADD ? first : {second,first[7:0]};
        assign bytes_out[8*g+:8] = first[7:0];
    end
    assign y = narrow ? {16'd0,bytes_out} : words;
endmodule
