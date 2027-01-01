`ifdef NPU_PROGRAM
// P5: a single aligned block is sufficient for all three permutations.
// The switch holds the input packet while we emit each completed block.
module flexcross_trans (
    input logic clk, reset,
    input logic [7:0] mode,
    input logic in_valid, in_last,
    input logic [63:0] in_data,
    output logic in_ready,
    output logic out_valid, out_last,
    output logic [63:0] out_data,
    input logic out_ready
);
    logic [7:0][63:0] words;
    logic [2:0] index_q;
    logic tail_q, emitting;
    wire last_word = index_q == (mode == 1 ? 3'd7 : 3'd3);
    assign in_ready = !emitting;
    assign out_valid = emitting;
    assign out_last = tail_q && last_word;
    always_comb begin
        case (mode)
            1: for (int i=0; i<8; i++)
                out_data[8*i+:8] = words[i][8*index_q+:8];
            // A[0..3], B[0..3] -> (A0,B0), ... (A3,B3).
            2: out_data = {words[{2'b01,index_q[1]}][32*index_q[0]+:32],
                           words[{2'b00,index_q[1]}][32*index_q[0]+:32]};
            default: out_data = {words[{1'b0,index_q[0],1'b1}][32*index_q[1]+:32],
                                 words[{1'b0,index_q[0],1'b0}][32*index_q[1]+:32]};
        endcase
    end
    always_ff @(posedge clk) begin
        if (reset) begin
            index_q <= 0;
            emitting <= 0;
            tail_q <= 0;
        end else if (in_valid && in_ready) begin
            words[index_q] <= in_data;
            index_q <= last_word ? 0 : index_q+1'b1;
            if (last_word) begin
                emitting <= 1;
                tail_q <= in_last;
            end
        end else if (out_valid && out_ready) begin
            index_q <= last_word ? 0 : index_q+1'b1;
            if (last_word) emitting <= 0;
        end
    end
`ifndef SYNTHESIS
    always @(posedge clk) if (!reset && in_valid && in_ready)
        assert (mode inside {1,2,3} && (!in_last || last_word));
`endif
endmodule
`endif
