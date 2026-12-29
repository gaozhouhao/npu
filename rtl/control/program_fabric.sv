`ifdef NPU_PROGRAM
// Crossbar endpoints P0 (DDR), P4 (L1M), P5 (TRANS). Requests reserve
// the destination before any data can be consumed. The source and sink
// may accept on different cycles, and a move retires on the write response.
module program_fabric #(
    parameter int ID_WIDTH = 1, BANKS = 16, BANK_BYTES = 4096
) (
    input logic clk, reset,
    input program_pkg::move_t move,
    output logic move_done, move_error,
    input logic aux_valid, local_write, writer_ready,
    input logic [63:0] aux_addr,
    input logic [31:0] aux_len,
    input logic [2:0] read_port,
    output logic fetch_ready,
    input npu_idma_pkg::wr_cmd_t wr,
    output npu_idma_pkg::wr_ret_t ack,
    output npu_idma_pkg::wr_cmd_t ddr_wr,
    input npu_idma_pkg::wr_ret_t ddr_ack,

    output logic [2:0] tx_valid, tx_last, rx_ready,
    output logic [2:0][2:0] tx_dest,
    output logic [2:0][127:0] tx_data,
    input logic [2:0] tx_ready, rx_valid, rx_last,
    input logic [2:0][127:0] rx_data,

    output logic [63:0] araddr,
    output logic [7:0] arlen,
    output logic [ID_WIDTH-1:0] arid,
    output logic arvalid, rready,
    input logic arready, rvalid, rlast,
    input logic [ID_WIDTH-1:0] rid,
    input logic [63:0] rdata,
    input logic [1:0] rresp
);
    import program_pkg::*;
    import npu_idma_pkg::*;
    localparam int DMA=0, MEM=1, TRANS=2; // packed port indices {P5,P4,P0}
    localparam logic [2:0] P0=0, P4=4, P5=5;
    wire load = move.opcode == I_LOAD;
    wire store = move.opcode == I_STORE;
    wire transform = move.opcode == I_TRANS;
    wire from_mem = transform || store;
    wire to_mem = transform || load;
    logic rd_issued, wr_issued, failed;
    rd_cmd_t rd;
    rd_ret_t rd_ack;
    wr_cmd_t mem_wr;
    wr_ret_t mem_ack;
    logic dma_ready;
    logic [ID_WIDTH-1:0] stream_id;
    logic [1:0] stream_resp;
    logic [63:0] stream_data, trans_data;
    npu_idma_read #(.ID_WIDTH(ID_WIDTH)) reader (
        .clk, .reset, .req_valid(load ? !rd_issued : aux_valid && !aux_addr[63]),
        .req_ready(dma_ready), .req_addr(load ? move.src : aux_addr),
        .req_len(load ? (move.nbytes >> 3)-1 : aux_len), .req_id('0),
        .tvalid(tx_valid[DMA]), .tready(tx_ready[DMA]), .tlast(tx_last[DMA]),
        .tdata(stream_data), .stream_id, .stream_resp,
        .araddr, .arlen, .arid, .arvalid, .rready, .arready, .rvalid, .rlast, .rid, .rdata, .rresp
    );
    assign tx_dest[DMA] = load ? P4 : read_port;
    assign tx_data[DMA] = load ? 128'({|stream_resp,8'hff,stream_data}) :
                                  128'({stream_id,stream_resp,stream_data});

    assign fetch_ready = aux_addr[63] ? !from_mem && rd_ack.req_ready : !load && dma_ready;
    assign rd.req_valid = from_mem ? !rd_issued : aux_valid && aux_addr[63];
    assign rd.req_addr = from_mem ? move.src : {1'b0,aux_addr[62:0]};
    assign rd.req_bytes = from_mem ? move.nbytes : (aux_len+1)<<3;
    assign rd.tready = tx_ready[MEM];
    program_l1m #(.BANKS(BANKS), .BANK_BYTES(BANK_BYTES)) memory (
        .clk, .reset, .rd, .rd_ack, .wr(mem_wr), .wr_ack(mem_ack)
    );
    assign tx_valid[MEM] = rd_ack.tvalid;
    assign tx_last[MEM] = rd_ack.tlast;
    assign tx_dest[MEM] = store ? P0 : transform ? P5 : read_port;
    assign tx_data[MEM] = from_mem ? 128'({8'hff,rd_ack.tdata}) :
                                      128'({rd_ack.error,1'b0,rd_ack.tdata});

    flexcross_trans trans (
        .clk, .reset, .mode(move.mode),
        .in_valid(rx_valid[TRANS]), .in_last(rx_last[TRANS]), .in_ready(rx_ready[TRANS]),
        .in_data(rx_data[TRANS][63:0]), .out_valid(tx_valid[TRANS]), .out_last(tx_last[TRANS]),
        .out_ready(tx_ready[TRANS]), .out_data(trans_data)
    );
    assign tx_dest[TRANS] = P4;
    assign tx_data[TRANS] = 128'({8'hff,trans_data});

    assign mem_wr.req_valid = to_mem ? !wr_issued : local_write && wr.req_valid;
    assign mem_wr.req_addr = to_mem ? move.dst : {1'b0,wr.req_addr[62:0]};
    assign mem_wr.req_bytes = to_mem ? move.nbytes : wr.req_bytes;
    assign mem_wr.rsp_ready = to_mem || (local_write && wr.rsp_ready);
    assign mem_wr.tvalid = rx_valid[MEM];
    assign mem_wr.tlast = rx_last[MEM];
    assign {mem_wr.tkeep,mem_wr.tdata} = rx_data[MEM][71:0];
    assign rx_ready[MEM] = mem_ack.tready;

    assign ddr_wr.req_valid = store ? !wr_issued : !local_write && wr.req_valid;
    assign ddr_wr.req_addr = store ? move.dst : wr.req_addr;
    assign ddr_wr.req_bytes = store ? move.nbytes : wr.req_bytes;
    assign ddr_wr.rsp_ready = store || (!local_write && wr.rsp_ready);
    assign ddr_wr.tvalid = rx_valid[DMA];
    assign ddr_wr.tlast = rx_last[DMA];
    assign {ddr_wr.tkeep,ddr_wr.tdata} = rx_data[DMA][71:0];
    assign rx_ready[DMA] = ddr_ack.tready;

    wire wr_ret_t result = local_write ? (to_mem ? '0 : mem_ack) : (store ? '0 : ddr_ack);
    assign ack.req_ready = result.req_ready;
    assign ack.rsp_valid = result.rsp_valid;
    assign ack.rsp_error = result.rsp_error;
    assign ack.tready = writer_ready;
    assign move_done = to_mem ? mem_ack.rsp_valid : store && ddr_ack.rsp_valid;
    assign move_error = failed || (to_mem ? mem_ack.rsp_error : ddr_ack.rsp_error);
    always_ff @(posedge clk) begin
        if (reset || move_done) begin
            rd_issued <= 0;
            wr_issued <= 0;
            failed <= 0;
        end else begin
            if ((load && dma_ready) || (from_mem && rd_ack.req_ready)) rd_issued <= 1;
            if ((store && ddr_ack.req_ready) || (to_mem && mem_ack.req_ready)) wr_issued <= 1;
            if ((load && rx_valid[MEM] && rx_ready[MEM] && rx_data[MEM][72]) ||
                (from_mem && rd_ack.tvalid && rd.tready && rd_ack.error)) failed <= 1;
        end
    end
`ifndef SYNTHESIS
    always @(posedge clk) if (!reset) begin
        if (move_done) assert (rd_issued && wr_issued);
        if (load && aux_valid) assert (aux_addr[63]);
        if (load && wr.req_valid) assert (!local_write);
        if (rx_valid[TRANS]) assert (transform);
    end
`endif
endmodule
`endif
