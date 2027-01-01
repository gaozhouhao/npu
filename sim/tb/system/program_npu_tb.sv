`timescale 1ns/1ps
`ifdef NPU_PROGRAM
// Exercise the native program port, including immediate restart after a
// failed transaction. Check AXI handshakes independently of the data oracle.
module program_npu_tb;
    import program_pkg::*;
    import npu_command_pkg::*;
    localparam int CODE='h100, CFG='h800, SRC='h1000, A='h2000, B='h3000, C='h4000, OUT='h5000;
    localparam int M=32, N=8, K=16, BYTES=128;
    localparam logic [63:0] LOCAL=64'h8000_0000_0000_0000;
    logic [15:0] desc_count;
    logic clk=0, reset=1, start=0, busy, done, error;
    always #5 clk = !clk;
    logic [63:0] desc_base;
    logic signed [31:0] acc_out [4][4];
    logic m_axi_arid, m_axi_rid, m_axi_awid, m_axi_bid;
    logic [63:0] m_axi_araddr, m_axi_awaddr, m_axi_rdata, m_axi_wdata;
    logic [7:0] m_axi_arlen, m_axi_awlen, m_axi_wstrb;
    logic [2:0] m_axi_arsize, m_axi_awsize;
    logic [1:0] m_axi_arburst, m_axi_awburst, m_axi_rresp, m_axi_bresp;
    logic m_axi_arvalid, m_axi_arready, m_axi_rlast, m_axi_rvalid, m_axi_rready;
    logic m_axi_awvalid, m_axi_awready, m_axi_wlast, m_axi_wvalid, m_axi_wready;
    logic m_axi_bvalid, m_axi_bready;
    npu_top #(.K_TILE_SIZE(16)) dut (
        .clk, .reset, .start, .desc_base, .desc_count, .busy, .done, .error, .acc_out,
        .m_axi_arid, .m_axi_araddr, .m_axi_arlen, .m_axi_arsize, .m_axi_arburst,
        .m_axi_arvalid, .m_axi_arready, .m_axi_rid, .m_axi_rdata, .m_axi_rresp,
        .m_axi_rlast, .m_axi_rvalid, .m_axi_rready, .m_axi_awid, .m_axi_awaddr,
        .m_axi_awlen, .m_axi_awsize, .m_axi_awburst, .m_axi_awvalid, .m_axi_awready,
        .m_axi_wdata, .m_axi_wstrb, .m_axi_wlast, .m_axi_wvalid, .m_axi_wready,
        .m_axi_bid, .m_axi_bresp, .m_axi_bvalid, .m_axi_bready
    );
    typedef enum {LOAD_ERR, TRANSPOSE, STORE_ERR, INTERLEAVE, WRONG_CFG,
                  DEINTERLEAVE, NO_END, BAD_TRANS, BAD_ALIAS, BAD_BOUND, CONFLICT, OVERLAP} test_t;
    test_t scenario;
    logic [1:0] ram_rresp, ram_bresp;
    axi_memory_model #(.WRITE_DATA_WIDTH(64)) ram (
        .m_axi_rresp(ram_rresp), .m_axi_bresp(ram_bresp), .*
    );
    assign m_axi_rresp = scenario == LOAD_ERR && ram.rd_addr == 64'(SRC)+8 ? 2'b10 : ram_rresp;
    assign m_axi_bresp = scenario == STORE_ERR ? 2'b10 : ram_bresp;

    // Count bytes by address phase, allowing the DMA to split bursts.
    int code_read, cfg_read, src_read, a_read, b_read, stored, c_written;
    logic saw_fault, saw_overlap;
    always @(posedge clk) begin
        if (reset || start) begin
            code_read <= 0; cfg_read <= 0;
            src_read <= 0; a_read <= 0; b_read <= 0; stored <= 0; c_written <= 0;
            saw_fault <= 0; saw_overlap <= 0;
        end else begin
            if (m_axi_arvalid && m_axi_arready) begin
                int bytes;
                bytes = (int'(m_axi_arlen)+1)*8;
                case (int'(m_axi_araddr))
                    CODE+code_read: code_read <= code_read+bytes;
                    CFG+cfg_read: cfg_read <= cfg_read+bytes;
                    SRC+src_read: begin
                        src_read <= src_read+bytes;
                        if (dut.executor_busy) saw_overlap <= 1;
                    end
                    A+a_read: a_read <= a_read+bytes;
                    B+b_read: b_read <= b_read+bytes;
                    default: $fatal(1, "Unexpected or duplicated read %h", m_axi_araddr);
                endcase
            end
            if (m_axi_awvalid && m_axi_awready) begin
                int bytes;
                bytes = (int'(m_axi_awlen)+1)*8;
                if (int'(m_axi_awaddr) == OUT+stored) stored <= stored+bytes;
                else if ((scenario inside {OVERLAP,CONFLICT}) && int'(m_axi_awaddr) >= C &&
                         int'(m_axi_awaddr)+bytes <= C+M*N*4) c_written <= c_written+bytes;
                else $fatal(1, "Unexpected or duplicated write %h", m_axi_awaddr);
            end
            if ((m_axi_rvalid && m_axi_rready && m_axi_rresp != 0) ||
                (m_axi_bvalid && m_axi_bready && m_axi_bresp != 0)) saw_fault <= 1;
        end
    end

    task automatic emit(input logic [7:0] op, input logic [7:0] mode=0,
                        input logic [63:0] src=0, input logic [63:0] dst=0,
                        input logic [31:0] nbytes=0);
        logic [255:0] words;
        words = {32'd0,nbytes,dst,src,24'd0,mode,24'h4e5001,op};
        for (int i=0; i<8; i++) ram.mem[CODE/4+int'(desc_count)*8+i] = words[32*i+:32];
        desc_count++;
    endtask

    function automatic int signed byte_at(input int addr);
        return int'($signed(ram.mem[addr/4][8*(addr%4)+:8]));
    endfunction

    task automatic run_case(input test_t which);
        descriptor_t cfg;
        logic bad, moves, matrix;
        logic [63:0] target;
        scenario = which;
        bad = which inside {LOAD_ERR, STORE_ERR, WRONG_CFG, NO_END, BAD_TRANS, BAD_ALIAS, BAD_BOUND};
        matrix = which inside {OVERLAP,CONFLICT};
        target = which == CONFLICT ? 0 : 8192;
        moves = which inside {LOAD_ERR, STORE_ERR, TRANSPOSE, INTERLEAVE, DEINTERLEAVE, CONFLICT, OVERLAP};
        desc_count = 0;
        // Vary the source between restarts to catch stale L1M data.
        for (int i=0; i<BYTES; i++) begin
            ram.mem[SRC/4+i/4][8*(i%4)+:8] = 8'(i*37+int'(which)*17);
            ram.mem[OUT/4+i/4] = 'hdeadbeef;
        end
        cfg='0; cfg.opcode=OP_GEMM; cfg.m=M; cfg.n=N; cfg.k=K;
        cfg.a_base=LOCAL; cfg.b_base=LOCAL+4096; cfg.c_base=64'(C);
        cfg.a_stride=K; cfg.b_stride=K; cfg.c_stride=4*N;
        if (which == BAD_ALIAS) cfg.a_base=cfg.c_base;
        if (which == BAD_BOUND) cfg.c_base=LOCAL+65528;
        for (int i=0; i<16; i++) ram.mem[CFG/4+i] = cfg[32*i+:32];
        case (which)
            WRONG_CFG: emit(I_ADD,0,64'(CFG));
            NO_END: emit(I_WAIT,15);
            BAD_TRANS: emit(I_TRANS,1,0,32,BYTES); // overlapping regions
            BAD_ALIAS, BAD_BOUND: emit(I_MATRIX,0,64'(CFG));
            OVERLAP, CONFLICT: begin
                emit(I_LOAD,0,64'(A),0,M*K);
                emit(I_LOAD,0,64'(B),4096,N*K);
                emit(I_WAIT,1);
                emit(I_MATRIX,0,64'(CFG));
                emit(I_LOAD,0,64'(SRC),target,BYTES);
                emit(I_WAIT,9);
                emit(I_STORE,0,target,64'(OUT),BYTES);
            end
            default: begin
                emit(I_LOAD,0,64'(SRC),0,BYTES);
                emit(I_WAIT,1);
                if (which inside {LOAD_ERR,STORE_ERR}) emit(I_STORE,0,0,64'(OUT),BYTES);
                else begin
                    emit(I_TRANS,which==TRANSPOSE ? 8'd1 : which==INTERLEAVE ? 8'd2 : 8'd3,
                         0,4096,BYTES);
                    emit(I_WAIT,15);
                    emit(I_STORE,0,4096,64'(OUT),BYTES);
                end
            end
        endcase
        if (which != NO_END) emit(I_END);
        start=1;
        @(negedge clk);
        start=0;
        while (!done) @(negedge clk);
        if (busy || error !== bad || ram.rd_active || ram.wr_active || m_axi_rvalid || m_axi_bvalid ||
            m_axi_arvalid || m_axi_awvalid || m_axi_wvalid)
            $fatal(1,"%s did not drain correctly, busy=%b error=%b",which.name(),busy,error);
        if ((!bad && code_read != int'(desc_count)*32) || code_read > int'(desc_count)*32 ||
            cfg_read != ((which inside {OVERLAP, CONFLICT, WRONG_CFG, BAD_ALIAS, BAD_BOUND}) ? 64 : 0))
            $fatal(1,"%s unexpected instruction/config fetch %0d/%0d",which.name(),code_read,cfg_read);
        if (saw_fault !== (which inside {LOAD_ERR, STORE_ERR}) ||
            src_read != (moves ? BYTES : 0) || stored != (moves && which!=LOAD_ERR ? BYTES : 0) ||
            a_read != (matrix ? M*K : 0) || b_read != (matrix ? N*K : 0) ||
            c_written != (matrix ? M*N*4 : 0))
            $fatal(1,"%s unexpected traffic, src=%0d dst=%0d A=%0d B=%0d C=%0d fault=%b",
                   which.name(),src_read,stored,a_read,b_read,c_written,saw_fault);

        if (!bad) for (int i=0; i<BYTES; i++) begin
            int j;
            case (which)
                TRANSPOSE: j = i/64*64 + (i%8)*8 + (i%64)/8;
                INTERLEAVE: j = i/32*32 + (i/4%2)*16 + (i%32)/8*4 + i%4;
                DEINTERLEAVE: j = i/32*32 + (i/4%4)*8 + (i/16%2)*4 + i%4;
                default: j=i;
            endcase
            if (byte_at(OUT+i) !== byte_at(SRC+j))
                $fatal(1,"%s dst[%0d] differs from src[%0d]",which.name(),i,j);
        end
        if (matrix) begin
            if (saw_overlap !== (which==OVERLAP)) $fatal(1,"Unexpected LOAD/GEMM concurrency");
            for (int r=0; r<M; r++) for (int c=0; c<N; c++) begin
                int sum;
                sum=0;
                for (int k=0; k<K; k++) sum += byte_at(A+r*K+k)*byte_at(B+c*K+k);
                if (ram.mem[C/4+r*N+c] !== sum)
                    $fatal(1,"C[%0d,%0d]=%h expected %h",r,c,ram.mem[C/4+r*N+c],sum);
            end
        end
        $display("PASS program %s",which.name());
    endtask

    initial begin
        desc_base=64'(CODE); desc_count=0;
        for (int i=0; i<M*K; i++) ram.mem[A/4+i/4][8*(i%4)+:8] = 8'(i%13-6);
        for (int i=0; i<N*K; i++) ram.mem[B/4+i/4][8*(i%4)+:8] = 8'(i%11-5);
        for (int i=0; i<M*N; i++) ram.mem[C/4+i] = 'hdeadbeef;
        repeat (5) @(negedge clk);
        reset=0;
        for (int i=int'(LOAD_ERR); i<=int'(OVERLAP); i++) run_case(test_t'(i));
        $display("PASS program_npu_tb");
        $finish;
    end
    initial #10000000 $fatal(1,"Program timeout in %s",scenario.name());
endmodule
`endif
