// OP_ADD keeps its encoding. Bits [5:1] select a VAE operation, bit 0
// retains the original fused output ReLU. All lengths are in elements.
package vae_pkg;
    typedef enum logic [4:0] {
        ADD, SUB, MUL, MAXIMUM, MINIMUM, RELU, CLAMP, ABS, REQUANT,
        HADD, HSUB, HMUL, H2I, I2H, QUANT, DEQUANT, HEXP, HRECIP,
        HRMAX, HRMIN, HRSUM, HSUB_SCALAR, HMUL_SCALAR, HADD_SCALAR
    } op_t;

    function automatic logic binary_op(input logic [4:0] op);
        return op <= MINIMUM || (op >= HADD && op <= HMUL);
    endfunction
    function automatic logic scaled(input logic [4:0] op);
        return op <= MUL || op == REQUANT;
    endfunction
    function automatic logic has_params(input logic [4:0] op);
        return scaled(op) || op == CLAMP || op == QUANT || op == DEQUANT;
    endfunction
    function automatic logic special_op(input logic [4:0] op);
        return op == HEXP || op == HRECIP;
    endfunction
    function automatic logic reduction(input logic [4:0] op);
        return op >= HRMAX && op <= HRSUM;
    endfunction
    function automatic logic broadcast(input logic [4:0] op);
        return op >= HSUB_SCALAR && op <= HADD_SCALAR;
    endfunction
    function automatic logic length_ok(input logic [4:0] op, input logic [31:0] m);
        return m != 0 && m[1:0] == 0 && (!reduction(op) || m <= 65504);
    endfunction
    function automatic logic half_in(input logic [4:0] op);
        return (op >= HADD && op <= H2I) || op == QUANT ||
               special_op(op) || reduction(op) || broadcast(op);
    endfunction
    function automatic logic half_out(input logic [4:0] op);
        return (op >= HADD && op <= HMUL) || op == I2H || op == DEQUANT ||
               special_op(op) || reduction(op) || broadcast(op);
    endfunction
    function automatic logic encoding_ok(input logic [23:0] flags,
                                          input logic [63:0] b, p);
        logic [4:0] op;
        op = flags[5:1];
        return flags[23:6] == 0 && op <= HADD_SCALAR && (!flags[0] || scaled(op)) &&
               (binary_op(op) || broadcast(op) || b == 0) && (has_params(op) || p == 0);
    endfunction

    typedef struct packed {
        logic req_ready;
        logic tvalid;
        logic [255:0] tdata;
        logic tlast;
        logic error;
    } rd_ret_t;
    typedef struct packed {
        logic req_valid;
        logic [63:0] req_addr;
        logic [31:0] req_bytes;
        logic tvalid;
        logic [255:0] tdata;
        logic [31:0] tkeep;
        logic tlast;
        logic rsp_ready;
    } wr_cmd_t;
endpackage
