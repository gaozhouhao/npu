`timescale 1ns/1ps

// Byte-addressed stream model. Requests may cross 4 KiB and start in
// either half of a physical beat. Only low lanes of a tail beat are valid.
module idma_add_engine_tb;
    logic clk, reset, cmd_valid, cmd_ready, busy, done, error, cmd_relu;
    logic [63:0] cmd_a_base, cmd_b_base, cmd_c_base, cmd_param_base;
    logic [31:0] cmd_elements;
    logic rd_req_valid, rd_req_ready, rd_tvalid, rd_tready, rd_tlast, rd_error;
    logic [63:0] rd_req_addr, rd_tdata;
    logic [31:0] rd_req_bytes;
    logic wr_req_valid, wr_req_ready, wr_tvalid, wr_tready, wr_tlast;
    logic [63:0] wr_req_addr, wr_tdata;
    logic [31:0] wr_req_bytes;
    logic [7:0] wr_tkeep;
    logic wr_rsp_valid, wr_rsp_ready, wr_rsp_error;
    logic [7:0] mem [0:32767], expected [0:511];
    idma_add_engine dut (.*);
    initial begin
        clk = 0;
        forever #5 clk = ~clk;
    end

    assert property (@(posedge clk) disable iff (reset)
        rd_req_valid && !rd_req_ready |=> rd_req_valid && $stable({rd_req_addr,rd_req_bytes}));
    assert property (@(posedge clk) disable iff (reset)
        wr_req_valid && !wr_req_ready |=> wr_req_valid && $stable({wr_req_addr,wr_req_bytes}));
    assert property (@(posedge clk) disable iff (reset)
        wr_tvalid && !wr_tready |=> wr_tvalid && $stable({wr_tdata,wr_tkeep,wr_tlast}));

    // Independent reference: signed division truncates toward zero.
    function automatic logic [7:0] golden(input logic signed [7:0] a, b,
                                          input int za, zb, zc, ma, mb, shift);
        longint total, divisor, q;
        total = (longint'(a)-64'(za))*ma + (longint'(b)-64'(zb))*mb;
        divisor = 64'sd1 <<< shift;
        q = (total + (total < 0 ? -divisor/2 : divisor/2))/divisor + 64'(zc);
        if (cmd_relu && q < 64'(zc)) q = 64'(zc);
        if (q > 127) q = 127;
        if (q < -128) q = -128;
        return q[7:0];
    endfunction

    task automatic run(input int id);
        int za, zb, zc, ma, mb, shift, a, b, p, n;
        int reads, writes, responses, rd_pos, rd_left, wr_left, delay, overlap;
        int offset, size, count;
        logic [191:0] params;
        logic [63:0] addr;
        bit invalid, bad_param, pending, hold_r, early, same_cycle, fast;
        // All bases exceed 4 GiB. Vary offsets independently across commands.
        cmd_param_base = 64'h1_0000_1000 - (1+64'(id)%5)*4;
        cmd_a_base = 64'h1_0000_3000 - 64'(id%16)*4;
        cmd_b_base = 64'h1_0000_5000 - 64'((id*7+1)%16)*4;
        cmd_c_base = 64'h1_0000_7000 - 64'((id*3+3)%16)*4;
        if (id == 7) cmd_c_base = cmd_a_base;
        if (id == 8) cmd_c_base = cmd_b_base;
        cmd_relu = id[0];
        case (id)
            0: n = 4;
            1: n = 8;
            2: n = 64;
            3: n = 124;
            4: n = 128;
            5: n = 132;
            6: n = 512;
            default: n = 256 + (id%32)*4;
        endcase
        cmd_elements = n;
        if (id == 16) cmd_elements = 0;
        if (id == 17) cmd_elements = n-1;
        if (id == 18) cmd_a_base += 2;
        if (id == 19) cmd_b_base += 2;
        if (id == 20) cmd_c_base += 2;
        if (id == 21) cmd_param_base += 2;
        invalid = id inside {[16:21], [42:45]};
        bad_param = id >= 13 && id <= 15;
        za = -11; zb = 23; zc = -7; ma = 5; mb = 3; shift = 3;
        case (id%6)
            0: shift = 0;
            1: begin ma = 'h7fffffff; mb = 'h7ffffffe; shift = 31; end
            2: shift = 62;
            3: begin za = -128; zb = 127; zc = 119; shift = 1; end
            default: shift = 3;
        endcase
        if (id == 13) ma = -1;
        if (id == 14) mb = -1;
        if (id == 15) shift = 63;
        params = {shift,mb,ma,zc,zb,za};
        p = int'(cmd_param_base[14:0]);
        a = int'(cmd_a_base[14:0]);
        b = int'(cmd_b_base[14:0]);
        for (int i=0; i<24; i++) mem[p+i] = params[i*8+:8];
        for (int i=0; i<n; i++) begin
            mem[a+i] = 8'($urandom);
            mem[b+i] = 8'($urandom);
            if (i < 2 && (id == 4 || id == 5)) begin
                mem[a+i] = i == 0 ? 8'(-7) : 8'(-15);
                mem[b+i] = 23; // +/-20 divided by 8 exercises both half ties.
            end
            if (!bad_param)
                expected[i] = golden(mem[a+i], mem[b+i], za, zb, zc, ma, mb, shift);
        end

        case (id)
            42: cmd_param_base = -64'd20;
            43: cmd_a_base = -64'd4;
            44: cmd_b_base = -64'd4;
            45: cmd_c_base = -64'd4;
            default: ;
        endcase
        reads = 0; writes = 0; responses = 0; overlap = 0;
        rd_pos = 0; rd_left = 0; wr_left = 0; delay = 0;
        pending = 0; hold_r = 0;
        fast = id == 6;
        early = id%4 == 0;
        same_cycle = id%4 == 1;
        cmd_valid = 1;
        @(posedge clk);
        if (!cmd_ready) $fatal(1, "Command %0d not accepted", id);
        @(negedge clk);
        cmd_valid = 0;
        while (!done) begin
            if (invalid || !busy || cmd_ready) $fatal(1, "Bad command state %0d", id);
            rd_req_ready = rd_left == 0 && (fast || $urandom_range(1) != 0);
            if (id == 47 && reads == 3 && responses == 0) rd_req_ready = 0;
            rd_tvalid = hold_r || (rd_left > 0 && (fast || $urandom_range(2) != 0));
            rd_tlast = rd_left <= 8;
            // Poison nonfinal status to check that only the final beat counts.
            rd_error = !rd_tlast || (id >= 9 && id <= 11 && reads == id-8) ||
                       (id == 46 && reads == 4);
            if (!hold_r)
                for (int i=0; i<8; i++) rd_tdata[i*8+:8] = i < rd_left ? mem[rd_pos+i] : 8'hde;
            wr_req_ready = wr_left == 0 && !pending && (fast || $urandom_range(1) != 0);
            wr_tready = wr_left > 0 && !(early && pending) &&
                        (fast || $urandom_range(1) != 0);
            wr_rsp_valid = pending && (early || (same_cycle && wr_left <= 8 && wr_tready) ||
                                       (wr_left == 0 && delay == 0));
            wr_rsp_error = (id == 12 || id == 47) && responses == 0;

            @(posedge clk);
            if (rd_tvalid && rd_tready && wr_tvalid && wr_tready) overlap++;
            if (delay > 0) delay--;
            hold_r = rd_tvalid && !rd_tready;
            if (rd_req_valid && rd_req_ready) begin
                offset = reads == 0 ? 0 : ((reads-1)/2)*128;
                addr = reads == 0 ? cmd_param_base :
                       (reads[0] ? cmd_a_base : cmd_b_base) + 64'(offset);
                size = reads == 0 ? 24 : n-offset > 128 ? 128 : n-offset;
                if (rd_req_addr !== addr || rd_req_bytes !== size || size <= 0)
                    $fatal(1, "Bad read %0d in case %0d", reads, id);
                rd_pos = int'(addr[14:0]);
                rd_left = size;
                reads++;
            end
            if (rd_tvalid && rd_tready) begin
                count = rd_left < 8 ? rd_left : 8;
                rd_pos += count;
                rd_left -= count;
            end
            if (wr_req_valid && wr_req_ready) begin
                wr_left = n-writes > 128 ? 128 : n-writes;
                if (wr_req_addr !== cmd_c_base+64'(writes) || wr_req_bytes !== wr_left || wr_left <= 0)
                    $fatal(1, "Bad write request in case %0d", id);
                pending = 1;
            end
            if (wr_tvalid && wr_tready) begin
                count = wr_left < 8 ? wr_left : 8;
                if (wr_tlast !== (wr_left <= 8) || wr_tkeep !== (count == 4 ? 8'h0f : 8'hff))
                    $fatal(1, "Bad tail in case %0d at %0d", id, writes);
                for (int i=0; i<count; i++) begin
                    if (!bad_param && wr_tdata[i*8+:8] !== expected[writes+i])
                        $fatal(1, "ADD %0d byte %0d got %h expected %h",
                               id, writes+i, wr_tdata[i*8+:8], expected[writes+i]);
                    mem[int'(cmd_c_base[14:0])+writes+i] = wr_tdata[i*8+:8];
                end
                writes += count;
                wr_left -= count;
                if (wr_tlast) delay = id == 46 ? 96 : 3;
            end
            if (wr_rsp_valid && wr_rsp_ready) begin
                pending = 0;
                responses++;
            end
            @(negedge clk);
        end
        if (busy || rd_req_valid || wr_req_valid || wr_tvalid || rd_left != 0 || wr_left != 0 || pending ||
            error !== (invalid || bad_param || id inside {[9:12],46,47}))
            $fatal(1, "Bad completion in case %0d, error=%b", id, error);
        if (bad_param || id inside {[9:11]}) begin
            if (reads != (bad_param ? 1 : id-8) || writes != 0 || responses != 0)
                $fatal(1, "Traffic after failed read in case %0d", id);
        end else if (id inside {12,46,47}) begin
            // Only the first write and the overlapping second A can retire.
            if (reads != 4 || writes != 128 || responses != 1)
                $fatal(1, "Incorrect drain in case %0d", id);
        end else if (!invalid &&
                     (reads != 1+2*((n+127)/128) || writes != n || responses != (n+127)/128))
            $fatal(1, "Incomplete command %0d", id);
        if (fast && overlap == 0) $fatal(1, "Missing read/write overlap");
        @(negedge clk);
    endtask

    initial begin
        reset = 1; cmd_valid = 0;
        rd_req_ready = 0; rd_tvalid = 0; rd_tdata = 0; rd_tlast = 0; rd_error = 0;
        wr_req_ready = 0; wr_tready = 0; wr_rsp_valid = 0; wr_rsp_error = 0;
        repeat (4) @(negedge clk);
        reset = 0;
        for (int id=0; id<49; id++) run(id);
        $display("PASS idma_add_engine_tb (49 commands)");
        $finish;
    end
    initial #1000000 $fatal(1, "ADD timeout");
endmodule
