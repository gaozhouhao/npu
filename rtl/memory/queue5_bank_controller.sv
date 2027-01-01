`ifdef NPU_QUEUE5
// Pin the resident physical bank between uses. Returning it to READY
// would let a lower numbered, prefetched bank win the next grant.
module queue5_bank_controller #(
    parameter int BUFFER_COUNT = 1
) (
    input logic clk,
    input logic reset, planned,
    input logic load_req,
    output logic load_grant,
    output logic load_bank,
    input logic load_done,
    input logic compute_req,
    output logic compute_grant,
    output logic compute_bank,
    input logic compute_done,
    input logic release_bank
);
    logic retained;
    wire pin = planned && !release_bank;
    wire grant;
    operand_bank_controller #(.BUFFER_COUNT(BUFFER_COUNT)) banks (
        .compute_req(compute_req && !retained), .compute_grant(grant),
        .compute_done(compute_done && !pin), .*
    );
    assign compute_grant = retained ? compute_req : grant;
    always_ff @(posedge clk) begin
        if (reset) retained <= 0;
        else if (compute_done) retained <= pin;
        else if (compute_grant) retained <= 0;
    end
endmodule
`endif
