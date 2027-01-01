`timescale 1ns/1ps
module queue5_tb;
    import npu_idma_pkg::*;
    logic clk=0, reset=1, start=0, host=1;
    always #5 clk=~clk;
    logic [63:0] base;
    logic [31:0] count;
    wire done, error, arst, init_error;
    rd_cmd_t host_rd;
    wide_read_t host_resp;
    wide_write_t host_wr;
    wr_ret_t host_ack;
    wire [63:0] araddr, awaddr;
    wire [7:0] arlen, awlen;
    wire arid, arvalid, rready, arready, rvalid, rlast, rid;
    wire [255:0] rdata, wdata;
    wire [1:0] rresp, awburst, bresp;
    wire awid, awvalid, wvalid, wlast, bready, awready, wready, bvalid, bid;
    wire [2:0] awsize;
    wire [31:0] wstrb;
    queue5_recovery_top dut (.*);
    litedram_core ddr (
        .clk, .user_clk(), .user_rst(arst), .init_done(),
        .wb_ctrl_ack(), .wb_ctrl_dat_r(), .wb_ctrl_err(), .init_error, .sim_trace(0),
        .wb_ctrl_adr(0), .wb_ctrl_dat_w(0), .wb_ctrl_cyc(0), .wb_ctrl_stb(0), .wb_ctrl_we(0),
        .wb_ctrl_sel(0), .wb_ctrl_cti(0), .wb_ctrl_bte(0),
        .user_port_npu_awid(awid), .user_port_npu_awaddr(awaddr[29:0]),
        .user_port_npu_awlen(awlen), .user_port_npu_awsize(awsize),
        .user_port_npu_awburst(awburst), .user_port_npu_awvalid(awvalid),
        .user_port_npu_awready(awready), .user_port_npu_wdata(wdata),
        .user_port_npu_wstrb(wstrb), .user_port_npu_wlast(wlast),
        .user_port_npu_wvalid(wvalid), .user_port_npu_wready(wready), .user_port_npu_bid(bid),
        .user_port_npu_bready(bready), .user_port_npu_bvalid(bvalid), .user_port_npu_bresp(bresp),
        .user_port_npu_arid(arid), .user_port_npu_araddr(araddr[29:0]),
        .user_port_npu_arlen(arlen), .user_port_npu_arsize(5), .user_port_npu_arburst(1),
        .user_port_npu_arvalid(arvalid), .user_port_npu_arready(arready),
        .user_port_npu_rid(rid), .user_port_npu_rdata(rdata), .user_port_npu_rresp(rresp),
        .user_port_npu_rlast(rlast), .user_port_npu_rready(rready), .user_port_npu_rvalid(rvalid)
    );
    logic [255:0] image [65536], expected [65536];
    int words, cycles=0, p1=0, p3=0, l1read=0, l1write=0, tasks=0;
    int p2=0, p5=0, moves=0, overlap=0;
    logic main_active, add_active;
    always @(posedge clk) if (reset) begin
        cycles<=0; p1<=0; p3<=0; l1read<=0; l1write<=0; tasks<=0;
        p2<=0; p5<=0; moves<=0; overlap<=0;
        main_active<=0; add_active<=0;
    end else if (!host) begin
        cycles <= cycles+1;
        tasks <= tasks + int'(dut.launch) + int'(dut.add_launch);
        if (dut.move_done) moves <= moves+1;
        if (dut.main_done) main_active <= 0;
        if (dut.vdone) add_active <= 0;
        if (dut.launch) main_active <= 1;
        if (dut.add_launch) add_active <= 1;
        if (main_active && add_active) overlap <= overlap+1;
        if ($test$plusargs("TRACE")) begin
            if (dut.launch)
                $display("launch %d op %d flags %x plan %x",cycles,dut.cmd.opcode,dut.cmd.flags,dut.plan);
            if (dut.add_launch)
                $display("add_launch %d flags %x",cycles,dut.add_cmd.flags);
        end
        // P2 also transports instruction fetches. Count only POOL replies.
        if (dut.pool && dut.main_resp.tvalid && dut.main_rd.tready) p2 <= p2+1;
        if (dut.bus.ov[5] && dut.bus.ore[5]) p5 <= p5+1;
        if (dut.bus.ov[1] && dut.bus.ore[1]) p1 <= p1+1;
        if (dut.bus.ov[3] && dut.bus.ore[3]) p3 <= p3+1;
        if (dut.bus.iv[4] && dut.bus.ir[4]) l1read <= l1read+1;
        if (dut.bus.ov[4] && dut.bus.ore[4]) l1write <= l1write+1;
        if (dut.mrd.req_valid && dut.cmd.flags[1] && dut.mrd.req_addr==dut.cmd.param_base)
            assert (dut.mrd.req_bytes==(dut.cmd.flags[3] ? 16 : 8));
        if (awvalid) assert (awsize==5 && awaddr<64'(words)*32);
        if (arvalid) assert (araddr<64'(words)*32);
        if (error) $fatal(1,"program error at cycle %d",cycles);
    end
    initial begin
        #3000000;
        $fatal(1,"timeout host=%d cycles=%d tasks=%d p1=%d p3=%d read=%d wr=%d",host,cycles,tasks,p1,p3,arvalid,awvalid);
    end
    task automatic run_image(input string prefix);
        if (words<=0 || words>65536) $fatal(1,"bad image size");
        $readmemh({prefix,"input.hex"},image,0,words-1);
        $readmemh({prefix,"expected.hex"},expected,0,words-1);
        reset=1;
        host_rd='0;
        host_wr='0;
        repeat(64) @(negedge clk);
        if (arst || init_error || $bits(ddr.user_port_npu_wdata)!=256 ||
            $bits(ddr.user_port_npu_rdata)!=256 || $bits(ddr.soc_litedramcore_interface_wdata)!=256 ||
            $bits(ddr.soc_litedramcore_interface_rdata)!=256 ||
            $bits(dut.bus.fabric.mem_wr.tdata)!=256 || $bits(dut.bus.fabric.rd_ack.tdata)!=256 ||
            $bits(dut.bus.crossbar.in_data[0])!=320 || $bits(dut.vwr.tdata)!=256)
            $fatal(1,"incorrect data path");
        reset=0;
        @(negedge clk);
        host_wr.req_valid=1;
        host_wr.req_bytes=words*32;
        do @(posedge clk); while (!host_ack.req_ready);
        @(negedge clk);
        host_wr.req_valid=0;
        for (int i=0;i<words;i++) begin
            host_wr.tvalid=1;
            host_wr.tdata=image[i];
            host_wr.tkeep='1;
            host_wr.tlast=i==words-1;
            do @(posedge clk); while (!host_ack.tready);
            @(negedge clk);
        end
        host_wr.tvalid=0;
        host_wr.rsp_ready=1;
        do @(posedge clk); while (!host_ack.rsp_valid);
        if (host_ack.rsp_error) $fatal(1,"image upload");
        @(negedge clk); host_wr='0;
        repeat(24) @(negedge clk);
        host=0; start=1;
        @(negedge clk); start=0;
        do @(negedge clk); while (!done && !error);
        if (error) $fatal(1,"dispatch failed cycle %d tasks=%d",cycles,tasks);
        host=1;
        repeat(24) @(negedge clk);
        host_rd.req_valid=1;
        host_rd.req_bytes=words*32;
        do @(posedge clk); while (!host_resp.req_ready);
        @(negedge clk); host_rd.req_valid=0;
        for (int i=0;i<words;i++) begin
            host_rd.tready=1;
            do @(posedge clk); while (!host_resp.tvalid);
            if (host_resp.error || host_resp.tlast!=(i==words-1) ||
                host_resp.tkeep!='1 || host_resp.tdata!==expected[i])
                $fatal(1,"DDR at byte %h got=%x expected=%x",32*i,host_resp.tdata,expected[i]);
            @(negedge clk);
        end
        $display("PASS DDR256 XBAR256 L1M256 bytes=%0d cycles=%0d tasks=%0d P1=%0d P2=%0d P3=%0d P5=%0d L1R=%0d L1W=%0d moves=%0d overlap=%0d",
                 words*32,cycles,tasks,p1,p2,p3,p5,l1read,l1write,moves,overlap);
    endtask
    initial begin
        int fd;
        string name;
        if ($test$plusargs("BATCH")) begin
            fd=$fopen("batch.txt","r");
            if (!fd) $fatal(1,"no batch file");
            while ($fscanf(fd,"%s %h %d %d",name,base,count,words)==4) begin
                $display("CASE %s",name);
                run_image({name,"/"});
            end
            $fclose(fd);
        end else begin
            if (!$value$plusargs("WORDS=%d",words) || !$value$plusargs("BASE=%h",base) ||
                !$value$plusargs("COUNT=%d",count)) $fatal(1,"bad args");
            run_image("");
        end
        $finish;
    end
endmodule
