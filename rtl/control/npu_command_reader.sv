// Sequential program control. Only a complete, successfully fetched
// descriptor can participate in a command handshake.
module npu_command_reader #(
    parameter int unsigned DESC_COUNT_WIDTH = 16,
    parameter int unsigned ADDR_WIDTH = 64
) (
    input logic clk, reset,
    input logic start,
    input logic [63:0] desc_base,
    input logic [DESC_COUNT_WIDTH-1:0] desc_count,
    output logic busy, done, error,

    output logic mem_read_req,
    output logic [63:0] mem_read_addr,
    input logic mem_read_ready, mem_read_valid, mem_read_error,
    input logic [31:0] mem_read_data,

    output npu_command_pkg::descriptor_t cmd,
    output logic cmd_valid,
    input logic cmd_ready, cmd_reject,
`ifdef NPU_FLEXCROSS
    input logic prefetch_ok,
    output logic [63:0] next_addr,
    output npu_command_pkg::descriptor_t next_cmd,
    output logic next_valid,
`endif
    input logic exec_done, exec_error
);
    typedef enum logic [2:0] {
        ST_IDLE, ST_READ_REQ, ST_READ_WAIT, ST_ISSUE, ST_WAIT_EXEC, ST_ADVANCE, ST_DONE
    } state_t;
    state_t state;
    logic [63:0] current_desc_addr;
    logic [DESC_COUNT_WIDTH-1:0] desc_remaining;
    logic [3:0] word_index;
    logic [15:0][31:0] words;
    // The count contributes six low zero bits. Keep the addition carry.
    localparam int END_WIDTH = DESC_COUNT_WIDTH > 58 ? DESC_COUNT_WIDTH + 7 : 65;
    logic [END_WIDTH-1:0] desc_end;
    logic bad_range;

    // The end is exclusive. Empty programs do not dereference the base.
    assign desc_end = END_WIDTH'(desc_base) + (END_WIDTH'(desc_count) << 6);
    assign bad_range = desc_count != '0 &&
        (desc_base[1:0] != 0 || desc_end > (END_WIDTH'(1) << ADDR_WIDTH));

    // The AXI master reports errors with done, one cycle after the data.
    // Cancel both possible successors of READ_WAIT, including issue of word 15.
`ifdef NPU_FLEXCROSS
    // Snapshot the issued descriptor. The same word reader can now fill
    // the following descriptor without changing the active engine's inputs.
    npu_command_pkg::descriptor_t active_cmd;
    logic active;
    wire retiring = active && exec_done;
    wire failed = retiring && exec_error;
    assign next_addr = current_desc_addr + 64'd64;
    assign mem_read_addr = (active ? next_addr : current_desc_addr) + {58'd0, word_index, 2'b00};
    assign mem_read_req = state == ST_READ_REQ && !mem_read_error && !failed;
    assign next_cmd = npu_command_pkg::descriptor_t'(words);
    assign cmd = active ? active_cmd : next_cmd;
    assign next_valid = state == ST_ISSUE && active && !mem_read_error;
    assign cmd_valid = state == ST_ISSUE && !active && !mem_read_error;
`else
    assign mem_read_req = state == ST_READ_REQ && !mem_read_error;
    assign mem_read_addr = current_desc_addr + {58'd0, word_index, 2'b00};
    assign cmd_valid = state == ST_ISSUE && !mem_read_error;
`endif
    assign busy = state != ST_IDLE && state != ST_DONE;
    assign done = state == ST_DONE;

`ifndef NPU_FLEXCROSS
    assign cmd = npu_command_pkg::descriptor_t'(words);
`endif

    always_ff @(posedge clk) begin
        if (reset) begin
            state <= ST_IDLE;
            current_desc_addr <= '0;
            desc_remaining <= '0;
            word_index <= '0;
            words <= '0;
            error <= 1'b0;
`ifdef NPU_FLEXCROSS
            active <= 1'b0;
            active_cmd <= '0;
        end else if (busy && (error || mem_read_error || failed)) begin
            // A fault on either side must drain the other. READ_WAIT owns
            // one accepted word. Allow its delayed status before restarting.
            error <= 1'b1;
            active <= active && !exec_done;
            if (active && !exec_done) state <= ST_WAIT_EXEC;
            else if (state == ST_READ_WAIT && !mem_read_error) begin
                if (mem_read_valid) state <= ST_ADVANCE;
            end else state <= ST_DONE;
        end else begin
            // Completion can arrive in any fetch state. Advance the base
            // but keep the outstanding request and fill index unchanged.
            if (retiring) begin
                active <= 1'b0;
                desc_remaining <= desc_remaining - 1'b1;
                current_desc_addr <= next_addr;
            end
`else
        end else if (busy && mem_read_error) begin
            error <= 1'b1;
            state <= ST_DONE;
        end else begin
`endif
            case (state)
                // Both states advertise !busy. Accept a new program on the
                // completion edge as well as after one or more idle cycles.
                ST_IDLE, ST_DONE: begin
                    if (start) begin
                        current_desc_addr <= desc_base;
                        desc_remaining <= desc_count;
                        word_index <= '0;
                        error <= bad_range;
                        state <= (desc_count == '0 || bad_range) ? ST_DONE : ST_READ_REQ;
                    end else state <= ST_IDLE;
                end
                ST_READ_REQ: if (mem_read_ready) state <= ST_READ_WAIT;
                ST_READ_WAIT: if (mem_read_valid) begin
                    words[word_index] <= mem_read_data;
                    word_index <= word_index + 1'b1;
                    state <= word_index == 4'd15 ? ST_ISSUE : ST_READ_REQ;
                end
`ifdef NPU_FLEXCROSS
                ST_ISSUE: if (cmd_valid && cmd_ready) begin
                    if (cmd_reject) begin
                        error <= 1'b1;
                        state <= ST_DONE;
                    end else begin
                        active_cmd <= next_cmd;
                        active <= 1'b1;
                        state <= ST_WAIT_EXEC;
                    end
                end
                ST_WAIT_EXEC: begin
                    if (desc_remaining > 1 && (prefetch_ok || exec_done))
                        state <= ST_READ_REQ;
                    else if (exec_done) state <= ST_ADVANCE;
                end
                ST_ADVANCE: state <= ST_DONE;
`else
                ST_ISSUE: if (cmd_ready) begin
                    if (cmd_reject) begin
                        error <= 1'b1;
                        state <= ST_DONE;
                    end else state <= ST_WAIT_EXEC;
                end
                ST_WAIT_EXEC: if (exec_done) begin
                    // Never execute a dependent layer after an engine failure.
                    error <= exec_error;
                    state <= ST_ADVANCE;
                end
                ST_ADVANCE: begin
                    if (error || desc_remaining == 1) state <= ST_DONE;
                    else begin
                        desc_remaining <= desc_remaining - 1'b1;
                        current_desc_addr <= current_desc_addr + 64'd64;
                        state <= ST_READ_REQ;
                    end
                end
`endif
                default: begin
                    state <= ST_DONE;
                    error <= 1'b1;
                end
            endcase
        end
    end
endmodule
