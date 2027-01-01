// Stateless SystemC boundary. The shared stream controller owns the registers,
// lane masks, and ready/valid timing for all four slices.
module vae_slice #(parameter bit REDUCE = 0) (
    input  logic [4:0]   op,
    input  logic         relu,
    input  logic [31:0]  a, b,
    input  logic [191:0] params,
    input  logic [56:0]  partial,
    output logic [56:0]  sum,
    output logic [31:0]  y
);
    import "DPI-C" pure function int unsigned sc_vae_slice(
        input byte unsigned opcode, input bit use_relu,
        input int unsigned src_a, src_b, input bit [191:0] coefficients);

    import "DPI-C" pure function longint sc_vae_accumulate(
        input longint prior, input shortint unsigned value);
    import "DPI-C" pure function shortint unsigned sc_vae_pack_sum(input longint value);
    wire [31:0] ordinary = sc_vae_slice({3'b000, op}, relu, a, b, params);
    if (REDUCE) begin : extended
        // HRSUM is function 20. This model also builds without the RTL package.
        wire signed [63:0] acc = op == 20 ?
            sc_vae_accumulate(64'($signed(partial)), a[15:0]) : 64'sd0;
        assign sum = acc[56:0];
        assign y = op == 20 ? {16'd0,sc_vae_pack_sum(acc)} : ordinary;
    end else begin : standard
        assign sum = 0;
        assign y = ordinary;
    end
endmodule
