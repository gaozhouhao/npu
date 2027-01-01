// Simulation-only nets between the SC adapters of one NPU. The original
// top, engines, aligner, DMA and memories are compiled unchanged.
// The three wrappers below import their port declarations at build time.
package sc_ports;
    import npu_idma_pkg::*;
    npu_command_pkg::descriptor_t add_cmd;
    int unsigned main_id, add_id;
    logic add_start, add_ready, add_done, add_fault;
    rd_cmd_t rd;
    rd_ret_t rd_ret;
    wr_cmd_t wr;
    wr_ret_t wr_ret;
    logic read_add, write_add, shared_p4, planned;
    logic [2:0] p4_src, compute_src;
    logic rx_valid, rx_ready, rx_last, tx_ready;
    logic [65:0] rx_data;
endpackage

`ifndef NPU_VAE
`include "idma_add_engine_ports.svh"
    // Rebind the existing P3 engine to its dedicated descriptor and
    // handshake. The legacy shared-command ADD path is unused in this build.
    import sc_ports::*;
    assign {cmd_ready,done,error} = {add_ready,add_done,add_fault};
    assign {rd_req_valid,rd_req_addr,rd_req_bytes,rd_tready} = '0;
    assign {wr_req_valid,wr_req_addr,wr_req_bytes,wr_tvalid,wr_tdata,
            wr_tkeep,wr_tlast,wr_rsp_ready} = '0;
    always @(posedge clk) if (!reset) assert (!cmd_valid);
    rtl_idma_add_engine #(.ADDR_WIDTH(ADDR_WIDTH)) engine (
        .clk, .reset, .busy, .cmd_valid(add_start), .cmd_ready(add_ready),
        .done(add_done), .error(add_fault), .cmd_elements(add_cmd.m),
        .cmd_a_base(add_cmd.a_base), .cmd_b_base(add_cmd.b_base),
        .cmd_c_base(add_cmd.c_base), .cmd_param_base(add_cmd.param_base),
        .cmd_relu(add_cmd.flags[0]),
        .rd_req_valid(rd.req_valid), .rd_req_addr(rd.req_addr), .rd_req_bytes(rd.req_bytes),
        .rd_req_ready(rd_ret.req_ready), .rd_tvalid(rd_ret.tvalid), .rd_tready(rd.tready),
        .rd_tdata(rd_ret.tdata), .rd_tlast(rd_ret.tlast), .rd_error(rd_ret.error),
        .wr_req_valid(wr.req_valid), .wr_req_addr(wr.req_addr), .wr_req_bytes(wr.req_bytes),
        .wr_req_ready(wr_ret.req_ready), .wr_tvalid(wr.tvalid), .wr_tready(wr_ret.tready),
        .wr_tdata(wr.tdata), .wr_tkeep(wr.tkeep), .wr_tlast(wr.tlast),
        .wr_rsp_ready(wr.rsp_ready), .wr_rsp_valid(wr_ret.rsp_valid), .wr_rsp_error(wr_ret.rsp_error)
    );
endmodule
`endif

// One physical read aligner and one writer. A segment already granted
// retains its route through backpressure, including the last response.
`include "idma_read_align_ports.svh"
    import "DPI-C" function void sc_read_owner(
        input bit rst, add, valid, ready, tail, output bit locked, prefer_add);
    logic held, prefer;
    wire pick = held ? prefer : sc_ports::rd.req_valid && (!rd.req_valid || prefer);
    assign sc_ports::read_add = pick;
    npu_idma_pkg::rd_cmd_t request;
    npu_idma_pkg::rd_ret_t response;
    assign request = pick ? sc_ports::rd : rd;
    assign ack = pick ? '0 : response;
    assign sc_ports::rd_ret = pick ? response : '0;
    wire consume;
    assign tready = !pick && consume;
    assign sc_ports::rx_ready = pick && consume;
    rtl_idma_read_align aligner (
        .clk, .reset, .rd(request), .ack(response), .req_valid, .req_ready, .req_addr, .req_len,
        .tvalid(pick ? sc_ports::rx_valid : tvalid), .tready(consume),
        .tdata(pick ? sc_ports::rx_data[63:0] : tdata), .tlast(pick ? sc_ports::rx_last : tlast),
        .resp(pick ? sc_ports::rx_data[65:64] : resp)
    );
    always @(posedge clk) begin
        bit h, p;
        sc_read_owner(reset,pick,request.req_valid,response.req_ready,
                      response.tvalid && request.tready && response.tlast,h,p);
        held <= h;
        prefer <= p;
    end
endmodule

`include "program_fabric_ports.svh"
    import "DPI-C" function void sc_write_owner(
        input bit rst, add, valid, ready, response, output bit locked, prefer_add);
    logic held, prefer;
    wire pick = held ? prefer : sc_ports::wr.req_valid && (!wr.req_valid || prefer);
    assign sc_ports::write_add = pick;
    npu_idma_pkg::wr_cmd_t request;
    npu_idma_pkg::wr_ret_t response;
    assign request = pick ? sc_ports::wr : wr;
    assign ack = pick ? '0 : response;
    assign sc_ports::wr_ret = pick ? response : '0;
    `include "event_p4.svh"
    always @(posedge clk) begin
        bit h, p;
        sc_write_owner(reset,pick,request.req_valid,response.req_ready,
                       response.rsp_valid && request.rsp_ready,h,p);
        held <= h;
        prefer <= p;
        if (!reset) begin
            assert (!(pick && wr.tvalid));
            assert (!(!pick && sc_ports::wr.tvalid));
        end
    end
endmodule
