// Simulation-only DPI bridge. A packed request returns one four-byte
// vector at the same synchronous SRAM boundary as the ordinary lane path.
module operand_banks #(
    parameter int unsigned ELEM_WIDTH = 8, LANE_COUNT = 4, MEM_WORD_WIDTH = 32,
    parameter int unsigned K_DEPTH = 256, BUFFER_COUNT = 2,
    parameter int unsigned K_ADDR_WIDTH = (K_DEPTH <= 1) ? 1 : $clog2(K_DEPTH),
    parameter int unsigned ELEMS_PER_WORD = MEM_WORD_WIDTH / ELEM_WIDTH,
    parameter int unsigned WORD_DEPTH = (K_DEPTH + ELEMS_PER_WORD - 1) / ELEMS_PER_WORD,
    parameter int unsigned WORD_ADDR_WIDTH = (WORD_DEPTH <= 1) ? 1 : $clog2(WORD_DEPTH),
    parameter int unsigned LANE_SEL_WIDTH = (LANE_COUNT <= 1) ? 1 : $clog2(LANE_COUNT),
    parameter int unsigned BANK_SEL_WIDTH = (BUFFER_COUNT <= 1) ? 1 : $clog2(BUFFER_COUNT)
) (
    input logic clk, wen,
    input logic [BANK_SEL_WIDTH-1:0] wbank,
    input logic [LANE_SEL_WIDTH-1:0] wlane,
    input logic [WORD_ADDR_WIDTH-1:0] waddr,
    input logic [MEM_WORD_WIDTH-1:0] wdata,
    input logic ren,
    input logic [BANK_SEL_WIDTH-1:0] rbank,
    input logic [K_ADDR_WIDTH-1:0] r_k_index,
    output logic [LANE_COUNT*ELEM_WIDTH-1:0] rdata
);
    import "DPI-C" function int unsigned sc_operand_register(input string instance_name);
    import "DPI-C" function void sc_operand_tick(
        input int unsigned id, depth, input bit we,
        input int unsigned wb, wl, wa, input longint unsigned wd,
        input bit re, input int unsigned rb, k,
        output bit packed_mode, output int unsigned vector);

    int unsigned port_id;
    initial begin
        if (LANE_COUNT != 4 || ELEM_WIDTH != 8 || MEM_WORD_WIDTH != 64 || BUFFER_COUNT > 2)
            $fatal(1, "SystemC operand adapter requires 4xINT8 lanes and 64-bit words");
        port_id = sc_operand_register($sformatf("%m"));
    end

    logic [31:0] legacy_data, pe4_data;
    logic pe4_read;
    rtl_operand_banks #(
        .ELEM_WIDTH(ELEM_WIDTH), .LANE_COUNT(LANE_COUNT), .MEM_WORD_WIDTH(MEM_WORD_WIDTH),
        .K_DEPTH(K_DEPTH), .BUFFER_COUNT(BUFFER_COUNT), .K_ADDR_WIDTH(K_ADDR_WIDTH)
    ) legacy (.rdata(legacy_data), .*);

    always @(posedge clk) if (wen || ren) begin
        bit use_pe4;
        int unsigned data;
        sc_operand_tick(port_id, K_DEPTH, wen, 32'(wbank), 32'(wlane), 32'(waddr),
                        wdata, ren, 32'(rbank), 32'(r_k_index), use_pe4, data);
        if (ren) begin
            pe4_read <= use_pe4;
            pe4_data <= data;
        end
    end
    assign rdata = pe4_read ? pe4_data : legacy_data;
endmodule
