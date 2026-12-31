// The two instances share stimuli. Compare valid signals even under stalls.
module crossbar_diff (
    input logic clk, reset,
    input logic [5:0] in_valid, in_last, out_ready,
    input logic [5:0][2:0] in_dest,
    input logic [5:0][127:0] in_data,
    output logic [5:0] in_ready,
    output logic busy
);
    logic [5:0] out_valid, out_last, sc_ready, sc_valid, sc_last;
    logic [5:0][2:0] out_src, sc_src;
    logic [5:0][127:0] out_data, sc_data;
    logic sc_busy;
    npu_flexcross #(.PORTS(6)) reference (.*);
    systemc_flexcross model (.in_ready(sc_ready), .out_valid(sc_valid),
        .out_last(sc_last), .out_src(sc_src), .out_data(sc_data), .busy(sc_busy), .*);

    always @(posedge clk) begin
        if (in_ready != sc_ready || out_valid != sc_valid || (!reset && busy != sc_busy))
            $fatal(1, "handshake divergence at %t", $time);
        for (int j=0; j<6; j++) if (out_valid[j]) begin
            if (out_src[j] != sc_src[j] || out_last[j] != sc_last[j] || out_data[j] != sc_data[j])
                $fatal(1, "output %0d divergence at %t", j, $time);
        end
    end
endmodule
