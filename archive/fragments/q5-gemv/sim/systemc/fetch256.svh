    // Narrow descriptor/quantization reader on the native AXI256 mux.
    // Hold one physical beat until the consumer takes its last 64-bit slice.
    wire [63:0] wide_araddr = {compat_araddr[63:5],5'b0};
    wire [7:0] wide_arlen = 8'((9'(compat_arlen)+9'(compat_araddr[4:3])) >> 2);
    wire [2:0] wide_arsize = 5;
    logic [255:0] wide_rdata;
    logic wide_rlast;
    logic [1:0] slice_q;
    logic [7:0] fetch_left_q;
    assign compat_rdata = wide_rdata[64*slice_q+:64];
    assign compat_rlast = fetch_left_q == 0;
    wire wide_rready = compat_rready && (&slice_q || compat_rlast);
    always @(posedge clk) begin
        if (reset) begin
            slice_q <= 0;
            fetch_left_q <= 0;
        end else if (compat_arvalid && compat_arready) begin
            slice_q <= compat_araddr[4:3];
            fetch_left_q <= compat_arlen;
        end else if (compat_rvalid && compat_rready) begin
            if (wide_rready) assert (wide_rlast == compat_rlast);
            slice_q <= slice_q+1'b1;
            fetch_left_q <= fetch_left_q-1'b1;
        end
    end
