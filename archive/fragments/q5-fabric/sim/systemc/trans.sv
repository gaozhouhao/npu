// Simulation boundary only. P5 storage and handshakes are owned by SystemC.
`ifdef NPU_SC_256
`define SC_TRANS_DATA bit [255:0]
`else
`define SC_TRANS_DATA longint unsigned
`endif
module flexcross_trans (
    input logic clk, reset,
    input logic [7:0] mode,
    input logic in_valid, in_last,
    input `SC_TRANS_DATA in_data,
    output logic in_ready,
    output logic out_valid, out_last,
    output `SC_TRANS_DATA out_data,
    input logic out_ready
);
    import "DPI-C" function void sc_trans_tick(
        input bit rst, input byte unsigned op, input bit valid_i, last_i,
        input `SC_TRANS_DATA data_i, input bit ready_i,
        output bit ready_o, valid_o, last_o, output `SC_TRANS_DATA data_o);

    // A paused receiver has no autonomous state transitions. Avoid DPI on
    // idle cycles, including long stretches of GEMM with no P5 traffic.
    always @(posedge clk) if (reset || in_valid || out_valid) begin
        bit accept, valid, last;
        `SC_TRANS_DATA data;
        sc_trans_tick(reset, mode, in_valid, in_last, in_data, out_ready, accept, valid, last, data);
        in_ready <= accept;
        out_valid <= valid;
        out_last <= last;
        out_data <= data;
    end

`ifdef NPU_SC_LOCKSTEP
    logic r_ready, r_valid, r_last;
    logic [63:0] r_data;
    // Keep unsupported inputs out of the shadow so the diagnostic below
    // wins over the RTL's generic mode assertion.
    rtl_flexcross_trans reference (
        .in_valid(in_valid && mode <= 3),
        .in_ready(r_ready), .out_valid(r_valid), .out_last(r_last), .out_data(r_data), .*);
    always @(posedge clk) if (!reset) begin
        if (mode > 3)
            $fatal(1, "SC-only TRANS modes require a build without RTL lockstep");
        if (in_ready !== r_ready || out_valid !== r_valid ||
                (out_valid && {out_last,out_data} !== {r_last,r_data}))
            $fatal(1, "SystemC TRANS mismatch at %t", $time);
    end
`endif
endmodule

`undef SC_TRANS_DATA
