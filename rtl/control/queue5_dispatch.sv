// 256-bit program path, QUEUE 5. Instruction/configuration fetch remains
// 32-bit. Seven in-order queues share one issue grant per clock. Compiler
// dependency bits order memory accesses; hardware only interlocks routes.
module queue5_dispatch #(
    parameter int DESC_COUNT_WIDTH = 16, L1M_BYTES = 1024*1024,
    // The standalone native wrapper shares one client between all engines.
    parameter bit SERIAL_FETCH = 0
) (
    input logic clk, reset, start,
    input logic [63:0] desc_base,
    input logic [DESC_COUNT_WIDTH-1:0] desc_count,
    output logic busy, done, error,
    output logic mem_read_req,
    output logic [63:0] mem_read_addr,
    output logic [31:0] mem_read_beats,
    input logic mem_read_ready, mem_read_valid, mem_read_last, mem_read_done, mem_read_error,
    input logic [31:0] mem_read_data,

    output npu_command_pkg::descriptor_t cmd,
    input npu_command_pkg::dispatch_t cfg,
    input logic [63:0] pool_output_last,
    output npu_command_pkg::fc_task_t active_task,
    output logic cmd_valid, select_gemv,
    input logic cmd_ready, compute_done, compute_error,
    output program_pkg::move_t move,
    input logic move_done, move_error,

    output logic [95:0] loop_plan,
    output logic shared_p4,
    output logic [31:0] main_id, add_id,
    output npu_command_pkg::descriptor_t add_cmd,
    output logic add_start,
    input logic add_ready, add_done, add_fault,
    output logic dot_wide_mode
);
    import npu_command_pkg::*;
    import program_pkg::*;
    localparam logic [7:0] I_QUEUE = 5, COPY_MODE = 36, ZERO_MODE = 37;
    localparam logic [64:0] DDR_END = 65'd1 << 63, LOCAL_END = 65'(L1M_BYTES);
    typedef enum logic [2:0] {IDLE, REQUEST, RECEIVE, DECODE, ISSUE, DRAIN, FINISH} phase_t;
    typedef enum logic [1:0] {FREE, CHECK, OFFER, RUN} stage_t;
    phase_t phase, next_phase;
    stage_t main_stage, add_stage;
    logic [63:0] code_base, code_end, pc;
    logic [DESC_COUNT_WIDTH-1:0] left;
    logic fetching_cfg, queued;
    logic [4:0] position;
    logic [7:0][31:0] insn;
    logic [15:0][31:0] words;
    descriptor_t incoming;
    assign incoming = descriptor_t'(words);
    wire [7:0] op = insn[0][7:0], mode = insn[1][7:0];
    wire [63:0] src = {insn[3],insn[2]}, dst = {insn[5],insn[4]};
    wire [31:0] size = insn[6];
    wire is_move = op >= I_LOAD && op <= I_TRANS;
    wire is_compute = op >= I_MATRIX && op <= I_GEMV;
    wire strided = is_move && mode[7];
    wire fault = (compute_done && compute_error) || (move_done && move_error) ||
                 (add_done && add_fault);
    assign done = phase == FINISH;
    assign busy = phase != IDLE && !done;
    wire launch = !busy && start;
    assign mem_read_addr = fetching_cfg ? src : pc;
    assign mem_read_beats = fetching_cfg ? 16 : 8;

    // Split the transfer into contiguous runs, retaining a single event
    // until the final write response (including any zero-padding packet).
    typedef struct packed {
        move_t first;
        logic [7:0] last_x, last_y;
        logic [31:0] sx, sy, dx, dy;
        logic [10:0] pad;
    } plan_t;
    plan_t plan, running_plan;
    always_comb begin
        plan = '0;
        plan.first = '{opcode:op, mode:mode, src:src, dst:dst, nbytes:size};
        if (strided) begin
            plan.first.mode = op == I_TRANS && mode[6:0] == 0 ? COPY_MODE : {1'b0,mode[6:0]};
            plan.first.nbytes = (32'(insn[3][31:17])+1) << 3;
            plan.last_x = insn[1][15:8];
            plan.last_y = insn[1][23:16];
            plan.pad = {insn[1][31:24],3'b0};
            if (op == I_STORE) begin
                plan.first.src = {44'b0,insn[3][16:0],3'b0};
                plan.first.dst = 64'(insn[2]);
                plan.sx = 32'(insn[6][15:0]) << 3;
                plan.sy = 32'(insn[6][31:16]) << 3;
                plan.dx = insn[4];
                plan.dy = insn[5];
            end else begin
                plan.first.src = 64'(insn[2]);
                plan.first.dst = {44'b0,insn[3][16:0],3'b0};
                plan.sx = insn[4];
                plan.sy = insn[5];
                plan.dx = 32'(insn[6][15:0]) << 3;
                plan.dy = 32'(insn[6][31:16]) << 3;
            end
        end
    end

    // TRANS rectangles have a fixed factor of 32 bytes. Only 1..32
    // multiples are defined. Constant moduli avoid a variable divider.
    function automatic logic trans_size_ok(input logic [6:0] kind, input logic [31:0] bytes);
        logic valid;
        valid = kind == 1 ? bytes[5:0] == 0 : (kind == 2 || kind == 3) && bytes[4:0] == 0;
        for (int k=1; k<=32; k++)
            if (kind == 7'(k+3)) valid = bytes[4:0] == 0 && (32'(bytes[20:5]) % k == 0);
        return valid;
    endfunction
    wire [64:0] src_end = 65'(src)+65'(size), dst_end = 65'(dst)+65'(size);
    wire clean = !(|{src,dst,size});
    wire aligned = size != 0 && {src[2:0],dst[2:0],size[2:0]} == 0;
    logic [5:0] defined_events;
    logic valid_insn;
    always_comb begin
        case (op)
            I_QUEUE: valid_insn = !queued && clean && mode == 5;
            I_WAIT:  valid_insn = clean && mode == 15;
            I_END:   valid_insn = clean && mode == 0;
            I_LOAD:  valid_insn = strided || (aligned && mode == 0 && src_end <= DDR_END && dst_end <= LOCAL_END);
            I_STORE: valid_insn = strided || (aligned && mode == 0 && src_end <= LOCAL_END && dst_end <= DDR_END &&
                                  (dst_end <= 65'(code_base) || dst >= code_end));
            I_TRANS: valid_insn = strided || (aligned && src_end <= LOCAL_END && dst_end <= LOCAL_END &&
                                  (src_end <= 65'(dst) || dst_end <= 65'(src)) && trans_size_ok(mode[6:0],size));
            default: valid_insn = is_compute && (mode == 0 || (op == I_GEMV && mode == 1)) &&
                                  ((dst == 0 && size == 0) || (op == I_MATRIX && size[31:13] == 1)) &&
                                  src[2:0] == 0 && src <= 64'h7fff_ffff_ffff_ffc0;
        endcase
        if (insn[0][31:8] != 24'h4e5001 || (!strided && insn[1][31:8] != 0) ||
            ((left == 1) != (op == I_END)) || (!queued && op != I_QUEUE)) valid_insn = 0;
        if (op == I_MATRIX && {dst,size} == 0) valid_insn = 0;
        if (is_compute || is_move) begin
            if (defined_events >= 32 || (insn[7] >> defined_events) != 0) valid_insn = 0;
        end else if (insn[7] != 0) valid_insn = 0;
    end

    // Strides and repetition counts are bounded by 32 and 8 bits. Check
    // the inclusive envelope (and row ordering) before the first write.
    wire [40:0] xspan = 41'(plan.last_x)*plan.dx, yspan = 41'(plan.last_y)*plan.dy;
    wire [40:0] run_bytes = 41'(plan.first.nbytes)+41'(plan.pad);
    wire [40:0] from_end = 41'(plan.first.src) + 41'(plan.last_x)*plan.sx +
                            41'(plan.last_y)*plan.sy + 41'(plan.first.nbytes);
    wire [40:0] to_end = 41'(plan.first.dst)+xspan+yspan+run_bytes;
    wire ordered_xy = (plan.last_x == 0 || 41'(plan.dx) >= run_bytes) &&
                      (plan.last_y == 0 || 41'(plan.dy) >= xspan+run_bytes);
    wire ordered_yx = (plan.last_y == 0 || 41'(plan.dy) >= run_bytes) &&
                      (plan.last_x == 0 || 41'(plan.dx) >= yspan+run_bytes);
    wire valid_nd = {insn[2][2:0],insn[4][2:0],insn[5][2:0]} == 0 &&
        (op == I_TRANS || (mode[6:0] == 0 && plan.pad == 0)) &&
        (mode[6:0] == 0 || trans_size_ok(mode[6:0],plan.first.nbytes)) &&
        (ordered_xy || ordered_yx) &&
        from_end <= (op == I_LOAD ? (41'd1 << 32) : 41'(L1M_BYTES)) &&
        to_end <= (op == I_STORE ? (41'd1 << 32) : 41'(L1M_BYTES)) &&
        (op != I_TRANS || 64'(from_end) <= plan.first.dst || 64'(to_end) <= plan.first.src) &&
        (op != I_STORE || 64'(to_end) <= code_base || plan.first.dst >= code_end);

    wire [15:0] mt = insn[4][15:0], nt = insn[4][31:16];
    wire [15:0] kt = insn[5][15:0], group_size = insn[5][31:16];
    wire [2:0] lead = size[12:10];
    wire [1:0] residency = incoming.flags[STATIONARY_B] ? 2 :
                           (kt == 1 || incoming.flags[REUSE_A]) ? 1 : 0;
    wire [15:0] inner = residency == 2 ? mt : nt;
    wire valid_loop = {dst,size} == 0 || (size[31:13] == 1 && mt != 0 && nt != 0 &&
        kt != 0 && !incoming.flags[FUSE_POOL] &&
        33'(mt) == ((33'(incoming.m)+3)>>2) && 33'(nt) == ((33'(incoming.n)+3)>>2) &&
        incoming.k == ((32'(kt)-1)<<8)+32'(size[7:0])+1 && size[9:8] == residency &&
        group_size != 0 && group_size <= inner &&
        (kt == 1 ? group_size == inner : group_size <= (residency != 0 ? 4 : 1)) &&
        lead != 0 && lead <= 4 && 16'(lead) <= group_size);

    // The two config checkers operate on pinned descriptors, not on
    // the shared fetch register. A tagged address names an L1M byte.
    typedef logic [96:0] bound_t;
    function automatic logic fits(input logic [63:0] addr, input bound_t bytes);
        return bound_t'(addr[62:0]) + bytes <= (addr[63] ? bound_t'(LOCAL_END) : bound_t'(DDR_END));
    endfunction
    function automatic logic separate(input logic [63:0] x, input bound_t nx,
                                      input logic [63:0] y, input bound_t ny);
        return nx == 0 || ny == 0 || bound_t'(x)+nx <= bound_t'(y) ||
               bound_t'(y)+ny <= bound_t'(x);
    endfunction
    function automatic logic allowed(input descriptor_t d, input bound_t a,b,c,p);
        return !d.param_base[63] && fits(d.param_base,p) && fits(d.a_base,a) &&
            fits(d.b_base,b) && fits(d.c_base,c) &&
            separate(d.c_base,c,code_base,bound_t'(code_end)-bound_t'(code_base)) &&
            separate(d.c_base,c,d.a_base,a) && separate(d.c_base,c,d.b_base,b) &&
            separate(d.c_base,c,d.param_base,p);
    endfunction
    bound_t a_bytes, b_bytes, c_bytes, p_bytes;
    wire [32:0] pitch = (33'(cmd.k) + 7) & ~33'd7;
    logic [7:0] main_op;
    logic format_ok;
    // FP16 K and strides are byte counts. A raw result is always FP32.
    wire fp_matrix = cmd.opcode == OP_GEMM && cmd.flags[8];
    wire fp_valid = (cmd.flags & ~24'h60) == 24'h100 &&
        !(cmd.flags[REUSE_A] && cmd.flags[STATIONARY_B]) &&
        cmd.m != 0 && cmd.n != 0 && cmd.k != 0 && !cmd.k[0] &&
        cmd.m <= 65535*4 && cmd.n <= 65535*4 && cmd.k <= 65535*256 &&
        {cmd.a_base[2:0],cmd.b_base[2:0],cmd.c_base[1:0]} == 0 &&
        {cmd.a_stride[2:0],cmd.b_stride[2:0],cmd.c_stride[1:0]} == 0 &&
        (cmd.a_stride == 0 || 33'(cmd.a_stride) >= pitch) &&
        33'(cmd.b_stride) >= pitch && cmd.c_stride >= (cmd.n << 2) &&
        cmd.pool_config == 0 && cmd.param_base == 0;
    always_comb begin
        case (main_op)
            I_MATRIX: format_ok = cfg.engine == ENGINE_GEMM && !cfg.buffered &&
                                  !(cmd.opcode == OP_GEMM && cmd.flags[FUSE_POOL]) && (!fp_matrix || fp_valid);
            I_GEMV:   format_ok = cfg.engine == ENGINE_GEMM && gemv_eligible(cmd);
            I_POOL:   format_ok = cfg.engine == ENGINE_POOL;
            default:  format_ok = 0;
        endcase
        if (main_op == I_MATRIX && !fp_matrix) begin
            format_ok = format_ok && (cmd.opcode == OP_GEMM || cmd.opcode == OP_CONV) &&
                (cmd.flags & ~24'h7f) == 0 && !(cmd.flags[5] && cmd.flags[6]) &&
                (!cmd.flags[RELU] || cmd.flags[REQUANT]) &&
                (!cmd.flags[PER_CHANNEL] || (cmd.flags[BIAS] && cmd.flags[REQUANT])) &&
                cmd.m > 0 && cmd.n > 0 && cmd.k > 0 && cmd.pool_config == 0 &&
                (cmd.flags[BIAS] || cmd.flags[REQUANT] || cmd.param_base == 0) &&
                {cmd.a_base[2:0],cmd.b_base[2:0],cmd.c_base[1:0],cmd.param_base[1:0]} == 0 &&
                {cfg.a_stride[2:0],cfg.b_stride[2:0],cfg.c_stride[1:0]} == 0 &&
                (cfg.a_stride == 0 || 33'(cfg.a_stride) >= pitch) &&
                33'(cfg.b_stride) >= pitch &&
                cfg.c_stride >= (cmd.flags[REQUANT] ? cmd.n : (cmd.n << 2));
            if (cmd.opcode == OP_CONV)
                format_ok = format_ok && cfg.input_c!=0 && cfg.input_h!=0 && cfg.input_w!=0 &&
                    cfg.output_h!=0 && cfg.output_w!=0 &&
                    64'(cmd.m)==64'(cfg.output_h)*cfg.output_w &&
                    64'(cmd.k)==64'(cfg.input_c)*cfg.kernel_h*cfg.kernel_w;
        end
        p_bytes = 0;
        if (main_op == I_POOL) begin
            a_bytes = bound_t'(cmd.m)*cmd.n*cmd.k;
            b_bytes = 0;
            c_bytes = bound_t'(pool_output_last)+1-bound_t'(cmd.c_base);
        end else begin
            a_bytes = cmd.opcode == OP_CONV ?
                bound_t'(cfg.input_h)*cfg.input_w*cfg.input_c :
                (bound_t'(cmd.m)-1)*cfg.a_stride + bound_t'(pitch);
            b_bytes = (bound_t'(cmd.n)-1)*cfg.b_stride + bound_t'(pitch);
            c_bytes = (bound_t'(cmd.m)-1)*cfg.c_stride +
                bound_t'(cmd.n)*(cmd.flags[REQUANT] ? 97'd1 : 97'd4);
            if (cmd.flags[BIAS] || cmd.flags[PER_CHANNEL])
                p_bytes = 16 + bound_t'(cmd.n)*(cmd.flags[PER_CHANNEL] ? 97'd12 : 97'd4);
            else if (cmd.flags[REQUANT]) p_bytes = 8;
        end
    end
    // OP_ADD includes the VAE functions. The optional second operand and
    // the two element widths affect the byte bounds checked before issue.
    wire [4:0] vae_op = add_cmd.flags[5:1];
    wire vae_valid = add_cmd.opcode == OP_ADD &&
        vae_pkg::encoding_ok(add_cmd.flags,add_cmd.b_base,add_cmd.param_base) &&
        vae_pkg::length_ok(vae_op, add_cmd.m) && add_cmd.n == 0 && add_cmd.k == 0 &&
        {add_cmd.a_base[1:0],add_cmd.b_base[1:0],add_cmd.c_base[1:0],add_cmd.param_base[1:0]} == 0 &&
        {add_cmd.a_stride,add_cmd.b_stride,add_cmd.c_stride,add_cmd.pool_config} == 0;
    wire [32:0] vae_input = 33'(add_cmd.m) << vae_pkg::half_in(vae_op);
    wire [32:0] vae_output = vae_pkg::reduction(vae_op) ? 33'd8 : 33'(add_cmd.m) << vae_pkg::half_out(vae_op);
    wire main_bad = main_stage == CHECK &&
        (!format_ok || !allowed(cmd,a_bytes,b_bytes,c_bytes,p_bytes));
    wire add_bad = add_stage == CHECK && (!vae_valid ||
        !allowed(add_cmd, bound_t'(vae_input), vae_pkg::broadcast(vae_op) ? 97'd8 :
                 vae_pkg::binary_op(vae_op) ? bound_t'(vae_input) : 0,
                 bound_t'(vae_output), vae_pkg::has_params(vae_op) ? 97'd24 : 0));
    wire local_error = error || main_bad || add_bad;
    assign cmd_valid = main_stage == OFFER && !error && format_ok && !fault;
    assign add_start = add_stage == OFFER && !error && vae_valid && !fault;
    assign select_gemv = main_op == I_GEMV;
    assign shared_p4 = main_stage != FREE && main_op == I_MATRIX &&
                       (cmd.a_base[63] || cmd.b_base[63] || cmd.c_base[63]);

    // Per-engine FIFO heads may bypass empty queues. Sequence numbers
    // and dependency bits are scoped to one WAIT-delimited window.
    typedef struct packed {
        logic [7:0] opcode;
        logic wide;
        logic [4:0] seq;
        logic [31:0] deps, config_id;
        logic [95:0] loops;
        descriptor_t data; // Move queues use the low bits for plan_t.
    } entry_t;
    entry_t head[0:6], tail[0:6], insert, candidate[0:6], selected;
    logic [6:0] occupied, full, push, pop;
    logic [31:0] configs, completed, completed_next;
    logic [4:0] main_seq, add_seq, move_seq;
    logic [7:0] x, y;
    logic [31:0] row_src, row_dst;
    wire padding = running_plan.pad != 0 && move.mode != ZERO_MODE;
    wire wrap_row = x == running_plan.last_x;
    wire more_runs = padding || !wrap_row || y != running_plan.last_y;
    wire move_retired = move_done && (fault || error || !more_runs);
    wire pending = main_stage == RUN || add_stage == RUN || move.opcode != 0 ||
        (!error && (|occupied || main_stage != FREE || add_stage != FREE));
    // Keep the shared client on the current task through its final response.
    assign mem_read_req = phase == REQUEST && !fault && (!SERIAL_FETCH || !pending);
    wire [2:0] index_in = is_move ? op[2:0]-1'b1 : op[2:0]+3'd3;
    logic advance, enqueue, next_error;
    wire barrier = phase == DECODE && op == I_WAIT && advance;

    // WAIT and DRAIN see pre-retirement occupancy. A grant on the same
    // edge sees newly completed events and the just-enqueued instruction.
    always_comb begin
        advance = 0;
        enqueue = 0;
        next_phase = phase;
        next_error = local_error || fault;
        if (!busy) begin
            next_phase = IDLE;
            if (launch) begin
                next_error = desc_count == 0 || desc_base[2:0] != 0 ||
                             65'(desc_base)+(65'(desc_count)<<5) > DDR_END;
                next_phase = next_error ? DRAIN : REQUEST;
            end
        end else if (local_error && phase != RECEIVE && !(mem_read_req && mem_read_ready))
            next_phase = pending ? DRAIN : FINISH;
        else if (fault && phase != RECEIVE && phase != DRAIN)
            next_phase = DRAIN;
        else case (phase)
            REQUEST: if (mem_read_req && mem_read_ready) next_phase = RECEIVE;
            RECEIVE: begin
                if (mem_read_valid && (position >= mem_read_beats[4:0] ||
                    mem_read_last != (position+1'b1 == mem_read_beats[4:0]))) next_error = 1;
                if (mem_read_done) begin
                    if (mem_read_error || position != mem_read_beats[4:0]) next_error = 1;
                    next_phase = next_error ? DRAIN : (fetching_cfg ? ISSUE : DECODE);
                end
            end
            DECODE: begin
                if (!valid_insn) begin
                    next_phase = DRAIN;
                    next_error = 1;
                end else if (op == I_END) next_phase = DRAIN;
                else if (op == I_WAIT || op == I_QUEUE) advance = !pending;
                else next_phase = is_compute ? REQUEST : ISSUE;
            end
            ISSUE: begin
                if ((strided && !valid_nd) || (op == I_MATRIX && !valid_loop)) begin
                    next_phase = DRAIN;
                    next_error = 1;
                end else if (!full[index_in]) begin
                    enqueue = 1;
                    advance = 1;
                end
            end
            DRAIN: if (!pending) next_phase = FINISH;
            default: begin next_phase = DRAIN; next_error = 1; end
        endcase
        if (advance) next_phase = REQUEST;
    end
    always_ff @(posedge clk) begin
        phase <= reset ? IDLE : next_phase;
        error <= !reset && next_error;
        if (reset || launch) begin
            code_base <= desc_base;
            code_end <= desc_base+(64'(desc_count)<<5);
            pc <= desc_base;
            left <= desc_count;
            fetching_cfg <= 0;
            queued <= 0;
            position <= 0;
        end else begin
            if (mem_read_req && mem_read_ready) position <= 0;
            if (phase == RECEIVE && mem_read_valid) begin
                if (fetching_cfg) words[position[3:0]] <= mem_read_data;
                else insn[position[2:0]] <= mem_read_data;
                position <= position + 1'b1;
            end
            if (advance) begin
                pc <= pc+32;
                left <= left-1'b1;
                queued <= 1;
                fetching_cfg <= 0;
            end else if (phase == DECODE && next_phase == REQUEST) fetching_cfg <= 1;
        end
    end
    always_comb begin
        completed_next = completed;
        if (!fault && !error) begin
            if (compute_done) completed_next[main_seq] = 1;
            if (add_done) completed_next[add_seq] = 1;
            if (move_retired) completed_next[move_seq] = 1;
        end
        insert = '0;
        insert.opcode = op;
        insert.wide = op == I_GEMV && mode == 1;
        insert.seq = defined_events[4:0];
        insert.deps = insn[7];
        insert.config_id = configs;
        insert.loops = op == I_MATRIX ? {size,dst} : '0;
        insert.data = is_move ? descriptor_t'(512'(plan)) : incoming;
        push = enqueue ? (7'd1 << index_in) : '0;
    end

    // P0 has one DDR reader. P4 arbitrates each L1M direction. A
    // non-fused MATRIX may use P4 concurrently with TRANS.
    function automatic logic compatible(input logic [7:0] calc_op, input descriptor_t d,
                                        input logic [7:0] mover);
        logic mat, fused;
        mat = calc_op == I_MATRIX;
        fused = mat && d.flags[FUSE_POOL];
        case (mover)
            I_LOAD: return d.a_base[63] && ((calc_op == I_POOL && !d.c_base[63]) ||
                           (mat && d.b_base[63] && (!fused || !d.c_base[63])));
            I_TRANS: return (mat && !fused) || !(d.a_base[63] || d.b_base[63] || d.c_base[63]);
            default: return 0;
        endcase
    endfunction
    wire main_busy = main_stage != FREE && !compute_done;
    wire add_busy = add_stage != FREE && !add_done;
    wire moving = move.opcode != 0 && !move_retired;
    logic [6:0] eligible;
    logic granted;
    logic [2:0] winner;
    always_comb begin
        granted = 0;
        winner = 0;
        selected = '0;
        for (int k=0; k<7; k++) begin
            candidate[k] = occupied[k] ? head[k] : insert;
            eligible[k] = busy && !next_error && (occupied[k] || push[k]) &&
                          !(|(candidate[k].deps & ~completed_next));
            if (k < 3)
                eligible[k] &= !moving && !add_busy &&
                    (!main_busy || compatible(main_op,cmd,candidate[k].opcode));
            else if (k == 4)
                eligible[k] &= !add_busy && !moving && (!main_busy || main_op == I_MATRIX);
            else
                eligible[k] &= !main_busy && (!add_busy || k == 3) &&
                    (!moving || compatible(candidate[k].opcode,candidate[k].data,move.opcode));
            if (eligible[k] && (!granted || candidate[k].seq < selected.seq)) begin
                winner = 3'(k);
                granted = 1;
                selected = candidate[k];
            end
        end
        pop = granted ? (7'd1 << winner) : '0;
    end
    always_ff @(posedge clk) begin
        if (reset || launch || barrier) begin
            defined_events <= 0;
            completed <= 0;
        end else begin
            completed <= completed_next;
            if (enqueue) defined_events <= defined_events+1'b1;
        end
        if (reset || launch) configs <= 0;
        else if (enqueue && is_compute) configs <= configs+1'b1;
        for (int k=0; k<7; k++) begin
            if (reset || launch) begin
                occupied[k] <= 0;
                full[k] <= 0;
            end else if (pop[k]) begin
                // Simultaneous push/pop on an empty queue is bypass.
                occupied[k] <= full[k] || (occupied[k] && push[k]);
                full[k] <= 0;
                head[k] <= full[k] ? tail[k] : insert;
            end else if (push[k]) begin
                occupied[k] <= 1;
                full[k] <= occupied[k];
                if (occupied[k]) tail[k] <= insert;
                else head[k] <= insert;
            end
        end
    end

    logic [15:0] task_id;
    wire take_add = add_start && add_ready;
    wire take_main = cmd_valid && cmd_ready;
    wire grant_main = pop[3] || pop[5] || pop[6];
    always_ff @(posedge clk) begin
        if (reset || launch) begin
            main_stage <= FREE;
            add_stage <= FREE;
            task_id <= 0;
            active_task <= '0;
            main_op <= 0;
            main_id <= 0;
            add_id <= 0;
            cmd <= '0;
            add_cmd <= '0;
            dot_wide_mode <= 0;
            loop_plan <= 0;
            main_seq <= 0;
            add_seq <= 0;
        end else begin
            task_id <= task_id + 16'(take_add) + 16'(take_main);
            if (take_main)
                active_task <= route_task(task_id + 16'(take_add),cfg,
                                           main_op == I_MATRIX && cmd.flags[FUSE_POOL]);
            else if (compute_done) active_task <= '0;
            if (grant_main) begin
                main_seq <= selected.seq;
                cmd <= selected.data;
                main_id <= selected.config_id;
                main_op <= selected.opcode;
                dot_wide_mode <= selected.wide;
                main_stage <= CHECK;
                loop_plan <= selected.loops;
            end else if (take_main) main_stage <= RUN;
            else if (compute_done || (next_error && main_stage != RUN)) begin
                main_stage <= FREE;
                loop_plan <= 0;
            end else if (main_stage == CHECK) main_stage <= OFFER;
            if (pop[4]) begin
                add_seq <= selected.seq;
                add_cmd <= selected.data;
                add_id <= selected.config_id;
                add_stage <= CHECK;
            end else if (take_add) add_stage <= RUN;
            else if (add_done || (next_error && add_stage != RUN)) add_stage <= FREE;
            else if (add_stage == CHECK) add_stage <= OFFER;
        end
    end

    plan_t selected_plan;
    assign selected_plan = plan_t'(selected.data);
    // Row bases are updated incrementally: no variable multiplies in
    // the response-to-request path. Padding is a local fill, not a read.
    always_ff @(posedge clk) begin
        if (reset || launch) begin
            move <= '0;
            move_seq <= 0;
            running_plan <= '0;
            row_src <= 0;
            row_dst <= 0;
            x <= 0;
            y <= 0;
        end else if (|pop[2:0]) begin
            move <= selected_plan.first;
            running_plan <= selected_plan;
            move_seq <= selected.seq;
            row_src <= selected_plan.first.src[31:0];
            row_dst <= selected_plan.first.dst[31:0];
            x <= 0;
            y <= 0;
        end else if (move_retired) move <= '0;
        else if (move_done) begin
            if (padding) begin
                move.dst <= move.dst+64'(running_plan.first.nbytes);
                move.nbytes <= 32'(running_plan.pad);
                move.mode <= ZERO_MODE;
            end else begin
                move <= running_plan.first;
                if (wrap_row) begin
                    x <= 0;
                    y <= y+1'b1;
                    row_src <= row_src+running_plan.sy;
                    row_dst <= row_dst+running_plan.dy;
                    move.src <= 64'(row_src)+64'(running_plan.sy);
                    move.dst <= 64'(row_dst)+64'(running_plan.dy);
                end else begin
                    x <= x+1'b1;
                    move.src <= move.src+64'(running_plan.sx);
                    move.dst <= move.dst+64'(running_plan.dx) -
                                (move.mode == ZERO_MODE ? 64'(running_plan.first.nbytes) : 64'd0);
                end
            end
        end
    end
endmodule
