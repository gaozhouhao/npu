// P1 owns both memories for the duration of a MATRIX or GEMV command.
// GEMV addresses are in 32-byte fills and 16-byte reads, respectively.
package queue5_operand_pkg;
    typedef struct packed {
        logic active, a_wen, b_wen, b_wbank;
        logic [6:0] waddr;
        logic [255:0] wdata;
        logic ren, b_rbank;
        logic [7:0] step;
    } request_t;
endpackage

// One operand, two slots. Each slot contains four 1 KiB lanes. Four
// independent 32x64 single-port slices per lane allow a full-width write
// to one lane (MATRIX) or a 64-bit write to each lane (GEMV).
module queue5_operands #(
    parameter bit WEIGHTS = 1'b0
) (
    input logic clk,
    input logic wen, wbank,
    input logic [1:0] wlane,
    input logic [2:0] waddr,
    input logic [255:0] wdata,
    input logic ren, rbank,
    input logic [7:0] r_k_index,
    output logic [127:0] rdata,
    input queue5_operand_pkg::request_t gemv_req,
    output logic [127:0] gemv_data
);
    wire vector_mode = gemv_req.active;
    wire write_en = vector_mode ? (WEIGHTS ? gemv_req.b_wen : gemv_req.a_wen) : wen;
    wire write_slot = vector_mode ? WEIGHTS && gemv_req.b_wbank : wbank;
    wire [4:0] write_row = vector_mode ? gemv_req.waddr[6:2] : {2'b0, waddr};
    wire read_en = vector_mode ? gemv_req.ren : ren;
    wire read_slot = vector_mode ? WEIGHTS && gemv_req.b_rbank : rbank;
    // MATRIX group g uses the low/high 32 bits of row g/2 in every lane.
    // GEMV step g selects lanes 0,1 or 2,3 in row g/2 instead.
    wire [7:0] group_index = vector_mode ? gemv_req.step : r_k_index;
    logic slot_q, upper_q;
    logic [1:0] slice_q;
    always_ff @(posedge clk)
        if (read_en) begin
            slot_q <= read_slot;
            slice_q <= group_index[2:1];
            upper_q <= group_index[0];
        end

    logic [63:0] words [2][4][4];
    logic [63:0] lanes [4];
    for (genvar lane = 0; lane < 4; lane++) begin : gen_lane
        for (genvar slot = 0; slot < 2; slot++) begin : gen_slot
            for (genvar s = 0; s < 4; s++) begin : gen_slice
                wire write_hit = vector_mode ? (gemv_req.waddr[1:0] == s) : (wlane == lane);
                wire read_hit = group_index[2:1] == s &&
                    (!vector_mode || group_index[0] == 1'(lane / 2));
                operand_sram u_sram (
                    .clk,
                    .wen(write_en && write_slot == slot && write_hit),
                    .waddr(write_row),
                    .wdata(vector_mode ? gemv_req.wdata[64*lane+:64] : wdata[64*s+:64]),
                    .ren(read_en && read_slot == slot && read_hit),
                    .raddr(group_index[7:3]), .rdata(words[slot][lane][s])
                );
            end
        end
        assign lanes[lane] = words[slot_q][lane][slice_q];
        assign rdata[32*lane+:32] = upper_q ? lanes[lane][63:32] : lanes[lane][31:0];
    end
    assign gemv_data = upper_q ? {lanes[3],lanes[2]} : {lanes[1],lanes[0]};

`ifndef SYNTHESIS
    always @(posedge clk) begin
        if (vector_mode) assert (!(wen || ren));
        if (read_en && write_en) assert (read_slot != write_slot);
        if (!vector_mode && ren) assert (r_k_index < 64);
    end
`endif
endmodule
