module matrix_tb;
    import npu_idma_pkg::*;
    import npu_command_pkg::*;
    rd_cmd_t rd;
    wide_read_t resp;
    wide_write_t wr;
    wr_ret_t ack;
    descriptor_t cmd;
    logic [95:0] plan;
    logic clk=0, reset=1, start=0, done,error;
    queue5_matrix dut (.gemv_req('0),.gemv_a_data(),.gemv_b_data(),.*);
    always #1 clk=~clk;
    logic [7:0] buffer[0:65535], expected[0:65535];
    int left=0,tgt=0,addr=0,cycles=0;
    logic writing=0,writing_done=0;
    always_comb begin
        ack='0;
        ack.req_ready=!writing && !writing_done;
        ack.tready=writing;
        ack.rsp_valid=writing_done;
        resp='0;
        resp.req_ready=left==0 && cycles%5!=4;
        resp.tvalid=left>0 && cycles%7!=3;
        resp.tlast=left<=32;
        for(int i=0;i<32;i++) begin
            resp.tkeep[i]=i<left;
            resp.tdata[i*8+:8]=buffer[16'(addr+i)];
        end
    end
    always_ff @(posedge clk) begin
        cycles<=cycles+1;
        if(cycles>500000) $fatal(1,"timeout");
        if (rd.req_valid && resp.req_ready) begin
            left<=rd.req_bytes;
            addr<=int'(rd.req_addr);
            assert(rd.req_bytes>0 && (!rd.req_addr[63] || rd.req_addr[1:0]==0 && rd.req_bytes[1:0]==0));
        end else if (resp.tvalid && rd.tready) begin
            left<=resp.tlast ? 0 : left-32;
            addr<=addr+32;
        end
        if (wr.req_valid && ack.req_ready) begin
            writing<=1;
            tgt<=int'(wr.req_addr);
        end
        if (wr.tvalid && ack.tready) begin
             writing<=0;
             writing_done<=1;
             for(int i=0;i<32;i++) if(wr.tkeep[i]) buffer[16'(tgt+i)]<=wr.tdata[i*8+:8];
        end
        if (ack.rsp_valid && wr.rsp_ready) writing_done<=0;
    end
    logic [607:0] inst[0:99];
    integer ncase;
    initial begin
        if (!$value$plusargs("ncase=%d",ncase)) $fatal;
        $readmemh("inst.hex",inst);
        repeat(3) @(negedge clk);
        reset=0;
        for (int t=0; t<ncase; t++) begin
            $readmemh($sformatf("in%0d.hex",t),buffer);
            $readmemh($sformatf("out%0d.hex",t),expected);
            {plan,cmd}=inst[t];
            start=1;
            @(negedge clk);
            start=0;
            while(!done) @(negedge clk);
            if(error) $fatal(1,"err t=%0d",t);
            for (int i=0;i<65536;i++)
                if(buffer[i]!=expected[i]) $fatal(1,"mismatch t=%0d pos=%0d got=%0d expected=%0d",t,i,$signed(buffer[i]),$signed(expected[i]));
            $display("PASS t=%0d cycles=%0d",t,cycles);
            repeat(3) @(negedge clk);
        end
        $finish;
    end
endmodule
