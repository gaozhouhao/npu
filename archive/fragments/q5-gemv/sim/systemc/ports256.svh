    // [255:0] payload, [287:256] byte enables, [290:288] read status.
    // Only compute ports use narrow streams. Collect one packet at a time
    // and hold the destination until a stalled final slice is accepted.
    wire [5:0] valid_in, last_in, ready_out;
    wire [5:0][2:0] dest_in;
    wire [5:0][319:0] data_in;
    logic [5:0][319:0] head;
    logic [5:0] tail;
    assign sc_ports::p1_beat = head[1][287:0];
    assign sc_ports::p4_src = out_src[4];
    assign sc_ports::rx_valid = out_valid[3];
    assign sc_ports::rx_last = out_last[3];
    assign sc_ports::rx_data = out_data[3][65:0];
    assign sc_ports::tx_ready = in_ready[3];
    for (genvar p=0; p<6; p++) begin : ports
        wire credit_ok = !reset && dest_in[p]<6 && credits[p][dest_in[p]];
        if (p==0 || p>=4) begin : native
            assign valid_in[p] = in_valid[p];
            assign last_in[p] = in_last[p];
            assign data_in[p] = in_data[p];
            assign dest_in[p] = in_dest[p];
            assign in_ready[p] = credit_ok;
            assign out_last[p] = tail[p];
            assign out_data[p] = head[p];
            assign ready_out[p] = out_ready[p];
        end else begin : compute
            wire offer = p==3 ? sc_ports::wr.tvalid : in_valid[p];
            wire last = p==3 ? sc_ports::wr.tlast : in_last[p];
            wire [71:0] word_data = p==3 ? {sc_ports::wr.tkeep,sc_ports::wr.tdata} : in_data[p][71:0];
            wire [2:0] target = p==3 ? (sc_ports::add_cmd.c_base[63] ? 3'd4 : 3'd0) : in_dest[p];
            logic [1:0] index_q, slice_q;
            logic [255:0] data_q;
            logic [31:0] mask_q;
            logic [2:0] dest_q;
            logic full_q, last_q;
            assign in_ready[p] = !reset && (!full_q || credit_ok);
            assign data_in[p] = {32'd0,mask_q,data_q};
            assign dest_in[p] = dest_q;
            assign last_in[p] = last_q;
            assign valid_in[p] = full_q;

            wire consume = p==3 ? sc_ports::rx_ready : out_ready[p];
            wire final_slice = (p==1 && (sc_ports::matrix_wide || sc_ports::dot_wide)) || &slice_q ||
                               !head[p][256 + 8*(32'(slice_q)+1)];
            assign ready_out[p] = consume && final_slice;
            assign out_last[p] = tail[p] && final_slice;
            assign out_data[p] = {253'd0,head[p][290:288],head[p][64*slice_q+:64]};
            always @(posedge clk) begin
                if (reset) begin
                    slice_q <= 0;
                    index_q <= 0;
                    full_q <= 0;
                    mask_q <= 0;
                end else begin
                    if (out_valid[p] && consume) begin
                        assert (&head[p][256+8*slice_q+:8]);
                        slice_q <= final_slice ? 0 : slice_q+1'b1;
                    end
                    if (full_q && credit_ok) full_q <= 0;
                    if (offer && in_ready[p]) begin
                        assert (index_q == 0 || target == dest_q);
                        assert (last || &word_data[71:64]);
                        data_q[64*index_q+:64] <= word_data[63:0];
                        mask_q <= (index_q==0 ? 32'b0 : mask_q) | (32'(word_data[71:64]) << (8*index_q));
                        dest_q <= target;
                        last_q <= last;
                        full_q <= last || &index_q;
                        index_q <= last ? 0 : index_q+1'b1;
                    end
                end
            end
        end
    end
