    // A config ID names a tile in program order. The two completion ports
    // may retire out of order, or both on the same edge.
    typedef struct packed {
        logic [63:0] addr;
        int unsigned nbytes, opcode;
    } tile_check_t;
    tile_check_t tile_checks[];
    string tile_files[];
    bit tile_seen[];
    // Match the shadow RAM in the generated event testbench, including
    // high P4 banks on the 1 MiB platform.
    localparam int MONITOR_L1M_BYTES = $size(l1m);
    localparam int MONITOR_L1M_BITS = $clog2(MONITOR_L1M_BYTES);

    // Sample the actual engine ports, independently of the SC issue log.
    longint unsigned busy_matrix, busy_add, busy_both;
    // Count physical transfers at P5 and actual MAC enables. A task
    // waiting in a queue or stalled on its output contributes neither.
    wire p5_take = u_dut.rx_valid[5] && u_dut.rx_ready[5];
    wire p5_send = u_dut.tx_valid[5] && u_dut.tx_ready[5];
    wire p5_fire = p5_take || p5_send;
    localparam int SIDE = `SC_PE_SIZE;
    wire [SIDE*SIDE-1:0] mac_fire;
    for (genvar r=0; r<SIDE; r++) begin : watch_rows
        for (genvar c=0; c<SIDE; c++) begin : watch_cols
            assign mac_fire[SIDE*r+c] =
                !u_dut.u_npu_gemm_engine.u_gemm_tile_compute.u_gemm_array.clear &&
                u_dut.u_npu_gemm_engine.u_gemm_tile_compute.u_gemm_array.array_a_valid[r][c] &&
                u_dut.u_npu_gemm_engine.u_gemm_tile_compute.u_gemm_array.array_b_valid[r][c];
        end
    end
    longint unsigned trans_io, trans_duplex, trans_busy, trans_mac;
    always @(posedge clk) begin
        if (reset || start) begin
            busy_matrix <= 0;
            busy_add <= 0;
            busy_both <= 0;
            trans_io <= 0;
            trans_duplex <= 0;
            trans_busy <= 0;
            trans_mac <= 0;
        end else begin
            if (p5_fire) begin
                trans_io <= trans_io + (p5_take && p5_send ? 64'd2 : 64'd1);
                if (p5_take && p5_send) trans_duplex <= trans_duplex + 1;
                if (u_dut.engine_busy) trans_busy <= trans_busy + 1;
                if (|mac_fire) trans_mac <= trans_mac + 1;
            end
            if (u_dut.engine_busy) busy_matrix <= busy_matrix + 1;
            if (u_dut.add_busy) busy_add <= busy_add + 1;
            if (u_dut.engine_busy && u_dut.add_busy) busy_both <= busy_both + 1;
            if (done) begin
                $display("SC_OBSERVED,matrix=%0d,add=%0d,both=%0d", busy_matrix, busy_add, busy_both);
                $display("SC_P4,trans_io=%0d,trans_busy=%0d,trans_mac=%0d,trans_duplex=%0d",trans_io,trans_busy,trans_mac,trans_duplex);
            end
        end
    end

    task automatic check_tensor(input int unsigned id, input npu_command_pkg::descriptor_t actual);
        tile_check_t tile;
        int fd;
        logic [31:0] golden;
        logic [7:0] value;
        logic [63:0] addr, span, row_bytes;
        row_bytes = 64'(actual.n)*(actual.flags[npu_command_pkg::REQUANT] ? 64'd1 : 64'd4);
        if (id >= config_count_cfg || tile_seen[id])
            $fatal(1, "Invalid or duplicate tile completion %0d", id);
        tile = tile_checks[id];
        if (tile.addr !== actual.c_base || tile.opcode != 32'(actual.opcode))
            $fatal(1, "Tile %0d unexpected opcode=%0d C=%h", id, actual.opcode, actual.c_base);
        if (tile.nbytes == 0 || tile.nbytes > MAX_LAYER_WORDS*4 ||
            (actual.opcode == npu_command_pkg::OP_ADD && actual.m != tile.nbytes) ||
            (actual.opcode == npu_command_pkg::OP_GEMM && 64'(actual.m)*row_bytes != 64'(tile.nbytes)))
            $fatal(1, "Tile %0d invalid size %0d", id, tile.nbytes);
        // A channel tile is packed in the reference file, but its rows
        // retain the original tensor pitch in memory. CONV encodes spatial
        // parameters in word 12 and must keep the contiguous check.
        span = 64'(tile.nbytes);
        if (actual.opcode == npu_command_pkg::OP_GEMM) begin
            if (actual.m > 1 && 64'(actual.c_stride) < row_bytes)
                $fatal(1, "Tile %0d invalid row pitch %0d", id, actual.c_stride);
            span = 64'(actual.m-1)*actual.c_stride + row_bytes;
        end
        if (64'(tile.addr[62:0]) + span >
            (tile.addr[63] ? 64'(MONITOR_L1M_BYTES) : 64'(image_words_cfg)*4))
            $fatal(1, "Tile %0d output range outside memory", id);
        fd = $fopen(tile_files[id], "r");
        if (fd == 0)
            $fatal(1, "Cannot open tile %0d golden file", id);
        addr = tile.addr;
        for (int unsigned i=0, col=0; i<tile.nbytes; i++) begin
            if ((i & 3) == 0)
                if ($fscanf(fd, "%h", golden) != 1)
                    $fatal(1, "Truncated tile %0d golden file", id);
            if (addr[63])
                value = l1m[addr[MONITOR_L1M_BITS-1:0]];
            else
                value = mem[int'(addr >> 2)][8*int'(addr[1:0])+:8];
            if (value !== golden[8*(i & 3)+:8])
                $fatal(1, "Tile %0d addr=%h actual=%h expected=%h", id, addr, value, golden[8*(i & 3)+:8]);
            addr++;
            col++;
            if (actual.opcode == npu_command_pkg::OP_GEMM && 64'(col) == row_bytes) begin
                addr += 64'(actual.c_stride) - row_bytes;
                col = 0;
            end
        end
        $fclose(fd);
        tile_seen[id] = 1;
        checked_configs++;
        checked_layers++;
        $display("SC_TILE PASS index=%0d opcode=%0d checked_bytes=%0d", id, tile.opcode, tile.nbytes);
    endtask

    always @(posedge clk) begin : check_completed_layer
        int scanned;
        int unsigned index, op, nbytes;
        logic [63:0] addr;
        string filename;
        if (reset) begin
            checked_configs = 0;
            checked_layers = 0;
        end else if (start) begin
            if (config_count_cfg != layer_count_cfg)
                $fatal(1, "Event checks require one record per config");
            tile_checks = new[config_count_cfg];
            tile_files = new[config_count_cfg];
            tile_seen = new[config_count_cfg];
            for (int unsigned i=0; i<config_count_cfg; i++) begin
                scanned = $fscanf(checks_fd, "%d %d %h %d %s", index, op, addr, nbytes, filename);
                if (scanned != 5 || index != i)
                    $fatal(1, "Malformed metadata for tile %0d", i);
                tile_checks[i] = {addr, nbytes, op};
                tile_files[i] = filename;
            end
        end else begin
            if (u_dut.frontend_exec_done)
                check_tensor(sc_ports::main_id, u_dut.cmd);
            if (sc_ports::add_done)
                check_tensor(sc_ports::add_id, sc_ports::add_cmd);
        end
    end
