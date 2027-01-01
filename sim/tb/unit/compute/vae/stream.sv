// Expose each iDMA handshake separately so the driver never depends on the
// internal packed bit offsets of rd_cmd_t or wr_cmd_t.
module vae_stream_tb (
    input  logic clk, reset, cmd_valid,
    input  npu_command_pkg::descriptor_t cmd,
    output logic cmd_ready, busy, done, error,
    output logic rd_req, rd_ready,
    output logic [63:0] rd_addr,
    output logic [31:0] rd_bytes,
    input  logic rd_accept, rd_valid, rd_last, rd_error,
    input  logic [255:0] rd_data,
    output logic wr_req, wr_valid, wr_last, rsp_ready,
    output logic [63:0] wr_addr,
    output logic [31:0] wr_bytes, wr_keep,
    output logic [255:0] wr_data,
    input  logic wr_accept, wr_ready, rsp_valid, rsp_error
);
    npu_idma_pkg::rd_cmd_t rd;
    vae_pkg::rd_ret_t rd_ret;
    vae_pkg::wr_cmd_t wr;
    npu_idma_pkg::wr_ret_t wr_ret;
    assign {rd_req, rd_addr, rd_bytes, rd_ready} = rd;
    assign rd_ret = '{req_ready:rd_accept, tvalid:rd_valid, tdata:rd_data,
                      tlast:rd_last, error:rd_error};
    assign {wr_req, wr_addr, wr_bytes, wr_valid, wr_data, wr_keep, wr_last, rsp_ready} = wr;
    assign wr_ret = '{req_ready:wr_accept, tready:wr_ready,
                      rsp_valid:rsp_valid, rsp_error:rsp_error};
    vae_engine dut (.*);
endmodule
