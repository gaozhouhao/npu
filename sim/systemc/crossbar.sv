// Simulation adapter for the SystemC queued crossbar. Sample the same
// pre-edge input bundle as the endpoints and publish in the NBA region.
module npu_flexcross #(
    parameter int unsigned PORTS = 6,
    parameter int unsigned DATA_WIDTH = 128,
    parameter int unsigned DEPTH = 4,
    localparam int unsigned IW = PORTS > 1 ? $clog2(PORTS) : 1
) (
    input  logic clk, reset,
    input  logic [PORTS-1:0] in_valid, in_last,
    output logic [PORTS-1:0] in_ready,
    input  logic [PORTS-1:0][IW-1:0] in_dest,
    input  logic [PORTS-1:0][DATA_WIDTH-1:0] in_data,
    output logic [PORTS-1:0] out_valid, out_last,
    input  logic [PORTS-1:0] out_ready,
    output logic [PORTS-1:0][DATA_WIDTH-1:0] out_data,
    output logic [PORTS-1:0][IW-1:0] out_src,
    output logic busy
);
`ifdef NPU_VAE
    localparam int FLIT_BITS=288;
`else
    localparam int FLIT_BITS=128;
`endif
    initial if (PORTS != 6 || DATA_WIDTH != FLIT_BITS || DEPTH != 4)
        $fatal(1, "SystemC crossbar requires six matching ports and depth 4");

    import "DPI-C" function void sc_crossbar_tick(
        input bit rst,
        input int unsigned valid_i, last_i, dest_i,
        input bit [6*FLIT_BITS-1:0] data_i,
        input int unsigned ready_i,
        output longint unsigned credit_o,
        output int unsigned valid_o, last_o, src_o,
        output bit [6*FLIT_BITS-1:0] data_o,
        output bit busy_o
    );

    logic [PORTS-1:0][PORTS-1:0] credits;
    logic [PORTS-1:0] valid_q;
    // Rebind just P3 in the event harness. Payloads use the same switch
    // queues, credits, packet locks and L1M/DDR backpressure as P1.
`ifdef NPU_VAE
    wire [5:0] valid_in=in_valid, last_in=in_last, ready_out=out_ready;
    wire [5:0][FLIT_BITS-1:0] data_in=in_data;
    wire [5:0][2:0] dest_in=in_dest;
`elsif NPU_SC_EVENTS
    wire [2:0] add_dest = sc_ports::add_cmd.c_base[63] ? 3'd4 : 3'd0;
    wire [5:0] valid_in = {in_valid[5:4],sc_ports::wr.tvalid,in_valid[2:0]};
    wire [5:0] last_in = {in_last[5:4],sc_ports::wr.tlast,in_last[2:0]};
    wire [5:0][2:0] dest_in = {in_dest[5:4],add_dest,in_dest[2:0]};
    wire [5:0][127:0] data_in = {in_data[5:4],56'd0,sc_ports::wr.tkeep,sc_ports::wr.tdata,in_data[2:0]};
    wire [5:0] ready_out = {out_ready[5:4],sc_ports::rx_ready,out_ready[2:0]};
    assign sc_ports::tx_ready = in_ready[3];
    assign sc_ports::p4_src = out_src[4];
    assign sc_ports::rx_valid = out_valid[3];
    assign sc_ports::rx_last = out_last[3];
    assign sc_ports::rx_data = out_data[3][65:0];
`else
    wire [5:0] valid_in=in_valid, last_in=in_last, ready_out=out_ready;
    wire [5:0][2:0] dest_in=in_dest;
    wire [5:0][127:0] data_in=in_data;
`endif
    for (genvar i=0; i<PORTS; ++i)
        assign in_ready[i] = !reset && 32'(dest_in[i]) < PORTS && credits[i][dest_in[i]];
    assign out_valid = reset ? '0 : valid_q;

    always @(posedge clk) begin
        longint unsigned credit_mask;
        int unsigned v, l, s;
        bit [6*FLIT_BITS-1:0] data;
        bit occupied;
        sc_crossbar_tick(reset, 32'(valid_in), 32'(last_in), 32'(dest_in),
                         data_in, 32'(ready_out), credit_mask, v, l, s, data, occupied);
        credits <= credit_mask[35:0];
        valid_q <= v[5:0];
        out_last <= l[5:0];
        out_src <= s[17:0];
        out_data <= data;
        busy <= occupied;
    end

`ifdef NPU_SC_LOCKSTEP
    logic [5:0] r_ready, r_valid, r_last;
    logic [5:0][2:0] r_src;
    logic [5:0][FLIT_BITS-1:0] r_data;
    logic r_busy;
    rtl_npu_flexcross #(.PORTS(6), .DATA_WIDTH(FLIT_BITS)) reference (
        .in_ready(r_ready), .out_valid(r_valid), .out_last(r_last),
        .out_data(r_data), .out_src(r_src), .busy(r_busy), .*);
    always @(posedge clk) if (!reset) begin
        if ({in_ready,out_valid,busy} !== {r_ready,r_valid,r_busy})
            $fatal(1, "SystemC switch handshake mismatch at %t", $time);
        for (int j=0; j<6; j++) if (out_valid[j] &&
            {out_data[j],out_src[j],out_last[j]} !== {r_data[j],r_src[j],r_last[j]})
            $fatal(1, "SystemC switch port %0d mismatch at %t", j,$time);
    end
`endif
endmodule
