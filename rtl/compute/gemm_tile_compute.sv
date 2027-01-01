// One local GEMM tile: operand SRAMs -> matrix controller/array -> result SRAM.
module gemm_tile_compute #(
    parameter int ROWS = 4,
    parameter int COLS = 4,
    parameter int DATA_WIDTH = 8,
    parameter int ACC_WIDTH = 32,
    parameter int A_BUFFER_COUNT = 1,
    parameter int B_BUFFER_COUNT = 1,
    parameter int DEPTH = 256,
    parameter int ADDR_WIDTH = ((DEPTH > ROWS ? DEPTH : ROWS) <= 1) ? 1 :
        $clog2(DEPTH > ROWS ? DEPTH : ROWS),
    parameter int K_SIZE_WIDTH = $clog2(DEPTH + 1),
    parameter int MEM_WORD_WIDTH = 32,
    parameter int ELEMS_PER_WORD = MEM_WORD_WIDTH / DATA_WIDTH,
    parameter int WORD_DEPTH = (DEPTH + ELEMS_PER_WORD - 1) / ELEMS_PER_WORD,
    parameter int WORD_ADDR_WIDTH = (WORD_DEPTH <= 1) ? 1 : $clog2(WORD_DEPTH),
    parameter int A_LANE_WIDTH = (ROWS <= 1) ? 1 : $clog2(ROWS),
    parameter int B_LANE_WIDTH = (COLS <= 1) ? 1 : $clog2(COLS),
    parameter int PSUM_SLOTS = 4,
    localparam int C_DEPTH = ROWS * PSUM_SLOTS,
    localparam int C_ADDR_WIDTH = (C_DEPTH <= 1) ? 1 : $clog2(C_DEPTH),
    parameter int ROW_INDEX_WIDTH = (ROWS <= 1) ? 1 : $clog2(ROWS),
    parameter int PE_STAGES = 1
) (
    input logic clk,
    input logic reset,
`ifdef NPU_QUEUE5
    input logic fp16,
    input queue5_operand_pkg::request_t gemv_req,
    output logic [127:0] gemv_a_data, gemv_b_data,
`endif
    input logic start,
    input logic [K_SIZE_WIDTH-1:0] tile_k_size,
    input logic clear_acc,
    input logic writeback_en,
    output logic busy,
    output logic done,
    input logic [C_ADDR_WIDTH-1:0] c_base_addr,

    // DMA writes one packed K word to one row/column lane at a time.
    input logic a_wen,
    input logic [A_LANE_WIDTH-1:0] a_wlane,
    input logic [WORD_ADDR_WIDTH-1:0] a_waddr,
    input logic [MEM_WORD_WIDTH-1:0] a_wdata,
    input logic a_wbank,
    input logic a_rbank,
    input logic b_wen,
    input logic [B_LANE_WIDTH-1:0] b_wlane,
    input logic [WORD_ADDR_WIDTH-1:0] b_waddr,
    input logic [MEM_WORD_WIDTH-1:0] b_wdata,
    input logic b_wbank,
    input logic b_rbank,

    // Both readers address rows as slot * ROWS + row.
    input logic psum_ren,
    input logic [C_ADDR_WIDTH-1:0] psum_raddr,
    output logic [COLS*ACC_WIDTH-1:0] psum_rdata,
    input logic psum_wr_en,
    input logic [C_ADDR_WIDTH-1:0] psum_wr_addr,
    input logic [COLS*ACC_WIDTH-1:0] psum_wr_data,
    input logic c_ren,
    input logic [C_ADDR_WIDTH-1:0] c_raddr,
    output logic [COLS*ACC_WIDTH-1:0] c_rdata,
    output logic signed [ACC_WIDTH-1:0] acc_out [ROWS][COLS]
);
    logic matrix_clear;
    logic operand_read_enable;
    logic [ADDR_WIDTH-1:0] operand_k_index;
    logic operand_valid;
`ifdef NPU_QUEUE5
    localparam int DOT_LANES = 4;
`elsif NPU_SC_DOT4
    localparam int DOT_LANES = 4;
`else
    localparam int DOT_LANES = 1;
`endif
    localparam int PE_BITS = DOT_LANES * DATA_WIDTH;
    localparam int ARITH_STAGES = DOT_LANES == 4 ? PE_STAGES : 1;
    localparam int GROUP_DEPTH = (DEPTH + DOT_LANES-1) / DOT_LANES;
    wire [K_SIZE_WIDTH-1:0] groups =
        K_SIZE_WIDTH'((32'(tile_k_size) + DOT_LANES - 1) / DOT_LANES);
    logic [PE_BITS-1:0] lane_mask;
    logic [2:0] valid_bytes;
    if (DOT_LANES == 4) begin : gen_tail_mask
        // Carry the tail mask with the synchronous SRAM response before skew.
        logic [K_SIZE_WIDTH-1:0] active_k;
        always_ff @(posedge clk) begin
            if (start) active_k <= tile_k_size;
            if (operand_read_enable)
                valid_bytes <= (operand_k_index == ADDR_WIDTH'(active_k >> 2) &&
                                active_k[1:0] != 0) ? {1'b0,active_k[1:0]} : 3'd4;
        end
    end else begin : gen_scalar
        assign valid_bytes = 3'd1;
    end
    for (genvar i=0; i<DOT_LANES; i++) begin : gen_lane
        assign lane_mask[i*DATA_WIDTH+:DATA_WIDTH] = {DATA_WIDTH{valid_bytes > 3'(i)}};
    end
    logic [ROWS*PE_BITS-1:0] operand_a_data;
    logic [COLS*PE_BITS-1:0] operand_b_data;
    logic signed [PE_BITS-1:0] matrix_a_data [ROWS];
    logic signed [PE_BITS-1:0] matrix_b_data [COLS];
    logic matrix_a_valid [ROWS];
    logic matrix_b_valid [COLS];
    logic result_write_enable;
    logic [ROW_INDEX_WIDTH-1:0] result_row;
    logic [C_ADDR_WIDTH-1:0] result_write_addr;
    logic [COLS*ACC_WIDTH-1:0] result_write_data;

    gemm_cycle_controller #(
        .ROWS(ROWS), .COLS(COLS), .DEPTH(GROUP_DEPTH), .PE_STAGES(ARITH_STAGES),
        .ADDR_WIDTH(ADDR_WIDTH), .K_SIZE_WIDTH(K_SIZE_WIDTH),
        .ROW_INDEX_WIDTH(ROW_INDEX_WIDTH)
    ) u_controller (
        .clk(clk), .reset(reset), .start(start), .tile_k_size(groups),
`ifdef NPU_QUEUE5
        .fp16,
`endif
        .clear_acc(clear_acc), .writeback_en(writeback_en),
        .clear(matrix_clear), .read_en(operand_read_enable),
        .read_addr(operand_k_index), .feed_valid(operand_valid),
        .c_wen(result_write_enable), .c_row(result_row),
        .busy(busy), .done(done)
    );

    // A has one SRAM lane per PE row; B is stored transposed, one per column.
`ifdef NPU_QUEUE5
    queue5_operands #(.WEIGHTS(1'b0)) u_a_buffer (
        .gemv_req, .gemv_data(gemv_a_data),
`else
    operand_banks #(
        .ELEM_WIDTH(DATA_WIDTH), .LANE_COUNT(ROWS),
        .MEM_WORD_WIDTH(MEM_WORD_WIDTH), .K_DEPTH(DEPTH),
        .BUFFER_COUNT(A_BUFFER_COUNT), .K_ADDR_WIDTH(ADDR_WIDTH)
    ) u_a_buffer (
`endif
        .clk(clk), .wen(a_wen), .wbank(a_wbank), .wlane(a_wlane),
        .waddr(a_waddr), .wdata(a_wdata), .ren(operand_read_enable),
        .rbank(a_rbank), .r_k_index(operand_k_index), .rdata(operand_a_data)
    );

`ifdef NPU_QUEUE5
    queue5_operands #(.WEIGHTS(1'b1)) u_b_buffer (
        .gemv_req, .gemv_data(gemv_b_data),
`else
    operand_banks #(
        .ELEM_WIDTH(DATA_WIDTH), .LANE_COUNT(COLS),
        .MEM_WORD_WIDTH(MEM_WORD_WIDTH), .K_DEPTH(DEPTH),
        .BUFFER_COUNT(B_BUFFER_COUNT), .K_ADDR_WIDTH(ADDR_WIDTH)
    ) u_b_buffer (
`endif
        .clk(clk), .wen(b_wen), .wbank(b_wbank), .wlane(b_wlane),
        .waddr(b_waddr), .wdata(b_wdata), .ren(operand_read_enable),
        .rbank(b_rbank), .r_k_index(operand_k_index), .rdata(operand_b_data)
    );

    for (genvar row = 0; row < ROWS; row++) begin : gen_a_lane
        assign matrix_a_data[row] = $signed(operand_a_data[row*PE_BITS +: PE_BITS] & lane_mask);
        assign matrix_a_valid[row] = operand_valid;
    end
    for (genvar col = 0; col < COLS; col++) begin : gen_b_lane
        assign matrix_b_data[col] = $signed(operand_b_data[col*PE_BITS +: PE_BITS] & lane_mask);
        assign matrix_b_valid[col] = operand_valid;
    end

    // Four converters serve one completed row per clock. SC already
    // returns binary32 results from its independent exact accumulator.
`ifdef NPU_QUEUE5
`ifndef NPU_SC_DOT4
    logic [87:0] wide [ROWS][COLS];
    logic [2:0] special [ROWS][COLS];
    logic [31:0] packed_fp [COLS];
    for (genvar col=0; col<COLS; col++) begin : converters
        queue5_fp_pack pack_row (.fixed_sum(wide[result_row][col]),
            .special(special[result_row][col]), .bits(packed_fp[col]));
    end
`endif
`endif
    gemm_array #(
`ifdef NPU_SC_DOT4
        .DATA_WIDTH(PE_BITS),
`elsif NPU_QUEUE5
        .DATA_WIDTH(DATA_WIDTH), .DOT_LANES(DOT_LANES), .PE_STAGES(ARITH_STAGES),
`else
        .DATA_WIDTH(DATA_WIDTH),
`endif
        .ROWS(ROWS), .COLS(COLS), .ACC_WIDTH(ACC_WIDTH)
    ) u_gemm_array (
        .clk(clk), .reset(reset), .clear(matrix_clear),
`ifdef NPU_SC_DOT4
        .valid_bytes, .fp16,
`elsif NPU_QUEUE5
        .fp16, .fp_sum(wide), .fp_special(special),
`endif
        .a_in(matrix_a_data), .a_valid_in(matrix_a_valid),
        .b_in(matrix_b_data), .b_valid_in(matrix_b_valid), .acc_out(acc_out)
    );

    assign result_write_addr = psum_wr_en ? psum_wr_addr :
        c_base_addr + C_ADDR_WIDTH'(result_row);
    always_comb begin
        for (int col = 0; col < COLS; col++)
            result_write_data[col*ACC_WIDTH +: ACC_WIDTH] =
`ifdef NPU_QUEUE5
`ifndef NPU_SC_DOT4
                fp16 ? packed_fp[col] :
`endif
`endif
                acc_out[result_row][col];
    end

    // Each slot has one physical access per cycle. A consumer can drain
    // another slot during either half of a PSUM read-modify-write.
    localparam int SLOT_WIDTH = (PSUM_SLOTS <= 1) ? 1 : $clog2(PSUM_SLOTS);
    typedef logic [COLS*ACC_WIDTH-1:0] c_row_t;
    logic [SLOT_WIDTH-1:0] write_slot, psum_slot, drain_slot;
    c_row_t bank_data [PSUM_SLOTS];
    logic c_wen;
    assign c_wen = result_write_enable || psum_wr_en;
    assign write_slot = SLOT_WIDTH'(32'(result_write_addr) / ROWS);
    assign psum_slot = SLOT_WIDTH'(32'(psum_raddr) / ROWS);
    assign drain_slot = SLOT_WIDTH'(32'(c_raddr) / ROWS);

    for (genvar slot = 0; slot < PSUM_SLOTS; slot++) begin : gen_result_bank
        c_row_t mem [ROWS];
        logic [ROW_INDEX_WIDTH-1:0] addr;
        logic wr, psum_rd, drain_rd;
        assign wr = c_wen && write_slot == SLOT_WIDTH'(slot);
        assign psum_rd = psum_ren && psum_slot == SLOT_WIDTH'(slot);
        assign drain_rd = c_ren && drain_slot == SLOT_WIDTH'(slot);
        assign addr = wr ? ROW_INDEX_WIDTH'(32'(result_write_addr) % ROWS) :
                  psum_rd ? ROW_INDEX_WIDTH'(32'(psum_raddr) % ROWS) :
                 drain_rd ? ROW_INDEX_WIDTH'(32'(c_raddr) % ROWS) : '0;
        always_ff @(posedge clk)
            if (wr) mem[addr] <= psum_wr_en ? psum_wr_data : result_write_data;
        assign bank_data[slot] = mem[addr];

`ifndef SYNTHESIS
        always @(posedge clk) if (!reset)
            assert ($onehot0({wr, psum_rd, drain_rd}))
                else $fatal(1, "Conflicting accesses to C bank %0d", slot);
`endif
    end

    // Hold each response independently, even if the other reader selects
    // the same bank on a later cycle.
    always_ff @(posedge clk) begin
        if (psum_ren) psum_rdata <= bank_data[psum_slot];
        if (c_ren) c_rdata <= bank_data[drain_slot];
    end

`ifndef SYNTHESIS
    always @(posedge clk) if (!reset) begin
        assert (!(result_write_enable && psum_wr_en));
        if (psum_ren) assert (32'(psum_raddr) < C_DEPTH);
        if (c_ren) assert (32'(c_raddr) < C_DEPTH);
    end
`endif
endmodule
