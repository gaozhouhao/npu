// Native client ports. req_bytes is a logical byte count, independent of
// AXI burst limits. A stream starts at byte lane 0 even for an offset address.
package npu_idma_pkg;
    typedef struct packed {
        logic req_valid;
        logic [63:0] req_addr;
        logic [31:0] req_bytes;
        logic tready;
    } rd_cmd_t;
    typedef struct packed {
        logic req_ready;
        logic tvalid;
        logic [63:0] tdata;
        logic tlast;
        logic error;
    } rd_ret_t;
    typedef struct packed {
        logic req_valid;
        logic [63:0] req_addr;
        logic [31:0] req_bytes;
        logic tvalid;
        logic [63:0] tdata;
        logic [7:0] tkeep;
        logic tlast;
        logic rsp_ready;
    } wr_cmd_t;
    typedef struct packed {
        logic req_ready;
        logic tready;
        logic rsp_valid;
        logic rsp_error;
    } wr_ret_t;
endpackage
