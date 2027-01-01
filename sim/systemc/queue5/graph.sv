// Same command, SRAM and crossbar implementation as the LiteDRAM tests.
// Only off-chip traffic terminates in fast_mem for a long graph.
module queue5_graph (
    input logic clk, reset, start,
    input logic [63:0] base,
    input logic [31:0] count,
    output logic done, error,
    output logic [63:0] feeds, overlap,
    output logic [31:0] debug
);
    queue5_recovery_top dut (
        .clk, .reset, .start, .base, .count, .done, .error,
        .host(1'b0), .host_rd('0), .host_wr('0), .host_resp(), .host_ack(),
        .araddr(), .arlen(), .arid(), .arvalid(), .rready(), .arready(1'b0),
        .rvalid(1'b0), .rlast(1'b0), .rid(1'b0), .rdata('0), .rresp('0),
        .awaddr(), .awlen(), .awid(), .awvalid(), .awsize(), .awburst(),
        .wdata(), .wstrb(), .wlast(), .wvalid(), .bready(),
        .awready(1'b0), .wready(1'b0), .bvalid(1'b0), .bid(1'b0), .bresp('0)
    );
    import "DPI-C" function void graph_event(input int unsigned id, input bit finished);
    logic matrix_active, vector_active;
    assign debug = {dut.main_id[7:0],dut.add_id[7:0],dut.reading,dut.writing,
                    dut.rd.req_valid,dut.rd.tready,dut.resp.tvalid,
                    dut.wr.req_valid,dut.wr.tvalid,dut.ack.tready,
                    dut.bus.iv[5:0],dut.move_error,dut.main_error};
    always_ff @(posedge clk) begin
        if (reset) begin
            feeds <= 0;
            overlap <= 0;
            matrix_active <= 0;
            vector_active <= 0;
        end else begin
            if (dut.launch) begin
                graph_event(dut.main_id,0);
                matrix_active <= !dut.aux;
            end
            if (dut.add_launch) begin
                graph_event(dut.add_id,0);
                vector_active <= 1;
            end
            if (dut.main_done) begin
                graph_event(dut.main_id,1);
                matrix_active <= 0;
            end
            if (dut.vdone) begin
                graph_event(dut.add_id,1);
                vector_active <= 0;
            end
            if (dut.matrix.tile.operand_valid) feeds <= feeds+1;
            if (matrix_active && vector_active) overlap <= overlap+1;
        end
    end
endmodule
