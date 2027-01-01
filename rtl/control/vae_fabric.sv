// Six-port switch with a native 256-bit P3 and 32 sideband bits. The
// AXI64/L1M64 compatibility endpoints own the width conversion. Keep the
// existing read aligner on their side of the switch, before coalescing.
// Other clients retain their original packet format, length and routing.
module vae_fabric (
    input logic clk, reset,
    input logic [5:0] in_valid, in_last, out_ready,
    input logic [5:0][2:0] in_dest,
    input logic [5:0][127:0] in_data,
    output logic [5:0] in_ready, out_valid, out_last,
    output logic [5:0][2:0] out_src,
    output logic [5:0][127:0] out_data,
    output logic busy,

    input npu_idma_pkg::rd_cmd_t vrd,
    output vae_pkg::rd_ret_t vret,
    input vae_pkg::wr_cmd_t vwr,
    output npu_idma_pkg::wr_ret_t vack,
    output npu_idma_pkg::rd_cmd_t rd,
    input npu_idma_pkg::rd_ret_t rd_ret,
    output npu_idma_pkg::wr_cmd_t wr,
    input npu_idma_pkg::wr_ret_t wr_ret,

    // Raw 64-bit words to the shared aligner, not a second P3 link.
    output logic raw_valid, raw_last,
    output logic [65:0] raw_data,
    input logic raw_ready
);
    localparam int P3=3;
    logic [5:0] valid_i, ready_i, last_i, valid_o, ready_o, last_o;
    logic [5:0][2:0] dest;
    logic [5:0][287:0] data_i, data_o;
    npu_flexcross #(.PORTS(6), .DATA_WIDTH(288)) u_flexcross (
        .clk, .reset, .busy, .in_valid(valid_i), .in_ready(ready_i),
        .in_last(last_i), .in_dest(dest), .in_data(data_i),
        .out_valid(valid_o), .out_ready(ready_o), .out_last(last_o),
        .out_src, .out_data(data_o)
    );

    logic from_local, to_local, read_active;
    logic [1:0] part;
    logic [191:0] partial;
    wire [2:0] source = from_local ? 4 : 0;
    wire pack = part == 3 || rd_ret.tlast;
    wire [255:0] assembled = {rd_ret.tdata,partial} >> {~part,6'b0};
    assign rd.req_valid = vrd.req_valid;
    assign rd.req_addr = vrd.req_addr;
    assign rd.req_bytes = vrd.req_bytes;
    // Reserve a switch credit before consuming any word of a flit. This
    // keeps ready independent of the iDMA tail and response paths.
    assign rd.tready = read_active && ready_i[source];
    assign raw_valid = read_active && in_valid[source] && in_dest[source] == 3;
    assign raw_data = in_data[source][65:0];
    assign raw_last = in_last[source];
    assign vret.req_ready = rd_ret.req_ready;
    assign vret.tvalid = valid_o[P3];
    assign vret.tlast = last_o[P3];
    assign vret.tdata = data_o[P3][255:0];
    assign vret.error = data_o[P3][256];

    always_ff @(posedge clk) begin
        if (reset) begin
            read_active <= 0;
            from_local <= 0;
            to_local <= 0;
            part <= 0;
        end else begin
            if (vrd.req_valid && rd_ret.req_ready) begin
                from_local <= vrd.req_addr[63];
                read_active <= 1;
            end
            if (vwr.req_valid && wr_ret.req_ready) to_local <= vwr.req_addr[63];
            if (rd_ret.tvalid && rd.tready) begin
                if (rd_ret.tlast) read_active <= 0;
                part <= pack ? 0 : part+1'b1;
                partial <= {rd_ret.tdata,partial[191:64]};
            end
        end
    end

    // Write address/responses use the ordinary ownership arbiter. The
    // payload traverses the switch once and is split at the chosen sink.
    assign wr.req_valid = vwr.req_valid;
    assign wr.req_addr = vwr.req_addr;
    assign wr.req_bytes = vwr.req_bytes;
    assign wr.rsp_ready = vwr.rsp_ready;
    assign wr.tvalid = vwr.tvalid;
    assign {wr.tdata,wr.tkeep,wr.tlast} = '0;
    assign vack.req_ready = wr_ret.req_ready;
    assign vack.rsp_valid = wr_ret.rsp_valid;
    assign vack.rsp_error = wr_ret.rsp_error;
    assign vack.tready = ready_i[P3];

    for (genvar i=0; i<6; i++) begin : ports
        if (i == P3) begin
            assign valid_i[i] = vwr.tvalid;
            assign last_i[i] = vwr.tlast;
            assign dest[i] = to_local ? 4 : 0;
            assign data_i[i] = {vwr.tkeep,vwr.tdata};
            assign in_ready[i] = ready_i[i];
            assign ready_o[i] = vrd.tready;
            assign out_valid[i] = raw_valid;
            assign out_last[i] = raw_last;
            assign out_data[i] = 128'(raw_data);
        end else if (i == 0 || i == 4) begin : memory
            // The response aligner may flush a final half word after the
            // physical tail. Its owner remains locked until that handshake.
            wire reading = source == i && read_active;
            assign valid_i[i] = reading ? rd_ret.tvalid && pack : in_valid[i];
            assign last_i[i] = reading ? rd_ret.tlast : in_last[i];
            assign dest[i] = reading ? 3 : in_dest[i];
            assign data_i[i] = reading ? {31'b0,rd_ret.error,assembled} : 288'(in_data[i]);
            assign in_ready[i] = reading ? raw_ready : ready_i[i];

            logic [1:0] sub;
            wire writing = out_src[i] == 3;
            wire [31:0] keep = data_o[i][287:256] >> (8*sub);
            wire final_word = !writing || keep[31:8] == 0;
            assign out_valid[i] = valid_o[i];
            assign out_last[i] = last_o[i] && final_word;
            assign out_data[i] = writing ? {56'b0,keep[7:0],data_o[i][64*sub+:64]} :
                                           data_o[i][127:0];
            assign ready_o[i] = out_ready[i] && final_word;
            always_ff @(posedge clk) begin
                if (reset) sub <= 0;
                else if (valid_o[i] && out_ready[i]) sub <= final_word ? 0 : sub+1'b1;
            end
        end else begin
            assign valid_i[i] = in_valid[i];
            assign last_i[i] = in_last[i];
            assign dest[i] = in_dest[i];
            assign data_i[i] = 288'(in_data[i]);
            assign in_ready[i] = ready_i[i];
            assign out_valid[i] = valid_o[i];
            assign out_last[i] = last_o[i];
            assign out_data[i] = data_o[i][127:0];
            assign ready_o[i] = out_ready[i];
        end
    end
endmodule
