`ifdef NPU_QUEUE5
// MATRIX words 4..6 select the compiler's loop. A zero plan retains
// the original scheduler, including its pool-channel tiling path.
module queue5_scheduler #(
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
    input logic [95:0] loop_plan,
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
    wire planned = |loop_plan;
    wire old_a, old_b, old_ar, old_br, old_ad, old_bd, old_ra, old_rb;
    wire old_start, old_clear, old_write, old_busy, old_done;
    wire [TILE_COUNT_WIDTH-1:0] old_lm, old_ln, old_lk, old_m, old_n;
    wire [K_SIZE_WIDTH-1:0] old_size, old_k;
    gemm_tile_scheduler #(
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

    // Dispatch validates and holds this plan through completion. For A
    // residency the outer index selects M and the group traverses N.
    // For B residency these roles are reversed.
    wire [15:0] mt = loop_plan[15:0], nt = loop_plan[31:16];
    wire [15:0] kt = loop_plan[47:32], group_size = loop_plan[63:48];
    wire [8:0] tail = 9'(loop_plan[71:64])+1'b1;
    wire resident_a = loop_plan[73:72]==1;
    wire resident_b = loop_plan[73:72]==2;
    wire [15:0] lead = 16'(loop_plan[76:74]);
    wire [15:0] inner_count = resident_b ? mt : nt;
    wire [15:0] outer_count = resident_b ? nt : mt;

    typedef struct packed {
        logic [15:0] outer, base, k, slot;
    } cursor_t;
    function automatic logic [15:0] width(input cursor_t c);
        return group_size < inner_count-c.base ? group_size : inner_count-c.base;
    endfunction
    function automatic cursor_t following(input cursor_t c);
        cursor_t n;
        n = c;
        n.slot = 0;
        if (c.k+1'b1 < kt) n.k = c.k+1'b1;
        else begin
            n.k = 0;
            if (group_size < inner_count-c.base) n.base = c.base+group_size;
            else begin
                n.base = 0;
                n.outer = c.outer+1'b1;
            end
        end
        return n;
    endfunction
    function automatic cursor_t advance(input cursor_t c);
        cursor_t n;
        n = c;
        n.slot = c.slot+1'b1;
        return n.slot==width(c) ? following(c) : n;
    endfunction

    typedef enum logic [2:0] {IDLE, LAUNCH, RUN, PSUM, WRITEBACK} phase_t;
    typedef enum logic [1:0] {EMPTY, REQUEST, LOADING, READY} reader_t;
    phase_t phase;
    reader_t a, b;
    cursor_t next_tile, load, run, ahead;
    logic active, finished, filling, got_a, got_b;
    wire next_valid = next_tile.outer < outer_count;
    wire fill = !filling && next_valid;
    wire need_a = !resident_a || load.slot==0;
    wire need_b = !resident_b || load.slot==0;
    wire final_k = run.k+1'b1==kt;
    wire [15:0] length = width(run);
    wire last = run.slot+1'b1==length;
    wire cursor_t lookahead = following(run);
    wire early = phase==LAUNCH && lead>1 && length>1 &&
                 run.slot==(length>lead ? length-lead : 0) &&
                 lookahead.outer<outer_count;
    wire can_launch = phase==IDLE || (phase==PSUM && matrix_done && !final_k) ||
                      (phase==WRITEBACK && writeback_done);
    wire launch = can_launch && (got_a || a_compute_grant) && (got_b || b_compute_grant);

    // The speculative resident read uses the other bank. Its coordinates
    // share one bus with the immediate streaming operand, which goes first.
    wire ra = a==REQUEST && (b!=REQUEST || need_a);
    wire rb = b==REQUEST && (a!=REQUEST || need_b);
    wire cursor_t addr = ((ra && !need_a) || (rb && !need_b)) ? ahead : load;
    wire reserve = filling && phase!=RUN && phase!=LAUNCH &&
                   (!need_a || a==READY || a_load_done) &&
                   (!need_b || b==READY || b_load_done);

    assign busy = planned ? active : old_busy;
    assign done = planned ? finished : old_done;
    assign a_load_req = planned ? ra : old_a;
    assign b_load_req = planned ? rb : old_b;
    assign a_compute_req = planned ? reserve && !got_a : old_ar;
    assign b_compute_req = planned ? reserve && !got_b : old_br;
    assign a_compute_done = planned ? phase==RUN && operand_done : old_ad;
    assign b_compute_done = planned ? phase==RUN && operand_done : old_bd;
    assign a_release_bank = planned ? last || !resident_a : old_ra;
    assign b_release_bank = planned ? last || !resident_b : old_rb;
    assign matrix_start = planned ? phase==LAUNCH : old_start;
    assign clear_acc = planned ? run.k==0 : old_clear;
    assign writeback_en = planned ? final_k : old_write;
    assign load_m_tile_idx = planned ? (resident_b ? addr.base+addr.slot : addr.outer) : old_lm;
    assign load_n_tile_idx = planned ? (resident_b ? addr.outer : addr.base+addr.slot) : old_ln;
    assign load_k_tile_idx = planned ? addr.k : old_lk;
    assign load_k_size = planned ? (addr.k+1'b1==kt ? tail : 9'd256) : old_size;
    assign compute_m_tile_idx = planned ? (resident_b ? run.base+run.slot : run.outer) : old_m;
    assign compute_n_tile_idx = planned ? (resident_b ? run.outer : run.base+run.slot) : old_n;
    assign compute_k_size = planned ? (final_k ? tail : 9'd256) : old_k;

    always_ff @(posedge clk) begin
        if (reset || start) begin
            active <= !reset && planned;
            finished <= 0;
            got_a <= 0;
            got_b <= 0;
            filling <= 0;
            a <= EMPTY;
            b <= EMPTY;
            phase <= IDLE;
            load <= '0;
            run <= '0;
            next_tile <= '0;
            ahead <= '0;
        end else if (active) begin
            if (!filling && !next_valid && phase==IDLE) begin
                active <= 0;
                finished <= 1;
            end
            if (fill) begin
                load <= next_tile;
                next_tile <= advance(next_tile);
                filling <= 1;
            end
            if (early) ahead <= lookahead;

            if (launch && need_a) a <= EMPTY;
            else if (a_load_done) a <= READY;
            else if (a_load_accept) a <= LOADING;
            else if (a==EMPTY && ((fill && (!resident_a || next_tile.slot==0)) ||
                                  (early && resident_a))) a <= REQUEST;
            if (launch && need_b) b <= EMPTY;
            else if (b_load_done) b <= READY;
            else if (b_load_accept) b <= LOADING;
            else if (b==EMPTY && ((fill && (!resident_b || next_tile.slot==0)) ||
                                  (early && resident_b))) b <= REQUEST;

            if (launch) begin
                got_a <= 0;
                got_b <= 0;
                run <= load;
                filling <= 0;
                phase <= LAUNCH;
            end else begin
                if (a_compute_grant) got_a <= 1;
                if (b_compute_grant) got_b <= 1;
                case (phase)
                    LAUNCH: phase <= RUN;
                    RUN: if (operand_done)
                        phase <= !matrix_done ? PSUM : final_k ? WRITEBACK : IDLE;
                    PSUM: if (matrix_done) phase <= final_k ? WRITEBACK : IDLE;
                    WRITEBACK: if (writeback_done) phase <= IDLE;
                    default: phase <= IDLE;
                endcase
            end
        end else finished <= 0;
    end
`ifndef SYNTHESIS
    initial assert (TILE_COUNT_WIDTH==16 && K_TILE_SIZE==256 && A_REUSE_BLOCK_SIZE==4 &&
                    A_BUFFER_COUNT==2 && B_BUFFER_COUNT==2);
    always @(posedge clk) if (!reset && active) begin
        assert (planned && !enable_pool_channel_tiling);
        if (a_load_accept) assert (ra);
        if (b_load_accept) assert (rb);
        if (a_load_done) assert (a==LOADING || a_load_accept);
        if (b_load_done) assert (b==LOADING || b_load_accept);
        if (early) assert (resident_a ? a==EMPTY : b==EMPTY);
        if (launch) assert (filling);
        if (!filling && !next_valid && phase==IDLE) assert (a==EMPTY && b==EMPTY);
    end
`endif
endmodule
`endif
