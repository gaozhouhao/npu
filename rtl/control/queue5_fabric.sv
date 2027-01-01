`ifdef NPU_QUEUE5
// P0 DDR, P4 L1M and P5 TRANS share the native 256-bit packet format.
// Compute command ownership is resolved by the parent before these ports.
module queue5_fabric #(
    parameter int ID_WIDTH = 1, BANKS = 256, BANK_BYTES = 4096
) (
    input logic clk, reset, shared_p4,
    input program_pkg::move_t move,
    output logic move_done, move_error,
    input logic aux_valid, local_write, writer_ready,
    input logic [63:0] aux_addr,
    input logic [31:0] aux_bytes,
    input logic [2:0] read_port,
    output logic fetch_ready,
    input npu_idma_pkg::wide_write_t wr,
    output npu_idma_pkg::wr_ret_t ack,
    output npu_idma_pkg::wide_write_t ddr_wr,
    input npu_idma_pkg::wr_ret_t ddr_ack,

    output logic [2:0] tx_valid, tx_last, rx_ready,
    output logic [2:0][2:0] tx_dest,
    output logic [2:0][319:0] tx_data,
    input logic [2:0] tx_ready, rx_valid, rx_last,
    input logic [2:0][319:0] rx_data,

    output logic [63:0] araddr,
    output logic [7:0] arlen,
    output logic [ID_WIDTH-1:0] arid,
    output logic arvalid, rready,
    input logic arready, rvalid, rlast,
    input logic [ID_WIDTH-1:0] rid,
    input logic [255:0] rdata,
    input logic [1:0] rresp
);
    import npu_idma_pkg::*;
    import program_pkg::*;
    localparam int DMA=0, MEM=1, TRANS=2;
    localparam logic [2:0] P0=0, P4=4, P5=5;
    wire load = move.opcode == I_LOAD;
    wire store = move.opcode == I_STORE;
    wire transform = move.opcode == I_TRANS;
    wire compute_read = aux_valid && aux_addr[63];
    wire compute_write = local_write && wr.req_valid;
    logic [31:0] fetched, reserved, sent;
    logic read_move, write_move, load_issued, store_issued, failed_q;
    logic [2:0] compute_writes;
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
    wide_read_t rd_ack;
    wide_write_t mem_wr;
    wire [31:0] dma_keep;
    wr_ret_t mem_ack;
    assign trans_valid = fill ? sent < move.nbytes : perm_valid;
    assign trans_last = fill ? move_tail : perm_last;

    // The shared read side admits one TRANS block at a time and lets
    // compute consume the next grant after a mover read. Both P5 slots
    // hold a complete block for every supported permutation.
    localparam int MAX_PACKET = 64*BYTES;
    wire [31:0] block_bytes = fill ? MAX_PACKET :
                              move.mode==1 ? 64 :
                              move.mode>=4 && move.mode<=35 ? (32'(move.mode)-3)<<5 : BYTES;
    wire [31:0] unfetched = move.nbytes-fetched;
    wire [31:0] unreserved = move.nbytes-reserved;
    wire trans_read = transform && !fill && fetched<move.nbytes &&
                      sent+block_bytes>=fetched && !(compute_read && read_move);
    wire [31:0] rd_size = store ? unfetched : !trans_read ? 0 :
                          shared_p4 && block_bytes<unfetched ? block_bytes : unfetched;

    // Bound mover wait to four compute requests. A shared LOAD releases
    // the switch every 64 beats. TRANS reservations always begin on block
    // boundaries and are at most 64 beats, including zero fill.
    wire has_payload = (load && dma_valid) || (transform && trans_valid);
    wire issue_write = has_payload && sent==reserved && reserved<move.nbytes &&
                       !(compute_write && compute_writes<4);
    wire [31:0] packet_bytes = transform ? block_bytes : MAX_PACKET;
    wire [31:0] wr_size = !issue_write ? 0 :
                          shared_p4 && packet_bytes<unreserved ? packet_bytes : unreserved;
    wire grant_rd = |rd_size;
    wire grant_wr = |wr_size;
    wire allow_move;

    // DDR LOAD remains a single request. Only its switch packets may split.
`ifdef NPU_SC_FAST_MEM
    assign {araddr,arlen,arid,arvalid,rready} = '0;
    queue5_fast_read #(.ID_WIDTH(ID_WIDTH)) reader (
`else
    npu_idma_read #(.ID_WIDTH(ID_WIDTH), .BYTE_COUNT(1)) reader (
        .araddr, .arlen, .arid, .arvalid, .arready, .rready, .rvalid, .rlast, .rid, .rdata, .rresp,
`endif
        .clk, .reset, .req_valid(load ? !load_issued : aux_valid && !aux_addr[63]),
        .req_ready(dma_ready), .req_addr(load ? move.src : aux_addr),
        .req_len(load ? move.nbytes : aux_bytes), .req_id('0),
        .tvalid(dma_valid), .tready(tx_ready[DMA] && (!load || allow_move)),
        .tkeep(dma_keep),
        .tlast(dma_last), .tdata(stream_data), .stream_id, .stream_resp
    );
    assign fetch_ready = aux_addr[63] ? !grant_rd && rd_ack.req_ready : !load && dma_ready;
    // Both SRAM request-ready signals depend only on the registered port
    // state. Keep requests upstream until the port can accept a new owner.
    assign rd.req_valid = rd_ack.req_ready && (grant_rd || compute_read);
    assign rd.req_addr = grant_rd ? move.src+64'(fetched) : {1'b0,aux_addr[62:0]};
    assign rd.req_bytes = grant_rd ? rd_size : aux_bytes;
    assign rd.tready = tx_ready[MEM];
`ifdef NPU_RECOVERY_SC
    program_l1m #(
`else
    queue5_l1m #(
`endif
        .BANKS(BANKS), .BANK_BYTES(BANK_BYTES)) memory (
        .clk, .reset, .rd, .rd_ack, .wr(mem_wr), .wr_ack(mem_ack)
    );
    assign tx_valid[MEM] = rd_ack.tvalid;
    assign tx_last[MEM] = rd_ack.tlast && (!read_move || fetched==move.nbytes);
    assign tx_dest[MEM] = read_move ? (store ? P0 : P5) : read_port;
    assign tx_data[MEM] = {29'b0,1'b0,rd_ack.error,1'b0,rd_ack.tkeep,rd_ack.tdata};
    queue5_trans trans (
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
    assign tx_dest[DMA] = load ? P4 : read_port;
    assign tx_data[DMA] = 320'({stream_id,stream_resp,dma_keep,stream_data});
    assign tx_valid[TRANS] = trans_valid && allow_move;
    assign tx_last[TRANS] = packet_last;
    assign tx_dest[TRANS] = P4;
    assign tx_data[TRANS] = $bits(tx_data[TRANS])'({move_keep,fill ? {BUS{1'b0}} : trans_data});
    assign mem_wr.req_valid = mem_ack.req_ready && (grant_wr || compute_write);
    assign mem_wr.req_addr = grant_wr ? move.dst+64'(reserved) : {1'b0,wr.req_addr[62:0]};
    assign mem_wr.req_bytes = grant_wr ? wr_size : wr.req_bytes;
    assign mem_wr.rsp_ready = write_move || (local_write && wr.rsp_ready);
    assign mem_wr.tvalid = rx_valid[MEM];
    assign mem_wr.tlast = rx_last[MEM];
    assign {mem_wr.tkeep,mem_wr.tdata} = rx_data[MEM][BUS+BYTES-1:0];
    assign rx_ready[MEM] = mem_ack.tready;

    assign ddr_wr.req_valid = store ? !store_issued : !local_write && wr.req_valid;
    assign ddr_wr.req_addr = store ? move.dst : wr.req_addr;
    assign ddr_wr.req_bytes = store ? move.nbytes : wr.req_bytes;
    assign ddr_wr.rsp_ready = store || (!local_write && wr.rsp_ready);
    assign ddr_wr.tvalid = rx_valid[DMA];
    assign ddr_wr.tlast = rx_last[DMA];
    assign {ddr_wr.tkeep,ddr_wr.tdata} = rx_data[DMA][BUS+BYTES-1:0];
    assign rx_ready[DMA] = ddr_ack.tready;

    assign ack.req_ready = local_write ? !grant_wr && mem_ack.req_ready :
                                        !store && ddr_ack.req_ready;
    assign ack.rsp_valid = local_write ? !write_move && mem_ack.rsp_valid :
                                        !store && ddr_ack.rsp_valid;
    assign ack.rsp_error = local_write ? !write_move && mem_ack.rsp_error :
                                        !store && ddr_ack.rsp_error;
    assign ack.tready = writer_ready;

    wire move_beat = load ? tx_valid[DMA] && tx_ready[DMA] :
                            transform && tx_valid[TRANS] && tx_ready[TRANS];
    wire write_reply = write_move && mem_ack.rsp_valid;
    wire failed = (load && move_beat && |stream_resp) ||
                  (read_move && rd_ack.tvalid && rd.tready && rd_ack.error) ||
                  (write_reply && mem_ack.rsp_error) || (store && ddr_ack.rsp_valid && ddr_ack.rsp_error);
    assign move_done = (write_reply && reserved==move.nbytes) || (store && ddr_ack.rsp_valid);
    // Source errors are latched before the destination's final response.
    assign move_error = failed_q || (write_reply && mem_ack.rsp_error) ||
                        (store && ddr_ack.rsp_error);

    // An instruction completes on the destination response. Preserve the
    // compute ownership and fairness state across instruction boundaries.
    always_ff @(posedge clk) begin
        if (reset) begin
            read_move <= 0;
            write_move <= 0;
            compute_writes <= 0;
        end else begin
            if (rd.req_valid) read_move <= grant_rd;
            if (mem_wr.req_valid) begin
                write_move <= grant_wr;
                if (grant_wr) compute_writes <= 0;
                else if (compute_writes<4) compute_writes <= compute_writes+1'b1;
            end else if (mem_ack.rsp_valid && mem_wr.rsp_ready)
                write_move <= 0;
        end
        if (reset || move_done) begin
            fetched <= 0;
            reserved <= 0;
            sent <= 0;
            load_issued <= 0;
            store_issued <= 0;
            failed_q <= 0;
        end else begin
            if (rd.req_valid) fetched <= fetched+rd_size;
            if (mem_wr.req_valid) reserved <= reserved+wr_size;
            if (move_beat) sent <= move_tail ? move.nbytes : sent+BYTES;
            if (load && dma_ready) load_issued <= 1;
            if (store && ddr_ack.req_ready) store_issued <= 1;
            if (failed) failed_q <= 1;
        end
    end
`ifndef SYNTHESIS
    always @(posedge clk) if (!reset) begin
        if (move_beat) assert ((load ? dma_last : trans_last)==move_tail);
        if (load && aux_valid) assert (aux_addr[63]);
        if (rx_valid[TRANS]) assert (transform);
        if (write_reply) assert (sent==reserved);
        assert (sent<=reserved && reserved<=move.nbytes && fetched<=move.nbytes);
        if (move_done) begin
            assert (store ? fetched==move.nbytes : sent==move.nbytes);
            if (!load && !fill) assert (fetched==move.nbytes);
        end
    end
`endif
endmodule
`endif
