// One aligned AXI32 INCR burst in, one aligned AXI64 INCR burst out.
// Legal input bursts are word aligned and do not cross a 4 KiB boundary.
// No merging across AWs: every original request still has its own B response.
module axi_write_width_adapter #(
    parameter int unsigned ADDR_WIDTH = 64,
    parameter int unsigned ID_WIDTH = 1
) (
    input  logic clk,
    input  logic reset,
    input  logic [ID_WIDTH-1:0] s_awid,
    input  logic [ADDR_WIDTH-1:0] s_awaddr,
    input  logic [7:0] s_awlen,
    input  logic [2:0] s_awsize,
    input  logic [1:0] s_awburst,
    input  logic s_awvalid,
    output logic s_awready,
    input  logic [31:0] s_wdata,
    input  logic [3:0] s_wstrb,
    input  logic s_wlast,
    input  logic s_wvalid,
    output logic s_wready,
    output logic [ID_WIDTH-1:0] s_bid,
    output logic [1:0] s_bresp,
    output logic s_bvalid,
    input  logic s_bready,
    output logic [ID_WIDTH-1:0] m_awid,
    output logic [ADDR_WIDTH-1:0] m_awaddr,
    output logic [7:0] m_awlen,
    output logic [2:0] m_awsize,
    output logic [1:0] m_awburst,
    output logic m_awvalid,
    input  logic m_awready,
    output logic [63:0] m_wdata,
    output logic [7:0] m_wstrb,
    output logic m_wlast,
    output logic m_wvalid,
    input  logic m_wready,
    input  logic [ID_WIDTH-1:0] m_bid,
    input  logic [1:0] m_bresp,
    input  logic m_bvalid,
    output logic m_bready
);
    logic active_q, aw_pending_q, data_pending_q;
    logic [ID_WIDTH-1:0] id_q;
    logic [ADDR_WIDTH-1:0] addr_q;
    logic [7:0] len_q, words_left_m1_q;
    logic [7:0] last_beat_index;
    logic upper_q, last_word, emit_beat, wait_response;
    logic [31:0] low_data_q;
    logic [3:0] low_strb_q;

    // The 9-bit index handles a 256-word burst starting in the upper lane.
    // Bypass AW if accepted immediately, otherwise hold it independently of W.
    assign last_beat_index = 8'(({1'b0, s_awlen} + {8'd0, s_awaddr[2]}) >> 1);
    assign s_awready = !reset && !active_q;
    assign m_awvalid = !reset && (active_q ? aw_pending_q : s_awvalid);
    assign m_awid = active_q ? id_q : s_awid;
    assign m_awaddr = active_q ? addr_q : {s_awaddr[ADDR_WIDTH-1:3], 3'b000};
    assign m_awlen = active_q ? len_q : last_beat_index;
    assign m_awsize = 3'd3;
    assign m_awburst = 2'b01;

    // Store only the lower word of a pair. An upper word or a lone final
    // lower word can pass straight through. The source holds it during stalls.
    assign last_word = (words_left_m1_q == 0);
    assign emit_beat = upper_q || last_word;
    assign s_wready = data_pending_q && (!emit_beat || m_wready);
    assign m_wvalid = data_pending_q && emit_beat && s_wvalid;
    assign m_wlast = last_word;
    assign m_wdata = upper_q ? {s_wdata, low_data_q} : {32'd0, s_wdata};
    assign m_wstrb = upper_q ? {s_wstrb, low_strb_q} : {4'd0, s_wstrb};

    assign wait_response = active_q && !aw_pending_q && !data_pending_q;
    assign s_bid = m_bid;
    assign s_bresp = m_bresp;
    assign s_bvalid = wait_response && m_bvalid;
    assign m_bready = wait_response && s_bready;

    always_ff @(posedge clk) begin
        if (reset) begin
            active_q <= 1'b0;
            aw_pending_q <= 1'b0;
            data_pending_q <= 1'b0;
            id_q <= '0;
            addr_q <= '0;
            len_q <= '0;
            words_left_m1_q <= '0;
            upper_q <= 1'b0;
            low_data_q <= '0;
            low_strb_q <= '0;
        end else if (s_awvalid && s_awready) begin
            active_q <= 1'b1;
            aw_pending_q <= !m_awready;
            data_pending_q <= 1'b1;
            id_q <= s_awid;
            addr_q <= {s_awaddr[ADDR_WIDTH-1:3], 3'b000};
            len_q <= last_beat_index;
            words_left_m1_q <= s_awlen;
            upper_q <= s_awaddr[2];
            low_data_q <= '0;
            low_strb_q <= '0;
        end else begin
            if (m_awvalid && m_awready)
                aw_pending_q <= 1'b0;
            if (s_wvalid && s_wready) begin
                upper_q <= !upper_q;
                words_left_m1_q <= words_left_m1_q - 8'd1;
                if (last_word)
                    data_pending_q <= 1'b0;
                if (!emit_beat) begin
                    low_data_q <= s_wdata;
                    low_strb_q <= s_wstrb;
                end
            end
            if (s_bvalid && s_bready)
                active_q <= 1'b0;
        end
    end

`ifndef SYNTHESIS
    always @(posedge clk) begin
        if (!reset && s_awvalid && s_awready) begin
            if (s_awsize != 3'd2 || s_awburst != 2'b01 || s_awaddr[1:0] != 0)
                $fatal(1, "Expected word-aligned AXI32 INCR write");
            if ({1'b0, s_awaddr[11:0]} + {3'd0, s_awlen, 2'd0} >= 13'd4096)
                $fatal(1, "AXI32 write crosses a 4 KiB boundary");
        end
        if (!reset && s_wvalid && s_wready && (s_wlast != last_word))
            $fatal(1, "AXI32 WLAST disagrees with AWLEN");
    end
`else
    // Only word-aligned INCR transfers are supported. AWLEN determines WLAST.
    wire _unused_protocol_checks = &{1'b0, s_awaddr[1:0], s_awsize, s_awburst, s_wlast};
`endif
endmodule
