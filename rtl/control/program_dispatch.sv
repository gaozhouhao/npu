`ifdef NPU_PROGRAM
// One compute slot and one movement slot. WAIT fences are explicit in
// the program. Structural dependencies also interlock at issue.
module program_dispatch #(
    parameter int DESC_COUNT_WIDTH = 16, L1M_BYTES = 65536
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
    input logic move_done, move_error
);
    import npu_command_pkg::*;
    import program_pkg::*;
    logic issue_valid, issue_ready, issue_reject;
    logic [7:0] opcode, mode;
    logic [63:0] src, dst, code_base, code_end;
    logic [31:0] nbytes;
    descriptor_t config_cmd, active_cmd;
    logic gemv_q;
    logic [15:0] task_id;
    wire running = active_task.read_dst != P_DMA;
    wire moving = move.opcode != 0;
    wire [3:0] pending = {running, move.opcode == I_TRANS, move.opcode == I_STORE,
                          move.opcode == I_LOAD};
    wire fault = (compute_done && compute_error) || (move_done && move_error);
    program_reader #(.DESC_COUNT_WIDTH(DESC_COUNT_WIDTH), .L1M_BYTES(L1M_BYTES)) reader (
        .clk, .reset, .start, .desc_base, .desc_count, .busy, .done, .error,
        .mem_read_req, .mem_read_addr, .mem_read_beats, .mem_read_ready,
        .mem_read_valid, .mem_read_data, .mem_read_last, .mem_read_done, .mem_read_error,
        .issue_valid, .issue_ready, .issue_reject, .opcode, .mode, .src, .dst,
        .nbytes, .config_cmd, .pending, .fault
    );
    assign cmd = running ? active_cmd : config_cmd;
    assign select_gemv = running ? gemv_q : opcode == I_GEMV;

    // Keep bit 63 as an address-space tag. Check whole operands before
    // handing a base to the engines, including the last padded K row.
    typedef logic [96:0] bound_t;
    function automatic logic fits(input logic [63:0] addr, input bound_t bytes);
        return bound_t'(addr[62:0]) + bytes <=
            (addr[63] ? bound_t'(L1M_BYTES) : (97'd1 << 63));
    endfunction
    function automatic logic separate(input logic [63:0] x, input bound_t nx,
                                      input logic [63:0] y, input bound_t ny);
        return nx == 0 || ny == 0 || bound_t'(x)+nx <= bound_t'(y) ||
            bound_t'(y)+ny <= bound_t'(x);
    endfunction
    bound_t a_bytes, b_bytes, c_bytes, p_bytes;
    wire [32:0] pitch = (33'(cmd.k) + 7) & ~33'd7;
    always_comb begin
        a_bytes = 0;
        b_bytes = 0;
        c_bytes = 0;
        p_bytes = 0;
        case (cfg.engine)
            ENGINE_GEMM: begin
                a_bytes = cmd.opcode == OP_CONV ?
                    bound_t'(cfg.input_h)*cfg.input_w*cfg.input_c :
                    (bound_t'(cmd.m)-1)*cfg.a_stride + bound_t'(pitch);
                b_bytes = (bound_t'(cmd.n)-1)*cfg.b_stride + bound_t'(pitch);
                // Covers even the unpooled matrix for fused convolution.
                c_bytes = (bound_t'(cmd.m)-1)*cfg.c_stride +
                    bound_t'(cmd.n)*(cmd.flags[REQUANT] ? 97'd1 : 97'd4);
                if (cmd.flags[BIAS] || cmd.flags[PER_CHANNEL])
                    p_bytes = 16 + bound_t'(cmd.n)*(cmd.flags[PER_CHANNEL] ? 97'd12 : 97'd4);
                else if (cmd.flags[REQUANT]) p_bytes = 8;
            end
            ENGINE_POOL: begin
                a_bytes = bound_t'(cmd.m)*cmd.n*cmd.k;
                c_bytes = bound_t'(pool_output_last)+1-bound_t'(cmd.c_base);
            end
            ENGINE_ADD: begin
`ifdef NPU_VAE
                a_bytes = bound_t'(cmd.m) << vae_pkg::half_in(cmd.flags[5:1]);
                b_bytes = vae_pkg::binary_op(cmd.flags[5:1]) ? a_bytes : 0;
                c_bytes = bound_t'(cmd.m) << vae_pkg::half_out(cmd.flags[5:1]);
                p_bytes = vae_pkg::has_params(cmd.flags[5:1]) ? 24 : 0;
`else
                a_bytes = bound_t'(cmd.m);
                b_bytes = bound_t'(cmd.m);
                c_bytes = bound_t'(cmd.m);
                p_bytes = 24;
`endif
            end
            default: ;
        endcase
    end
    logic matches_engine;
    always_comb case (opcode)
        I_MATRIX: matches_engine = cfg.engine == ENGINE_GEMM && !cfg.buffered &&
            !(cmd.opcode == OP_GEMM && cmd.flags[FUSE_POOL]);
        I_GEMV: matches_engine = cfg.engine == ENGINE_GEMM && gemv_eligible(cmd);
        I_POOL: matches_engine = cfg.engine == ENGINE_POOL;
        I_ADD: matches_engine = cfg.engine == ENGINE_ADD;
        default: matches_engine = 0;
    endcase
    wire operands_ok = !cmd.param_base[63] && fits(cmd.param_base,p_bytes) &&
        fits(cmd.a_base,a_bytes) && fits(cmd.b_base,b_bytes) && fits(cmd.c_base,c_bytes) &&
        separate(cmd.c_base,c_bytes,code_base,(bound_t'(code_end)-bound_t'(code_base))) &&
        separate(cmd.c_base,c_bytes,cmd.a_base,a_bytes) &&
        separate(cmd.c_base,c_bytes,cmd.b_base,b_bytes) &&
        separate(cmd.c_base,c_bytes,cmd.param_base,p_bytes);

    // The next LOAD may use DDR read + L1M write while MATRIX/POOL
    // uses L1M read + DDR write. ADD and GEMV also read parameters via P0.
    wire overlap_ok = opcode == I_LOAD && !gemv_q && cmd.a_base[63] && !cmd.c_base[63] &&
        (cfg.engine == ENGINE_POOL || (cfg.engine == ENGINE_GEMM && cmd.b_base[63])) &&
        separate(src,bound_t'(nbytes),cmd.c_base,c_bytes) &&
        separate({1'b1,dst[62:0]},bound_t'(nbytes),cmd.a_base,a_bytes) &&
        separate({1'b1,dst[62:0]},bound_t'(nbytes),cmd.b_base,b_bytes);
    wire compute = opcode inside {I_MATRIX,I_GEMV,I_POOL,I_ADD};
    assign issue_reject = compute && !(matches_engine && operands_ok);
    assign issue_ready = !moving && (compute ? !running && (issue_reject || cmd_ready)
                                              : !running || overlap_ok);
    assign cmd_valid = issue_valid && compute && !running && !moving && !issue_reject;

    always_ff @(posedge clk) begin
        if (reset || start) begin
            code_base <= desc_base;
            code_end <= desc_base + (64'(desc_count) << 5);
            active_task <= '0;
            move <= '0;
            task_id <= 0;
            gemv_q <= 0;
        end else begin
            if (compute_done) active_task <= '0;
            if (move_done) move <= '0;
            if (cmd_valid && cmd_ready) begin
                active_cmd <= config_cmd;
                active_task <= route_task(task_id,cfg,cmd.flags[FUSE_POOL]);
                gemv_q <= select_gemv;
                task_id <= task_id + 1'b1;
            end
            if (issue_valid && issue_ready && !compute)
                move <= '{opcode:opcode, mode:mode, src:src, dst:dst, nbytes:nbytes};
        end
    end
endmodule
`endif
