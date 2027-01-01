`ifdef NPU_QUEUE5
// P5. One complete permutation block per 1 KiB slot. In copy mode each
// block is a single flit, giving a two-entry FIFO. Fill bypasses P5.
module queue5_trans (
    input logic clk, reset,
    input logic [7:0] mode,
    input logic in_valid, in_last,
    input logic [255:0] in_data,
    output logic in_ready,
    output logic out_valid, out_last,
    output logic [255:0] out_data,
    input logic out_ready
);
    wire pack4 = mode>=4 && mode<=35;
    wire [5:0] beats = pack4 ? 6'(mode-3) : mode==1 ? 6'd2 : 6'd1;
    logic [4:0] rx, tx;
    logic [1:0] used, tail;
    logic head;
    wire slot = head ^ used[0];
    assign in_ready = used < 2;
    assign out_valid = used != 0;
    wire push = in_valid && in_ready;
    wire pop = out_valid && out_ready;
    wire end_rx = 6'(rx)+1'b1 == beats;
    wire end_tx = 6'(tx)+1'b1 == beats;
    assign out_last = out_valid && end_tx && tail[head];
    always_ff @(posedge clk) begin
        if (reset) begin
            rx <= 0;
            tx <= 0;
            used <= 0;
            head <= 0;
        end else begin
            if (push) begin
                rx <= end_rx ? 0 : rx+1'b1;
                if (end_rx) tail[slot] <= in_last;
            end
            if (pop) begin
                tx <= end_tx ? 0 : tx+1'b1;
                if (end_tx) head <= !head;
            end
            case ({push && end_rx,pop && end_tx})
                2'b10: used <= used+1'b1;
                2'b01: used <= used-1'b1;
                default: ;
            endcase
        end
    end

    // Each incoming beat contains four 8-byte words. Partition the slot
    // by source row AND input lane. Thus a write never needs two ports
    // per slice, even if the beat straddles a row boundary. On output,
    // gather one word from each of four rows for the [4,K] -> [K,4] pack.
    // A row spans <=32 words, so the low 5 bits of the word number suffice
    // within a row. Other modes read whole beats from rows 0 and 1.
    wire [7:0] row_words = pack4 ? 8'(beats) : 8'd4;
    wire [3:0][3:0][63:0] slices;
    wire [3:0][63:0] row_data;
    for (genvar row=0; row<4; row++) begin : rows
        wire [7:0] base = row_words*8'(row);

        wire [4:0] idx = base[4:0]+(pack4 ? tx : 5'd0);
        for (genvar lane=0; lane<4; lane++) begin : lanes
            wire [7:0] word_idx = {1'b0,rx,2'(lane)};
            wire wr = push && (word_idx-base)<row_words;
            logic [63:0] mem [0:15];
            always_ff @(posedge clk)
                if (wr) mem[{slot,rx[2:0]}] <= in_data[64*lane+:64];
            assign slices[row][lane] = mem[{head,idx[4:2]}];
        end
        assign row_data[row] = slices[row][idx[1:0]];
    end

    wire [511:0] block = {slices[1],slices[0]};
    wire [255:0] transpose, join_tiles, split_tiles, interleave;
    for (genvar i=0; i<32; i++) begin : permute
        localparam int T = (i%8)*8 + i/8;
        localparam int J = (i/4%2)*16 + (i/8)*4 + i%4;
        localparam int S = (i/4%4)*8 + (i/16)*4 + i%4;
        assign transpose[8*i+:8] = tx[0] ? block[8*(T+4)+:8] : block[8*T+:8];
        assign join_tiles[8*i+:8] = block[8*J+:8];
        assign split_tiles[8*i+:8] = block[8*S+:8];
        assign interleave[8*i+:8] = row_data[i%4][8*(i/4)+:8];
    end
    always_comb begin
        case (mode)
            1: out_data = transpose;
            2: out_data = join_tiles;
            3: out_data = split_tiles;
            36: out_data = block[255:0];
            default: out_data = interleave;
        endcase
    end

`ifndef SYNTHESIS
    logic [7:0] op;
    always @(posedge clk) if (!reset) begin
        if (push) begin
            op <= mode;
            assert (mode>=1 && mode<=36);
            assert (!in_last || end_rx);
        end
        if (rx!=0 || out_valid) assert (mode==op);
        assert (used <= 2);
    end
`endif
endmodule
`endif
