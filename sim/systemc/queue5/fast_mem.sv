`ifdef NPU_SC_FAST_MEM
// Functional DDR at the packed iDMA stream boundary. Retains command,
// beat and reply handshakes but does not model AXI, refresh or bank timing.
// +GRAPH_STALL optionally inserts deterministic bubbles for handshake tests.
module queue5_fast_read #(parameter int ID_WIDTH = 1) (
    input logic clk, reset, req_valid,
    output logic req_ready,
    input logic [63:0] req_addr,
    input logic [31:0] req_len,
    input logic [ID_WIDTH-1:0] req_id,
    output logic tvalid,
    input logic tready,
    output logic [255:0] tdata,
    output logic [31:0] tkeep,
    output logic tlast,
    output logic [ID_WIDTH-1:0] stream_id,
    output logic [1:0] stream_resp
);
    import "DPI-C" function void graph_read(input longint unsigned addr,
        input int unsigned count, output bit [255:0] data);
    logic [63:0] addr;
    logic [31:0] left;
    logic [2:0] phase;
    bit stalls;
    initial stalls = $test$plusargs("GRAPH_STALL");
    wire pause_read = stalls && phase==2;
    assign req_ready = !reset && !tvalid && left==0 && !pause_read;
    assign stream_resp = '0;

    // 'left' excludes the beat held in the output register. A stalled
    // consumer therefore never causes repeated reads of the same address.
    always_ff @(posedge clk) begin
        bit [255:0] data;
        logic [31:0] bytes, count;
        logic [63:0] base;
        if (reset) begin
            addr <= 0;
            left <= 0;
            phase <= 0;
            tvalid <= 0;
            tdata <= 0;
            tkeep <= 0;
            tlast <= 0;
            stream_id <= 0;
        end else begin
            phase <= phase+1'b1;
            if (!tvalid || tready) begin
                tvalid <= 0;
                if (!pause_read && (left!=0 || (req_ready && req_valid))) begin
                    bytes = left!=0 ? left : req_len;
                    base = left!=0 ? addr : req_addr;
                    if (bytes==0) $fatal(1, "empty DDR read");
                    count = bytes>=32 ? 32 : bytes;
                    graph_read(base,count,data);
                    if (left==0) stream_id <= req_id;
                    tdata <= data;
                    tkeep <= 32'hffff_ffff >> (32-count);
                    tlast <= bytes<=32;
                    tvalid <= 1;
                    addr <= base+64'(count);
                    left <= bytes-count;
                end
            end
        end
    end
endmodule

module queue5_fast_write (
    input logic clk, reset,
    input npu_idma_pkg::wide_write_t wr,
    output npu_idma_pkg::wr_ret_t ack
);
    import "DPI-C" function void graph_write(input longint unsigned addr,
        input int unsigned count, input bit [255:0] data);
    logic [63:0] addr;
    logic [31:0] left;
    logic [2:0] phase;
    bit stalls;
    initial stalls = $test$plusargs("GRAPH_STALL");
    wire [31:0] count = left>=32 ? 32 : left;
    logic rsp_valid;
    assign ack.rsp_valid = rsp_valid;
    assign ack.req_ready = !reset && left==0 && !rsp_valid;
    assign ack.tready = !reset && left!=0 && !(stalls && phase==5);
    assign ack.rsp_error = 0;
    always_ff @(posedge clk) begin
        if (reset) begin
            addr <= 0;
            left <= 0;
            phase <= 0;
            rsp_valid <= 0;
        end else begin
            phase <= phase+1'b1;
            if (wr.rsp_ready) rsp_valid <= 0;
            if (wr.req_valid && ack.req_ready) begin
                if (wr.req_bytes==0) $fatal(1, "empty DDR write");
                addr <= wr.req_addr;
                left <= wr.req_bytes;
            end
            if (wr.tvalid && ack.tready) begin
                if (wr.tkeep !== (32'hffff_ffff >> (32-count)) || wr.tlast !== (left<=32))
                    $fatal(1,"bad DDR write at %h remaining=%0d keep=%h last=%b",
                           addr,left,wr.tkeep,wr.tlast);
                graph_write(addr,count,wr.tdata);
                addr <= addr+64'(count);
                left <= left-count;
                rsp_valid <= wr.tlast;
            end
        end
    end
endmodule
`endif
