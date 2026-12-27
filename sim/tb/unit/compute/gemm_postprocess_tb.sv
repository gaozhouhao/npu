`timescale 1ns/1ps

module gemm_postprocess_tb;
    localparam int unsigned LANES = 4;
    localparam int unsigned ACC_WIDTH = 32;
    logic bias_en, requant_en, relu_en;
    logic [31:0] multiplier [LANES];
    logic [5:0] shift [LANES];
    logic signed [7:0] data_out_int8 [LANES];
    logic signed [ACC_WIDTH-1:0] data_in [LANES], bias [LANES], data_out [LANES];

    gemm_postprocess #(.LANES(LANES), .ACC_WIDTH(ACC_WIDTH)) u_dut (
        .bias_en, .data_in, .bias, .data_out_int32(data_out), .data_out_int8,
        .requant_en, .relu_en, .multiplier, .shift, .output_zero_point(8'sd0)
    );

    task automatic check_bias(input bit enable);
        logic signed [ACC_WIDTH-1:0] expected;
        bias_en = enable;
        #1;
        for (int lane = 0; lane < LANES; lane++) begin
            expected = enable ? data_in[lane] + bias[lane] : data_in[lane];
            if (data_out[lane] !== expected)
                $fatal(1, "Bias enable=%b lane %0d got %0d expected %0d",
                       enable, lane, data_out[lane], expected);
        end
    endtask

    initial begin
        requant_en = 0;
        relu_en = 0;
        multiplier = '{default: 1};
        shift = '{default: 0};
        data_in = '{100, -200, 3000, -4000};
        bias = '{10, 20, -30, -40};

        check_bias(0);
        check_bias(1);
        bias = '{default: 0};
        check_bias(1);

        requant_en = 1;
        #1;
        if (data_out_int8[0] !== 8'sd100 || data_out_int8[1] !== -8'sd128 ||
            data_out_int8[2] !== 8'sd127 || data_out_int8[3] !== -8'sd128)
            $fatal(1, "INT8 saturation mismatch");
        relu_en = 1;
        #1;
        if (data_out_int8[1] !== 8'sd0 || data_out_int8[3] !== 8'sd0)
            $fatal(1, "ReLU mismatch");
        data_in[0] = 7;
        data_in[1] = -7;
        shift[0] = 1;
        shift[1] = 1;
        relu_en = 0;
        #1;
        if (data_out_int8[0] !== 8'sd4 || data_out_int8[1] !== -8'sd4)
            $fatal(1, "Signed ties-away rounding mismatch");
        $display("TEST_PASS gemm_postprocess_tb");
        $finish;
    end
endmodule
