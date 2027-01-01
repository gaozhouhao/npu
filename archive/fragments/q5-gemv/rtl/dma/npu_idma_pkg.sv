// Native client ports. req_bytes is a logical byte count, independent of
// AXI burst limits. A stream starts at byte lane 0 even for an offset address.
package npu_idma_pkg;
    // Physical P0 beat width. The matrix reader still counts logical
    // 64-bit words, while the native clients below request byte counts.
`ifdef NPU_BUS256
    localparam int unsigned BUS_BITS = 256;
`else
    localparam int unsigned BUS_BITS = 64;
`endif

`ifdef NPU_FLEXCROSS
    // req_bytes is the contiguous inner span. Both strides are byte
    // distances between starts, never gaps after the previous segment.
    typedef struct packed {
        logic [31:0] rows;
        logic [63:0] stride;
        logic [31:0] planes;
        logic [63:0] plane_stride;
    } tensor_shape_t;
    localparam tensor_shape_t LINEAR = '{rows:1, stride:0, planes:1, plane_stride:0};
`endif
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
    typedef struct packed {
        logic req_valid;
        logic [63:0] req_addr;
        logic [31:0] req_bytes;
        logic tvalid;
        logic [255:0] tdata;
        logic [31:0] tkeep;
        logic tlast, rsp_ready;
    } wide_write_t;
    typedef struct packed {
        logic req_ready, tvalid;
        logic [255:0] tdata;
        logic [31:0] tkeep;
        logic tlast, error;
    } wide_read_t;
endpackage
