// Only the SC event build uses these adapters. Zero plan words preserve
// the original scheduler so an older image can serve as a timing control.
`include "gemm_tile_scheduler_ports.svh"
    wire planned = sc_ports::planned;
    wire old_a, old_b, old_ar, old_br, old_ad, old_bd, old_ra, old_rb;
    wire old_start, old_clear, old_write, old_busy, old_done;
    wire [15:0] old_lm, old_ln, old_lk, old_m, old_n;
    wire [8:0] old_size, old_k;
    rtl_gemm_tile_scheduler #(
        .TILE_COUNT_WIDTH(TILE_COUNT_WIDTH), .K_TILE_SIZE(K_TILE_SIZE), .K_SIZE_WIDTH(K_SIZE_WIDTH), .ENABLE_MULTI_K_A_REUSE(ENABLE_MULTI_K_A_REUSE),
        .A_REUSE_BLOCK_SIZE(A_REUSE_BLOCK_SIZE), .A_BUFFER_COUNT(A_BUFFER_COUNT), .B_BUFFER_COUNT(B_BUFFER_COUNT)
    ) legacy (
        .start(start && !planned),
        .a_load_req(old_a), .b_load_req(old_b),
        .load_m_tile_idx(old_lm), .load_n_tile_idx(old_ln), .load_k_tile_idx(old_lk),
        .load_k_size(old_size), .compute_k_size(old_k),
        .a_compute_req(old_ar), .b_compute_req(old_br),
        .a_compute_done(old_ad), .b_compute_done(old_bd),
        .a_release_bank(old_ra), .b_release_bank(old_rb),
        .matrix_start(old_start), .clear_acc(old_clear), .writeback_en(old_write),
        .compute_m_tile_idx(old_m), .compute_n_tile_idx(old_n),
        .busy(old_busy), .done(old_done), .*
    );

    import "DPI-C" function void sc_loop_tick(
        input bit rst, launch, aa, ba, ad, bd, ag, bg, operands, matrix, written,
        output bit [159:0] signals);
    logic [159:0] q;
    always @(posedge clk) if (reset || (planned && (start || q[128] || q[129]))) begin
        bit [159:0] signals;
        if (!reset && start) begin
            assert (TILE_COUNT_WIDTH==16 && K_TILE_SIZE==256 && A_REUSE_BLOCK_SIZE==4 &&
                    A_BUFFER_COUNT==2 && B_BUFFER_COUNT==2 && !enable_pool_channel_tiling);
        end
        sc_loop_tick(reset, start, a_load_accept, b_load_accept, a_load_done, b_load_done,
                     a_compute_grant, b_compute_grant, operand_done, matrix_done,
                     writeback_done, signals);
        q <= signals;
    end
    wire [14:0] ctrl = q[142:128];
    // Forward the final load completion into bank acquisition on this edge.
    wire reserve = ctrl[4] && (ctrl[5] || a_load_done) && (ctrl[6] || b_load_done);
    assign busy = planned ? ctrl[0] : old_busy;
    assign done = planned ? ctrl[1] : old_done;
    assign a_load_req = planned ? ctrl[2] : old_a;
    assign b_load_req = planned ? ctrl[3] : old_b;
    assign a_compute_req = planned ? reserve && !ctrl[7] : old_ar;
    assign b_compute_req = planned ? reserve && !ctrl[8] : old_br;
    assign a_compute_done = planned ? ctrl[9] && operand_done : old_ad;
    assign b_compute_done = planned ? ctrl[9] && operand_done : old_bd;
    assign a_release_bank = planned ? ctrl[10] : old_ra;
    assign b_release_bank = planned ? ctrl[11] : old_rb;
    assign matrix_start = planned ? ctrl[12] : old_start;
    assign clear_acc = planned ? ctrl[13] : old_clear;
    assign writeback_en = planned ? ctrl[14] : old_write;
    assign load_m_tile_idx = planned ? q[15:0] : old_lm;
    assign load_n_tile_idx = planned ? q[31:16] : old_ln;
    assign load_k_tile_idx = planned ? q[47:32] : old_lk;
    assign load_k_size = planned ? q[56:48] : old_size;
    assign compute_m_tile_idx = planned ? q[79:64] : old_m;
    assign compute_n_tile_idx = planned ? q[95:80] : old_n;
    assign compute_k_size = planned ? q[104:96] : old_k;
endmodule

// Pin the resident physical bank between uses. Returning it to READY
// would let the lower numbered, prefetched bank win the next grant.
`include "operand_bank_controller_ports.svh"
    logic retained;
    wire pin = sc_ports::planned && !release_bank;
    wire grant;
    rtl_operand_bank_controller #(.BUFFER_COUNT(BUFFER_COUNT)) banks (
        .compute_req(compute_req && !retained), .compute_grant(grant),
        .compute_done(compute_done && !pin), .*
    );
    assign compute_grant = retained ? compute_req : grant;
    always @(posedge clk) begin
        if (reset) retained <= 0;
        else if (compute_done) retained <= pin;
        else if (compute_grant) retained <= 0;
    end
endmodule
