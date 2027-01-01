// Simulation-only sideband for the P1 implementation selected at issue.
package sc_gemv;
    logic dot4;
endpackage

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
    // Keep the shared, combinational descriptor decoder. The instruction
    // stream, both issue slots and all state transitions belong to SystemC.
    logic [7:0] opcode;
    logic request, offer;
`ifdef NPU_SC_EVENTS
    import sc_ports::*;
    assign sc_ports::compute_src = 3'(active_task.write_src);
    dispatch_t add_cfg;
    assign add_cfg = decode(add_cmd,64,16,4,4,256,16);
    logic add_offer;
    wire fault = (compute_done && compute_error) || (move_done && move_error) ||
                 (add_done && add_fault);
    assign add_start = add_offer && add_cfg.engine == ENGINE_ADD && !fault;
    import "DPI-C" function void sc_event_inputs(input bit ready, format_ok, retired, serialize,
        serial_p4, serial_trans);
    import "DPI-C" function void sc_event_outputs(output int unsigned id, aid,
        output bit valid, output bit [511:0] words, output bit shared, planned);
    bit serial_add, serial_p4, serial_trans;
    initial begin
        serial_add = $test$plusargs("SC_SERIAL_ADD");
        serial_p4 = $test$plusargs("SC_SERIAL_P4");
        serial_trans = $test$plusargs("SC_SERIAL_TRANS");
    end
`else
    wire fault = (compute_done && compute_error) || (move_done && move_error);
`endif
    assign mem_read_req = request && !fault;

    logic accepted_format;
    always_comb case (opcode)
        I_MATRIX: accepted_format = cfg.engine == ENGINE_GEMM && !cfg.buffered &&
            !(cmd.opcode == OP_GEMM && cmd.flags[FUSE_POOL]);
        I_GEMV: accepted_format = cfg.engine == ENGINE_GEMM && gemv_eligible(cmd);
        I_POOL: accepted_format = cfg.engine == ENGINE_POOL;
        I_ADD: accepted_format = cfg.engine == ENGINE_ADD;
        default: accepted_format = 0;
    endcase
    assign cmd_valid = offer && accepted_format && !fault;

    import "DPI-C" function void sc_frontend_tick(
        input bit rst, go, input longint unsigned base, input int unsigned count,
        input bit ready, valid, last, rd_done, rd_error, input int unsigned data,
        input bit launch_ready, format_ok, retired, moved, failed,
        input longint unsigned pool_last,
        output int unsigned status, output longint unsigned addr,
        output bit [511:0] command, output int unsigned task_bits,
        output bit [175:0] move_bits);

    initial if (L1M_BYTES != 65536 || DESC_COUNT_WIDTH > 32)
        $fatal(1, "SystemC frontend requires 64 KiB L1M and at most 32-bit instruction counts");
    always @(posedge clk) begin
        int unsigned flags, header;
        longint unsigned address;
        bit [511:0] words;
        bit [175:0] transfer;
`ifdef NPU_SC_EVENTS
        int unsigned id, aid;
        bit av, share, planned;
        bit [511:0] awords;
        sc_event_inputs(add_ready, add_cfg.engine == ENGINE_ADD, add_done, serial_add,
                        serial_p4, serial_trans);
`endif
        sc_frontend_tick(reset, start, desc_base, 32'(desc_count),
            mem_read_ready, mem_read_valid, mem_read_last, mem_read_done,
            mem_read_error, mem_read_data, cmd_ready, accepted_format,
            compute_done, move_done, fault, pool_output_last,
            flags, address, words, header, transfer);
`ifdef NPU_SC_EVENTS
        sc_event_outputs(id,aid,av,awords,share,planned);
        sc_ports::planned <= planned;
        sc_ports::shared_p4 <= share;
        main_id <= id;
        add_id <= aid;
        add_offer <= av;
        add_cmd <= descriptor_t'(awords);
`endif
        {select_gemv, offer, request, error, done, busy} <= flags[5:0];
        mem_read_beats <= flags[6] ? 16 : 8;
        sc_gemv::dot4 <= flags[7];
        opcode <= flags[15:8];
        mem_read_addr <= address;
        cmd <= descriptor_t'(words);
        active_task <= fc_task_t'(header);
        move <= move_t'(transfer);
    end

`ifdef NPU_SC_LOCKSTEP
    // Observer only. All outputs driving the platform still come from SystemC.
    logic r_busy, r_done, r_error, r_req, r_valid, r_gemv;
    logic [63:0] r_addr;
    logic [31:0] r_beats;
    descriptor_t r_cmd;
    fc_task_t r_task;
    move_t r_move;
    rtl_program_dispatch #(.DESC_COUNT_WIDTH(DESC_COUNT_WIDTH), .L1M_BYTES(L1M_BYTES)) reference (
        .busy(r_busy), .done(r_done), .error(r_error), .mem_read_req(r_req),
        .mem_read_addr(r_addr), .mem_read_beats(r_beats), .cmd(r_cmd),
        .active_task(r_task), .cmd_valid(r_valid), .select_gemv(r_gemv), .move(r_move), .*);
    longint unsigned edges;
    always @(posedge clk) begin
        if (reset || start) edges <= 0;
        else if (busy) edges <= edges+1;
        if (!reset) begin
            if ({busy,done,error,mem_read_req,cmd_valid,select_gemv,active_task,move} !==
                {r_busy,r_done,r_error,r_req,r_valid,r_gemv,r_task,r_move})
                $fatal(1, "SystemC dispatch mismatch at edge %0d", edges);
            if (mem_read_req && {mem_read_addr,mem_read_beats} !== {r_addr,r_beats})
                $fatal(1, "SystemC fetch mismatch at edge %0d", edges);
            if ((cmd_valid || active_task != 0) && cmd !== r_cmd)
                $fatal(1, "SystemC descriptor mismatch at edge %0d", edges);
            if (done) $display("SYSTEMC_LOCKSTEP PASS cycles=%0d", edges);
        end
    end
`endif
endmodule
