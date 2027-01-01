module npu_idma_read #(
    parameter int unsigned ID_WIDTH = 1
) (
    input logic clk, reset,
    input logic req_valid,
    output logic req_ready,
    input logic [63:0] req_addr,
    input logic [31:0] req_len, // logical beats minus one, independent of ARLEN
    input logic [ID_WIDTH-1:0] req_id,
    output logic tvalid,
    input logic tready,
    output logic [255:0] tdata, output logic [31:0] tkeep,
    output logic tlast,
    output logic [ID_WIDTH-1:0] stream_id,
    output logic [1:0] stream_resp,

    output logic [63:0] araddr,
    output logic [7:0] arlen,
    output logic [ID_WIDTH-1:0] arid,
    output logic arvalid, rready,
    input logic arready, rvalid, rlast,
    input logic [ID_WIDTH-1:0] rid,
    input logic [255:0] rdata,
    input logic [1:0] rresp
);
endmodule
