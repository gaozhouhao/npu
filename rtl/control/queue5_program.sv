// Queue 5 program fetch shares the native read port. Engine ownership is
// independent and a task retires only after its final write response.
module queue5_program (
    input logic clk, reset, start,
    input logic [63:0] base,
    input logic [31:0] count,
    output logic done, error,

    output npu_idma_pkg::rd_cmd_t fetch,
    input npu_idma_pkg::wide_read_t fetch_ret,
    output logic fetching,

    output logic launch, add_launch, gemv, dot_wide_mode,
    output logic [31:0] main_id, add_id,
    output npu_command_pkg::descriptor_t add_cmd,
    input logic add_done, add_error,
    output logic shared_p4,
    output npu_command_pkg::descriptor_t cmd,
    output logic [95:0] plan,
    input logic compute_done, compute_error,

    output program_pkg::move_t move,
    input logic move_done, move_error
);
    import npu_command_pkg::*;

    // Native iDMA aligns the first requested byte to lane zero. Each
    // instruction is one full beat and each descriptor is two full beats.
    typedef enum logic [2:0] {IDLE, READ, UNPACK, DISCARD, COMPLETE} state_t;
    state_t state;
    logic request, final_beat, failed;
    logic [63:0] addr;
    logic [31:0] words;
    logic [255:0] packet;
    logic [2:0] index_q;
    assign fetching = request || state != IDLE;
    assign fetch.req_valid = request && state == IDLE;
    assign fetch.req_addr = addr;
    assign fetch.req_bytes = words << 2;
    assign fetch.tready = state == READ || state == DISCARD;
    wire accepted = fetch.req_valid && fetch_ret.req_ready;
    wire last_word = final_beat && index_q == 7;
    always_ff @(posedge clk) begin
        if (reset) begin
            state <= IDLE;
            failed <= 0;
            final_beat <= 0;
            index_q <= 0;
        end else case (state)
            IDLE: if (accepted) begin
                final_beat <= words == 8;
                failed <= 0;
                state <= READ;
            end
            READ: if (fetch_ret.tvalid) begin
                if (fetch_ret.error || !(&fetch_ret.tkeep) || fetch_ret.tlast != final_beat) begin
                    // A malformed stream still owns P0 until its tail.
                    failed <= 1;
                    state <= fetch_ret.tlast ? COMPLETE : DISCARD;
                end else begin
                    packet <= fetch_ret.tdata;
                    index_q <= 0;
                    state <= UNPACK;
                end
            end
            UNPACK: begin
                packet <= packet >> 32;
                index_q <= index_q + 1'b1;
                if (index_q == 7) begin
                    final_beat <= 1;
                    state <= final_beat ? COMPLETE : READ;
                end
            end
            DISCARD: if (fetch_ret.tvalid && fetch_ret.tlast) state <= COMPLETE;
            COMPLETE: state <= IDLE;
            default: state <= IDLE;
        endcase
    end

    descriptor_t main_cmd, legacy;
    dispatch_t cfg;
    logic [95:0] main_plan;
    logic main_valid, add_valid;
    // The shared descriptor decoder treats bit 8 as a legacy Conv mode.
    // Keep the real FP16 type on the execution interface and validate it
    // separately in queue5_dispatch.
    always_comb begin
        legacy = main_cmd;
        if (main_cmd.opcode == OP_GEMM) legacy.flags[8] = 0;
        cfg = decode(legacy,64,16,4,4,256,16);
    end
    assign cmd = main_cmd;
    assign plan = main_plan;
    always_ff @(posedge clk) begin
        launch <= !reset && main_valid;
        add_launch <= !reset && add_valid;
    end

    // MaxPool stores kernel and stride as four bytes in word 15. Word
    // 10 contains the top, left, bottom and right padding, low byte first.
    function automatic logic [32:0] pool_extent(input logic [31:0] n,
                                                input logic [7:0] lo, hi, kernel, stride);
        logic [32:0] padded;
        padded = 33'(n) + 33'(lo) + 33'(hi);
        if (stride == 0 || n == 0 || lo >= kernel || hi >= kernel || padded < 33'(kernel))
            return 0;
        return (padded - 33'(kernel)) / 33'(stride) + 1;
    endfunction
    wire [31:0] shape = main_cmd.pool_config == 0 ? 32'h02020202 : main_cmd.pool_config;
    wire [31:0] pad = main_cmd.a_stride;
    wire [32:0] rows = pool_extent(main_cmd.m,pad[7:0],pad[23:16],shape[7:0],shape[23:16]);
    wire [32:0] cols = pool_extent(main_cmd.n,pad[15:8],pad[31:24],shape[15:8],shape[31:24]);
    wire [97:0] pool_bytes = main_cmd.opcode == OP_GLOBAL_AVGPOOL ? 98'(main_cmd.k) :
                             98'(rows)*cols*main_cmd.k;
    wire [98:0] pool_end = 99'(main_cmd.c_base) + 99'(pool_bytes);
    wire [63:0] pool_last = pool_end[63:0] - 1'b1;
    dispatch_t checked_cfg;
    always_comb begin
        checked_cfg = cfg;
        if (cfg.engine == ENGINE_POOL && (pool_bytes == 0 || |pool_end[98:64] ||
            main_cmd.m == 0 || main_cmd.n == 0 || main_cmd.k[1:0] != 0 ||
            (main_cmd.opcode == OP_MAXPOOL && (rows[32] || cols[32]))))
            checked_cfg.engine = ENGINE_NONE;
    end

    queue5_dispatch #(.DESC_COUNT_WIDTH(32), .SERIAL_FETCH(0)) dispatch (
        .clk, .reset, .start, .desc_base(base), .desc_count(count), .busy(), .done, .error,
        .mem_read_req(request), .mem_read_addr(addr), .mem_read_beats(words),
        .mem_read_ready(accepted), .mem_read_valid(state == UNPACK),
        .mem_read_last(last_word), .mem_read_data(packet[31:0]),
        .mem_read_done(state == COMPLETE), .mem_read_error(failed),
        .cmd(main_cmd), .cfg(checked_cfg), .pool_output_last(pool_last),
        .active_task(), .cmd_valid(main_valid), .cmd_ready(1'b1),
        .compute_done, .compute_error,
        .move, .move_done, .move_error, .loop_plan(main_plan),
        .add_cmd, .add_start(add_valid), .add_ready(1'b1),
        .add_done, .add_fault(add_error),
        .select_gemv(gemv), .dot_wide_mode, .shared_p4, .main_id, .add_id
    );
endmodule
