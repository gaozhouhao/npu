`timescale 1ns/1ps
// Independent probe of the recovered simulation core. No NPU wrapper.
module litedram256_probe;
  logic clk=0, arst, init_error;
  always #5 clk=~clk;
  logic awvalid=0, awready, wvalid=0, wready, wlast=0, bvalid, bready=0;
  logic arvalid=0, arready, rvalid, rready=0, rlast;
  logic [1:0] rresp, bresp;
  logic [255:0] rd, data;
  logic [31:0] mask;
  litedram_core u(.clk, .user_rst(arst), .init_error, .sim_trace(0),
   .wb_ctrl_adr(0), .wb_ctrl_dat_w(0), .wb_ctrl_cyc(0), .wb_ctrl_stb(0), .wb_ctrl_we(0),
   .wb_ctrl_sel(0), .wb_ctrl_cti(0), .wb_ctrl_bte(0),
   .user_port_npu_awid(0), .user_port_npu_awaddr(30'h1000), .user_port_npu_awlen(3),
   .user_port_npu_awsize(5), .user_port_npu_awburst(1), .user_port_npu_awvalid(awvalid),
   .user_port_npu_awready(awready), .user_port_npu_wdata(data), .user_port_npu_wstrb(mask),
   .user_port_npu_wlast(wlast), .user_port_npu_wvalid(wvalid), .user_port_npu_wready(wready),
   .user_port_npu_bready(bready), .user_port_npu_bvalid(bvalid), .user_port_npu_bresp(bresp),
   .user_port_npu_arid(0), .user_port_npu_araddr(30'h1000), .user_port_npu_arlen(3),
   .user_port_npu_arsize(5), .user_port_npu_arburst(1), .user_port_npu_arvalid(arvalid),
   .user_port_npu_arready(arready), .user_port_npu_rdata(rd), .user_port_npu_rresp(rresp),
   .user_port_npu_rlast(rlast), .user_port_npu_rready(rready), .user_port_npu_rvalid(rvalid));
  logic [255:0] expected [4];
  initial begin
    #200000; $fatal(1,"timeout");
  end
  initial begin
    repeat(64) @(negedge clk);
    if(arst || init_error || $bits(u.user_port_npu_wdata)!=256 ||
       $bits(u.user_port_npu_rdata)!=256 || $bits(u.soc_litedramcore_interface_wdata)!=256 ||
       $bits(u.soc_litedramcore_interface_rdata)!=256) $fatal(1,"wrong core");
    for (int pass=0;pass<2;pass++) begin
      awvalid=1;
      do @(posedge clk); while(!awready);
      @(negedge clk); awvalid=0;
      for(int i=0;i<4;i++) begin
        mask=pass==0 ? '1 : (32'h55555555 << (i%2));
        for(int j=0;j<32;j++) begin
          data[8*j+:8]=8'(32*i+j+128*pass);
          if(mask[j]) expected[i][8*j+:8]=data[8*j+:8];
        end
        wlast=i==3; wvalid=1;
        do @(posedge clk); while(!wready);
        @(negedge clk);
      end
      wvalid=0; bready=1;
      do @(posedge clk); while(!bvalid);
      if(bresp!=0) $fatal(1,"B error");
      @(negedge clk); bready=0;
      repeat(32) @(negedge clk);
      arvalid=1;
      do @(posedge clk); while(!arready);
      @(negedge clk); arvalid=0; rready=1;
      for(int j=0;j<4;j++) begin
        do @(posedge clk); while(!rvalid);
        if(rresp!=0 || rlast!=(j==3) || rd!==expected[j]) $fatal(1,"read mismatch %d %d",pass,j);
      end
      @(negedge clk); rready=0;
    end
    $display("PASS independent LiteDRAM AXI256 + native256, 2x4 beats, 32 byte strobes");
    $finish;
  end
endmodule
