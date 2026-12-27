
module gemm_tile_order #(
    parameter int unsigned TILE_COUNT_WIDTH = 16,
    parameter bit ENABLE_A_REUSE = 1'b1,
    parameter bit ENABLE_MULTI_K_A_REUSE = 1'b0,
    parameter int unsigned A_REUSE_BLOCK_SIZE = 4
) (
    input logic enable_multi_k_a_reuse,
    input logic enable_b_stationary,
    input logic enable_pool_channel_tiling,

    input logic [TILE_COUNT_WIDTH-1:0] m_tile_count,
    input logic [TILE_COUNT_WIDTH-1:0] n_tile_count,
    input logic [TILE_COUNT_WIDTH-1:0] k_tile_count,

    input logic [TILE_COUNT_WIDTH-1:0] cursor_m,
    input logic [TILE_COUNT_WIDTH-1:0] cursor_n,
    input logic [TILE_COUNT_WIDTH-1:0] cursor_k,

    output logic [TILE_COUNT_WIDTH-1:0] next_m,
    output logic [TILE_COUNT_WIDTH-1:0] next_n,
    output logic [TILE_COUNT_WIDTH-1:0] next_k,
    output logic next_valid,

    input logic resident_a_valid,
    input logic [TILE_COUNT_WIDTH-1:0] resident_a_m,
    input logic [TILE_COUNT_WIDTH-1:0] resident_a_k,

    output logic reuse_a,
    output logic allow_new_a_load,

    input logic [TILE_COUNT_WIDTH-1:0] compute_m,
    input logic [TILE_COUNT_WIDTH-1:0] compute_n,
    output logic release_a,
    output logic release_b,

    output logic a_reuse_enabled
);

    typedef logic [TILE_COUNT_WIDTH-1:0] tile_t;
    localparam tile_t BLOCK_SIZE = tile_t'(A_REUSE_BLOCK_SIZE);

    // The inner axis is N for resident A(M,K), M for resident B(K,N).
    // Fused channel tiling also walks M first, but keeps K innermost.
    logic m_inner, grouped, multi_k_a_reuse;
    tile_t inner_count, outer_count, cursor_inner, cursor_outer;
    tile_t compute_inner, next_inner, next_outer, block_base;
    logic [TILE_COUNT_WIDTH:0] block_end;
    logic last_in_group;

    assign m_inner = enable_b_stationary || enable_pool_channel_tiling;
    assign inner_count = m_inner ? m_tile_count : n_tile_count;
    assign outer_count = m_inner ? n_tile_count : m_tile_count;
    assign cursor_inner = m_inner ? cursor_m : cursor_n;
    assign cursor_outer = m_inner ? cursor_n : cursor_m;
    assign compute_inner = m_inner ? compute_m : compute_n;

    assign multi_k_a_reuse = ENABLE_A_REUSE && ENABLE_MULTI_K_A_REUSE &&
        enable_multi_k_a_reuse && !m_inner && (A_REUSE_BLOCK_SIZE > 1) &&
        (k_tile_count > 1) && (n_tile_count > 1);
    assign grouped = multi_k_a_reuse ||
        (enable_b_stationary && !enable_pool_channel_tiling && k_tile_count > 1);
    assign a_reuse_enabled = ENABLE_A_REUSE && !m_inner && n_tile_count > 1 &&
        (k_tile_count == 1 || multi_k_a_reuse);

    // The load cursor can be a group ahead of compute. Derive release
    // independently, including a short final group and non-power-of-two sizes.
    assign block_base = (cursor_inner / BLOCK_SIZE) * BLOCK_SIZE;
    assign block_end = {1'b0, block_base} + {1'b0, BLOCK_SIZE};
    assign last_in_group = (compute_inner == inner_count - 1'b1) ||
        (grouped && compute_inner % BLOCK_SIZE == BLOCK_SIZE - 1'b1);

    assign reuse_a = a_reuse_enabled && resident_a_valid &&
        (cursor_m == resident_a_m) && (cursor_k == resident_a_k) &&
        (cursor_n != (multi_k_a_reuse ? block_base : '0));
    assign allow_new_a_load = !a_reuse_enabled || !resident_a_valid;
    assign release_a = !a_reuse_enabled || last_in_group;
    assign release_b = !enable_b_stationary || last_in_group;

    // Grouped: outer -> inner group -> K -> element within group.
    // Ordinary: outer -> inner -> K (also covers both single-K orders).
    always_comb begin
        next_inner = cursor_inner;
        next_outer = cursor_outer;
        next_k = cursor_k;
        next_valid = (inner_count != 0 && outer_count != 0 && k_tile_count != 0);

        if (next_valid) begin
            if (grouped && cursor_inner < inner_count - 1'b1 &&
                {1'b0, cursor_inner} + 1'b1 < block_end) begin
                next_inner = cursor_inner + 1'b1;
            end else if (cursor_k < k_tile_count - 1'b1) begin
                next_k = cursor_k + 1'b1;
                if (grouped) next_inner = block_base;
            end else begin
                next_k = '0;
                if (cursor_inner < inner_count - 1'b1) begin
                    next_inner = cursor_inner + 1'b1;
                end else begin
                    next_inner = '0;
                    if (cursor_outer < outer_count - 1'b1)
                        next_outer = cursor_outer + 1'b1;
                    else
                        next_valid = 1'b0;
                end
            end
        end
    end

    assign next_m = m_inner ? next_inner : next_outer;
    assign next_n = m_inner ? next_outer : next_inner;

endmodule
