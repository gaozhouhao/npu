`timescale 1ns/1ps

module gemm_tile_scheduler_tb #(
    parameter int unsigned A_BUFFER_COUNT = 2,
    parameter int unsigned B_BUFFER_COUNT = 2,
    parameter int unsigned TILE_COUNT_WIDTH = 4,
    parameter int unsigned K_TILE_SIZE = 256,
    parameter bit ENABLE_MULTI_K_A_REUSE = 1
);
    localparam int unsigned K_SIZE_WIDTH     = $clog2(K_TILE_SIZE + 1);

    typedef logic [TILE_COUNT_WIDTH-1:0] tile_count_t;
    typedef logic [K_SIZE_WIDTH-1:0]     k_size_t;

    logic clk, reset, start, busy, done;
    logic enable_pool_channel_tiling, enable_b_stationary, enable_multi_k_a_reuse;
    tile_count_t m_tile_count, n_tile_count, k_tile_count;
    tile_count_t m_tile_idx, n_tile_idx, k_tile_idx, compute_m, compute_n;
    k_size_t last_k_size, load_k_size, current_k_size;
    logic a_load_req, a_load_accept, a_load_done;
    logic b_load_req, b_load_accept, b_load_done;
    logic a_compute_req, a_compute_grant, a_compute_done, a_release_bank;
    logic b_compute_req, b_compute_grant, b_compute_done, b_release_bank;
    logic matrix_start, matrix_done, writeback_done, clear_acc, writeback_en;
`ifdef NPU_FLEXCROSS
    logic operand_done;
`endif

    gemm_tile_scheduler #(
        .TILE_COUNT_WIDTH(TILE_COUNT_WIDTH),
        .K_TILE_SIZE(K_TILE_SIZE), .K_SIZE_WIDTH(K_SIZE_WIDTH),
        .A_BUFFER_COUNT(A_BUFFER_COUNT), .B_BUFFER_COUNT(B_BUFFER_COUNT),
        .ENABLE_MULTI_K_A_REUSE(ENABLE_MULTI_K_A_REUSE)
    ) dut (
        .clk, .reset, .start, .busy, .done,
        .enable_multi_k_a_reuse, .enable_b_stationary, .enable_pool_channel_tiling,
        .m_tile_count, .n_tile_count, .k_tile_count, .last_k_size,
        .a_load_req, .a_load_accept, .a_load_done,
        .b_load_req, .b_load_accept, .b_load_done,
        .load_m_tile_idx(m_tile_idx), .load_n_tile_idx(n_tile_idx),
        .load_k_tile_idx(k_tile_idx), .load_k_size,
        .a_compute_req, .a_compute_grant, .a_compute_done, .a_release_bank,
        .b_compute_req, .b_compute_grant, .b_compute_done, .b_release_bank,
`ifdef NPU_FLEXCROSS
        .operand_done,
`endif
        .matrix_start, .matrix_done, .writeback_done, .clear_acc, .writeback_en,
        .compute_k_size(current_k_size),
        .compute_m_tile_idx(compute_m), .compute_n_tile_idx(compute_n)
    );

    initial clk = 0;
    always #5 clk = ~clk;

    task automatic reset_dut;
        reset = 1;
        start = 0;
        enable_pool_channel_tiling = 0;
        enable_b_stationary = 0;
        enable_multi_k_a_reuse = 0;
        a_load_accept = 0;
        a_load_done = 0;
        b_load_accept = 0;
        b_load_done = 0;
        a_compute_grant = 0;
        b_compute_grant = 0;
`ifdef NPU_FLEXCROSS
        operand_done = 0;
`endif
        matrix_done = 0;
        writeback_done = 0;
        m_tile_count = '0;
        n_tile_count = '0;
        k_tile_count = '0;
        last_k_size = '0;

        repeat (3) @(posedge clk);
        @(negedge clk);
        reset = 0;
        @(posedge clk);
        #1;
        if ({busy, done} !== 2'b00) $fatal(1, "Scheduler not idle after reset");
    endtask

    task automatic start_gemm(input tile_count_t m_count, n_count, k_count,
                              input k_size_t final_k_size);
        @(negedge clk);
        m_tile_count = m_count;
        n_tile_count = n_count;
        k_tile_count = k_count;
        last_k_size = final_k_size;
        start = 1;
        @(negedge clk);
        start = 0;
    endtask

    task automatic finish_gemm;
        wait (done === 1'b1);
        #1;
        if (busy !== 1'b0) $fatal(1, "Scheduler still busy in DONE");
        @(posedge clk);
        #1;
        if (done !== 1'b0) $fatal(1, "done must be a one-cycle pulse");
    endtask

    // Normal requests get staggered grants. The early completion case
    // finishes A before B is accepted, then grants both compute banks at once.
    task automatic service_tile(input tile_count_t m, n, k, input bit early_a);
        bit need_b, release_b, final_k;
        k_size_t expected_size;
        need_b = !enable_b_stationary || m == 0;
        release_b = !enable_b_stationary || m == m_tile_count - 1;
        final_k = k == k_tile_count - 1;
        expected_size = final_k ? last_k_size : k_size_t'(K_TILE_SIZE);

        wait (a_load_req === 1'b1);
        #1;
        if (busy !== 1'b1 || {m_tile_idx, n_tile_idx, k_tile_idx} !== {m, n, k} ||
            load_k_size !== expected_size)
            $fatal(1, "Wrong load at tile (%0d,%0d,%0d)", m, n, k);
        if (early_a && b_load_req !== 1'b1)
            $fatal(1, "Expected simultaneous A and B load requests");
        @(negedge clk);
        a_load_accept = 1;
        @(negedge clk);
        a_load_accept = 0;

        if (early_a) begin
            @(negedge clk);
            a_load_done = 1;
            @(negedge clk);
            a_load_done = 0;
            repeat (4) begin
                if (b_load_req !== 1'b1 || matrix_start !== 1'b0)
                    $fatal(1, "B must remain pending after early A completion");
                @(negedge clk);
            end
        end

        if (need_b) begin
            wait (b_load_req === 1'b1);
            if (!early_a) @(negedge clk);
            b_load_accept = 1;
            @(negedge clk);
            b_load_accept = 0;
        end
        if (!early_a) begin
            @(negedge clk);
            a_load_done = 1;
            @(negedge clk);
            a_load_done = 0;
        end
        if (need_b) begin
            repeat (early_a ? 3 : 1) @(negedge clk);
            b_load_done = 1;
            @(negedge clk);
            b_load_done = 0;
        end

        wait (a_compute_req === 1'b1 && (!early_a || b_compute_req === 1'b1));
        @(negedge clk);
        a_compute_grant = 1;
        b_compute_grant = early_a;
        @(negedge clk);
        a_compute_grant = 0;
        if (!early_a) begin
            wait (b_compute_req === 1'b1);
            @(negedge clk);
            b_compute_grant = 1;
            @(negedge clk);
        end
        b_compute_grant = 0;

        wait (matrix_start === 1'b1);
        #1;
        if (compute_m !== m || compute_n !== n || current_k_size !== expected_size ||
            clear_acc !== (k == 0) || writeback_en !== final_k || done !== 1'b0)
            $fatal(1, "Wrong launch at tile (%0d,%0d,%0d), K=%0d", m, n, k, expected_size);
        if (a_release_bank !== 1'b1 || b_release_bank !== release_b)
            $fatal(1, "Unexpected bank release at tile (%0d,%0d,%0d)", m, n, k);

        repeat (early_a ? 3 : 1) @(negedge clk);
`ifdef NPU_FLEXCROSS
        operand_done = 1;
`endif
        matrix_done = 1;
        #1;
        if (a_compute_done !== 1'b1 || b_compute_done !== 1'b1 ||
            a_release_bank !== 1'b1 || b_release_bank !== release_b)
            $fatal(1, "Wrong completion at tile (%0d,%0d,%0d)", m, n, k);
        @(negedge clk);
`ifdef NPU_FLEXCROSS
        operand_done = 0;
`endif
        matrix_done = 0;
        if (final_k) begin
            repeat (early_a ? 3 : 2) @(negedge clk);
            writeback_done = 1;
            @(negedge clk);
            writeback_done = 0;
        end
    endtask

    // Channel-tiled pooling completes all M tiles before changing N.
    task automatic check_walk(input tile_count_t mt, nt, kt, input k_size_t tail,
                              input bit pool, hold_b);
        reset_dut();
        enable_pool_channel_tiling = pool;
        enable_b_stationary = hold_b;
        start_gemm(mt, nt, kt, tail);
        enable_pool_channel_tiling = 0; // Check that start latched the policy.
        for (tile_count_t outer = 0; outer < (pool ? nt : mt); outer++)
            for (tile_count_t inner = 0; inner < (pool ? mt : nt); inner++)
                for (tile_count_t k = 0; k < kt; k++)
                    service_tile(pool ? inner : outer, pool ? outer : inner, k, 0);
        finish_gemm();
    endtask

    // Accept requests as soon as they appear, including while the previous
    // tile is computing. Multi-K visits a full block then a one-tile tail.
    task automatic check_reuse(input bit multi_k, late, hold_b);
        typedef struct packed {
            tile_count_t m, n, k;
            logic first_use, last_use;
        } tile_t;
        tile_t order[30], expected;
        int width, depth, total, loads, refills, launches, banks;
        int refill_left, stream_left, run_left, wb_left;
        bit need_refill, acquired, refill, stream;
`ifdef NPU_FLEXCROSS
        int psum_left;
        bit have_a, have_b, can_reserve, expect_launch;
        bit saw_psum_grant, saw_wb_grant;
`endif

        reset_dut();
        banks = hold_b ? B_BUFFER_COUNT : A_BUFFER_COUNT;
        width = multi_k ? 4 : 5;
        depth = multi_k ? 3 : 1;
        total = 0;
        for (int outer=0; outer<2; outer++)
            for (int base=0; base<5; base+=width)
                for (int k=0; k<depth; k++)
                    for (int inner=base; inner<5 && inner<base+width; inner++) begin
                        order[total] = '{tile_count_t'(hold_b ? inner : outer),
                                         tile_count_t'(hold_b ? outer : inner), tile_count_t'(k),
                                         inner == base, inner == 4 || inner == base+width-1};
                        total++;
                    end

        loads=0; refills=0; launches=0; need_refill=0; acquired=0;
        refill_left=0; stream_left=0; run_left=0; wb_left=0;
`ifdef NPU_FLEXCROSS
        psum_left=0; have_a=0; have_b=0; expect_launch=0;
        saw_psum_grant=0; saw_wb_grant=0;
`endif
        enable_multi_k_a_reuse=multi_k && !hold_b;
        enable_b_stationary=hold_b;
        start_gemm(hold_b ? 5 : 2, hold_b ? 2 : 5, tile_count_t'(depth), 13);
        while (!done) begin
            a_load_accept=a_load_req;
            b_load_accept=b_load_req;
            refill=hold_b ? b_load_accept : a_load_accept;
            stream=hold_b ? a_load_accept : b_load_accept;
            a_load_done=(hold_b ? stream_left : refill_left) == 1;
            b_load_done=(hold_b ? refill_left : stream_left) == 1;
`ifdef NPU_FLEXCROSS
            // A/B are no longer needed when the core finishes. Grouped K
            // still owns the compute coordinates during the PSUM update.
            operand_done=run_left == 1;
            matrix_done=multi_k ? psum_left == 1 : operand_done;
            writeback_done=wb_left == 1;
            #1;
            // Exercise simultaneous, A-first and B-first reservations.
            a_compute_grant=a_compute_req && (launches%3 != 2 || have_b);
            b_compute_grant=b_compute_req && (launches%3 != 1 || have_a);
`else
            matrix_done=run_left == 1;
            writeback_done=wb_left == 1;
            a_compute_grant=a_compute_req;
            b_compute_grant=b_compute_req;
`endif
            #1;

            // The streaming operand identifies each new tile, even when
            // a single resident bank still awaits its previous release.
            if (stream) begin
                if (loads >= total || loads != launches || need_refill)
                    $fatal(1, "Unexpected stream load at tile %0d", loads);
                expected=order[loads];
                need_refill=expected.first_use;
                loads++;
                stream_left=4;
            end
            if (refill || stream) begin
                expected=order[loads-1];
                if ({m_tile_idx,n_tile_idx,k_tile_idx} !== {expected.m,expected.n,expected.k} ||
                    32'(load_k_size) != (expected.k == k_tile_count-1 ? 13 : K_TILE_SIZE))
                    $fatal(1, "Wrong load coordinates at tile %0d", loads-1);
            end
            if (refill) begin
                if (!need_refill || refill_left != 0)
                    $fatal(1, "Duplicate resident load at tile %0d", loads-1);
                if (loads > 1 && (banks > 1 ? run_left <= 1 : run_left != 0))
                    $fatal(1, "Wrong prefetch timing at tile %0d, banks=%0d", loads-1, banks);
                need_refill=0;
                refills++;
                refill_left=late ? 14 : 3;
            end
            if ((hold_b ? b_load_done : a_load_done) && loads > 1 && banks > 1 &&
                (late ? run_left != 0 : run_left <= 1))
                $fatal(1, "Prefetch completion missed the intended release window");

`ifdef NPU_FLEXCROSS
            // A countdown of one supplies the final load completion now.
            // Check both the completion bypass and the saved ready slot.
            can_reserve=loads == launches+1 && !need_refill &&
                        refill_left <= 1 && stream_left <= 1 && run_left == 0;
            if (a_compute_req !== (can_reserve && !have_a) ||
                b_compute_req !== (can_reserve && !have_b))
                $fatal(1, "Missing, early or repeated bank request at tile %0d", launches);
            if (a_compute_grant || b_compute_grant) begin
                if (psum_left != 0) saw_psum_grant=1;
                if (wb_left != 0) saw_wb_grant=1;
            end
            have_a |= a_compute_grant;
            have_b |= b_compute_grant;
            acquired=have_a && have_b;
            if (matrix_start !== expect_launch)
                $fatal(1, "Early or delayed router launch at tile %0d", launches);
            if (matrix_start) begin
                have_a=0;
                have_b=0;
            end
`else
            if (a_compute_grant || b_compute_grant) begin
                if (!a_compute_grant || !b_compute_grant || acquired || loads != launches+1 ||
                    need_refill || refill_left != 0 || stream_left != 0 || run_left != 0 || wb_left != 0)
                    $fatal(1, "Premature or repeated acquisition at tile %0d", launches);
                acquired=1;
            end
`endif
            if (matrix_start) begin
                if (!acquired) $fatal(1, "Launch without bank grants");
                launches++;
                acquired=0;
                run_left=9;
            end
`ifdef NPU_FLEXCROSS
            if (run_left != 0 || psum_left != 0 || wb_left != 0) expected=order[launches-1];
            if ((run_left != 0 || psum_left != 0 || wb_left != 0) &&
`else
            if (run_left != 0) expected=order[launches-1];
            if (run_left != 0 &&
`endif
                (compute_m != expected.m || compute_n != expected.n ||
                 clear_acc != (expected.k == 0) || writeback_en != (expected.k == k_tile_count-1) ||
                 32'(current_k_size) != (writeback_en ? 13 : K_TILE_SIZE)))
                $fatal(1, "Wrong active tile %0d", launches-1);
`ifdef NPU_FLEXCROSS
            if (a_compute_done !== operand_done || b_compute_done !== operand_done ||
                (operand_done && (a_release_bank != (hold_b || expected.last_use) ||
`else
            if (a_compute_done != matrix_done || b_compute_done != matrix_done ||
                (matrix_done && (a_release_bank != (hold_b || expected.last_use) ||
`endif
                                 b_release_bank != (!hold_b || expected.last_use))))
                $fatal(1, "Wrong bank release at tile %0d", launches-1);
            if (matrix_done && writeback_en) wb_left=4;
`ifdef NPU_FLEXCROSS
            if (multi_k && operand_done) psum_left=5;
            // The last K needs writeback acceptance as well as PSUM done.
            expect_launch=acquired && run_left == 0 && psum_left <= 1 && wb_left <= 1;
            if (psum_left > 0) psum_left--;
`endif
            if (refill_left > 0) refill_left--;
            if (stream_left > 0) stream_left--;
            if (run_left > 0) run_left--;
            if (wb_left > 0) wb_left--;
            @(negedge clk);
        end
        if (loads != total || launches != total || refills != (multi_k ? 12 : 2) ||
            run_left != 0 || wb_left != 0)
            $fatal(1, "Incomplete stationary traversal");
`ifdef NPU_FLEXCROSS
        if (psum_left != 0 || have_a || have_b || (multi_k ? !saw_psum_grant : !saw_wb_grant))
            $fatal(1, "Missing reservation coverage or leaked grant");
`endif
        finish_gemm();
        $display("%s reuse PASS banks=%0d late=%b launches=%0d refills=%0d",
                 hold_b ? "B" : "A", banks, late, launches, refills);
    endtask

    initial begin
        // M, N, K tile counts; last K length; pool channel order; B residency.
        check_walk(2, 2, 3, 16, 0, 0);  // Two full K blocks followed by 16 elements.
        check_walk(1, 1, 1, 16, 0, 0);  // Clear and write back the same tile.
        check_walk(1, 1, 2, k_size_t'(K_TILE_SIZE), 0, 0);
        check_walk(2, 3, 3, 13, 1, 0);
        check_walk(2, 3, 1, K_TILE_SIZE >= 17 ? 17 : 15, 1, 0);  // Do not keep A across channel tiles.
        check_walk(3, 2, 1, K_TILE_SIZE >= 19 ? 19 : 13, 1, 1);  // Keep B across spatial tiles.

        reset_dut();
        start_gemm(1, 1, 1, 7);
        service_tile(0, 0, 0, 1);
        finish_gemm();
        $display("EARLY DMA DONE REGRESSION PASS");

        for (int late = 0; late < 2; late++) begin
            check_reuse(0, late != 0, 0);
`ifdef NPU_FLEXCROSS
            check_reuse(0, late != 0, 1);
`endif
            if (ENABLE_MULTI_K_A_REUSE) begin
                check_reuse(1, late != 0, 0);
                check_reuse(1, late != 0, 1);
            end
        end
        $display("TEST_PASS gemm_tile_scheduler_tb");
        $finish;
    end

    initial begin
        #100000;
        $fatal(1, "tile scheduler timeout");
    end
endmodule
