module aux_tb (
    input logic clk, reset,start, gemv,dot_wide_mode,
    input npu_command_pkg::descriptor_t cmd,
    output logic done,error,
    input logic ready_r, valid_r, last_r, err_r,
    input logic [255:0] data_r,
    input logic [31:0] keep_r,
    output logic valid_req_r,ready_data_r,
    output logic [63:0] addr_r,addr_w,
    output logic [31:0] bytes_r,bytes_w,
    input logic ready_w, ready_data_w,valid_rsp,err_rsp,
    output logic valid_req_w,valid_w,last_w,ready_rsp,
    output logic [255:0] data_w,
    output logic [31:0] keep_w
);
    queue5_operand_pkg::request_t gemv_req;
    logic [127:0] gemv_a_data, gemv_b_data;
    npu_idma_pkg::rd_cmd_t rd;
    npu_idma_pkg::wide_read_t resp;
    npu_idma_pkg::wide_write_t wr;
    npu_idma_pkg::wr_ret_t ack;
    assign resp={ready_r,valid_r,data_r,keep_r,last_r,err_r};
    assign ack={ready_w,ready_data_w,valid_rsp,err_rsp};
    assign {valid_req_r,addr_r,bytes_r,ready_data_r}=rd;
    assign {valid_req_w,addr_w,bytes_w,valid_w,data_w,keep_w,last_w,ready_rsp}=wr;
    queue5_aux aux(.*);
    queue5_operands #(.WEIGHTS(0)) a (
        .clk,.wen('0),.wbank('0), .wlane('0), .waddr('0), .wdata('0), .ren('0),.rbank('0),.r_k_index('0),.rdata(),
        .gemv_req,.gemv_data(gemv_a_data));
    queue5_operands #(.WEIGHTS(1)) b (
        .clk,.wen('0),.wbank('0), .wlane('0), .waddr('0), .wdata('0), .ren('0),.rbank('0),.r_k_index('0),.rdata(),
        .gemv_req,.gemv_data(gemv_b_data));
endmodule
