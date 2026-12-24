`timescale 1ns/1ps

// Check the independent AW and W streams against a descriptor-derived burst
// plan. In particular the slave accepts data before accepting the first AW.
module npu_idma_write_tb;
    localparam int ROWS = 26;
    localparam int DEPTH = `NPU_IDMA_OUTSTANDING;
    localparam logic [63:0] BASE = 64'h0000_1234_0000_0000;
    localparam int START [ROWS] = '{
        'h0ffb, 'h1106, 'h1320, 'h1523, 'h1611, 'h27f4, 'h3fff, 'h4582, 'h4800, 'h5335,
        'h6000, 'h6010, 'h6020, 'h6030, 'h6040, 'h6050, 'h6060, 'h6070,
        'h6080, 'h6090, 'h60a0, 'h60b0, 'h60c0, 'h60d0, 'h60e0, 'h60f0
    };
    localparam int LENGTH [ROWS] = '{
        19, 1, 8, 7, 10, 2087, 13, 6, 4, 32, 1, 2, 3, 4, 5, 6, 7, 8, 8, 7, 6, 5, 4, 3, 2, 1
    };

    logic clk = 0, reset = 1;
    always #5 clk = !clk;
    logic req_valid, req_ready, tlast, tvalid, tready, rsp_valid, rsp_error, rsp_ready;
    logic [63:0] req_addr, tdata;
    logic [31:0] req_bytes;
    logic [7:0] tkeep;
    logic m_axi_awid, m_axi_awvalid, m_axi_awready;
    logic [63:0] m_axi_awaddr;
    logic [7:0] m_axi_awlen;
    logic [2:0] m_axi_awsize;
    logic [1:0] m_axi_awburst;
    logic [63:0] m_axi_wdata;
    logic [7:0] m_axi_wstrb;
    logic m_axi_wlast, m_axi_wvalid, m_axi_wready;
    logic m_axi_bid, m_axi_bvalid, m_axi_bready;
    logic [1:0] m_axi_bresp;

    npu_idma_write dut (.*);

    function automatic logic [7:0] payload(input int row, offset);
        return 8'(row * 71 + offset * 13 + (offset >> 6) + 3);
    endfunction

    typedef struct packed {
        int row;
        int addr;
        int beats;
        bit final_burst;
    } burst_t;
    burst_t plan [ROWS*3];

    // AW, W and B each have a separate cursor. A B may only be sent once
    // the corresponding address and all its data have both been accepted.
    initial begin : run
        int bursts, issued, stream_row, stream_offset, completed, retired;
        int aw, w, beat, b, addr, limit, n, row, index, peak;
        logic [7:0] mask, seen_keep;
        logic [72:0] held_w, held_aw;
        logic held_error;
        bit hold_w, hold_aw, hold_rsp, hold_t;
        bit saw_w_first, saw_aw_stall, saw_w_stall, saw_b_stall, saw_rsp_stall;
        bit row_error [ROWS];

        bursts = 0;
        for (int i=0; i<ROWS; ++i) begin
            row_error[i] = 0;
            addr = START[i] & ~7;
            limit = (START[i] + LENGTH[i] + 7) & ~7;
            // iDMA defaults to 256 beats per naturally aligned virtual page.
            while (addr < limit) begin
                n = 2048 - (addr % 2048);
                if (n > limit-addr) n = limit-addr;
                plan[bursts] = '{i, addr, n/8, addr+n == limit};
                addr += n;
                bursts++;
            end
        end
        issued=0; stream_row=0; stream_offset=0; completed=0; retired=0;
        aw=0; w=0; beat=0; b=0; peak=0; seen_keep='0;
        req_valid=0; tvalid=0; rsp_ready=0;
        m_axi_bvalid=0; m_axi_awready=0; m_axi_wready=0;
        repeat (4) @(negedge clk);
        reset=0;

        for (int cycle=0; cycle<4000; cycle++) begin
            req_valid = issued < ROWS;
            if (req_valid) begin
                req_addr = BASE + 64'(START[issued]);
                req_bytes = LENGTH[issued];
            end
            // Pack each row at lane zero, with gaps between some transfers.
            // Inactive lanes contain poison so accidental strobes are visible.
            tvalid = stream_row < issued && (hold_t || cycle%7 != 5);
            if (tvalid) begin
                n = LENGTH[stream_row] - stream_offset;
                tlast = n <= 8;
                if (n > 8) n = 8;
                tkeep = 8'((1 << n)-1);
                tdata = '1;
                for (int lane=0; lane<n; ++lane)
                    tdata[8*lane+:8] = payload(stream_row,stream_offset+lane);
            end

            m_axi_awready = cycle >= 14 && cycle%5 != 3;
            m_axi_wready = cycle%4 != 3;
            m_axi_bvalid = cycle >= 30 && b < aw && b < w;
            // First B of a split row, a single-burst row with the wrong ID,
            // and the final B of a long split row. Following rows must recover.
            m_axi_bid = m_axi_bvalid && plan[b].row == 2;
            m_axi_bresp = m_axi_bvalid && (b == 0 ||
                (plan[b].row == 5 && plan[b].final_burst)) ? 2'b10 : 2'b00;
            // Hold the final group until the request window fills. With
            // one outstanding row a stalled response blocks the next request
            // before a second physical response can be offered.
            rsp_ready = cycle >= 50 && cycle%9 >= 3 && (retired < 10 || issued >= 10+DEPTH);

            @(posedge clk);
            if (hold_aw && (!m_axi_awvalid || {m_axi_awid,m_axi_awaddr,m_axi_awlen} !== held_aw))
                $fatal(1,"AW changed while stalled");
            if (hold_w && (!m_axi_wvalid || {m_axi_wlast,m_axi_wstrb,m_axi_wdata} !== held_w))
                $fatal(1,"W changed while stalled");
            if (hold_rsp && (!rsp_valid || rsp_error !== held_error))
                $fatal(1,"Row response changed while stalled");
            hold_aw = m_axi_awvalid && !m_axi_awready;
            hold_w = m_axi_wvalid && !m_axi_wready;
            hold_rsp = rsp_valid && !rsp_ready;
            hold_t = tvalid && !tready;
            held_aw = {m_axi_awid,m_axi_awaddr,m_axi_awlen};
            held_w = {m_axi_wlast,m_axi_wstrb,m_axi_wdata};
            held_error = rsp_error;
            saw_aw_stall |= hold_aw;
            saw_w_stall |= hold_w;
            saw_b_stall |= m_axi_bvalid && !m_axi_bready;
            saw_rsp_stall |= hold_rsp;

            if (req_valid && req_ready) begin
                issued++;
                if (issued-retired > DEPTH) $fatal(1,"Too many outstanding rows");
                if (issued-retired > peak) peak = issued-retired;
            end
            if (tvalid && tready) begin
                n = $countones(tkeep);
                seen_keep[n-1] = 1;
                stream_offset += n;
                if (tlast) begin
                    if (stream_offset != LENGTH[stream_row]) $fatal(1,"Incorrect TLAST");
                    stream_row++;
                    stream_offset = 0;
                end
            end
            if (m_axi_awvalid && {m_axi_awsize,m_axi_awburst,m_axi_awid} !== {3'd3,2'd1,1'b0})
                $fatal(1,"Unexpected AXI write attributes");
            if (m_axi_awvalid && m_axi_awready) begin
                if (aw >= bursts || plan[aw].row >= issued ||
                    m_axi_awaddr !== BASE + 64'(plan[aw].addr) ||
                    m_axi_awlen !== 8'(plan[aw].beats-1))
                    $fatal(1,"AW %0d addr=%h len=%0d",aw,m_axi_awaddr,m_axi_awlen);
                aw++;
            end
            if (m_axi_wvalid && m_axi_wready) begin
                if (w >= bursts || plan[w].row >= issued) $fatal(1,"Unexpected W");
                if (w >= aw) saw_w_first=1;
                row = plan[w].row;
                mask = '0;
                for (int lane=0; lane<8; ++lane) begin
                    index = plan[w].addr + beat*8 + lane - START[row];
                    if (index >= 0 && index < LENGTH[row]) begin
                        mask[lane] = 1;
                        if (m_axi_wdata[8*lane+:8] !== payload(row,index))
                            $fatal(1,"Row %0d byte %0d payload mismatch",row,index);
                    end
                end
                if (m_axi_wstrb !== mask || m_axi_wlast !== (beat+1 == plan[w].beats))
                    $fatal(1,"W burst %0d beat %0d strb=%h expected=%h last=%b",
                           w,beat,m_axi_wstrb,mask,m_axi_wlast);
                if (m_axi_wlast) begin
                    w++;
                    beat=0;
                end else beat++;
            end
            if (m_axi_bvalid && m_axi_bready) begin
                row_error[plan[b].row] |= m_axi_bid || m_axi_bresp != 0;
                if (plan[b].final_burst) completed++;
                b++;
            end
            if (rsp_valid) begin
                if (retired >= completed || rsp_error !== row_error[retired])
                    $fatal(1,"Wrong completion row=%0d completed=%0d err=%b",retired,completed,rsp_error);
                if (rsp_ready) retired++;
            end
            @(negedge clk);
            if (retired == ROWS) begin
                if (stream_row != ROWS || aw != bursts || w != bursts || b != bursts ||
                    peak != DEPTH || seen_keep != 8'hff || !saw_w_first || !saw_aw_stall ||
                    !saw_w_stall || (DEPTH > 1 && !saw_b_stall) || !saw_rsp_stall)
                    $fatal(1,"Missing coverage peak=%0d keep=%h W-first=%b stalls AW/W/B/rsp=%b",
                           peak,seen_keep,saw_w_first,{saw_aw_stall,saw_w_stall,saw_b_stall,saw_rsp_stall});
                repeat (8) begin
                    if (rsp_valid || m_axi_awvalid || m_axi_wvalid) $fatal(1,"Extra traffic");
                    @(negedge clk);
                end
                $display("PASS npu_idma_write_tb rows=%0d bursts=%0d peak=%0d",ROWS,bursts,peak);
                $finish;
                break;
            end
        end
        if (retired != ROWS) $fatal(1,"Timeout issued=%0d AW=%0d W=%0d B=%0d rsp=%0d",
                                    issued,aw,w,b,retired);
    end
endmodule
