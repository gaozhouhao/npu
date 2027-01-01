`timescale 1ns/1ps
// Exercise only public NPU pins. Every failure is followed by a valid
// command on the very next start opportunity, without resetting the DUT.
module npu_fault_recovery_tb #(
    parameter int unsigned AXI_WRITE_WIDTH = 64
);
    localparam int WRITE_BYTES = AXI_WRITE_WIDTH / 8;
    localparam int WRITE_WORDS = AXI_WRITE_WIDTH / 32;
    localparam logic [63:0] AW_MASK = ~(64'(WRITE_BYTES) - 1);
    localparam int GEMM = 1, CONV = 2, GAP = 4, ADD = 5;
    localparam int FUSED_CONV = CONV | (32'h82 << 8); // requant and MaxPool
    localparam int A = 256, B = 384, C = 512;
    localparam int A_LONG = 8192, B_LONG = 12288, LONG_K = 264;
    localparam logic [31:0] CANARY = 32'hdead_beef;
    localparam logic [63:0] LAST_ROW = -64'd16;
    logic clk, reset = 1, start = 0, busy, done, error;
    logic signed [31:0] unused_acc [4][4];
    initial clk = 0;
    always #5 clk = ~clk;
    logic [63:0] desc_base;
    logic [15:0] desc_count;

    logic m_axi_arid, m_axi_rid, m_axi_awid, m_axi_bid;
    logic [63:0] m_axi_araddr, m_axi_awaddr, m_axi_rdata;
    logic [7:0] m_axi_arlen, m_axi_awlen;
    logic [2:0] m_axi_arsize, m_axi_awsize;
    logic [1:0] m_axi_arburst, m_axi_awburst, m_axi_rresp, m_axi_bresp;
    logic m_axi_arvalid, m_axi_arready, m_axi_rlast, m_axi_rvalid, m_axi_rready;
    logic m_axi_awvalid, m_axi_awready, m_axi_wlast, m_axi_wvalid, m_axi_wready;
    logic m_axi_bvalid, m_axi_bready;
    logic [AXI_WRITE_WIDTH-1:0] m_axi_wdata;
    logic [WRITE_BYTES-1:0] m_axi_wstrb;

    npu_top #(.AXI_WRITE_WIDTH(AXI_WRITE_WIDTH)) dut (
        .clk, .reset, .start, .desc_base, .desc_count, .busy, .done, .error, .acc_out(unused_acc),
        .m_axi_arid, .m_axi_araddr, .m_axi_arlen, .m_axi_arsize, .m_axi_arburst,
        .m_axi_arvalid, .m_axi_arready, .m_axi_rid, .m_axi_rdata, .m_axi_rresp,
        .m_axi_rlast, .m_axi_rvalid, .m_axi_rready,
        .m_axi_awid, .m_axi_awaddr, .m_axi_awlen, .m_axi_awsize, .m_axi_awburst,
        .m_axi_awvalid, .m_axi_awready, .m_axi_wlast, .m_axi_wvalid, .m_axi_wready,
        .m_axi_wdata, .m_axi_wstrb, .m_axi_bid, .m_axi_bresp, .m_axi_bvalid, .m_axi_bready
    );

    // The stock slave accepts AW first. In WAIT_W it holds off AW until
    // seeing WVALID. In W_FIRST a one-beat queue accepts W before AW.
    typedef enum logic [1:0] {NORMAL, WAIT_W, W_FIRST} mode_t;
    mode_t mode;
    logic mem_awready, mem_wready, allow_aw, seen_w, full;
    logic [AXI_WRITE_WIDTH-1:0] data_q;
    logic [WRITE_BYTES-1:0] strb_q;
    logic last_q;
    logic [1:0] mem_rresp, mem_bresp;
    typedef enum logic [3:0] {
        OK, INVALID, DESC_FIRST, DESC_LAST, READ_A, READ_B, PREFETCH_A, PREFETCH_B, NEXT_B_SLICE, READ_PARAM, WRITE_C
    } fault_t;
    fault_t fault;
    string current_case;
    int fault_request, fault_write, injections;

    assign allow_aw = mode == NORMAL || (mode == WAIT_W ? seen_w : full);
    assign m_axi_awready = mem_awready && allow_aw;
    assign m_axi_wready = mode == W_FIRST ? !full : mem_wready;
    // Each current 32-bit descriptor word generates one external read.
    assign m_axi_rresp = ((fault == READ_A && ram.rd_addr == 64'(A)) ||
        (fault == READ_B && ram.rd_addr == 64'(B)) ||
        (fault == PREFETCH_A && ram.rd_addr == 64'(A+32)) ||
        (fault == PREFETCH_B && ram.rd_addr == 64'(B+32)) ||
        (fault == NEXT_B_SLICE && ram.rd_addr == 64'(B_LONG+256)) ||
        (fault == READ_PARAM && ram.rd_addr == 64'd4104) ||
        ((fault == DESC_FIRST || fault == DESC_LAST) && ram.read_requests == fault_request))
        ? 2'b10 : mem_rresp;
    assign m_axi_bresp = (fault == WRITE_C && ram.write_requests == fault_write)
        ? 2'b10 : mem_bresp;

    // Alias the last legal 16 bytes to C, preserving the physical lane.
    // The final four-byte pixel occupies the upper half of a 64-bit beat.
    axi_memory_model #(.WRITE_DATA_WIDTH(AXI_WRITE_WIDTH)) ram (
        .m_axi_awaddr(m_axi_awaddr >= LAST_ROW ? 64'(C) + 64'(m_axi_awaddr[3:0]) : m_axi_awaddr),
        .m_axi_rresp(mem_rresp), .m_axi_bresp(mem_bresp),
        .m_axi_awready(mem_awready), .m_axi_awvalid(m_axi_awvalid && allow_aw),
        .m_axi_wready(mem_wready), .m_axi_wvalid(mode == W_FIRST ? full : m_axi_wvalid),
        .m_axi_wdata(mode == W_FIRST ? data_q : m_axi_wdata),
        .m_axi_wstrb(mode == W_FIRST ? strb_q : m_axi_wstrb),
        .m_axi_wlast(mode == W_FIRST ? last_q : m_axi_wlast), .*
    );

    // In the 8x8x8 GEMM each A row fits one AXI read beat. Reusing A
    // across the two N tiles must not fetch the same row twice.
    wire tiled_gemm = ram.mem[0] == GEMM && ram.mem[1] == 8 && ram.mem[2] == 8;
    wire tiled_b = ram.mem[0] == (GEMM | 32'h4000) && ram.mem[3] == LONG_K;
    logic [7:0] a_rows_seen;
    always @(posedge clk) begin
        if (reset || (start && !busy)) a_rows_seen <= '0;
        else if (tiled_gemm && m_axi_rvalid && m_axi_rready &&
                 ram.rd_addr >= 64'(A) && ram.rd_addr < 64'(A+64)) begin
            if (a_rows_seen[ram.rd_addr[5:3]])
                $fatal(1, "%s fetched A twice at %h", current_case, ram.rd_addr);
            a_rows_seen[ram.rd_addr[5:3]] <= 1'b1;
        end
    end

    assert property (@(posedge clk) disable iff (reset)
        m_axi_awvalid && !m_axi_awready |=> m_axi_awvalid &&
        $stable({m_axi_awaddr, m_axi_awlen, m_axi_awsize, m_axi_awburst, m_axi_awid}));
    assert property (@(posedge clk) disable iff (reset)
        m_axi_wvalid && !m_axi_wready |=> m_axi_wvalid &&
        $stable({m_axi_wdata, m_axi_wstrb, m_axi_wlast}));

    always @(posedge clk) begin
        if (reset) begin
            full <= 0;
            seen_w <= 0;
            injections <= 0;
        end else begin
            seen_w <= m_axi_wvalid;
            if (mode == W_FIRST && m_axi_wvalid && m_axi_wready) begin
                full <= 1;
                data_q <= m_axi_wdata;
                strb_q <= m_axi_wstrb;
                last_q <= m_axi_wlast;
            end else if (mem_wready)
                full <= 0;
            if ((m_axi_rvalid && m_axi_rready && m_axi_rresp == 2'b10) ||
                (m_axi_bvalid && m_axi_bready && m_axi_bresp == 2'b10))
                injections <= injections + 1;
            if (m_axi_arvalid && m_axi_arready &&
                int'(m_axi_araddr[11:0]) + (int'(m_axi_arlen)+1)*8 > 4096)
                $fatal(1, "AXI read crossed 4 KiB at %h len=%0d", m_axi_araddr, m_axi_arlen);
            if (m_axi_awvalid && m_axi_awready && mode == W_FIRST && !full)
                $fatal(1, "W_FIRST did not accept data before the address");
            if (m_axi_awvalid && m_axi_awready &&
                int'(m_axi_awaddr[11:0]) + (int'(m_axi_awlen)+1)*WRITE_BYTES > 4096)
                $fatal(1, "AXI write crossed 4 KiB at %h len=%0d", m_axi_awaddr, m_axi_awlen);
            if ((tiled_gemm || tiled_b) && m_axi_awvalid) begin
                if (m_axi_awaddr < 64'(C) ||
                    65'(m_axi_awaddr) + (65'(m_axi_awlen)+1)*WRITE_BYTES > 65'(C+256))
                    $fatal(1, "%s wrote outside the C matrix at %h", current_case, m_axi_awaddr);
            end else if ((fault == OK || fault == PREFETCH_B) && m_axi_awvalid &&
                m_axi_awaddr !== ({ram.mem[9], ram.mem[8]} & AW_MASK))
                $fatal(1, "Unexpected output address %h", m_axi_awaddr);
            if (fault == INVALID && desc_base != 0 && m_axi_arvalid)
                $fatal(1, "Attempted to fetch from an invalid descriptor range");
`ifdef NPU_FLEXCROSS
            // An executing command may prefetch descriptor 1 before it
            // learns about a fault. Only the descriptor client may read it.
            if (fault != OK && dut.task_issue && dut.task_offer.task_id != 0)
                $fatal(1, "%s issued the trailing task after a fault", current_case);
            if (fault != OK && m_axi_arvalid && m_axi_arready && m_axi_araddr >= 64 && m_axi_araddr < 128 &&
                !(dut.desc_busy && dut.compat_arready && dut.compat_owner_q == npu_command_pkg::ENGINE_NONE))
                $fatal(1, "%s unexpected non-descriptor read", current_case);
            if (fault == READ_PARAM && m_axi_arvalid && m_axi_araddr >= 128 && m_axi_araddr < 4096)
                $fatal(1, "%s read operands after a parameter fault", current_case);
`else
            if (fault == READ_PARAM && m_axi_arvalid && m_axi_araddr >= 64 && m_axi_araddr < 4096)
                $fatal(1, "%s read operands after a parameter fault", current_case);
            if (fault != OK && m_axi_arvalid && m_axi_araddr >= 64 && m_axi_araddr < 128)
                $fatal(1, "Read next descriptor after a fault");
`endif
            if ((fault == INVALID || fault == DESC_FIRST || fault == DESC_LAST) &&
                (m_axi_awvalid || m_axi_wvalid || (m_axi_arvalid && m_axi_araddr >= 64)))
                $fatal(1, "%s issued a data operation", current_case);
        end
    end

    // The default GEMM/Conv writes four distinct words in a single burst,
    // so dropping or duplicating the early beat is visible.
    task automatic prepare(input int op, input int param_addr = 4096);
        desc_base = 0;
        for (int i=0; i<32; i++) ram.mem[i] = 0;
        ram.mem[0] = op;
        ram.mem[1] = 1;
        ram.mem[2] = 4;
        ram.mem[3] = 8;
        ram.mem[4] = A;
        ram.mem[6] = B;
        ram.mem[8] = C;
        case (op)
            GEMM: begin
                ram.mem[10] = 8;
                ram.mem[11] = 8;
                ram.mem[12] = 16;
            end
            CONV: begin
                ram.mem[10] = 32'h0001_0001; // one pixel
                ram.mem[11] = 32'h0101_0008; // 1x1 filter, eight channels
                ram.mem[12] = 32'h0000_0101;
            end
            ADD: begin
                ram.mem[1] = 4;
                ram.mem[2] = 0;
                ram.mem[3] = 0;
                ram.mem[13] = param_addr;
                ram.mem[param_addr/4+0] = -3;
                ram.mem[param_addr/4+1] = 1;
                ram.mem[param_addr/4+2] = 4;
                ram.mem[param_addr/4+3] = 7;
                ram.mem[param_addr/4+4] = 5;
                ram.mem[param_addr/4+5] = 1;
            end
            default: begin
                ram.mem[2] = 1;
                ram.mem[3] = 4;
                ram.mem[6] = 0;
            end
        endcase
        // A valid trailing descriptor must never run after an error.
        ram.mem[16] = GAP;
        ram.mem[17] = 1;
        ram.mem[18] = 1;
        ram.mem[19] = 4;
        ram.mem[20] = A;
        ram.mem[24] = C;
        for (int j=0; j<4; j++) ram.mem[C/4+j] = CANARY;
    endtask

    // A5, one data bank, and a full-image plan unless the case selects
    // another plan. Each output channel uses eight bytes of weights.
    task automatic prepare_cbuf(input logic [7:0] plan = 8'h11);
        prepare(CONV);
        ram.mem[0] = {8'ha5, plan, 8'd0, 8'(CONV)};
    endtask

    int checks = 0;
    task automatic execute(input string label, input fault_t scenario = OK);
        int prior_reads, prior_writes, prior_faults, first_word, words, beats, cycles;
        logic [31:0] expected;
        if (busy !== 0) $fatal(1, "%s started while busy", label);
        current_case = label;
        fault = scenario;
        desc_count = fault == OK ? 1 : 2;
        fault_request = ram.read_requests + (fault == DESC_LAST ? 16 : 1);
        fault_write = ram.write_requests + 1;
        prior_faults = injections;
        prior_reads = ram.read_requests;
        prior_writes = ram.write_beats;
        start = 1;
        @(negedge clk);
        start = 0;
        for (cycles=0; cycles<(tiled_b ? 8000 : 2000) && !done; cycles++) begin
            if (busy !== 1) $fatal(1, "%s lost start or dropped busy", label);
            // No result is available before the last K slice. Once the
            // fault arrives, the active GEMM may drain writes (no rollback).
            if (fault == NEXT_B_SLICE && injections == prior_faults &&
                (m_axi_awvalid || m_axi_wvalid || ram.write_beats != prior_writes))
                $fatal(1, "%s wrote before the second K slice", label);
            // An additional start during execution must have no effect.
            start = (cycles == 5);
            @(negedge clk);
        end
        if (done !== 1 || busy !== 0 || error !== (fault != OK) ||
            full || ram.rd_active || ram.wr_active || m_axi_rvalid || m_axi_bvalid)
            $fatal(1, "%s cycles=%0d done=%b busy=%b error=%b AWVALID=%b WVALID=%b",
                   label, cycles, done, busy, error, m_axi_awvalid, m_axi_wvalid);
`ifdef NPU_FLEXCROSS
        // Error completions must drain queued data and release packet locks
        // before the next descriptor can run without resetting the switch.
        if (dut.fc_busy !== 0)
            $fatal(1, "%s completed with a live FlexCross packet", label);
`endif
        if (injections != prior_faults + (fault == OK || fault == INVALID ? 0 : 1))
            $fatal(1, "%s did not inject the expected response", label);
        // A wrapped request at address zero can look like a descriptor read.
        if (fault == INVALID && ram.read_requests != prior_reads + (desc_base == 0 ? 16 : 0))
            $fatal(1, "%s issued unexpected reads", label);
        checks++;
        // GEMM data already in flight on a DMA error may still retire.
        // ADD must stop before issuing any write on a read fault.
        if ((fault == READ_A && ram.mem[0] == GEMM) ||
            fault inside {PREFETCH_A, NEXT_B_SLICE, WRITE_C}) begin
            $display("PASS %s cycles=%0d", label, cycles);
            return;
        end
        if (tiled_gemm || tiled_b) begin
            if ((tiled_gemm && a_rows_seen !== 8'hff) || ram.write_beats != prior_writes + 64/WRITE_WORDS)
                $fatal(1, "%s incomplete GEMM traffic", label);
            for (int i=0; i<64; i++) begin
                expected = ram.mem[3] * (i/8+1) * (i%8+2);
                if (ram.mem[C/4+i] !== expected)
                    $fatal(1, "%s C[%0d]=%h expected %h", label, i, ram.mem[C/4+i], expected);
            end
            $display("PASS %s cycles=%0d", label, cycles);
            return;
        end
        first_word = int'(ram.mem[8][3:2]);
        // A failed speculative B fill must drain the current four-channel
        // tile, without issuing the tile that would use the bad weights.
        words = (fault != OK && fault != PREFETCH_B) ? 0 :
            (ram.mem[0] inside {GAP, ADD, FUSED_CONV} ? 1 : 4);
        beats = (words + WRITE_WORDS - 1) / WRITE_WORDS;
        if (ram.write_beats != prior_writes + beats)
            $fatal(1, "%s unexpected write count", label);
        for (int i=0; i<4; i++) begin
            expected = CANARY;
            if (i >= first_word && i < first_word + words) begin
                case (ram.mem[0])
                    GAP: expected = 32'h0101_0101;
                    ADD: expected = 32'h1515_1515; // round((4*7 + 1*5)/2) + 4
                    FUSED_CONV: expected = 32'h2820_1810; // packed INT8 16,24,32,40
                    default: expected = 8*(i+2);
                endcase
            end
            if (ram.mem[C/4+i] !== expected)
                $fatal(1, "%s C[%0d]=%h expected %h", label, i, ram.mem[C/4+i], expected);
        end
        $display("PASS %s mode=%0d cycles=%0d", label, mode, cycles);
    endtask

    task automatic check_next_a;
        // Two M groups, each with two N tiles and one K tile. Inject on
        // the first beat of row 4, independent of when the next bank fills.
        prepare(GEMM);
        ram.mem[1] = 8;
        ram.mem[2] = 8;
        ram.mem[12] = 32;
        for (int i=0; i<16; i++) begin
            ram.mem[A/4+i] = 32'hffff_ffff;
            ram.mem[B/4+i] = (i/2+2) * 32'h0101_0101;
        end
        execute("SLVERR next resident A tile", PREFETCH_A);

        // Restart on done with new A values to expose stale bank contents.
        for (int i=0; i<16; i++) ram.mem[A/4+i] = (i/2+1) * 32'h0101_0101;
        for (int i=0; i<64; i++) ram.mem[C/4+i] = CANARY;
        execute("resident A restart after SLVERR");
    endtask

    task automatic check_next_b_slice;
        // Fail the first beat of B(K=1,N=0) while K=0 is still in flight.
        prepare(GEMM);
        ram.mem[0] |= 32'h4000;
        ram.mem[1] = 8; ram.mem[2] = 8; ram.mem[3] = LONG_K;
        ram.mem[4] = A_LONG; ram.mem[6] = B_LONG;
        ram.mem[10] = LONG_K; ram.mem[11] = LONG_K; ram.mem[12] = 32;
        for (int i=0; i<8*(LONG_K/4); i++) begin
            ram.mem[A_LONG/4+i] = (i/(LONG_K/4)+1) * 32'h0101_0101;
            ram.mem[B_LONG/4+i] = 32'hffff_ffff;
        end
        execute("SLVERR second B slice", NEXT_B_SLICE);
        // Change every weight so a stale bank or PSUM cannot pass the restart.
        for (int i=0; i<8*(LONG_K/4); i++)
            ram.mem[B_LONG/4+i] = (i/(LONG_K/4)+2) * 32'h0101_0101;
        execute("resident B restart after SLVERR");
    endtask

    task automatic reject_and_restart(input string label, input fault_t scenario = INVALID);
        execute(label, scenario);
        if (ram.mem[0] == ADD) prepare(ADD);
        else if (ram.mem[0][7:0] == 8'(GEMM)) prepare(GEMM);
        else if (ram.mem[0][31:24] != 0) prepare_cbuf();
        else prepare(GAP);
        execute("restart on error completion");
    endtask

    task automatic check_cbuf;
        prepare_cbuf(); reject_and_restart("SLVERR CBUF A fill", READ_A);
        prepare_cbuf(); reject_and_restart("SLVERR CBUF B fill", READ_B);
        prepare_cbuf(); reject_and_restart("SLVERR CBUF writeback", WRITE_C);
        prepare_cbuf(8'h1a); // mode 2, weights outermost, two groups of four
        ram.mem[2] = 8;
        ram.mem[15] = 4 << 16;
        reject_and_restart("SLVERR CBUF next B group", PREFETCH_B);

        prepare_cbuf(); ram.mem[0][31:24] = 8'ha4;
        reject_and_restart("invalid CBUF signature");
        prepare_cbuf(8'h12); reject_and_restart("zero CBUF channel tile");
        prepare_cbuf(8'h12); ram.mem[15] = 2 << 16;
        reject_and_restart("unaligned CBUF channel tile");
        prepare_cbuf(); ram.mem[11][15:0] = 0; ram.mem[3] = 0;
        reject_and_restart("CBUF zero input channels and K");
        prepare_cbuf(); ram.mem[0] |= 32'h6000; // reuse A and hold B stationary
        reject_and_restart("conflicting CBUF dataflow flags");
        prepare_cbuf(); ram.mem[0] |= 32'h0200; ram.mem[13] = 4098;
        reject_and_restart("unaligned CBUF requant header");

        // The first tile fits. Reject the full span before any fill.
        prepare_cbuf(8'h12);
        ram.mem[0] |= 32'h0100; // bias starts at byte 16, four bytes per channel
        ram.mem[2] = 8;
        ram.mem[15] = 4 << 16;
        {ram.mem[14], ram.mem[13]} = -64'd32;
        reject_and_restart("CBUF second bias group address wrap");
        for (int base_word=4; base_word<=8; base_word+=2) begin
            prepare_cbuf(8'h14); // mode 4, split both height and channels
            ram.mem[1] = 2;
            ram.mem[2] = 8;
            ram.mem[10] = 32'h0001_0002;
            ram.mem[15] = 32'h0004_0001;
            {ram.mem[base_word+1], ram.mem[base_word]} = base_word == 4 ? -64'd8 : -64'd32;
            reject_and_restart($sformatf("CBUF full span wrap at word %0d", base_word));
        end
    endtask

    task automatic reject_wrap(input int op, base_word, bytes_left, input string field,
                               input logic [23:0] flags = 0);
        prepare(op);
        ram.mem[0] |= {flags, 8'd0};
        ram.mem[1] = 2;
        // Two pixels for Conv, two 8-byte rows with 16-byte stride for GEMM.
        ram.mem[10] = op == CONV ? 32'h0002_0001 : 16;
        {ram.mem[base_word+1], ram.mem[base_word]} = -64'(bytes_left);
        reject_and_restart($sformatf("%s %s address wrap", op == CONV ? "Conv" : "GEMM", field));
    endtask

    task automatic delayed_writes(input mode_t write_mode);
        mode = write_mode;
        prepare(GAP); execute("GAP delayed AW");
        prepare(GEMM); execute("GEMM delayed AW");
        prepare(ADD, 4088); execute("ADD delayed AW");
    endtask

    initial begin
        mode = NORMAL;
        repeat (4) @(negedge clk);
        reset = 0;
        for (int i=0; i<8; i++) ram.mem[A/4+i] = 32'h0101_0101;
        for (int j=0; j<8; j++) ram.mem[B/4+j] = (j/2+2)*32'h0101_0101;
        prepare(GAP); execute("normal GAP");
        // execute returns on the negedge of the done pulse. Do not insert idle cycles.
        prepare(GEMM); execute("restart on success");
        prepare(GAP); desc_base = 2; reject_and_restart("unaligned descriptor");
        prepare(GAP); desc_base = 64'hffff_ffff_ffff_ffc0; reject_and_restart("descriptor range wrap");
        prepare(GAP); reject_and_restart("SLVERR first word", DESC_FIRST);
        prepare(GAP); reject_and_restart("SLVERR last word", DESC_LAST);
        prepare(255); reject_and_restart("unknown opcode");
        prepare(GEMM); ram.mem[4] = A+4; reject_and_restart("unaligned A");
        prepare(GEMM); ram.mem[6] = B+4; reject_and_restart("unaligned B");
        prepare(GEMM); ram.mem[10] = 4; reject_and_restart("unaligned A stride");
        prepare(GEMM); ram.mem[11] = 4; reject_and_restart("unaligned B stride");
        prepare(CONV); ram.mem[6] = B+4; reject_and_restart("unaligned Conv B");
        prepare(CONV); execute("valid Conv");
        check_cbuf();
        prepare(GEMM);
        {ram.mem[9], ram.mem[8]} = LAST_ROW;
        execute("GEMM C ends at last legal byte");
        // A 2x2 input produces just one pooled pixel. Only the four final
        // output bytes must fit, even though the intermediate needs sixteen.
        prepare(CONV);
        ram.mem[0] = FUSED_CONV;
        ram.mem[1] = 4;
        {ram.mem[9], ram.mem[8]} = -64'd4;
        ram.mem[10] = 32'h0002_0002;
        ram.mem[13] = 4096;
        ram.mem[1024] = 1;
        ram.mem[1025] = 0;
        execute("fused Conv C ends at last legal byte");
        ram.mem[C/4+3] = CANARY;
        ram.mem[1] = 8;
        ram.mem[10] = 32'h0004_0002;
        reject_and_restart("fused Conv C address wrap");
        for (int op=GEMM; op<=CONV; op++) begin
            reject_wrap(op, 4, op == CONV ? 8 : 16, "A");
            reject_wrap(op, 6, 24, "B");
            reject_wrap(op, 8, 16, "C");
            reject_wrap(op, 13, 16, "bias", 24'h01);
            reject_wrap(op, 13, 4, "requant header", 24'h02);
            reject_wrap(op, 13, 32, "per-channel params", 24'h0a);
        end
        prepare(GEMM);
        ram.mem[1] = 2;
        ram.mem[10] = 16; // two separate A reads
        reject_and_restart("SLVERR first A row", READ_A);
        prepare(GEMM); reject_and_restart("SLVERR on B response", WRITE_C);
        // Per-channel GEMM must finish reading its header before loading operands.
        prepare(GEMM);
        ram.mem[0] = GEMM | (32'h0a << 8);
        ram.mem[12] = 4;
        ram.mem[13] = 4096;
        ram.mem[1026] = 0;
        ram.mem[1027] = 0;
        reject_and_restart("SLVERR GEMM parameter header", READ_PARAM);
        prepare(GAP); reject_and_restart("SLVERR GAP input", READ_A);
        prepare(GAP); reject_and_restart("SLVERR GAP writeback", WRITE_C);
        prepare(ADD); reject_and_restart("SLVERR ADD parameters", READ_PARAM);
        prepare(ADD); reject_and_restart("SLVERR ADD writeback", WRITE_C);
        prepare(ADD); reject_and_restart("SLVERR ADD operand", READ_A);
        for (int addr=4072; addr<=4096; addr+=4) begin
            prepare(ADD, addr);
            execute($sformatf("ADD params at 0x%h", addr));
        end
        delayed_writes(WAIT_W);
        delayed_writes(W_FIRST);
        mode = NORMAL;
        check_next_a();
        check_next_b_slice();
        @(negedge clk);
        if (busy || done || error) $fatal(1, "Did not return to idle");
        $display("TEST_PASS npu_fault_recovery_tb checks=%0d", checks);
        $finish;
    end
endmodule
