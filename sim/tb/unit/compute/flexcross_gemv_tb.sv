`timescale 1ns/1ps

// Logical tensor-DMA interface. Each region starts above 4 GiB and close
// to a page boundary. Track logical bytes, independent of burst splitting.
module flexcross_gemv_tb;
    import npu_command_pkg::*;
    localparam logic [63:0] BASE = 64'h1_0000_0000;
    localparam int P = 'h0ff8, A = 'h5ff8, B = 'h7ff8, C = 'h21fff8;
    typedef enum int {OK, BAD_ZP, BAD_MULT, BAD_SHIFT, FAIL_PARAM,
                      FAIL_A, FAIL_B, FAIL_WRITE, EARLY_WRITE_ERR} fault_t;

    logic clk, reset, cmd_valid, cmd_ready, busy, done, error;
    descriptor_t cmd;
    npu_idma_pkg::rd_cmd_t rd;
    npu_idma_pkg::rd_ret_t rd_ack;
    npu_idma_pkg::wr_cmd_t wr;
    npu_idma_pkg::wr_ret_t wr_ack;
    logic signed [7:0] mem [0:B+2048*1024-1], expected [0:1023];

    flexcross_gemv dut (.*);
    task automatic check_dispatch(input descriptor_t fc);
        descriptor_t d;
        if (!gemv_eligible(fc)) $fatal(1, "eligible FC rejected");
        d = fc; d.m = 2;
        if (gemv_eligible(d)) $fatal(1, "batched FC selected");
        d = fc; d.n = 1025; d.c_stride = 1032;
        if (gemv_eligible(d)) $fatal(1, "oversized N selected");
        d = fc; d.k = 2056; d.b_stride = d.k;
        if (gemv_eligible(d)) $fatal(1, "oversized K selected");
        d = fc; d.k = 7; d.b_stride = d.k;
        if (gemv_eligible(d)) $fatal(1, "partial K beat selected");
        d = fc; d.b_stride = d.k + 8;
        if (gemv_eligible(d)) $fatal(1, "padded weights selected");
        d = fc; d.flags[FUSE_POOL] = 1;
        if (gemv_eligible(d)) $fatal(1, "fused pool selected");
        d = fc; d.c_base = d.b_base + 8;
        if (gemv_eligible(d)) $fatal(1, "overlapping write selected");
        d = fc; d.c_base = 64'hffff_ffff_ffff_fff8;
        if (gemv_eligible(d)) $fatal(1, "address overflow selected");
    endtask

    initial begin
        clk = 0;
        forever #5 clk = ~clk;
    end
    assert property (@(posedge clk) disable iff (reset)
        rd.req_valid && !rd_ack.req_ready |=> rd.req_valid && $stable({rd.req_addr,rd.req_bytes}));
    assert property (@(posedge clk) disable iff (reset)
        wr.req_valid && !wr_ack.req_ready |=> wr.req_valid && $stable({wr.req_addr,wr.req_bytes}));
    assert property (@(posedge clk) disable iff (reset)
        wr.tvalid && !wr_ack.tready |=> wr.tvalid && $stable({wr.tdata,wr.tkeep,wr.tlast}));

    task automatic put_word(input int addr, value);
        for (int j=0; j<4; j++) mem[addr+j] = value[j*8+:8];
    endtask

    // Folded biases already include the input zero-point correction.
    // Use signed division to check the RTL's ties-away-from-zero shift.
    task automatic prepare(input int k, n, input bit relu, input fault_t fault);
        int dot, bias, mult, shift, zp;
        longint product, divisor, q;
        zp = relu ? 13 : -9;
        put_word(P, 0);
        put_word(P+4, 0);
        put_word(P+8, fault == BAD_ZP ? 128 : -7);
        put_word(P+12, zp);
        for (int i=0; i<k; i++) mem[A+i] = 8'($urandom);
        for (int j=0; j<n; j++) begin
            dot = 0;
            for (int i=0; i<k; i++) begin
                mem[B+j*k+i] = 8'($urandom);
                dot += int'(mem[A+i]) * int'(mem[B+j*k+i]);
            end
            bias = 173*j-801;
            mult = 1+j%5;
            shift = (k > 128 ? 13 : 10) + j%4;
            case (j)
                0, 1: begin bias = (j == 0 ? 1 : -1) - dot; mult = 1; shift = 1; end
                2, 3: begin bias = (j == 2 ? 999 : -999) - dot; shift = 0; end
                4: begin mult = 'h7fffffff; shift = 62; end
                5: mult = 0;
                default: ;
            endcase
            put_word(P+16+j*12, bias);
            put_word(P+20+j*12, fault == BAD_MULT && j == 0 ? -1 : mult);
            put_word(P+24+j*12, fault == BAD_SHIFT && j == 1 ? 63 : shift);
            product = (longint'(dot) + longint'(bias))*mult;
            divisor = 64'sd1 <<< shift;
            q = (product + (product < 0 ? -divisor/2 : divisor/2))/divisor + longint'(zp);
            if (relu && q < longint'(zp)) q = longint'(zp);
            if (q > 127) q = 127;
            if (q < -128) q = -128;
            expected[j] = q[7:0];
        end
    endtask

    task automatic run(input int k, n, input logic [23:0] flags, input fault_t fault);
        int rd_pos, rd_left, wr_left, written, size, delay, cycles;
        int a_bytes, b_bytes, p_bytes;
        bit hold_r, pending, fail_read, injected, early;
        prepare(k,n,flags[RELU],fault);
        cmd = '0;
        cmd.opcode = OP_GEMM;
        cmd.flags = flags;
        cmd.m = 1;
        cmd.n = n;
        cmd.k = k;
        cmd.b_stride = k;
        cmd.c_stride = (n+3) & ~3;
        cmd.a_base = BASE+64'(A);
        cmd.b_base = BASE+64'(B);
        cmd.c_base = BASE+64'(C);
        cmd.param_base = BASE+64'(P);
        cmd_valid = 1;
        @(posedge clk);
        if (!cmd_ready) $fatal(1, "GEMV command not accepted");
        @(negedge clk);
        cmd_valid = 0;
        rd_pos = 0; rd_left = 0; wr_left = 0; written = 0; delay = 0; cycles = 0;
        a_bytes = 0; b_bytes = 0; p_bytes = 0;
        hold_r = 0; pending = 0; fail_read = 0; injected = 0;
        early = fault == EARLY_WRITE_ERR || (fault == OK && n == 13);
        while (!done) begin
            cycles++;
            if (cycles > 1000000 || !busy || cmd_ready)
                $fatal(1, "GEMV timeout or invalid state k=%0d n=%0d fault=%0d", k,n,fault);
            rd_ack.req_ready = rd_left == 0 && cycles%4 != 1;
            rd_ack.tvalid = hold_r || (rd_left != 0 && cycles%7 != 3);
            rd_ack.tlast = rd_left <= 8;
            rd_ack.error = fail_read && rd_ack.tlast;
            for (int i=0; i<8; i++)
                rd_ack.tdata[i*8+:8] = i < rd_left ? mem[rd_pos+i] : 8'hde;
            wr_ack.req_ready = !pending && wr_left == 0 && cycles%5 != 2;
            wr_ack.tready = wr_left != 0 && !(early && pending) && cycles%3 != 0;
            wr_ack.rsp_valid = pending && (early || (wr_left == 0 && delay == 0));
            wr_ack.rsp_error = fault == FAIL_WRITE || fault == EARLY_WRITE_ERR;
            @(posedge clk);
            hold_r = rd_ack.tvalid && !rd.tready;
            if (rd.req_valid && rd_ack.req_ready) begin
                rd_pos = int'(rd.req_addr-BASE);
                rd_left = rd.req_bytes;
                if (rd.req_addr[63:32] != 1 || rd_pos[1:0] != 0 ||
                    rd_left <= 0 || rd_left[1:0] != 0 || rd_left > n*k+16+n*12)
                    $fatal(1, "Malformed GEMV read addr=%h bytes=%0d",rd.req_addr,rd_left);
                if (rd_pos >= A && rd_pos+rd_left <= A+k) begin
                    a_bytes += rd_left;
                    fail_read = fault == FAIL_A;
                end else if (rd_pos >= B && rd_pos+rd_left <= B+n*k) begin
                    b_bytes += rd_left;
                    fail_read = fault == FAIL_B;
                end else if (rd_pos >= P && rd_pos+rd_left <= P+16+n*12) begin
                    p_bytes += rd_left;
                    fail_read = fault == FAIL_PARAM;
                end else $fatal(1, "GEMV out-of-range read addr=%h bytes=%0d",rd.req_addr,rd_left);
            end
            if (rd_ack.tvalid && rd.tready) begin
                if (rd_ack.error) injected = 1;
                size = rd_left < 8 ? rd_left : 8;
                rd_pos += size;
                rd_left -= size;
            end
            if (wr.req_valid && wr_ack.req_ready) begin
                wr_left = wr.req_bytes;
                if (wr.req_addr != cmd.c_base+64'(written) || wr_left < 1 || wr_left > n-written)
                    $fatal(1, "GEMV incorrect output address or size");
                pending = 1;
            end
            if (delay != 0) delay--;
            if (wr.tvalid && wr_ack.tready) begin
                size = wr_left < 8 ? wr_left : 8;
                if (wr.tlast !== (wr_left <= 8) || wr.tkeep !== (8'hff >> (8-size)))
                    $fatal(1, "Bad GEMV tail at output byte %0d",written);
                for (int i=0; i<size; i++)
                    if (wr.tdata[i*8+:8] !== expected[written+i])
                        $fatal(1, "GEMV channel %0d got %h expected %h",
                               written+i,wr.tdata[i*8+:8],expected[written+i]);
                written += size;
                wr_left -= size;
                if (wr.tlast) delay = 7;
            end
            if (wr_ack.rsp_valid && wr.rsp_ready) begin
                pending = 0;
                if (wr_ack.rsp_error) injected = 1;
            end
            @(negedge clk);
        end
        if (busy || rd.req_valid || rd_left != 0 || wr.req_valid || wr.tvalid || wr_left != 0 || pending ||
            error !== (fault != OK) || (fault >= FAIL_PARAM && !injected))
            $fatal(1, "Incorrect GEMV completion or drain, fault=%0d error=%b",fault,error);
        if (fault == OK && (written != n || a_bytes != k || b_bytes != n*k || p_bytes != 16+n*12))
            $fatal(1, "GEMV traffic A=%0d B=%0d params=%0d C=%0d",a_bytes,b_bytes,p_bytes,written);
        if (fault != OK && fault < FAIL_WRITE && written != 0)
            $fatal(1, "GEMV wrote after initial input fault");
        rd_ack = '0; wr_ack = '0;
        @(negedge clk);
    endtask

    initial begin
        reset = 1; cmd = '0; cmd_valid = 0; rd_ack = '0; wr_ack = '0;
        repeat (4) @(negedge clk);
        reset = 0;
        run(8, 1, 11, OK);
        run(24, 7, 15, OK);
        run(256, 13, 43, OK);
        run(264, 33, 47, OK);
        for (int f=1; f<=int'(EARLY_WRITE_ERR); f++) begin
            run(64, 17, 43, fault_t'(f));
            run(16, 9, 11, OK); // recovery without resetting the engine
        end
        run(8, 1024, 11, OK);
        run(2048, 1001, 43, OK);
        check_dispatch(cmd);
        $display("TEST_PASS flexcross_gemv_tb");
        $finish;
    end
endmodule
