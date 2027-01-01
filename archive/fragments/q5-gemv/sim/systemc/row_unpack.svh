    // Matrix descriptors count 8-byte units. A coalesced 32-byte flit
    // may end in the next lane. Retain at most three units and issue one
    // SRAM write per cycle, without splitting the original DMA request.
    logic [191:0] carry_q;
    logic [1:0] held_q;
    logic [31:0] left_q;
    wire unpack = packed_rows && |row_words[1:0];
    wire [2:0] take = left_q >= 4 ? 3'd4 : left_q[2:0];
    wire buffered = unpack && {1'b0,held_q} >= take && take != 0;
    wire [2:0] incoming = buffered ? 0 : 3'($countones(sc_ports::p1_beat[287:256]) >> 3);
    wire [447:0] joined = 448'(carry_q) |
        (buffered ? '0 : (448'(rd_data) << (64*held_q)));
    assign rd_data_ready = reader_out_ready && !buffered;
    assign reader_out_valid = rd_data_valid || buffered;
    assign reader_out_data = unpack ?
        joined[255:0] & ('1 >> (64*(4-32'(take)))) : rd_data;

    always_ff @(posedge clk) begin
        if (reset || reader_start) begin
            left_q <= row_words;
            held_q <= 0;
            carry_q <= 0;
        end else if (unpack && reader_out_valid && reader_out_ready) begin
            assert (incoming + {1'b0,held_q} >= take);
            held_q <= 2'({1'b0,held_q} + incoming - take);
            carry_q <= 192'(joined >> (64*take));
            left_q <= left_q == 32'(take) ? row_words : left_q - 32'(take);
        end
    end
