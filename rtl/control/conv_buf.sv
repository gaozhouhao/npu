// One descriptor owns the banks until completion. The frontend holds its
// decoded fields throughout WAIT_EXEC. All ranges below are half-open bytes.
module conv_buf #(
    parameter int BANKS=16, BANK_BYTES=4096, ID_WIDTH=1, MAX_BEATS=64,
    localparam int AW=$clog2(BANKS*BANK_BYTES)
) (
    input logic clk, reset, enable, start, weight_outer, pe_active, report_done,
    input logic [3:0] data_banks,
    input logic [31:0] logical_k, mac_fires,
    input logic [31:0] ih, iw, ic, kh, stride_h, pad_top, oh, ow, oc, b_stride,
    input logic [31:0] tile_h, oc_tile,
    input logic [63:0] a_base, b_base,
    output logic ready, launch, done, failed,
    input logic engine_ready, engine_done, engine_error,
    output logic [31:0] m_offset, n_offset, m_count, n_count,

    input logic [63:0] s_addr,
`ifdef NPU_IDMA
    // Internal logical length (words minus one). Physical AXI ARLEN stays 8 bits.
    input logic [31:0] s_len,
`else
    input logic [7:0] s_len,
`endif
    input logic [ID_WIDTH-1:0] s_id,
    input logic s_valid, s_rready,
    output logic s_ready, s_rvalid, s_last,
    output logic [63:0] s_data,
    output logic [ID_WIDTH-1:0] s_rid,
    output logic [1:0] s_resp,

`ifdef NPU_FLEXCROSS
    input logic [1:0] fc_req_dest,
    output logic [1:0] fc_rd_dest,
    output logic fc_rd_valid,
    output logic [127:0] fc_rd_data,
    output logic fc_rd_last,
    input logic fc_rd_ready,
    input logic fc_fill_valid,
    input logic [127:0] fc_fill_data,
    input logic fc_fill_last,
    output logic fc_fill_ready,
`endif
    output logic [63:0] araddr,
    output logic [7:0] arlen,
    output logic [ID_WIDTH-1:0] arid,
    output logic arvalid, rready,
    input logic arready, rvalid, rlast,
    input logic [ID_WIDTH-1:0] rid,
    input logic [63:0] rdata,
    input logic [1:0] rresp
);
`ifndef NPU_PERF_ENABLE
    // Simulation-only observation inputs have no effect on the datapath.
    wire _unused_perf = &{1'b0, pe_active, report_done, logical_k, mac_fires};
`elsif SYNTHESIS
    wire _unused_report_done = report_done;
`endif
    typedef enum logic [3:0] {IDLE, PLAN, LOAD_A, LOAD_B, REQUEST, RECEIVE,
                              ISSUE, RUN, COMPLETE} state_t;
    state_t state;
    logic [31:0] y, rows, first_y, end_y;
    // An aligned range can end exactly one byte past 64'hffff_ffff_ffff_ffff.
    // Keep the carry in DDR bounds and cursor, including speculative fills.
    // Only actual requests and bounded offsets into local SRAM narrow to 64 bits.
    typedef logic [64:0] bound_t;
    localparam bound_t DDR_END = 65'd1 << 64;
    bound_t lo, hi, blo, bhi, a_lo, a_hi, b_lo, b_hi, cursor, limit;
    logic [63:0] pitch, capacity, head, ptr;
    // A spare, whole-bank-aligned second slot is used only for OC-outer
    // traversals. A completed fill is promoted at the next group boundary.
    logic [63:0] b_ptr, next_ptr;
    bound_t next_base, next_limit, prefetch_end;
    logic prefetching, prefetched, drained, drain_error;
    wire [63:0] slot_bytes = (64'(oc_tile)*b_stride + 64'(BANK_BYTES)-1) &
                             ~(64'(BANK_BYTES)-1);
    wire [31:0] pending_n = oc-n_offset-n_count;
    wire [31:0] next_count = pending_n < oc_tile ? pending_n : oc_tile;
    wire [63:0] spare = b_ptr == capacity ? capacity+slot_bytes : capacity;
    logic weight, more_h, more_n, next_h, next_n;
    function automatic logic [63:0] wrap(input logic [63:0] x, size);
        return x >= size ? x-size : x;
    endfunction
    assign ready = state == IDLE;
    assign launch = state == ISSUE;
    assign done = state == COMPLETE;
    assign capacity = 64'(data_banks)*BANK_BYTES;
    assign pitch = 64'(iw)*ic;
    assign rows = oh-y < tile_h ? oh-y : tile_h;
    assign n_count = oc-n_offset < oc_tile ? oc-n_offset : oc_tile;
    assign m_count = rows*ow;
    assign m_offset = y*ow;
    assign first_y = y*stride_h > pad_top ? y*stride_h-pad_top : 0;
    assign end_y = (y+rows-1)*stride_h+kh;
    wire [31:0] clipped_end = end_y <= pad_top ? 0 :
        (end_y-pad_top > ih ? ih : end_y-pad_top);
    // Full-input plans retain the entire image across OC groups.
    wire [31:0] row_lo = tile_h >= oh ? 0 : (first_y > ih ? ih : first_y);
    wire [31:0] row_hi = tile_h >= oh ? ih : clipped_end;
    assign lo = (bound_t'(a_base) + pitch*row_lo) & ~65'd7;
    assign hi = (bound_t'(a_base) + pitch*row_hi + 65'd7) & ~65'd7;
    assign blo = bound_t'(b_base) + bound_t'(n_offset)*b_stride;
    assign bhi = blo + bound_t'(n_count)*b_stride;
    assign prefetch_end = bhi + bound_t'(next_count)*b_stride;
    assign more_h = y+rows < oh;
    assign more_n = n_offset+n_count < oc;
    assign next_h = more_h && (weight_outer || !more_n);
    assign next_n = more_n && (!weight_outer || !more_h);

    logic req_ready, tvalid, tlast, tready;
    logic push, fill_last;
    logic [63:0] fill_data;
    logic [ID_WIDTH-1:0] fill_id;
    logic [1:0] fill_resp;
    wire [63:0] span = 64'((limit-cursor)>>3);
`ifdef NPU_IDMA
    // One contiguous fill or prefetch per descriptor. The local ring may
    // wrap independently of the linear DDR address. iDMA owns AXI splitting.
    wire _unused_legacy_limit = &{1'b0, MAX_BEATS};
    wire [31:0] req_len = enable ? 32'(span-1) : s_len;
    wire expected_last = cursor+8 == limit;
`else
    // The legacy port drives AXI directly, so it must form legal bursts.
    logic [63:0] burst, boundary;
    assign boundary = 512-64'(cursor[11:3]);
    assign burst = span < boundary ? span : boundary;
    wire [8:0] beats = burst > 64'(MAX_BEATS) ? 9'(MAX_BEATS) : 9'(burst);
    logic [8:0] left;
    wire expected_last = left == 1;
    wire [7:0] req_len = enable ? 8'(beats-1'b1) : s_len;
    always_ff @(posedge clk) begin
        if (reset) left <= 0;
        else if (state == REQUEST && req_ready) left <= beats;
        else if (push) left <= left-1;
    end
`endif
    // One shared request/stream channel for fills, prefetches and bypass
    // operand reads. Local SRAM hits do not enter the external DMA.
    wire [63:0] req_addr = enable ? cursor[63:0] : s_addr;
    wire [ID_WIDTH-1:0] req_id = enable ? '0 : s_id;
    wire req_valid = enable ? state == REQUEST : s_valid;
    logic [63:0] tdata;
    logic [1:0] stream_resp;
    logic [ID_WIDTH-1:0] stream_id;
`ifdef NPU_IDMA
    npu_idma_read #(.ID_WIDTH(ID_WIDTH)) i_read_dma (
        .clk, .reset, .req_addr, .req_len, .req_id, .req_valid, .req_ready,
        .tready, .tvalid, .tlast, .tdata, .stream_resp, .stream_id,
        .araddr, .arlen, .arid, .arvalid, .arready, .rready, .rvalid,
        .rlast, .rid, .rdata, .rresp
    );
`else
    assign {araddr, arlen, arid, arvalid, rready} =
           {req_addr, req_len, req_id, req_valid, tready};
    assign {req_ready, tvalid, tlast, stream_id, tdata, stream_resp} =
           {arready, rvalid, rlast, rid, rdata, rresp};
`endif
`ifdef NPU_FLEXCROSS
    // Bind the packet to the actual accepted iDMA request. Local reads
    // have no such handshake and cannot steal the prefetch destination.
    logic fc_is_fill;
    always_ff @(posedge clk) begin
        if (reset) begin
            fc_rd_dest <= '0;
            fc_is_fill <= 0;
        end else if (req_valid && req_ready) begin
            fc_rd_dest <= fc_req_dest;
            fc_is_fill <= enable;
        end
    end
    // Only fills and prefetches enter CBUF at the matrix endpoint.
    // Retire at CBUF so queued data (including a final error) drains before
    // the banks can be promoted or another fill can start.
    assign fc_rd_valid = tvalid;
    assign fc_rd_data = {fc_is_fill, 127'({stream_id, stream_resp, tdata})};
    assign fc_rd_last = tlast;
    assign tready = fc_rd_ready;
    assign fc_fill_ready = state == RECEIVE;
    assign push = fc_fill_valid && fc_fill_ready;
    assign fill_last = fc_fill_last;
    assign {fill_id, fill_resp, fill_data} = fc_fill_data[65+ID_WIDTH:0];
    wire _unused_fc_padding = &{1'b0, fc_fill_data[127:66+ID_WIDTH]};
`else
    assign tready = enable ? state == RECEIVE : s_rready;
    assign push = state == RECEIVE && tvalid;
    assign {fill_last, fill_id, fill_resp, fill_data} = {tlast, stream_id, stream_resp, tdata};
`endif
    wire fill_error = fill_resp != 0 || fill_id != 0 || fill_last != expected_last;
    wire retain = lo >= a_lo && lo < a_hi;
    wire [63:0] new_head = retain ? wrap(head+64'(lo-a_lo),capacity) : 0;

    always_ff @(posedge clk) begin
        if (reset) begin
            state <= IDLE;
            failed <= 0;
            y <= 0;
            n_offset <= 0;
            weight <= 0;
            cursor <= 0;
            limit <= 0;
            ptr <= 0;
            a_lo <= 0;
            a_hi <= 0;
            b_lo <= 0;
            b_hi <= 0;
            head <= 0;
            b_ptr <= 0;
            next_base <= 0;
            next_limit <= 0;
            next_ptr <= 0;
            prefetched <= 0;
            prefetching <= 0;
        end else case (state)
            IDLE: if (start && enable) begin
                y <= 0;
                n_offset <= 0;
                prefetched <= 0;
                prefetching <= 0;
                a_hi <= 0;
                b_hi <= 0;
                failed <= 0;
                state <= PLAN;
            end
            PLAN: begin
                if (rows == 0 || n_count == 0 || capacity == 0 ||
                    capacity >= 64'(BANKS)*BANK_BYTES || hi < lo || hi > DDR_END ||
                    hi-lo > bound_t'(capacity) || bhi > DDR_END || bhi <= blo ||
                    blo[2:0] != 0 || b_stride[2:0] != 0 ||
                    bhi-blo > bound_t'(BANKS)*BANK_BYTES-bound_t'(capacity) ||
                    (lo < bhi && blo < hi)) begin
                    failed <= 1;
                    state <= COMPLETE;
                end else state <= LOAD_A;
            end
            LOAD_A: begin
                // Retire the prefix only after the engine has drained. The
                // retained suffix stays in place, even across a bank wrap.
                head <= new_head;
                a_lo <= lo;
                a_hi <= hi;
                weight <= 0;
                cursor <= retain ? a_hi : lo;
                limit <= hi;
                ptr <= retain ? wrap(head+64'(a_hi-a_lo),capacity) : 0;
                state <= (retain ? a_hi : lo) < hi ? REQUEST : LOAD_B;
            end
            LOAD_B: begin
                weight <= 1;
                b_lo <= blo;
                b_hi <= bhi;
                cursor <= blo;
                limit <= bhi;
                ptr <= capacity;
                if (blo == b_lo && bhi == b_hi) state <= ISSUE;
                else if (prefetched && blo == next_base && bhi == next_limit) begin
                    b_ptr <= next_ptr;
                    prefetched <= 0;
                    state <= ISSUE;
                end else begin
                    b_ptr <= capacity;
                    state <= REQUEST;
                end
            end
            REQUEST: if (req_ready) begin
                state <= RECEIVE;
            end
            RECEIVE: if (push) begin
                ptr <= weight ? ptr+8 : wrap(ptr+8,capacity);
                cursor <= cursor+8;
                if (fill_error) failed <= 1;
                if (fill_last) begin
                    if (failed || fill_error) begin
                        state <= prefetching ? RUN : COMPLETE;
                        prefetching <= 0;
                    end
                    else if (cursor+8 < limit) state <= REQUEST;
                    else if (prefetching) begin
                        prefetched <= 1;
                        prefetching <= 0;
                        state <= RUN;
                    end else state <= weight ? ISSUE : LOAD_B;
                end
            end
            ISSUE: if (engine_ready) begin
                // A speculative request precedes the next PLAN check.
                if (weight_outer && more_n && !prefetched && prefetch_end <= DDR_END &&
                    capacity+2*slot_bytes <= 64'(BANKS)*BANK_BYTES) begin
                    prefetching <= 1;
                    next_ptr <= spare;
                    ptr <= spare;
                    cursor <= bhi;
                    next_base <= bhi;
                    next_limit <= prefetch_end;
                    limit <= prefetch_end;
                    state <= REQUEST;
                end else state <= RUN;
            end
            RUN: if (engine_done || drained) begin
                failed <= failed || engine_error || drain_error;
                if (failed || engine_error || drain_error || !(more_h || more_n)) state <= COMPLETE;
                else begin
                    if (next_h) begin
                        y <= y+rows;
                        if (!weight_outer) n_offset <= 0;
                    end
                    if (next_n) begin
                        n_offset <= n_offset+n_count;
                        if (weight_outer) y <= 0;
                    end
                    state <= PLAN;
                end
            end
            default: state <= IDLE;
        endcase
    end

    // A short compute may retire before the final speculative burst.
    always_ff @(posedge clk) begin
        if (reset || state == ISSUE) begin
            drained <= 0;
            drain_error <= 0;
        end else if (prefetching && engine_done) begin
            drained <= 1;
            drain_error <= engine_error;
        end
    end

    // Local AXI read adapter. A stalled response holds both data and ID.
    logic valid_q, last_q, conflict, local_weight;
    logic [ID_WIDTH-1:0] id_q;
    logic [$bits(s_len)-1:0] remaining;
    logic [63:0] rd_ptr, local_data;
    wire is_b = bound_t'(s_addr) >= b_lo && bound_t'(s_addr) < b_hi;
    wire accept = s_valid && s_ready && enable;
    wire advance = valid_q && s_rready && !last_q;
    wire read_en = accept || advance;
    wire [63:0] local_addr = accept ?
        (is_b ? b_ptr+64'(bound_t'(s_addr)-b_lo) : wrap(head+64'(bound_t'(s_addr)-a_lo),capacity)) :
        (local_weight ? rd_ptr+8 : wrap(rd_ptr+8,capacity));
    assign s_ready = enable ? (state == RUN || prefetching) && !valid_q : req_ready;
`ifdef NPU_FLEXCROSS
    // Bypass responses go straight from iDMA to the requesting engine.
    assign s_rvalid = enable && valid_q;
    assign s_last = last_q;
    assign s_rid = id_q;
    assign s_resp = 2'b0;
    assign s_data = local_data;
`else
    assign s_rvalid = enable ? valid_q : tvalid;
    assign s_last = enable ? last_q : tlast;
    assign s_rid = enable ? id_q : stream_id;
    assign s_resp = enable ? 2'b0 : stream_resp;
    assign s_data = enable ? local_data : tdata;
`endif
    always_ff @(posedge clk) begin
        if (reset) begin
            valid_q <= 0;
            last_q <= 0;
            remaining <= 0;
            local_weight <= 0;
            id_q <= 0;
            rd_ptr <= 0;
        end else if (read_en) begin
            rd_ptr <= local_addr;
            valid_q <= 1;
            if (accept) begin
                id_q <= s_id;
                remaining <= s_len;
                last_q <= s_len == 0;
                local_weight <= is_b;
            end else begin
                remaining <= remaining-1;
                last_q <= remaining == 1;
            end
        end else if (s_rready) valid_q <= 0;
    end
    conv_buf_bank #(.BANKS(BANKS), .BANK_BYTES(BANK_BYTES)) storage (
        .clk, .reset, .wen(push), .waddr(ptr[AW-1:0]), .wdata(fill_data),
        .ren(read_en), .raddr(local_addr[AW-1:0]), .rdata(local_data), .conflict);

`ifdef SYNTHESIS
    wire _unused_conflict = conflict;
`else
    always @(posedge clk) if (!reset) begin
        assert (!conflict);
        if (accept) begin
            assert ((state == RUN || prefetching) && s_addr[2:0] == 0);
            assert (is_b || (bound_t'(s_addr) >= a_lo && bound_t'(s_addr) < a_hi));
            assert (bound_t'(s_addr)+(bound_t'(s_len)+1)*8 <= (is_b ? b_hi : a_hi));
        end
        if (state == REQUEST) begin
            assert (cursor < limit && limit <= DDR_END);
            assert (cursor[2:0] == 0 && limit[2:0] == 0);
`ifdef NPU_IDMA
            assert (span < (64'd1 << 29));
`endif
        end
`ifndef NPU_IDMA
        if (push) assert (left != 0);
`endif
        if (push) begin
            assert (cursor < limit && fill_id == 0);
            assert (weight ? ptr >= capacity && ptr < 64'(BANKS)*BANK_BYTES : ptr < capacity);
            assert (ptr == (prefetching ? next_ptr+64'(cursor-next_base) :
                weight ? capacity+64'(cursor-b_lo) : wrap(head+64'(cursor-a_lo),capacity)));
        end
        if (state == RUN && engine_done) assert (!valid_q);
    end
`endif
`ifdef NPU_PERF_ENABLE
    // Count physical AXI transfers (including aligned halo), independently
    // of parameter/descriptor traffic on the compatibility port.
    logic [63:0] a_ar,b_ar,a_beats,b_beats,reads,writes,conflicts,a_wait,b_wait;
    logic [63:0] macs, a_payload, b_payload, pending_payload;
    wire bound_t a_end = bound_t'(a_base)+pitch*ih;
    wire bound_t valid_start = cursor < bound_t'(a_base) ? bound_t'(a_base) : cursor;
    wire bound_t valid_end = cursor+8 > a_end ? a_end : cursor+8;
    logic [63:0] h_switch,n_switch,overlap,pe_cycles;
    logic bus_b, outstanding;
    wire addr_b = araddr >= b_base &&
        bound_t'(araddr) < bound_t'(b_base)+bound_t'(oc)*b_stride;
    always_ff @(posedge clk) begin
        if (reset || start && ready) begin
            macs<=0; a_payload<=0; b_payload<=0; pending_payload<=0;
            a_ar<=0; b_ar<=0; a_beats<=0; b_beats<=0;
            reads<=0; writes<=0; conflicts<=0; a_wait<=0; b_wait<=0;
            h_switch<=0; n_switch<=0; overlap<=0; pe_cycles<=0;
            bus_b<=0; outstanding<=0;
        end else begin
            macs <= macs + 64'(mac_fires);
            if (state == LOAD_B) pending_payload <= 64'(n_count)*logical_k;
            if (state == ISSUE) pending_payload <= 64'(next_count)*logical_k;
            if (push && !weight && valid_end > valid_start)
                a_payload <= a_payload + 64'(valid_end-valid_start);
            if (push && weight && cursor+8 == limit)
                b_payload <= b_payload + pending_payload;
            if (arvalid && arready) begin
                if (addr_b) b_ar<=b_ar+1; else a_ar<=a_ar+1;
                bus_b<=addr_b;
                outstanding<=1;
            end
            if (rvalid && rready) begin
                if (bus_b) b_beats<=b_beats+1; else a_beats<=a_beats+1;
                if (rlast) outstanding<=0;
            end
            if (read_en && !conflict) reads<=reads+8;
            if (push) writes<=writes+8;
            if (conflict) conflicts<=conflicts+1;
            if (state == REQUEST || state == RECEIVE) begin
                if (!weight) a_wait<=a_wait+1;
                else if (!prefetching || drained) b_wait<=b_wait+1;
            end
            if (state == RUN && (engine_done || drained)) begin
                if (next_h || (next_n && weight_outer && y != 0)) h_switch<=h_switch+1;
                if (next_n || (next_h && !weight_outer && n_offset != 0)) n_switch<=n_switch+1;
            end
            if (pe_active) begin
                pe_cycles<=pe_cycles+1;
                if (outstanding) overlap<=overlap+1;
            end
        end
    end
`ifndef SYNTHESIS
    always @(posedge clk) if (!reset && report_done)
        $display("CONV_BUF,a_ar=%0d,b_ar=%0d,a_beats=%0d,b_beats=%0d,a_bytes=%0d,b_bytes=%0d,local_read=%0d,local_write=%0d,conflict_stall=%0d,a_wait=%0d,b_wait=%0d,h_switch=%0d,n_switch=%0d,pe_active=%0d,overlap=%0d,mac=%0d,fill_a_payload=%0d,fill_b_payload=%0d",
            a_ar,b_ar,a_beats,b_beats,a_beats*8,b_beats*8,reads,writes,conflicts,a_wait,b_wait,h_switch,n_switch,pe_cycles,overlap,macs,a_payload,b_payload);
`endif
`endif
endmodule
