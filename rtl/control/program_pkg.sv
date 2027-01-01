`ifdef NPU_PROGRAM
// Byte opcodes of the native FlexCross program. Each instruction is 32 B.
package program_pkg;
    localparam logic [7:0] I_LOAD   = 8'h01, I_STORE = 8'h02, I_TRANS = 8'h03,
                           I_WAIT   = 8'h04, I_MATRIX = 8'h10, I_ADD = 8'h11,
                           I_POOL   = 8'h12, I_GEMV = 8'h13, I_END = 8'hff;
    typedef struct packed {
        logic [7:0] opcode, mode;
        logic [63:0] src, dst;
        logic [31:0] nbytes;
    } move_t;
endpackage
`endif
