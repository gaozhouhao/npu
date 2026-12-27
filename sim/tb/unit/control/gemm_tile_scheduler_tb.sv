`timescale 1ns/1ps

module gemm_tile_scheduler_tb #(
    parameter int unsigned A_BUFFER_COUNT = 2,
    parameter int unsigned B_BUFFER_COUNT = 2
);

    localparam int unsigned TILE_COUNT_WIDTH = 4;
    localparam int unsigned K_TILE_SIZE      = 256;
    localparam int unsigned K_SIZE_WIDTH     = $clog2(K_TILE_SIZE + 1);

    typedef logic [TILE_COUNT_WIDTH-1:0] tile_count_t;
    typedef logic [K_SIZE_WIDTH-1:0]     k_size_t;


    // ============================================================
    // Clock / reset
    // ============================================================

    logic clk;
    logic reset;


    // ============================================================
    // GEMM command
    // ============================================================

    logic start;
    logic enable_pool_channel_tiling;
    logic enable_b_stationary;
    logic enable_multi_k_a_reuse;

    tile_count_t m_tile_count;
    tile_count_t n_tile_count;
    tile_count_t k_tile_count;

    k_size_t last_k_size;


    // ============================================================
    // Loader interface
    // ============================================================

    logic a_load_req;
    logic a_load_accept;
    logic a_load_done;

    logic b_load_req;
    logic b_load_accept;
    logic b_load_done;


    // ============================================================
    // Buffer manager interface
    // ============================================================

    logic a_compute_req;
    logic a_compute_grant;
    logic a_compute_done;
    logic a_release_bank;

    logic b_compute_req;
    logic b_compute_grant;
    logic b_compute_done;
    logic b_release_bank;


    // ============================================================
    // Matrix controller interface
    // ============================================================

    logic matrix_start;
    logic matrix_done;
    logic writeback_done;
    tile_count_t compute_m, compute_n;
    k_size_t load_k_size;

    logic clear_acc;
    logic writeback_en;

    k_size_t current_k_size;


    // ============================================================
    // Tile coordinates
    // ============================================================

    tile_count_t m_tile_idx;
    tile_count_t n_tile_idx;
    tile_count_t k_tile_idx;


    // ============================================================
    // Status
    // ============================================================

    logic busy;
    logic done;


    // ============================================================
    // Loop variables
    // ============================================================

    integer m_i;
    integer n_i;
    integer k_i;


    // ============================================================
    // DUT
    // ============================================================

    gemm_tile_scheduler #(
        .TILE_COUNT_WIDTH (TILE_COUNT_WIDTH),
        .K_TILE_SIZE      (K_TILE_SIZE),
        .K_SIZE_WIDTH     (K_SIZE_WIDTH),
        .A_BUFFER_COUNT   (A_BUFFER_COUNT),
        .B_BUFFER_COUNT   (B_BUFFER_COUNT),
        .ENABLE_MULTI_K_A_REUSE(1'b1)
    ) dut (
        .enable_multi_k_a_reuse,
        .enable_b_stationary(enable_b_stationary),
        .enable_pool_channel_tiling(enable_pool_channel_tiling),
        .clk             (clk),
        .reset           (reset),

        .start           (start),

        .m_tile_count    (m_tile_count),
        .n_tile_count    (n_tile_count),
        .k_tile_count    (k_tile_count),

        .last_k_size     (last_k_size),

        .a_load_req      (a_load_req),
        .a_load_accept   (a_load_accept),
        .a_load_done     (a_load_done),

        .b_load_req      (b_load_req),
        .b_load_accept   (b_load_accept),
        .b_load_done     (b_load_done),

        .a_compute_req   (a_compute_req),
        .a_compute_grant (a_compute_grant),
        .a_compute_done  (a_compute_done),
        .a_release_bank  (a_release_bank),

        .b_compute_req   (b_compute_req),
        .b_compute_grant (b_compute_grant),
        .b_compute_done  (b_compute_done),
        .b_release_bank  (b_release_bank),

        .matrix_start    (matrix_start),
        .matrix_done     (matrix_done),
        .writeback_done(writeback_done),

        .clear_acc       (clear_acc),
        .writeback_en    (writeback_en),

        .compute_k_size  (current_k_size),

        .load_m_tile_idx (m_tile_idx),
        .load_n_tile_idx (n_tile_idx),
        .load_k_tile_idx (k_tile_idx),
        .load_k_size(load_k_size),
        .compute_m_tile_idx(compute_m),
        .compute_n_tile_idx(compute_n),

        .busy            (busy),
        .done            (done)
    );


    // ============================================================
    // Clock
    // ============================================================

    initial begin
        clk = 1'b0;
    end

    always #5 clk = ~clk;


    // ============================================================
    // Clear all driven response signals
    // ============================================================

    task automatic clear_drivers;
        begin

            start = 1'b0;
            enable_pool_channel_tiling = 1'b0;
            enable_b_stationary = 1'b0;
            enable_multi_k_a_reuse = 1'b0;

            a_load_accept = 1'b0;
            a_load_done   = 1'b0;

            b_load_accept = 1'b0;
            b_load_done   = 1'b0;

            a_compute_grant = 1'b0;
            b_compute_grant = 1'b0;

            matrix_done = 1'b0;
            writeback_done = 1'b0;

        end
    endtask


    // ============================================================
    // Reset DUT
    // ============================================================

    task automatic reset_dut;
        begin

            clear_drivers();

            m_tile_count = '0;
            n_tile_count = '0;
            k_tile_count = '0;
            last_k_size  = '0;

            reset = 1'b1;

            repeat (3) begin
                @(posedge clk);
            end

            @(negedge clk);
            reset = 1'b0;

            @(posedge clk);
            #1;

            if (busy !== 1'b0) begin
                $fatal(1, "busy must be 0 after reset");
            end

            if (done !== 1'b0) begin
                $fatal(1, "done must be 0 after reset");
            end

        end
    endtask


    // ============================================================
    // Start one complete GEMM
    // ============================================================

    task automatic start_gemm(
        input tile_count_t m_count,
        input tile_count_t n_count,
        input tile_count_t k_count,
        input k_size_t     final_k_size
    );
        begin

            @(negedge clk);

            m_tile_count = m_count;
            n_tile_count = n_count;
            k_tile_count = k_count;
            last_k_size  = final_k_size;

            start = 1'b1;

            @(negedge clk);

            start = 1'b0;

        end
    endtask


    // ============================================================
    // Service and verify one (m,n,k) local GEMM
    //
    // Intentionally stagger A and B responses.
    // This verifies that the scheduler correctly remembers
    // independently completed handshakes.
    // ============================================================

    task automatic service_tile(
        input tile_count_t exp_m,
        input tile_count_t exp_n,
        input tile_count_t exp_k,
        input logic        exp_clear,
        input logic        exp_writeback,
        input k_size_t     exp_k_size
    );
        begin

            // ----------------------------------------------------
            // Wait for load requests.
            // ----------------------------------------------------

            wait (a_load_req === 1'b1);

            #1;

            if (
                (m_tile_idx !== exp_m) ||
                (n_tile_idx !== exp_n) ||
                (k_tile_idx !== exp_k)
            ) begin
                $fatal(
                    1,
                    "Wrong tile during load: got (%0d,%0d,%0d), expected (%0d,%0d,%0d)",
                    m_tile_idx,
                    n_tile_idx,
                    k_tile_idx,
                    exp_m,
                    exp_n,
                    exp_k
                );
            end

            if (busy !== 1'b1) begin
                $fatal(1, "Scheduler must be busy while processing a tile");
            end


            // Accept A first.

            @(negedge clk);
            a_load_accept = 1'b1;

            @(negedge clk);
            a_load_accept = 1'b0;


            // B is deliberately accepted later. Channel-tiled, single-K
            // pooling reuses B for all M tiles of the same N group.
            if (!enable_b_stationary || exp_m == 0) begin
                wait (b_load_req === 1'b1);

                @(negedge clk);
                b_load_accept = 1'b1;

                @(negedge clk);
                b_load_accept = 1'b0;
            end


            // ----------------------------------------------------
            // Simulate load completion.
            //
            // A and B finish at different times.
            // ----------------------------------------------------

            @(negedge clk);
            a_load_done = 1'b1;

            @(negedge clk);
            a_load_done = 1'b0;

            if (!enable_b_stationary || exp_m == 0) begin
                @(negedge clk);
                b_load_done = 1'b1;

                @(negedge clk);
                b_load_done = 1'b0;
            end


            // ----------------------------------------------------
            // Acquire compute banks.
            // ----------------------------------------------------

            wait (a_compute_req === 1'b1);

            @(negedge clk);
            a_compute_grant = 1'b1;

            @(negedge clk);
            a_compute_grant = 1'b0;


            wait (b_compute_req === 1'b1);

            @(negedge clk);
            b_compute_grant = 1'b1;

            @(negedge clk);
            b_compute_grant = 1'b0;


            // ----------------------------------------------------
            // Matrix launch.
            // ----------------------------------------------------

            wait (matrix_start === 1'b1);

            #1;

            if (
                (compute_m !== exp_m) ||
                (compute_n !== exp_n)
            ) begin
                $fatal(
                    1,
                    "Wrong tile during launch: got (%0d,%0d,%0d), expected (%0d,%0d,%0d)",
                    compute_m,
                    compute_n,
                    exp_k,
                    exp_m,
                    exp_n,
                    exp_k
                );
            end

            if (clear_acc !== exp_clear) begin
                $fatal(
                    1,
                    "clear_acc wrong at (%0d,%0d,%0d)",
                    exp_m,
                    exp_n,
                    exp_k
                );
            end

            if (writeback_en !== exp_writeback) begin
                $fatal(
                    1,
                    "writeback_en wrong at (%0d,%0d,%0d)",
                    exp_m,
                    exp_n,
                    exp_k
                );
            end

            if (current_k_size !== exp_k_size) begin
                $fatal(
                    1,
                    "current_k_size wrong at (%0d,%0d,%0d): got %0d expected %0d",
                    exp_m,
                    exp_n,
                    exp_k,
                    current_k_size,
                    exp_k_size
                );
            end

            if (
                (a_release_bank !== 1'b1) ||
                (b_release_bank !==
                    (!enable_b_stationary || exp_m == m_tile_count-1))
            ) begin
                $fatal(
                    1,
                    "Unexpected operand-bank release policy"
                );
            end

            if (done !== 1'b0) begin
                $fatal(1, "done asserted before entire GEMM completed");
            end


            // ----------------------------------------------------
            // Simulate matrix computation completion.
            // ----------------------------------------------------

            @(negedge clk);
            matrix_done = 1'b1;

            #1;

            if (
                (a_compute_done !== 1'b1) ||
                (b_compute_done !== 1'b1)
            ) begin
                $fatal(
                    1,
                    "Buffer compute_done signals missing"
                );
            end

            @(negedge clk);
            matrix_done = 1'b0;
            if (exp_writeback) begin
                repeat (2) @(negedge clk);
                writeback_done = 1'b1;
                @(negedge clk);
                writeback_done = 1'b0;
            end

        end
    endtask


    // ============================================================
    // Verify final scheduler done pulse
    // ============================================================

    task automatic finish_gemm;
        begin

            wait (done === 1'b1);

            #1;

            if (busy !== 1'b0) begin
                $fatal(1, "busy must be 0 in DONE state");
            end

            @(posedge clk);
            #1;

            if (done !== 1'b0) begin
                $fatal(1, "done must be a one-cycle pulse");
            end

        end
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
            matrix_done=run_left == 1;
            writeback_done=wb_left == 1;
            a_compute_grant=a_compute_req;
            b_compute_grant=b_compute_req;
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

            if (a_compute_grant || b_compute_grant) begin
                if (!a_compute_grant || !b_compute_grant || acquired || loads != launches+1 ||
                    need_refill || refill_left != 0 || stream_left != 0 || run_left != 0 || wb_left != 0)
                    $fatal(1, "Premature or repeated acquisition at tile %0d", launches);
                acquired=1;
            end
            if (matrix_start) begin
                if (!acquired) $fatal(1, "Launch without bank grants");
                launches++;
                acquired=0;
                run_left=9;
            end
            if (run_left != 0) expected=order[launches-1];
            if (run_left != 0 &&
                (compute_m != expected.m || compute_n != expected.n ||
                 clear_acc != (expected.k == 0) || writeback_en != (expected.k == k_tile_count-1) ||
                 32'(current_k_size) != (writeback_en ? 13 : K_TILE_SIZE)))
                $fatal(1, "Wrong active tile %0d", launches-1);
            if (a_compute_done != matrix_done || b_compute_done != matrix_done ||
                (matrix_done && (a_release_bank != (hold_b || expected.last_use) ||
                                 b_release_bank != (!hold_b || expected.last_use))))
                $fatal(1, "Wrong bank release at tile %0d", launches-1);
            if (matrix_done && writeback_en) wb_left=4;
            if (refill_left > 0) refill_left--;
            if (stream_left > 0) stream_left--;
            if (run_left > 0) run_left--;
            if (wb_left > 0) wb_left--;
            @(negedge clk);
        end
        if (loads != total || launches != total || refills != (multi_k ? 12 : 2) ||
            run_left != 0 || wb_left != 0)
            $fatal(1, "Incomplete stationary traversal");
        finish_gemm();
        $display("%s reuse PASS banks=%0d late=%b launches=%0d refills=%0d",
                 hold_b ? "B" : "A", banks, late, launches, refills);
    endtask

    // ============================================================
    // Test sequence
    // ============================================================

    initial begin

        reset = 1'b1;

        clear_drivers();

        m_tile_count = '0;
        n_tile_count = '0;
        k_tile_count = '0;
        last_k_size  = '0;


        // ========================================================
        // TEST 1
        //
        // M tiles = 2
        // N tiles = 2
        // K tiles = 3
        //
        // K:
        // 256 + 256 + 16
        //
        // Expected total local GEMMs:
        // 2 * 2 * 3 = 12
        // ========================================================

        $display("TEST 1: 2x2x3 tiling with K remainder");

        reset_dut();

        start_gemm(
            tile_count_t'(2),
            tile_count_t'(2),
            tile_count_t'(3),
            k_size_t'(16)
        );

        for (m_i = 0; m_i < 2; m_i = m_i + 1) begin

            for (n_i = 0; n_i < 2; n_i = n_i + 1) begin

                for (k_i = 0; k_i < 3; k_i = k_i + 1) begin

                    service_tile(
                        tile_count_t'(m_i),
                        tile_count_t'(n_i),
                        tile_count_t'(k_i),

                        (k_i == 0),
                        (k_i == 2),

                        (k_i == 2)
                            ? k_size_t'(16)
                            : k_size_t'(K_TILE_SIZE)
                    );

                end

            end

        end

        finish_gemm();


        // ========================================================
        // TEST 2
        //
        // Single tile in every dimension.
        //
        // The same K tile must be BOTH first and last:
        //
        // clear_acc    = 1
        // writeback_en = 1
        // ========================================================

        $display("TEST 2: 1x1x1 boundary case");

        reset_dut();

        start_gemm(
            tile_count_t'(1),
            tile_count_t'(1),
            tile_count_t'(1),
            k_size_t'(16)
        );

        service_tile(
            tile_count_t'(0),
            tile_count_t'(0),
            tile_count_t'(0),
            1'b1,
            1'b1,
            k_size_t'(16)
        );

        finish_gemm();


        // ========================================================
        // TEST 3
        //
        // K exactly divisible by K_TILE_SIZE:
        //
        // K = 512
        // = 256 + 256
        //
        // Final K size must be 256, NOT 0.
        // ========================================================

        $display("TEST 3: exact K division");

        reset_dut();

        start_gemm(
            tile_count_t'(1),
            tile_count_t'(1),
            tile_count_t'(2),
            k_size_t'(K_TILE_SIZE)
        );

        service_tile(
            tile_count_t'(0),
            tile_count_t'(0),
            tile_count_t'(0),
            1'b1,
            1'b0,
            k_size_t'(K_TILE_SIZE)
        );

        service_tile(
            tile_count_t'(0),
            tile_count_t'(0),
            tile_count_t'(1),
            1'b0,
            1'b1,
            k_size_t'(K_TILE_SIZE)
        );

        finish_gemm();


        // Pooling state only fits one output-channel tile. Finish all M
        // tiles of each N group, with K innermost and normal writeback waits.
        $display("TEST 4: channel-tiled pooling 2x3x3 and latched mode");
        reset_dut();
        enable_pool_channel_tiling = 1'b1;
        start_gemm(tile_count_t'(2), tile_count_t'(3), tile_count_t'(3),
                   k_size_t'(13));
        // Inputs may already describe another command; the active policy
        // must keep the mode accepted with start.
        enable_pool_channel_tiling = 1'b0;
        for (n_i = 0; n_i < 3; n_i = n_i + 1) begin
            for (m_i = 0; m_i < 2; m_i = m_i + 1) begin
                for (k_i = 0; k_i < 3; k_i = k_i + 1) begin
                    service_tile(tile_count_t'(m_i), tile_count_t'(n_i),
                                 tile_count_t'(k_i), k_i == 0, k_i == 2,
                                 k_i == 2 ? k_size_t'(13) : k_size_t'(K_TILE_SIZE));
                end
            end
        end
        finish_gemm();

        // K=1 would normally retain A across N. Channel tiling must instead
        // request and release a fresh A tile on every spatial visit.
        $display("TEST 5: channel tiling disables single-K A residency");
        reset_dut();
        enable_pool_channel_tiling = 1'b1;
        start_gemm(tile_count_t'(2), tile_count_t'(3), tile_count_t'(1),
                   k_size_t'(17));
        enable_pool_channel_tiling = 1'b0;
        for (n_i = 0; n_i < 3; n_i = n_i + 1) begin
            for (m_i = 0; m_i < 2; m_i = m_i + 1) begin
                service_tile(tile_count_t'(m_i), tile_count_t'(n_i),
                             tile_count_t'(0), 1'b1, 1'b1, k_size_t'(17));
            end
        end
        finish_gemm();

        $display("TEST 6: channel tiling preserves single-K B residency");
        reset_dut();
        enable_pool_channel_tiling = 1'b1;
        enable_b_stationary = 1'b1;
        start_gemm(tile_count_t'(3), tile_count_t'(2), tile_count_t'(1),
                   k_size_t'(19));
        enable_pool_channel_tiling = 1'b0;
        for (n_i = 0; n_i < 2; n_i = n_i + 1) begin
            for (m_i = 0; m_i < 3; m_i = m_i + 1) begin
                service_tile(tile_count_t'(m_i), tile_count_t'(n_i),
                             tile_count_t'(0), 1'b1, 1'b1, k_size_t'(19));
            end
        end
        finish_gemm();


        for (int late=0; late<2; late++) begin
            check_reuse(0, late!=0, 0);
            check_reuse(1, late!=0, 0);
            check_reuse(1, late!=0, 1);
        end

        // ========================================================
        // PASS
        // ========================================================

        $display("All gemm_tile_scheduler tests passed.");

        $display("TEST_PASS gemm_tile_scheduler_tb");
        $finish;

    end

    initial begin
        #100000;
        $fatal(1, "tile scheduler timeout");
    end
endmodule
