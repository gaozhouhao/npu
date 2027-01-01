`ifdef NPU_PROGRAM
// One in-order issue slot. The engines capture operands on acceptance, so
// fetching the next instruction does not depend on their completion.
module program_reader #(
    parameter int ADDR_WIDTH = 64, DESC_COUNT_WIDTH = 16, L1M_BYTES = 65536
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

    output logic issue_valid,
    input logic issue_ready, issue_reject,
    output logic [7:0] opcode, mode,
    output logic [63:0] src, dst,
    output logic [31:0] nbytes,
    output npu_command_pkg::descriptor_t config_cmd,
    input logic [3:0] pending,
    input logic fault
);
    import program_pkg::*;
    typedef enum logic [2:0] {IDLE, FETCH, RECEIVE, DECODE, ISSUE, DRAIN, DONE} state_t;
    state_t state;
    logic [63:0] pc, code_start, code_end;
    logic [DESC_COUNT_WIDTH-1:0] left;
    logic [7:0][31:0] insn;
    logic [15:0][31:0] operands;
    logic fetching_config;
    logic [4:0] count;
    assign {nbytes, dst, src} = insn[6:2];
    assign opcode = insn[0][7:0];
    assign mode = insn[1][7:0];
    assign config_cmd = npu_command_pkg::descriptor_t'(operands);

    // Bit 63 selects L1M in compute operands. Use the lower half for DDR
    // and preserve range carries until after validation.
    localparam int PW = DESC_COUNT_WIDTH > 59 ? DESC_COUNT_WIDTH + 6 : 65;
    localparam logic [64:0] DDR_END = 65'd1 << (ADDR_WIDTH < 63 ? ADDR_WIDTH : 63);
    wire [PW-1:0] end_pc = PW'(desc_base) + (PW'(desc_count) << 5);
    wire bad_program = desc_count == 0 || desc_base[2:0] != 0 ||
        end_pc > PW'(DDR_END);
    wire [64:0] src_end = 65'(src) + 65'(nbytes);
    wire [64:0] dst_end = 65'(dst) + 65'(nbytes);
    wire movement = {src[2:0],dst[2:0],nbytes[2:0]} == 0 && nbytes != 0;
    wire clean_args = {src,dst,nbytes} == 0;
`ifdef NPU_VAE
    // Event-mode vector programs execute in P3 order. The serial frontend
    // has one compute slot, so all earlier events have retired at issue.
    // Reject unsupported queued tasks and forward/self dependencies.
    logic vector_queue;
    logic [5:0] issued;
    localparam logic [7:0] I_QUEUE = 5;
    wire deps_ok = vector_queue && opcode == I_ADD ?
        (issued < 32 && (insn[7] >> issued) == 0) :
        (insn[7] == 0 && (!vector_queue || opcode == I_END ||
                         (opcode == I_WAIT && mode == 15)));
`else
    wire deps_ok = insn[7] == 0;
`endif
    wire header_ok = insn[0][31:8] == 24'h4e5001 && insn[1][31:8] == 0 &&
        deps_ok && ((left == 1) == (opcode == I_END));
    logic args_ok, compute;
    always_comb begin
        compute = 0;
        case (opcode)
            I_LOAD: args_ok = movement && mode == 0 && src_end <= DDR_END &&
                dst_end <= 65'(L1M_BYTES);
            I_STORE: args_ok = movement && mode == 0 && src_end <= 65'(L1M_BYTES) &&
                dst_end <= DDR_END && (dst_end <= 65'(code_start) || dst >= code_end);
            I_TRANS: args_ok = movement && src_end <= 65'(L1M_BYTES) &&
                dst_end <= 65'(L1M_BYTES) && (src_end <= 65'(dst) || dst_end <= 65'(src)) &&
                ((mode == 1 && nbytes[5:0] == 0) ||
                 ((mode == 2 || mode == 3) && nbytes[4:0] == 0));
            I_MATRIX, I_ADD, I_POOL, I_GEMV: begin
                compute = 1;
                args_ok = mode == 0 && {dst,nbytes} == 0 && src[2:0] == 0 &&
                    65'(src) + 65'd64 <= DDR_END;
            end
`ifdef NPU_VAE
            I_QUEUE: args_ok = clean_args && pc == code_start && mode == 1;
`endif
            I_WAIT: args_ok = clean_args && mode != 0 && mode[7:4] == 0;
            I_END: args_ok = clean_args && mode == 0;
            default: args_ok = 0;
        endcase
    end

    assign busy = state != IDLE && state != DONE;
    assign done = state == DONE;
    assign mem_read_req = state == FETCH && !fault;
    assign mem_read_addr = fetching_config ? src : pc;
    assign mem_read_beats = fetching_config ? 32'd16 : 32'd8;
    assign issue_valid = state == ISSUE && !fault;
    wire expected_last = count == (fetching_config ? 5'd15 : 5'd7);
    wire wait_clear = (pending & mode[3:0]) == 0;

    always_ff @(posedge clk) begin
        if (reset) begin
`ifdef NPU_VAE
            vector_queue <= 0;
            issued <= 0;
`endif
            state <= IDLE;
            error <= 0;
            pc <= 0;
            code_start <= 0;
            code_end <= 0;
            left <= 0;
            count <= 0;
            fetching_config <= 0;
            insn <= 0;
            operands <= 0;
        end else if (busy && fault && state != RECEIVE && state != DRAIN) begin
            error <= 1;
            state <= DRAIN;
        end else case (state)
            IDLE, DONE: if (start) begin
`ifdef NPU_VAE
                vector_queue <= 0;
                issued <= 0;
`endif
                pc <= desc_base;
                code_start <= desc_base;
                code_end <= end_pc[63:0];
                left <= desc_count;
                fetching_config <= 0;
                error <= bad_program;
                state <= bad_program ? DRAIN : FETCH;
            end else state <= IDLE;
            FETCH: if (mem_read_ready) begin
                state <= RECEIVE;
                count <= 0;
            end
            RECEIVE: begin
                // Even after a fault, let the read master finish its accepted
                // burst. Its status is valid one cycle after the last word.
                if (fault) error <= 1;
                if (mem_read_valid) begin
                    if (fetching_config) operands[count[3:0]] <= mem_read_data;
                    else insn[count[2:0]] <= mem_read_data;
                    if (mem_read_last != expected_last || 32'(count) >= mem_read_beats)
                        error <= 1;
                    count <= count + 1'b1;
                end
                if (mem_read_done) begin
                    if (fault || error || mem_read_error || 32'(count) != mem_read_beats) begin
                        error <= 1;
                        state <= DRAIN;
                    end else state <= fetching_config ? ISSUE : DECODE;
                end
            end
            DECODE: begin
                if (!header_ok || !args_ok) begin
                    error <= 1;
                    state <= DRAIN;
                end else if (opcode == I_END) state <= DRAIN;
`ifdef NPU_VAE
                else if (opcode == I_QUEUE) begin
                    vector_queue <= 1;
                    pc <= pc + 32;
                    left <= left - 1'b1;
                    state <= FETCH;
                end
`endif
                else if (opcode == I_WAIT) begin
                    if (wait_clear) begin
`ifdef NPU_VAE
                        issued <= 0;
`endif
                        pc <= pc + 32;
                        left <= left - 1'b1;
                        state <= FETCH;
                    end
                end else if (compute) begin
                    fetching_config <= 1;
                    state <= FETCH;
                end else state <= ISSUE;
            end
            ISSUE: if (issue_ready) begin
                if (issue_reject) begin
                    error <= 1;
                    state <= DRAIN;
                end else begin
                    pc <= pc + 32;
                    left <= left - 1'b1;
                    fetching_config <= 0;
`ifdef NPU_VAE
                    if (vector_queue) issued <= issued + 1'b1;
`endif
                    state <= FETCH;
                end
            end
            DRAIN: begin
                if (fault) error <= 1;
                if (pending == 0) state <= DONE;
            end
            default: begin
                error <= 1;
                state <= DRAIN;
            end
        endcase
    end
endmodule
`endif
