// Stateless SystemC boundary. The shared stream controller owns the registers,
// lane masks, and ready/valid timing for all four slices.
module vae_slice (
    input  logic [4:0]   op,
    input  logic         relu,
    input  logic [31:0]  a, b,
    input  logic [191:0] params,
    output logic [31:0]  y
);
    import "DPI-C" pure function int unsigned sc_vae_slice(
        input byte unsigned opcode, input bit use_relu,
        input int unsigned src_a, src_b, input bit [191:0] coefficients);

    assign y = sc_vae_slice({3'b000, op}, relu, a, b, params);
endmodule
