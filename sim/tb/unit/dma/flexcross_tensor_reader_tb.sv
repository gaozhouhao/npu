`timescale 1ns/1ps
`ifdef NPU_FLEXCROSS
module flexcross_tensor_reader_tb;
    logic clk = 0, reset = 1, busy;
    logic [1:0] job_dest, dest;
    npu_idma_pkg::rd_cmd_t job, segment;
    npu_idma_pkg::rd_ret_t result, response;
    npu_idma_pkg::tensor_shape_t shape;
    flexcross_tensor_reader dut (.*);
    always #5 clk = ~clk;

    assert property (@(posedge clk) disable iff (reset)
        segment.req_valid && !response.req_ready |=>
        segment.req_valid && $stable({segment.req_addr,segment.req_bytes,dest}));
    assert property (@(posedge clk) disable iff (reset)
        result.tvalid && !job.tready |=>
        result.tvalid && $stable({result.tdata,result.tlast,result.error,dest}));

    // Model the logical side of the aligner. Each segment ends on its own
    // beat, even when only the lower four bytes of that beat are used.
    task automatic check_job(input logic [1:0] port, input logic [63:0] base,
                             input int rows, planes, bytes, fail_segment);
        int issued, sent, received, beats, segments, req_hold, tail_hold;
        bit accepted, active;
        logic [63:0] expected_addr;
        beats = (bytes+7)/8;
        segments = fail_segment < 0 ? rows*planes : fail_segment+1;
        issued = 0; sent = 0; received = 0;
        accepted = 0; active = 0; req_hold = 2; tail_hold = 3;
        while (received < segments*beats) begin
            @(negedge clk);
            // Change every command field after acceptance to expose live
            // routing or address-generation dependencies on the next job.
            job.req_valid = !accepted;
            job.req_addr = accepted ? '0 : base;
            job.req_bytes = accepted ? 32'd4 : bytes;
            job_dest = accepted ? (port == 1 ? 2'd3 : 2'd1) : port;
            shape.rows = accepted ? 1 : rows;
            shape.stride = accepted ? 0 : 64'd64;
            shape.planes = accepted ? 1 : planes;
            shape.plane_stride = accepted ? 0 : 64'd512;
            job.tready = received+1 != segments*beats || tail_hold == 0;
            response.req_ready = !active && req_hold == 0;
            response.tvalid = active;
            response.tdata = 64'(sent+1);
            response.tlast = active && (sent+1)%beats == 0;
            response.error = response.tlast && issued-1 == fail_segment;
            @(posedge clk);
            if (accepted && (!busy || dest !== port))
                $fatal(1, "Tensor ownership lost on port %0d", port);
            if (job.req_valid && result.req_ready) accepted = 1;
            if (segment.req_valid) begin
                expected_addr = base + 64'(issued/rows)*512 + 64'(issued%rows)*64;
                if (issued >= segments || dest !== port ||
                    segment.req_addr !== expected_addr || segment.req_bytes !== bytes)
                    $fatal(1, "Unexpected segment %0d at %h on port %0d", issued, segment.req_addr, dest);
                if (req_hold > 0) req_hold--;
                if (response.req_ready) begin
                    if (!accepted) $fatal(1, "Segment accepted without a job");
                    issued++;
                    active = 1;
                    req_hold = 2;
                end
            end
            if (response.tvalid && segment.tready) begin
                sent++;
                if (response.tlast) active = 0;
            end
            if (result.tvalid) begin
                if (result.tdata !== 64'(received+1) ||
                    result.tlast !== (received+1 == segments*beats) ||
                    result.error !== (fail_segment >= 0 && received+1 == segments*beats))
                    $fatal(1, "Unexpected tensor output at beat %0d", received);
                if (job.tready) received++;
                else tail_hold--;
            end
        end
        if (active || sent != received || issued != segments || tail_hold != 0)
            $fatal(1, "Incomplete tensor transfer");
    endtask

    // First reject an empty job. Then read the last valid word in the
    // address space and reject the second row before it wraps to zero.
    task automatic check_fault(input bit wrap);
        @(negedge clk);
        job_dest = 2'd2;
        shape = npu_idma_pkg::LINEAR;
        shape.rows = wrap ? 2 : 0;
        shape.stride = 8;
        job.req_addr = 64'hffff_ffff_ffff_fff8;
        job.req_bytes = 8;
        job.req_valid = 1;
        job.tready = 0;
        response = '0;
        response.req_ready = 1;
        @(posedge clk);
        if (!result.req_ready || segment.req_valid !== wrap)
            $fatal(1, "Unexpected acceptance of first segment");
        @(negedge clk);
        job.req_valid = 0;
        job_dest = 1;
        if (wrap) begin
            job.tready = 1;
            response.tvalid = 1;
            response.tlast = 1;
            @(posedge clk);
            if (!segment.tready || !result.tvalid || result.tlast || result.error)
                $fatal(1, "Legal first row rejected");
            @(negedge clk);
            response.tvalid = 0;
            response.tlast = 0;
            job.tready = 0;
            @(posedge clk);
            if (segment.req_valid) $fatal(1, "Wrapped address reached iDMA");
        end
        repeat (2) begin
            @(posedge clk);
            if (!busy || dest != 2 || segment.req_valid ||
                !result.tvalid || !result.tlast || !result.error)
                $fatal(1, "Invalid job lost its terminal error");
        end
        @(negedge clk);
        job.tready = 1;
        @(posedge clk);
    endtask

    initial begin
        job = '0; shape = '0; response = '0; job_dest = 0;
        repeat (3) @(negedge clk);
        reset = 0;
        check_job(2, 64'h1_0000_0ffc, 3, 2, 12, -1);
        check_job(1, 64'h2_0000_1000, 4, 1, 16,  1);
        check_fault(0);
        check_fault(1);
        check_job(3, 64'h3_0000_0004, 1, 1,  4, -1);
        check_job(1, 64'h4_0000_0020, 4, 1, 24, -1);
        @(negedge clk);
        job = '0; response = '0;
        @(posedge clk);
        if (busy || segment.req_valid || result.tvalid) $fatal(1, "Tensor reader failed to drain");
        $display("TEST_PASS flexcross_tensor_reader_tb");
        $finish;
    end
    initial #20000 $fatal(1, "Tensor reader timeout");
endmodule
`endif
