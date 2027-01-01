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
    output sc_ports::wide_write_t ddr_wr,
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
