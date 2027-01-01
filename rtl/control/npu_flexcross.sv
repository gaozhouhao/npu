// Single-hop, lossless crosspoint-queued switch. A free entry is one
// credit. Sources may advance after a beat is enqueued, independently of
// other destinations. Each output preserves packets across stalls and gaps.
module npu_flexcross #(
    parameter int unsigned PORTS = 7,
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
    localparam int PW = DEPTH > 1 ? $clog2(DEPTH) : 1;
    localparam int CW = $clog2(DEPTH+1);
    typedef logic [IW-1:0] port_t;
    typedef logic [PW-1:0] ptr_t;
    function automatic ptr_t advance(input ptr_t p);
        return p == ptr_t'(DEPTH-1) ? '0 : p+1'b1;
    endfunction

    logic [PORTS-1:0] credits [PORTS];
    logic [PORTS-1:0] occupied;
    assign busy = |occupied;
    for (genvar i=0; i<PORTS; i++) begin : g_input
        assign in_ready[i] = !reset && 32'(in_dest[i]) < PORTS && credits[i][in_dest[i]];
    end

    for (genvar j=0; j<PORTS; j++) begin : g_output
        logic [PORTS-1:0] present;
        logic [DATA_WIDTH:0] head [PORTS];
        port_t first, select;
        logic locked;
        wire take = out_valid[j] && out_ready[j];

        for (genvar i=0; i<PORTS; i++) begin : g_fifo
            logic [DATA_WIDTH:0] mem [DEPTH];
            ptr_t wr, rd;
            logic [CW-1:0] count;
            wire push = in_valid[i] && in_ready[i] && in_dest[i] == port_t'(j);
            wire pop = take && select == port_t'(i);
            assign credits[i][j] = count < CW'(DEPTH);
            assign present[i] = count != 0;
            assign head[i] = mem[rd];
            always_ff @(posedge clk) begin
                if (reset) begin
                    wr <= '0;
                    rd <= '0;
                    count <= '0;
                end else begin
                    if (push) begin
                        mem[wr] <= {in_last[i], in_data[i]};
                        wr <= advance(wr);
                    end
                    if (pop) rd <= advance(rd);
                    if (push != pop) count <= push ? count+1'b1 : count-1'b1;
                end
            end
        end

        // Keep the current grant even when its first beat is backpressured.
        // Only a successful tail transfer moves the round-robin cursor.
        always_comb begin
            select = first;
            for (int offset=PORTS-1; offset>=0; offset--) begin
                int unsigned idx;
                idx = 32'(first) + offset;
                if (idx >= PORTS) idx = idx-PORTS;
                if (!locked && present[idx]) select = port_t'(idx);
            end
        end
        assign occupied[j] = locked || |present;
        assign out_valid[j] = !reset && present[select];
        assign out_src[j] = select;
        assign {out_last[j], out_data[j]} = head[select];
        always_ff @(posedge clk) begin
            if (reset) begin
                first <= '0;
                locked <= 0;
            end else if (out_valid[j]) begin
                if (take && out_last[j]) begin
                    first <= select == port_t'(PORTS-1) ? '0 : select+1'b1;
                    locked <= 0;
                end else begin
                    first <= select;
                    locked <= 1;
                end
            end
        end
    end
endmodule
