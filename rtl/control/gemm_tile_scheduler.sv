
module gemm_tile_scheduler #(
    parameter int unsigned TILE_COUNT_WIDTH = 16,
    parameter int unsigned K_TILE_SIZE = 256,
    parameter int unsigned K_SIZE_WIDTH = $clog2(K_TILE_SIZE + 1),
    parameter bit ENABLE_MULTI_K_A_REUSE = 1'b0,
    parameter int unsigned A_REUSE_BLOCK_SIZE = 4,
    parameter int unsigned A_BUFFER_COUNT = 2,
    parameter int unsigned B_BUFFER_COUNT = 2
) (
    input logic clk,
    input logic reset,

    input logic start,
    input logic enable_multi_k_a_reuse,
    input logic enable_b_stationary,
    input logic enable_pool_channel_tiling,

    input logic [TILE_COUNT_WIDTH-1:0] m_tile_count,
    input logic [TILE_COUNT_WIDTH-1:0] n_tile_count,
    input logic [TILE_COUNT_WIDTH-1:0] k_tile_count,
    input logic [K_SIZE_WIDTH-1:0] last_k_size,

    output logic a_load_req,
    input logic a_load_accept,
    input logic a_load_done,

    output logic b_load_req,
    input logic b_load_accept,
    input logic b_load_done,

    output logic [TILE_COUNT_WIDTH-1:0] load_m_tile_idx,
    output logic [TILE_COUNT_WIDTH-1:0] load_n_tile_idx,
    output logic [TILE_COUNT_WIDTH-1:0] load_k_tile_idx,
    output logic [K_SIZE_WIDTH-1:0] load_k_size,

    output logic a_compute_req,
    input logic a_compute_grant,
    output logic a_compute_done,
    output logic a_release_bank,

    output logic b_compute_req,
    input logic b_compute_grant,
    output logic b_compute_done,
    output logic b_release_bank,

    output logic matrix_start,
`ifdef NPU_FLEXCROSS
    // The PE has finished using A/B. The PSUM may still own this tile.
    input logic operand_done,
`endif
    input logic matrix_done,
    input logic writeback_done,

    output logic clear_acc,
    output logic writeback_en,
    output logic [K_SIZE_WIDTH-1:0] compute_k_size,

    output logic [TILE_COUNT_WIDTH-1:0] compute_m_tile_idx,
    output logic [TILE_COUNT_WIDTH-1:0] compute_n_tile_idx,

    output logic busy,
    output logic done
);

    typedef logic [K_SIZE_WIDTH-1:0] k_size_t;

    localparam k_size_t FULL_K_SIZE = k_size_t'(K_TILE_SIZE);

    typedef enum logic [1:0] {
        LD_IDLE,
        LD_REQ,
        LD_WAIT
    } load_state_t;

    typedef enum logic [2:0] {
        CP_IDLE,
`ifdef NPU_FLEXCROSS
        CP_WAIT_PSUM,
`else
        CP_ACQUIRE,
`endif
        CP_LAUNCH,
        CP_RUN,
        CP_WAIT_WRITEBACK
    } compute_state_t;

    load_state_t load_state;
    compute_state_t compute_state;

    logic [TILE_COUNT_WIDTH-1:0] m_tile_count_q;
    logic [TILE_COUNT_WIDTH-1:0] n_tile_count_q;
    logic [TILE_COUNT_WIDTH-1:0] k_tile_count_q;
    k_size_t last_k_size_q;

    logic active_q;
    logic done_q;
    logic b_stationary_q;
    logic multi_k_a_reuse_q;
    logic pool_channel_tiling_q;

    // ============================================================
    // Traversal cursor
    // ============================================================

    logic next_valid_q;

    logic [TILE_COUNT_WIDTH-1:0] next_m_q;
    logic [TILE_COUNT_WIDTH-1:0] next_n_q;
    logic [TILE_COUNT_WIDTH-1:0] next_k_q;

    logic [TILE_COUNT_WIDTH-1:0] policy_next_m;
    logic [TILE_COUNT_WIDTH-1:0] policy_next_n;
    logic [TILE_COUNT_WIDTH-1:0] policy_next_k;

    logic policy_next_valid;
    logic policy_reuse_a;
    logic policy_allow_a_load;
    logic policy_release_a;
    logic policy_a_reuse_enabled;

    // ============================================================
    // A(M,K) tag for the load cursor. The bank controller separately
    // holds the physical bank until the running tile releases its operands.
    // ============================================================

    logic resident_a_valid_q;
    logic [TILE_COUNT_WIDTH-1:0] resident_a_m_q;
    logic [TILE_COUNT_WIDTH-1:0] resident_a_k_q;

    // ============================================================
    // B(K,N) tag. Each K slice is shared by the M tiles in one group.
    // ============================================================

    logic resident_b_valid_q;
    logic [TILE_COUNT_WIDTH-1:0] resident_b_n_q;
    logic [TILE_COUNT_WIDTH-1:0] resident_b_k_q;

    // ============================================================
    // Load pipeline
    // ============================================================

    logic [TILE_COUNT_WIDTH-1:0] load_m_q;
    logic [TILE_COUNT_WIDTH-1:0] load_n_q;
    logic [TILE_COUNT_WIDTH-1:0] load_k_q;

    logic a_reuse_q;
    logic b_reuse_q;

    logic a_load_issued_q;
    logic b_load_issued_q;
    logic a_load_finished_q;
    logic b_load_finished_q;

    logic a_load_accept_effective;
    logic a_load_done_effective;
    logic b_load_accept_effective;
    logic b_load_done_effective;

    // ============================================================
    // Ready queue
    // ============================================================

    logic ready_valid_q;

    logic [TILE_COUNT_WIDTH-1:0] ready_m_q;
    logic [TILE_COUNT_WIDTH-1:0] ready_n_q;
    logic [TILE_COUNT_WIDTH-1:0] ready_k_q;

    // ============================================================
    // Compute pipeline
    // ============================================================

    logic [TILE_COUNT_WIDTH-1:0] compute_m_q;
    logic [TILE_COUNT_WIDTH-1:0] compute_n_q;
    logic [TILE_COUNT_WIDTH-1:0] compute_k_q;

    logic a_acquired_q;
    logic b_acquired_q;

    // ============================================================
    // Tile policy
    // ============================================================

    gemm_tile_order #(
        .TILE_COUNT_WIDTH(TILE_COUNT_WIDTH),
        .ENABLE_MULTI_K_A_REUSE(ENABLE_MULTI_K_A_REUSE),
        .A_REUSE_BLOCK_SIZE(A_REUSE_BLOCK_SIZE)
    ) u_gemm_tile_order (
        .enable_multi_k_a_reuse(multi_k_a_reuse_q),
        .enable_b_stationary(b_stationary_q),
        .enable_pool_channel_tiling(pool_channel_tiling_q),

        .m_tile_count(m_tile_count_q),
        .n_tile_count(n_tile_count_q),
        .k_tile_count(k_tile_count_q),

        .cursor_m(next_m_q),
        .cursor_n(next_n_q),
        .cursor_k(next_k_q),

        .next_m(policy_next_m),
        .next_n(policy_next_n),
        .next_k(policy_next_k),
        .next_valid(policy_next_valid),

        .resident_a_valid(resident_a_valid_q),
        .resident_a_m(resident_a_m_q),
        .resident_a_k(resident_a_k_q),

        .reuse_a(policy_reuse_a),
        .allow_new_a_load(policy_allow_a_load),

        .compute_m(compute_m_q),
        .compute_n(compute_n_q),
        .release_a(policy_release_a),
        .release_b(b_release_bank),

        .a_reuse_enabled(policy_a_reuse_enabled)
    );

    // ============================================================
    // Coordinates
    // ============================================================

    assign load_m_tile_idx = load_m_q;
    assign load_n_tile_idx = load_n_q;
    assign load_k_tile_idx = load_k_q;

    assign compute_m_tile_idx = compute_m_q;
    assign compute_n_tile_idx = compute_n_q;

    assign load_k_size =
        (
            (k_tile_count_q != '0) &&
            (
                load_k_q ==
                (k_tile_count_q - TILE_COUNT_WIDTH'(1))
            )
        )
            ? last_k_size_q
            : FULL_K_SIZE;

    assign compute_k_size =
        (
            (k_tile_count_q != '0) &&
            (
                compute_k_q ==
                (k_tile_count_q - TILE_COUNT_WIDTH'(1))
            )
        )
            ? last_k_size_q
            : FULL_K_SIZE;

    assign clear_acc = (compute_k_q == '0);

    assign writeback_en =
        (k_tile_count_q != '0) &&
        (
            compute_k_q ==
            (k_tile_count_q - TILE_COUNT_WIDTH'(1))
        );

    // ============================================================
    // A load
    // ============================================================

    assign a_load_req =
        (load_state == LD_REQ) &&
        !a_load_issued_q &&
        !a_reuse_q &&
        policy_allow_a_load;

    assign a_load_accept_effective =
        a_reuse_q || a_load_accept;

    assign a_load_done_effective =
        a_reuse_q || a_load_done;

    // ============================================================
    // B load
    //
    // A new (K,N) waits for the previous load tag to be released.
    // ============================================================

    assign b_load_req =
        (load_state == LD_REQ) &&
        !b_load_issued_q &&
        !b_reuse_q &&
        (!b_stationary_q || !resident_b_valid_q);

    assign b_load_accept_effective =
        b_reuse_q || b_load_accept;

    assign b_load_done_effective =
        b_reuse_q || b_load_done;

    // ============================================================
    // Compute acquisition
    // ============================================================

    // Acquire each bank once, remembering grants until both arrive.
`ifdef NPU_FLEXCROSS
    // A completed loader can feed the arbiter on its final cycle. If either
    // bank stalls, the existing one-entry ready slot keeps the coordinates.
    wire load_complete = load_state == LD_WAIT &&
        (a_load_finished_q || a_load_done_effective) &&
        (b_load_finished_q || b_load_done_effective);
    wire reserve = (ready_valid_q || load_complete) &&
        (compute_state == CP_IDLE || compute_state == CP_WAIT_PSUM ||
         compute_state == CP_WAIT_WRITEBACK);
    assign a_compute_req = reserve && !a_acquired_q;
    assign b_compute_req = reserve && !b_acquired_q;
    assign a_compute_done = compute_state == CP_RUN && operand_done;
    assign b_compute_done = a_compute_done;

    // Old coordinates, clear_acc, release policy and parameter tags must
    // remain stable through the retiring edge, even with two early grants.
    wire can_advance = compute_state == CP_IDLE ||
        (compute_state == CP_WAIT_PSUM && matrix_done && !writeback_en) ||
        (compute_state == CP_WAIT_WRITEBACK && writeback_done);
    wire handoff = reserve && can_advance &&
        (a_acquired_q || a_compute_grant) && (b_acquired_q || b_compute_grant);
`ifndef SYNTHESIS
    // The bypass and saved ready slot describe the same single-entry path.
    always @(posedge clk) if (!reset && active_q) begin
        assert (!(ready_valid_q && load_complete));
        if (a_acquired_q || b_acquired_q) assert (ready_valid_q);
        if (a_compute_grant) assert (a_compute_req);
        if (b_compute_grant) assert (b_compute_req);
        if (compute_state == CP_WAIT_PSUM && !matrix_done) assert (!handoff);
        if (compute_state == CP_WAIT_WRITEBACK && !writeback_done) assert (!handoff);
    end
`endif
`else
    assign a_compute_req =
        (compute_state == CP_ACQUIRE) && !a_acquired_q;

    assign b_compute_req =
        (compute_state == CP_ACQUIRE) && !b_acquired_q;

    assign a_compute_done =
        (compute_state == CP_RUN) &&
        matrix_done;

    assign b_compute_done =
        (compute_state == CP_RUN) &&
        matrix_done;
`endif

    assign matrix_start = (compute_state == CP_LAUNCH);

    assign a_release_bank = policy_release_a;

    assign busy = active_q;
    assign done = done_q;

    // ============================================================
    // Scheduler state
    // ============================================================

    always_ff @(posedge clk) begin
        if (reset) begin

            m_tile_count_q <= '0;
            n_tile_count_q <= '0;
            k_tile_count_q <= '0;
            last_k_size_q <= '0;

            active_q <= 1'b0;
            done_q <= 1'b0;

            b_stationary_q <= 1'b0;
            multi_k_a_reuse_q <= 1'b0;
            pool_channel_tiling_q <= 1'b0;

            next_valid_q <= 1'b0;
            next_m_q <= '0;
            next_n_q <= '0;
            next_k_q <= '0;

            resident_a_valid_q <= 1'b0;
            resident_a_m_q <= '0;
            resident_a_k_q <= '0;

            resident_b_valid_q <= 1'b0;
            resident_b_n_q <= '0;
            resident_b_k_q <= '0;

            load_state <= LD_IDLE;
            load_m_q <= '0;
            load_n_q <= '0;
            load_k_q <= '0;

            a_reuse_q <= 1'b0;
            b_reuse_q <= 1'b0;

            a_load_issued_q <= 1'b0;
            b_load_issued_q <= 1'b0;
            a_load_finished_q <= 1'b0;
            b_load_finished_q <= 1'b0;

            ready_valid_q <= 1'b0;
            ready_m_q <= '0;
            ready_n_q <= '0;
            ready_k_q <= '0;

            compute_state <= CP_IDLE;
            compute_m_q <= '0;
            compute_n_q <= '0;
            compute_k_q <= '0;

            a_acquired_q <= 1'b0;
            b_acquired_q <= 1'b0;

        end else begin

            done_q <= 1'b0;

            if (start && !active_q) begin

                m_tile_count_q <= m_tile_count;
                n_tile_count_q <= n_tile_count;
                k_tile_count_q <= k_tile_count;
                last_k_size_q <= last_k_size;

                active_q <= 1'b1;

                b_stationary_q <=
                    enable_b_stationary &&
                    (!enable_pool_channel_tiling || k_tile_count == 1);

                multi_k_a_reuse_q <= enable_multi_k_a_reuse;
                pool_channel_tiling_q <= enable_pool_channel_tiling;

                next_valid_q <= 1'b1;
                next_m_q <= '0;
                next_n_q <= '0;
                next_k_q <= '0;

                resident_a_valid_q <= 1'b0;
                resident_a_m_q <= '0;
                resident_a_k_q <= '0;

                resident_b_valid_q <= 1'b0;
                resident_b_n_q <= '0;
                resident_b_k_q <= '0;

                load_state <= LD_IDLE;

                a_reuse_q <= 1'b0;
                b_reuse_q <= 1'b0;

                a_load_issued_q <= 1'b0;
                b_load_issued_q <= 1'b0;
                a_load_finished_q <= 1'b0;
                b_load_finished_q <= 1'b0;

                ready_valid_q <= 1'b0;
                compute_state <= CP_IDLE;

                a_acquired_q <= 1'b0;
                b_acquired_q <= 1'b0;

            end else if (active_q) begin

                // At launch both compute banks are locked and the ready slot
                // has just emptied. On the last use of A, the loader can now
                // target the spare bank. Never clear the new tag on completion
                // of the old tile. A single bank must wait for actual release.
                if (policy_release_a &&
                    ((A_BUFFER_COUNT > 1) ? matrix_start : a_compute_done))
                    resident_a_valid_q <= 1'b0;

                // The last M may prefetch a new B into the spare bank.
                // An unbuffered stream must wait for physical release.
                if (b_release_bank &&
`ifdef NPU_FLEXCROSS
                    ((B_BUFFER_COUNT > 1) ? matrix_start : b_compute_done))
`else
                    ((B_BUFFER_COUNT > 1 && k_tile_count_q > 1) ? matrix_start : b_compute_done))
`endif
                    resident_b_valid_q <= 1'b0;

                // ================================================
                // LOAD FSM
                // ================================================

                case (load_state)

                    LD_IDLE: begin
                        if (
                            next_valid_q &&
                            !ready_valid_q
                        ) begin
                            load_m_q <= next_m_q;
                            load_n_q <= next_n_q;
                            load_k_q <= next_k_q;

                            a_reuse_q <= policy_reuse_a;

                            b_reuse_q <=
                                b_stationary_q &&
                                resident_b_valid_q &&
                                (next_n_q == resident_b_n_q) &&
                                (next_k_q == resident_b_k_q);

                            a_load_issued_q <= 1'b0;
                            b_load_issued_q <= 1'b0;
                            a_load_finished_q <= 1'b0;
                            b_load_finished_q <= 1'b0;

                            next_m_q <= policy_next_m;
                            next_n_q <= policy_next_n;
                            next_k_q <= policy_next_k;
                            next_valid_q <= policy_next_valid;

                            load_state <= LD_REQ;
                        end
                    end

                    LD_REQ: begin

                        if (a_load_done_effective)
                            a_load_finished_q <= 1'b1;

                        if (b_load_done_effective)
                            b_load_finished_q <= 1'b1;

                        if (a_load_accept_effective) begin
                            a_load_issued_q <= 1'b1;

                            if (
                                policy_a_reuse_enabled &&
                                !a_reuse_q &&
                                a_load_accept
                            ) begin
                                resident_a_valid_q <= 1'b1;
                                resident_a_m_q <= load_m_q;
                                resident_a_k_q <= load_k_q;
                            end
                        end

                        if (b_load_accept_effective) begin
                            b_load_issued_q <= 1'b1;

                            if (
                                b_stationary_q &&
                                !b_reuse_q &&
                                b_load_accept
                            ) begin
                                resident_b_valid_q <= 1'b1;
                                resident_b_n_q <= load_n_q;
                                resident_b_k_q <= load_k_q;
                            end
                        end

                        if (
                            (
                                a_load_issued_q ||
                                a_load_accept_effective
                            ) &&
                            (
                                b_load_issued_q ||
                                b_load_accept_effective
                            )
                        ) begin
                            load_state <= LD_WAIT;
                        end
                    end

                    LD_WAIT: begin

                        if (a_load_done_effective)
                            a_load_finished_q <= 1'b1;

                        if (b_load_done_effective)
                            b_load_finished_q <= 1'b1;

`ifdef NPU_FLEXCROSS
                        if (load_complete) begin
`else
                        if ((a_load_finished_q || a_load_done_effective) &&
                            (b_load_finished_q || b_load_done_effective)) begin
`endif
                            ready_valid_q <= 1'b1;

                            ready_m_q <= load_m_q;
                            ready_n_q <= load_n_q;
                            ready_k_q <= load_k_q;

                            a_load_issued_q <= 1'b0;
                            b_load_issued_q <= 1'b0;
                            a_load_finished_q <= 1'b0;
                            b_load_finished_q <= 1'b0;

                            load_state <= LD_IDLE;
                        end
                    end

                    default: begin
                        load_state <= LD_IDLE;
                    end

                endcase

                // ================================================
                // COMPUTE FSM
                // ================================================

`ifdef NPU_FLEXCROSS
                // Reserving A/B changes only bank ownership. Launch remains
                // registered, so no SRAM read depends on a combinational grant.
                if (handoff) begin
                    compute_m_q <= ready_valid_q ? ready_m_q : load_m_q;
                    compute_n_q <= ready_valid_q ? ready_n_q : load_n_q;
                    compute_k_q <= ready_valid_q ? ready_k_q : load_k_q;
                    ready_valid_q <= 1'b0;
                    a_acquired_q <= 1'b0;
                    b_acquired_q <= 1'b0;
                    compute_state <= CP_LAUNCH;
                end else begin
                    if (a_compute_grant) a_acquired_q <= 1'b1;
                    if (b_compute_grant) b_acquired_q <= 1'b1;
                    case (compute_state)
                        CP_LAUNCH: compute_state <= CP_RUN;
                        CP_RUN: if (operand_done) begin
                            if (!matrix_done) compute_state <= CP_WAIT_PSUM;
                            else compute_state <= writeback_en ? CP_WAIT_WRITEBACK : CP_IDLE;
                        end
                        CP_WAIT_PSUM: if (matrix_done)
                            compute_state <= writeback_en ? CP_WAIT_WRITEBACK : CP_IDLE;
                        CP_WAIT_WRITEBACK: if (writeback_done)
                            compute_state <= CP_IDLE;
                        default: compute_state <= CP_IDLE;
                    endcase
                end
`else
                case (compute_state)

                    CP_IDLE: begin
                        if (ready_valid_q) begin
                            a_acquired_q <= 1'b0;
                            b_acquired_q <= 1'b0;
                            compute_state <= CP_ACQUIRE;
                        end
                    end

                    CP_ACQUIRE: begin

                        if (a_compute_grant)
                            a_acquired_q <= 1'b1;

                        if (b_compute_grant)
                            b_acquired_q <= 1'b1;

                        if (
                            (
                                a_acquired_q ||
                                a_compute_grant
                            ) &&
                            (
                                b_acquired_q ||
                                b_compute_grant
                            )
                        ) begin
                            compute_m_q <= ready_m_q;
                            compute_n_q <= ready_n_q;
                            compute_k_q <= ready_k_q;

                            ready_valid_q <= 1'b0;

                            a_acquired_q <= 1'b0;
                            b_acquired_q <= 1'b0;

                            compute_state <= CP_LAUNCH;
                        end
                    end

                    CP_LAUNCH: begin
                        compute_state <= CP_RUN;
                    end

                    CP_RUN: begin
                        if (matrix_done) begin

                            if (
                                (k_tile_count_q != '0) &&
                                (
                                    compute_k_q ==
                                    (
                                        k_tile_count_q -
                                        TILE_COUNT_WIDTH'(1)
                                    )
                                )
                            ) begin
                                compute_state <= CP_WAIT_WRITEBACK;
                            end else begin
                                compute_state <= CP_IDLE;
                            end
                        end
                    end

                    CP_WAIT_WRITEBACK: begin
                        if (writeback_done)
                            compute_state <= CP_IDLE;
                    end

                    default: begin
                        compute_state <= CP_IDLE;
                    end

                endcase
`endif

                // ================================================
                // Command completion
                // ================================================

                if (
                    !next_valid_q &&
                    (load_state == LD_IDLE) &&
                    !ready_valid_q &&
                    (compute_state == CP_IDLE)
                ) begin
                    active_q <= 1'b0;
                    done_q <= 1'b1;
                end

            end
        end
    end

endmodule
