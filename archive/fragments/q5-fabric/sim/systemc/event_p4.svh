    // SC event platform only. P0, P4 and P5 retain the ordinary packet
    // interfaces. The transaction owners and packet cursors live in l1m.cpp.
    import npu_idma_pkg::*;
    import program_pkg::*;
    localparam int DMA=0, MEM=1, TRANS=2;
    localparam logic [2:0] P0=0, P4=4, P5=5;
    wire load = move.opcode == I_LOAD;
    wire store = move.opcode == I_STORE;
    wire transform = move.opcode == I_TRANS;
    wire [2:0] compute_port = sc_ports::read_add ? 3'd3 : read_port;
    wire compute_local = pick ? sc_ports::add_cmd.c_base[63] : local_write;
    wire compute_read = aux_valid && aux_addr[63];
    wire compute_write = compute_local && request.req_valid;

    import "DPI-C" pure function longint unsigned sc_p4_grants(
        input int unsigned op, mode, size, read_end, write_end, count, flags,
        input bit sharing, compute_rd, compute_wr, payload);
    import "DPI-C" function void sc_p4_tick(
        input bit rst, done, error, fill, dma_req, store_req, read_req, input int unsigned read_grant,
        input bit write_req, input int unsigned write_grant,
        input bit beat, response_valid, input int unsigned size,
        output int unsigned flags, read_end, write_end, count);
    int unsigned state, fetched, reserved, sent;
    wire read_move = state[0];
    wire write_move = state[1];
    wire load_issued = state[3], store_issued = state[4];
    wire dma_valid, dma_ready, dma_last, trans_valid, trans_last;
    // P5 zero generator uses the normal packet grants and backpressure.
    wire fill = transform && move.mode == 8'd37;
    wire perm_valid, perm_last;
    localparam int BUS = $bits(rdata), BYTES = BUS/8;
    wire [BUS-1:0] stream_data, trans_data;
    wire [31:0] remaining = move.nbytes-sent;
    wire [BYTES-1:0] move_keep = remaining>=BYTES ? '1 : {BYTES{1'b1}} >> (BYTES-remaining);
    wire move_tail = remaining<=BYTES;
    wire [ID_WIDTH-1:0] stream_id;
    wire [1:0] stream_resp;
    rd_cmd_t rd;
`ifdef NPU_SC_256
    sc_ports::wide_read_t rd_ack;
    sc_ports::wide_write_t mem_wr;
    wire [31:0] dma_keep;
`else
    rd_ret_t rd_ack;
    wr_cmd_t mem_wr;
`endif
    wr_ret_t mem_ack;
    assign trans_valid = fill ? sent < move.nbytes : perm_valid;
    assign trans_last = fill ? move_tail : perm_last;
    wire [63:0] grants = sc_p4_grants(32'(move.opcode),32'(move.mode),move.nbytes,
        fetched,reserved,sent,state,sc_ports::shared_p4,compute_read,compute_write,
        load ? dma_valid : trans_valid);
    wire [31:0] rd_size = grants[31:0], wr_size = grants[63:32];
    wire grant_rd = |rd_size;
    wire grant_wr = |wr_size;
    wire allow_move;

    // DDR LOAD remains a single request. Only its switch packets may split.
    npu_idma_read #(.ID_WIDTH(ID_WIDTH)) reader (
        .clk, .reset, .req_valid(load ? !load_issued : aux_valid && !aux_addr[63]),
        .req_ready(dma_ready), .req_addr(load ? move.src : aux_addr),
        .req_len(load ? (move.nbytes >> 3)-1 : aux_len), .req_id('0),
        .tvalid(dma_valid), .tready(tx_ready[DMA] && (!load || allow_move)),
`ifdef NPU_SC_256
        .tkeep(dma_keep),
`endif
        .tlast(dma_last), .tdata(stream_data), .stream_id, .stream_resp,
        .araddr, .arlen, .arid, .arvalid, .arready, .rready, .rvalid, .rlast, .rid, .rdata, .rresp
    );
    assign fetch_ready = aux_addr[63] ? !grant_rd && rd_ack.req_ready : !load && dma_ready;
    // Both SRAM request-ready signals depend only on the registered port
    // state. Keep requests upstream until the port can accept a new owner.
    assign rd.req_valid = rd_ack.req_ready && (grant_rd || compute_read);
    assign rd.req_addr = grant_rd ? move.src+64'(fetched) : {1'b0,aux_addr[62:0]};
    assign rd.req_bytes = grant_rd ? rd_size : (aux_len+1)<<3;
    assign rd.tready = tx_ready[MEM];
    program_l1m #(.BANKS(BANKS), .BANK_BYTES(BANK_BYTES)) memory (
        .clk, .reset, .rd, .rd_ack, .wr(mem_wr), .wr_ack(mem_ack)
    );
    assign tx_valid[MEM] = rd_ack.tvalid;
    assign tx_last[MEM] = rd_ack.tlast && (!read_move || fetched==move.nbytes);
    assign tx_dest[MEM] = read_move ? (store ? P0 : P5) : compute_port;
`ifdef NPU_SC_256
    assign tx_data[MEM] = {29'b0,1'b0,rd_ack.error,1'b0,rd_ack.tkeep,rd_ack.tdata};
`else
    assign tx_data[MEM] = read_move ? 128'({8'hff,rd_ack.tdata}) :
                                      128'({rd_ack.error,1'b0,rd_ack.tdata});

`endif
    flexcross_trans trans (
        .clk, .reset, .mode(move.mode),
        .in_valid(rx_valid[TRANS]), .in_last(rx_last[TRANS]), .in_ready(rx_ready[TRANS]),
        .in_data(rx_data[TRANS][BUS-1:0]), .out_valid(perm_valid), .out_last(perm_last),
        .out_ready(tx_ready[TRANS] && allow_move), .out_data(trans_data)
    );

    // Grant the address before injecting payload. The switch holds a
    // packet through its last beat and the memory holds its response.
    wire start_move = grant_wr && mem_ack.req_ready;
    assign allow_move = sent < reserved || start_move;
    wire packet_last = sent+BYTES >= (start_move ? reserved+wr_size : reserved);
    assign tx_valid[DMA] = dma_valid && (!load || allow_move);
    assign tx_last[DMA] = load ? packet_last : dma_last;
    assign tx_dest[DMA] = load ? P4 : compute_port;
`ifdef NPU_SC_256
    assign tx_data[DMA] = {29'b0,stream_id,stream_resp,dma_keep,stream_data};
`else
    assign tx_data[DMA] = load ? 128'({|stream_resp,8'hff,stream_data}) :
                                  128'({stream_id,stream_resp,stream_data});
`endif
    assign tx_valid[TRANS] = trans_valid && allow_move;
    assign tx_last[TRANS] = packet_last;
    assign tx_dest[TRANS] = P4;
    assign tx_data[TRANS] = $bits(tx_data[TRANS])'({move_keep,fill ? {BUS{1'b0}} : trans_data});
    assign mem_wr.req_valid = mem_ack.req_ready && (grant_wr || compute_write);
    assign mem_wr.req_addr = grant_wr ? move.dst+64'(reserved) : {1'b0,request.req_addr[62:0]};
    assign mem_wr.req_bytes = grant_wr ? wr_size : request.req_bytes;
    assign mem_wr.rsp_ready = write_move || (compute_local && request.rsp_ready);
    assign mem_wr.tvalid = rx_valid[MEM];
    assign mem_wr.tlast = rx_last[MEM];
    assign {mem_wr.tkeep,mem_wr.tdata} = rx_data[MEM][BUS+BYTES-1:0];
    assign rx_ready[MEM] = mem_ack.tready;

    assign ddr_wr.req_valid = store ? !store_issued : !compute_local && request.req_valid;
    assign ddr_wr.req_addr = store ? move.dst : request.req_addr;
    assign ddr_wr.req_bytes = store ? move.nbytes : request.req_bytes;
    assign ddr_wr.rsp_ready = store || (!compute_local && request.rsp_ready);
    assign ddr_wr.tvalid = rx_valid[DMA];
    assign ddr_wr.tlast = rx_last[DMA];
    assign {ddr_wr.tkeep,ddr_wr.tdata} = rx_data[DMA][BUS+BYTES-1:0];
    assign rx_ready[DMA] = ddr_ack.tready;

    assign response.req_ready = compute_local ? !grant_wr && mem_ack.req_ready :
                                               !store && ddr_ack.req_ready;
    assign response.rsp_valid = compute_local ? !write_move && mem_ack.rsp_valid :
                                               !store && ddr_ack.rsp_valid;
    assign response.rsp_error = compute_local ? !write_move && mem_ack.rsp_error :
                                               !store && ddr_ack.rsp_error;
    assign response.tready = pick ? sc_ports::tx_ready : writer_ready;

    wire move_beat = load ? tx_valid[DMA] && tx_ready[DMA] :
                            transform && tx_valid[TRANS] && tx_ready[TRANS];
    wire write_reply = write_move && mem_ack.rsp_valid;
    wire failed = (load && move_beat && |stream_resp) ||
                  (read_move && rd_ack.tvalid && rd.tready && rd_ack.error) ||
                  (write_reply && mem_ack.rsp_error) || (store && ddr_ack.rsp_valid && ddr_ack.rsp_error);
    assign move_done = (write_reply && reserved==move.nbytes) || (store && ddr_ack.rsp_valid);
    // Source errors are latched before the destination's final response.
    assign move_error = state[5] || (write_reply && mem_ack.rsp_error) ||
                        (store && ddr_ack.rsp_error);
    always @(posedge clk) begin
        int unsigned flags, nr, nw, ns;
        sc_p4_tick(reset,move_done,failed,fill,load && !load_issued && dma_ready,
            store && !store_issued && ddr_ack.req_ready,rd.req_valid && rd_ack.req_ready,rd_size,
            mem_wr.req_valid && mem_ack.req_ready,wr_size,move_beat,
            mem_ack.rsp_valid && mem_wr.rsp_ready,move.nbytes,flags,nr,nw,ns);
        state <= flags;
        fetched <= nr;
        reserved <= nw;
        sent <= ns;
        if (!reset) begin
            if (move_beat) assert ((load ? dma_last : trans_last) == (move_tail));
            if (load && aux_valid) assert (aux_addr[63]);
            if (rx_valid[TRANS]) assert (transform);
            if (rx_valid[MEM] && rx_ready[MEM])
                assert (sc_ports::p4_src == (write_move ? (load ? P0 : P5) :
                                            pick ? 3'd3 : sc_ports::compute_src));
        end
    end
