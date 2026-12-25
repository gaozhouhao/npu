
module npu_top #(
    parameter int unsigned ADDR_WIDTH = 64,
    parameter int unsigned DESC_COUNT_WIDTH = 16,
    parameter int unsigned TILE_COUNT_WIDTH = 16,
    parameter int unsigned ROWS = 4,
    parameter int unsigned COLS = 4,
    parameter int unsigned DATA_WIDTH = 8,
    parameter int unsigned ACC_WIDTH = 32,
    parameter int unsigned MEM_WORD_WIDTH = 32,
    parameter int unsigned ID_WIDTH = 1,
    parameter int unsigned K_TILE_SIZE = 256,
    parameter int unsigned A_BUFFER_COUNT = 2,
    parameter int unsigned B_BUFFER_COUNT = 2,
    parameter int unsigned PSUM_SLOT_COUNT = 4,
    parameter int unsigned A_REUSE_BLOCK_SIZE = 4,
    parameter int unsigned CONV_MAX_REQUEST_BEATS = 64,
    parameter int unsigned CONV_BUF_BANK_NUM = 16,
    parameter int unsigned CONV_BUF_BANK_SIZE = 4096,
    parameter int unsigned POOL_LINE_WORDS = 1024,
    parameter int unsigned POOL_OUTPUT_FIFO_DEPTH = 16,
    parameter int unsigned AXI_WRITE_WIDTH = 64
) (
    input logic clk,
    input logic reset,
    input logic start,
    input logic [63:0] desc_base,
    input logic [DESC_COUNT_WIDTH-1:0] desc_count,

    output logic busy,
    output logic done,
    output logic error,
    output logic signed [ACC_WIDTH-1:0] acc_out [ROWS][COLS],

    output logic [ID_WIDTH-1:0] m_axi_arid,
    output logic [ADDR_WIDTH-1:0] m_axi_araddr,
    output logic [7:0] m_axi_arlen,
    output logic [2:0] m_axi_arsize,
    output logic [1:0] m_axi_arburst,
    output logic m_axi_arvalid,
    input  logic m_axi_arready,

    input  logic [ID_WIDTH-1:0] m_axi_rid,
    input  logic [63:0] m_axi_rdata,
    input  logic [1:0] m_axi_rresp,
    input  logic m_axi_rlast,
    input  logic m_axi_rvalid,
    output logic m_axi_rready,

    output logic [ID_WIDTH-1:0] m_axi_awid,
    output logic [ADDR_WIDTH-1:0] m_axi_awaddr,
    output logic [7:0] m_axi_awlen,
    output logic [2:0] m_axi_awsize,
    output logic [1:0] m_axi_awburst,
    output logic m_axi_awvalid,
    input  logic m_axi_awready,

    output logic [AXI_WRITE_WIDTH-1:0] m_axi_wdata,
    output logic [(AXI_WRITE_WIDTH/8)-1:0] m_axi_wstrb,
    output logic m_axi_wlast,
    output logic m_axi_wvalid,
    input  logic m_axi_wready,

    input  logic [ID_WIDTH-1:0] m_axi_bid,
    input  logic [1:0] m_axi_bresp,
    input  logic m_axi_bvalid,
    output logic m_axi_bready

`ifdef NPU_PERF_ENABLE
    ,
    output logic [63:0] perf_total_cycles,
    output logic [63:0] perf_executor_cycles,
    output logic [63:0] perf_pool_cycles,
    output logic [63:0] perf_ar_transactions,
    output logic [63:0] perf_r_beats,
    output logic [63:0] perf_aw_transactions,
    output logic [63:0] perf_w_beats,
    output logic [63:0] perf_written_bytes,
    output logic [63:0] perf_ar_stall_cycles,
    output logic [63:0] perf_r_wait_cycles,
    output logic [63:0] perf_aw_stall_cycles,
    output logic [63:0] perf_w_stall_cycles,
    output logic [63:0] perf_b_wait_cycles,
    output logic perf_layer_done_pulse,
    output logic [31:0] perf_completed_layer_index,
    output logic [7:0] perf_completed_layer_opcode,
    output logic [63:0] perf_completed_layer_cycles,
    output logic [63:0] perf_completed_layer_executor_cycles,
    output logic [63:0] perf_completed_layer_pool_cycles,
    output logic [63:0] perf_completed_layer_ar,
    output logic [63:0] perf_completed_layer_r_beats,
    output logic [63:0] perf_completed_layer_aw,
    output logic [63:0] perf_completed_layer_w_beats
`endif
);

    localparam logic [7:0] OP_GEMM = 8'h01;
    localparam logic [7:0] OP_CONV = 8'h02;
    localparam logic [7:0] OP_ADD = 8'h05;
    localparam logic [7:0] OP_MAXPOOL = 8'h03;
    localparam logic [7:0] OP_GLOBAL_AVGPOOL = 8'h04;

    typedef struct packed {
        logic [ID_WIDTH-1:0] id;
        logic [ADDR_WIDTH-1:0] addr;
        logic [7:0] len;
        logic [2:0] size;
        logic [1:0] burst;
        logic valid;
    } axar_t;

    typedef struct packed {
        logic [ID_WIDTH-1:0] id;
        logic [MEM_WORD_WIDTH-1:0] data;
        logic [1:0] resp;
        logic last;
        logic valid;
    } axr_t;

    typedef axar_t axaw_t;

    typedef struct packed {
        logic [MEM_WORD_WIDTH-1:0] data;
        logic [(MEM_WORD_WIDTH/8)-1:0] strb;
        logic last;
        logic valid;
    } axw_t;

    typedef struct packed {
        logic [ID_WIDTH-1:0] id;
        logic [1:0] resp;
        logic valid;
    } axb_t;

    axar_t desc_ar;
    axar_t exec_ar;
    axar_t selected_ar;
    axr_t desc_r;
    axr_t exec_r;
    axr_t selected_r;
    logic desc_arready;
    logic desc_rready;
    logic exec_arready;
    logic exec_rready;
    logic selected_arready;
    logic selected_rready;

`ifdef NPU_IDMA
    npu_idma_pkg::rd_cmd_t pool_rd, add_rd, aux_rd;
    npu_idma_pkg::rd_ret_t pool_rd_ack, add_rd_ack, aux_rd_ack;
    npu_idma_pkg::wr_cmd_t pool_wr, add_wr, exec_wr, wr;
    npu_idma_pkg::wr_ret_t pool_wr_ack, add_wr_ack, exec_wr_ack, ack;
`else
    axar_t pool_ar;
    axar_t add_ar;
    axr_t pool_r;
    axr_t add_r;
    axaw_t exec_aw;
    axaw_t pool_aw;
    axaw_t add_aw;
    axaw_t selected_aw;
    axw_t exec_w;
    axw_t pool_w;
    axw_t add_w;
    axw_t selected_w;
    axb_t exec_b;
    axb_t pool_b;
    axb_t add_b;
    axb_t selected_b;
    logic pool_arready;
    logic add_arready;
    logic pool_rready;
    logic add_rready;
    logic exec_awready;
    logic pool_awready;
    logic add_awready;
    logic exec_wready;
    logic pool_wready;
    logic add_wready;
    logic exec_bready;
    logic pool_bready;
    logic add_bready;
    logic selected_awready;
    logic selected_wready;
    logic selected_bready;
`endif

    // ============================================================
    // Command Frontend
    // ============================================================

    logic frontend_mem_read_req;
    logic frontend_mem_read_ready;
    logic frontend_mem_read_valid;
    logic [63:0] frontend_mem_read_addr;
    logic [31:0] frontend_mem_read_data;

    logic frontend_cmd_valid;
    logic frontend_cmd_ready;
    logic [7:0] frontend_cmd_opcode;
    logic [23:0] frontend_cmd_flags;

    logic [31:0] frontend_cfg_m;
    logic [31:0] frontend_cfg_n;
    logic [31:0] frontend_cfg_k;

    logic [63:0] frontend_cfg_a_base;
    logic [63:0] frontend_cfg_b_base;
    logic [63:0] frontend_cfg_c_base;

    logic [31:0] frontend_cfg_a_stride;
    logic [31:0] frontend_cfg_b_stride;
    logic [31:0] frontend_cfg_c_stride;

    logic [31:0] frontend_cfg_param0;
    logic [31:0] frontend_cfg_param1;
    logic [31:0] frontend_cfg_pool_config;
    logic [31:0] pool_kernel_h, pool_kernel_w;
    logic [31:0] pool_stride_h, pool_stride_w;
    logic pool_config_valid;
    logic [95:0] pool_min_line_words_calc;

    logic frontend_exec_done;
    logic frontend_busy;
    logic frontend_done;

    logic desc_axi_busy;
    logic desc_axi_done;
    logic desc_axi_error;

    logic desc_req_ready;
    logic desc_data_valid;
    logic desc_data_last;
    logic [MEM_WORD_WIDTH-1:0] desc_data;

    // ============================================================
    // Descriptor Decoding and Conv Geometry
    // ============================================================

    logic conv_mode;
    logic common_flags_valid;
    logic conv_geometry_valid;

    logic frontend_bias_en;
    logic frontend_requant_en;
    logic frontend_relu_en;
    logic frontend_same_en;
    logic frontend_per_channel_en;
    logic frontend_multi_k_a_reuse;
    logic frontend_b_stationary;
    logic frontend_fuse_maxpool;
    logic fused_pool_geometry_valid;

    logic [31:0] conv_input_h;
    logic [31:0] conv_input_w;
    logic [31:0] conv_input_c;
    logic [31:0] conv_kernel_h;
    logic [31:0] conv_kernel_w;
    logic [31:0] conv_stride_h;
    logic [31:0] conv_stride_w;
    logic [31:0] conv_pad_top;
    logic [31:0] conv_pad_left;
    logic [31:0] conv_output_w;
    logic [31:0] conv_output_positions;

    logic [63:0] conv_padded_h;
    logic [63:0] conv_padded_w;
    logic [63:0] conv_hout_calc;
    logic [63:0] conv_wout_calc;
    logic [63:0] conv_m_calc;
    logic [63:0] conv_k_calc;
    logic [63:0] conv_b_stride_calc;
    logic [63:0] conv_c_stride_calc;
    logic [63:0] conv_m_tiles_calc, conv_n_tiles_calc, conv_k_tiles_calc;

    logic [31:0] exec_a_stride;
    logic [31:0] exec_b_stride;
    logic [31:0] exec_c_stride;

    assign frontend_bias_en = frontend_cmd_flags[0];
    assign frontend_requant_en = frontend_cmd_flags[1];
    assign frontend_relu_en = frontend_cmd_flags[2];
    assign frontend_same_en = frontend_cmd_flags[4];
    assign frontend_per_channel_en = frontend_cmd_flags[3];
    assign frontend_multi_k_a_reuse = frontend_cmd_flags[5];
    assign frontend_b_stationary = frontend_cmd_flags[6];
    assign frontend_fuse_maxpool = frontend_cmd_flags[7];

    // Word 15: {stride_w, stride_h, kernel_w, kernel_h}; zero is legacy 2x2/s2.
    assign pool_kernel_h = frontend_cfg_pool_config == 0 ? 32'd2 :
        {24'd0, frontend_cfg_pool_config[7:0]};
    assign pool_kernel_w = frontend_cfg_pool_config == 0 ? 32'd2 :
        {24'd0, frontend_cfg_pool_config[15:8]};
    assign pool_stride_h = frontend_cfg_pool_config == 0 ? 32'd2 :
        {24'd0, frontend_cfg_pool_config[23:16]};
    assign pool_stride_w = frontend_cfg_pool_config == 0 ? 32'd2 :
        {24'd0, frontend_cfg_pool_config[31:24]};
    assign pool_config_valid = pool_kernel_h != 0 && pool_kernel_w != 0 &&
        pool_stride_h != 0 && pool_stride_w != 0;
    // Raw samples occupy KH complete input rows; overlap and stride do not
    // change that allocation. Widen before multiplying to avoid wraparound.
    assign pool_min_line_words_calc =
        96'(pool_kernel_h) * 96'(conv_wout_calc) * 96'(COLS / 4);

    assign conv_mode = (frontend_cmd_opcode == OP_CONV);

    assign conv_input_h =
        {16'd0, frontend_cfg_a_stride[15:0]};
    assign conv_input_w =
        {16'd0, frontend_cfg_a_stride[31:16]};
    assign conv_input_c =
        {16'd0, frontend_cfg_b_stride[15:0]};

    assign conv_kernel_h =
        {24'd0, frontend_cfg_b_stride[23:16]};
    assign conv_kernel_w =
        {24'd0, frontend_cfg_b_stride[31:24]};

    assign conv_stride_h =
        {24'd0, frontend_cfg_c_stride[7:0]};
    assign conv_stride_w =
        {24'd0, frontend_cfg_c_stride[15:8]};
    assign conv_pad_top =
        {24'd0, frontend_cfg_c_stride[23:16]};
    assign conv_pad_left =
        {24'd0, frontend_cfg_c_stride[31:24]};

    // Word 0 upper half: A5 signature, data bank count, order, mode.
    wire [2:0] buf_mode = frontend_cmd_flags[10:8];
    wire [3:0] buf_banks = frontend_cmd_flags[15:12];
    wire buf_enable = conv_mode && frontend_cmd_flags[23:16] == 8'ha5 &&
        buf_mode >= 1 && buf_mode <= 4 && buf_banks != 0 &&
        32'(buf_banks) < CONV_BUF_BANK_NUM && (!frontend_fuse_maxpool || buf_mode == 1);
    wire [31:0] buf_h = buf_mode <= 2 ? 32'(conv_hout_calc) :
        {16'd0, frontend_cfg_pool_config[15:0]};
    wire [31:0] buf_n = buf_mode == 1 || buf_mode == 3 ? frontend_cfg_n :
        {16'd0, frontend_cfg_pool_config[31:16]};
    assign common_flags_valid =
        (frontend_cmd_flags[23:8] == 16'd0 || (buf_enable && buf_h != 0 && buf_n != 0 &&
            (buf_n >= frontend_cfg_n || buf_n[1:0] == 0))) &&
        (buf_enable || frontend_fuse_maxpool || frontend_cfg_pool_config == 32'd0) &&
        (!frontend_fuse_maxpool ||
            (frontend_requant_en &&
                ((conv_mode && fused_pool_geometry_valid) ||
                 (frontend_cmd_opcode == OP_GEMM && pool_config_valid &&
                  frontend_cfg_m == 32'(ROWS))))) &&
        !(frontend_multi_k_a_reuse && frontend_b_stationary) &&
        (
            !frontend_b_stationary ||
            (
                frontend_cfg_k != 32'd0 &&
                frontend_cfg_k <= 32'(K_TILE_SIZE)
            )
        ) &&
        (!frontend_same_en || conv_mode) &&
        !(frontend_per_channel_en && !frontend_requant_en) &&
        !(frontend_relu_en && !frontend_requant_en) &&
        (
            frontend_bias_en ||
            frontend_requant_en ||
            (
                frontend_cfg_param0 == 32'd0 &&
                frontend_cfg_param1 == 32'd0
            )
        );

    always_comb begin
        conv_padded_h =
            64'(conv_input_h) + (64'(conv_pad_top) << 1);
        conv_padded_w =
            64'(conv_input_w) + (64'(conv_pad_left) << 1);

        conv_hout_calc = 64'd0;
        conv_wout_calc = 64'd0;

        if (
            conv_kernel_h != 32'd0 &&
            conv_padded_h >= 64'(conv_kernel_h)
        ) begin
            if (conv_stride_h == 32'd1)
                conv_hout_calc =
                    conv_padded_h - 64'(conv_kernel_h) + 64'd1;
            else if (conv_stride_h == 32'd2)
                conv_hout_calc =
                    ((conv_padded_h - 64'(conv_kernel_h)) >> 1)
                    + 64'd1;
        end

        if (
            conv_kernel_w != 32'd0 &&
            conv_padded_w >= 64'(conv_kernel_w)
        ) begin
            if (conv_stride_w == 32'd1)
                conv_wout_calc =
                    conv_padded_w - 64'(conv_kernel_w) + 64'd1;
            else if (conv_stride_w == 32'd2)
                conv_wout_calc =
                    ((conv_padded_w - 64'(conv_kernel_w)) >> 1)
                    + 64'd1;
        end

        if (conv_mode && frontend_same_en &&
            conv_stride_h != 32'd0 && conv_stride_w != 32'd0) begin
            conv_hout_calc =
                (64'(conv_input_h) + 64'(conv_stride_h) - 64'd1) /
                64'(conv_stride_h);
            conv_wout_calc =
                (64'(conv_input_w) + 64'(conv_stride_w) - 64'd1) /
                64'(conv_stride_w);
        end

        conv_m_calc = conv_hout_calc * conv_wout_calc;
        conv_k_calc =
            64'(conv_kernel_h) *
            64'(conv_kernel_w) *
            64'(conv_input_c);

        conv_b_stride_calc =
            (64'(frontend_cfg_k) + 64'd7) &
            64'hffff_ffff_ffff_fff8;

        conv_c_stride_calc =
            64'(frontend_cfg_n) *
            (frontend_requant_en ? 64'd1 : 64'd4);

        // These are stored counts, so the largest representable count is
        // 2**TILE_COUNT_WIDTH-1. Ceiling additions must not wrap at 32 bits.
        conv_m_tiles_calc =
            (64'(frontend_cfg_m) + 64'(ROWS) - 64'd1) / 64'(ROWS);
        conv_n_tiles_calc =
            (64'(frontend_cfg_n) + 64'(COLS) - 64'd1) / 64'(COLS);
        conv_k_tiles_calc =
            (64'(frontend_cfg_k) + 64'(K_TILE_SIZE) - 64'd1) / 64'(K_TILE_SIZE);
    end

    assign conv_output_w = 32'(conv_wout_calc);
    assign conv_output_positions = 32'(conv_m_calc);

    // A fused Conv writes only the pooled HWC tensor at C_BASE.  M/N and
    // convolution geometry still describe the unpooled convolution output.
    assign fused_pool_geometry_valid =
        (MEM_WORD_WIDTH == 32) && (COLS >= 4) && (COLS % 4 == 0) &&
        pool_config_valid &&
        conv_hout_calc >= 64'(pool_kernel_h) &&
        conv_wout_calc >= 64'(pool_kernel_w) &&
        frontend_cfg_n[1:0] == 2'b00 &&
        frontend_cfg_n % 32'(COLS) == 32'd0 &&
        // Larger channel sets reuse this storage one COLS-channel block at a
        // time; only the minimum active block must fit before execution.
        (pool_min_line_words_calc <= 96'(POOL_LINE_WORDS));

    assign conv_geometry_valid =
        conv_input_h != 32'd0 &&
        conv_input_w != 32'd0 &&
        conv_input_c != 32'd0 &&
        conv_kernel_h != 32'd0 &&
        conv_kernel_w != 32'd0 &&
        (conv_stride_h == 32'd1 || conv_stride_h == 32'd2) &&
        (conv_stride_w == 32'd1 || conv_stride_w == 32'd2) &&
        conv_m_calc != 64'd0 &&
        conv_wout_calc <= 64'hffff_ffff &&
        conv_m_calc == 64'(frontend_cfg_m) &&
        conv_k_calc == 64'(frontend_cfg_k) &&
        frontend_cfg_n != 32'd0 &&
        conv_m_tiles_calc <= 64'({TILE_COUNT_WIDTH{1'b1}}) &&
        conv_n_tiles_calc <= 64'({TILE_COUNT_WIDTH{1'b1}}) &&
        conv_k_tiles_calc <= 64'({TILE_COUNT_WIDTH{1'b1}}) &&
        conv_b_stride_calc <= 64'hffff_ffff &&
        conv_c_stride_calc <= 64'hffff_ffff &&
        frontend_cfg_b_base[1:0] == 2'b00 &&
        frontend_cfg_c_base[1:0] == 2'b00;

    assign exec_a_stride =
        conv_mode ? 32'd0 : frontend_cfg_a_stride;
    assign exec_b_stride =
        conv_mode ? 32'(conv_b_stride_calc) :
                    frontend_cfg_b_stride;
    assign exec_c_stride =
        conv_mode ? 32'(conv_c_stride_calc) :
                    frontend_cfg_c_stride;

    // ============================================================
    // Command Routing
    // ============================================================

    logic gemm_conv_cmd;
    logic pool_cmd;
    logic pool_descriptor_valid;
    logic descriptor_supported;
    logic unsupported_accept;
    logic unsupported_pending_q;

    logic executor_cmd_valid;
    logic executor_cmd_ready;
    logic executor_busy;
    logic executor_done;
    logic executor_error;

    logic pool_cmd_valid;
    logic pool_cmd_ready;
    logic pool_busy;
    logic pool_done;
    logic pool_error;
    logic pool_active_q;
    logic add_active_q;
    logic add_cmd;
    logic add_descriptor_valid;
    logic add_cmd_valid;
    logic add_cmd_ready;
    logic add_busy;
    logic add_done;
    logic add_error;

    assign gemm_conv_cmd =
        (frontend_cmd_opcode == OP_GEMM) || conv_mode;

    assign pool_cmd =
        (frontend_cmd_opcode == OP_MAXPOOL) ||
        (frontend_cmd_opcode == OP_GLOBAL_AVGPOOL);

    assign pool_descriptor_valid =
        pool_cmd &&
        frontend_cmd_flags == 24'd0 &&
        (
            (
                (frontend_cmd_opcode == OP_MAXPOOL) &&
                pool_config_valid &&
                // The pool engine validates padded geometry before issuing
                // memory requests. Raw input can be smaller than the window.
                (frontend_cfg_m != 32'd0) &&
                (frontend_cfg_n != 32'd0)
            ) ||
            (
                (frontend_cmd_opcode == OP_GLOBAL_AVGPOOL) &&
                (frontend_cfg_pool_config == 32'd0) &&
                (frontend_cfg_a_stride == 32'd0) &&
                (frontend_cfg_m != 32'd0) &&
                (frontend_cfg_n != 32'd0)
            )
        ) &&
        frontend_cfg_k != 32'd0 &&
        frontend_cfg_k[1:0] == 2'b00 &&
        frontend_cfg_a_base[1:0] == 2'b00 &&
        frontend_cfg_c_base[1:0] == 2'b00 &&
        frontend_cfg_b_base == 64'd0 &&
        // MaxPool word 10 carries {right, bottom, left, top} padding.
        frontend_cfg_b_stride == 32'd0 &&
        frontend_cfg_c_stride == 32'd0 &&
        frontend_cfg_param0 == 32'd0 &&
        frontend_cfg_param1 == 32'd0;

    assign add_cmd = (frontend_cmd_opcode == OP_ADD);
    assign add_descriptor_valid =
        add_cmd &&
        (frontend_cfg_pool_config == 32'd0) &&
        (frontend_cmd_flags[23:1] == 23'd0) &&
        (frontend_cfg_m != 32'd0) &&
        (frontend_cfg_m[1:0] == 2'b00) &&
        (frontend_cfg_n == 32'd0) &&
        (frontend_cfg_k == 32'd0) &&
        (frontend_cfg_a_base[1:0] == 2'b00) &&
        (frontend_cfg_b_base[1:0] == 2'b00) &&
        (frontend_cfg_c_base[1:0] == 2'b00) &&
        (frontend_cfg_param0[1:0] == 2'b00) &&
        (frontend_cfg_a_stride == 32'd0) &&
        (frontend_cfg_b_stride == 32'd0) &&
        (frontend_cfg_c_stride == 32'd0);

    assign add_cmd_valid = frontend_cmd_valid &&
        add_descriptor_valid && !add_active_q;

    assign descriptor_supported =
        (
            gemm_conv_cmd &&
            common_flags_valid &&
            (!conv_mode || conv_geometry_valid)
        ) ||
        pool_descriptor_valid ||
        add_descriptor_valid;

    assign executor_cmd_valid =
        frontend_cmd_valid &&
        descriptor_supported &&
        gemm_conv_cmd;

    assign pool_cmd_valid =
        frontend_cmd_valid &&
        pool_descriptor_valid &&
        !pool_active_q;

    assign frontend_cmd_ready =
        (add_cmd && add_descriptor_valid) ?
        (add_cmd_ready && !add_active_q) :
        descriptor_supported ?
        (
            pool_cmd ?
            (pool_cmd_ready && !pool_active_q) :
            executor_cmd_ready
        ) :
        1'b1;

    assign unsupported_accept =
        frontend_cmd_valid &&
        frontend_cmd_ready &&
        !descriptor_supported;

    assign frontend_exec_done =
        add_done || executor_done ||
        pool_done ||
        unsupported_pending_q;

    always_ff @(posedge clk) begin
        if (reset) begin
            unsupported_pending_q <= 1'b0;
            pool_active_q <= 1'b0;
            add_active_q <= 1'b0;
        end else begin
            unsupported_pending_q <= unsupported_accept;
            if (add_cmd_valid && add_cmd_ready)
                add_active_q <= 1'b1;
            else if (add_done)
                add_active_q <= 1'b0;
            if (pool_cmd_valid && pool_cmd_ready)
                pool_active_q <= 1'b1;
            else if (pool_done)
                pool_active_q <= 1'b0;
        end
    end

    // ============================================================
    // Command Frontend
    // ============================================================

    npu_command_reader #(
        .DESC_COUNT_WIDTH(DESC_COUNT_WIDTH)
    ) u_frontend (
        .clk(clk),
        .reset(reset),
        .start(start),
        .desc_base(desc_base),
        .desc_count(desc_count),
        .mem_read_req(frontend_mem_read_req),
        .mem_read_addr(frontend_mem_read_addr),
        .mem_read_ready(frontend_mem_read_ready),
        .mem_read_valid(frontend_mem_read_valid),
        .mem_read_data(frontend_mem_read_data),
        .cmd_valid(frontend_cmd_valid),
        .cmd_ready(frontend_cmd_ready),
        .cmd_opcode(frontend_cmd_opcode),
        .cmd_flags(frontend_cmd_flags),
        .cfg_m(frontend_cfg_m),
        .cfg_n(frontend_cfg_n),
        .cfg_k(frontend_cfg_k),
        .cfg_a_base(frontend_cfg_a_base),
        .cfg_b_base(frontend_cfg_b_base),
        .cfg_c_base(frontend_cfg_c_base),
        .cfg_a_stride(frontend_cfg_a_stride),
        .cfg_b_stride(frontend_cfg_b_stride),
        .cfg_c_stride(frontend_cfg_c_stride),
        .cfg_param0(frontend_cfg_param0),
        .cfg_param1(frontend_cfg_param1),
        .cfg_pool_config(frontend_cfg_pool_config),
        .exec_done(frontend_exec_done),
        .busy(frontend_busy),
        .done(frontend_done)
    );

    // ============================================================
    // Descriptor AXI Reader
    // ============================================================

    assign frontend_mem_read_ready = desc_req_ready;
    assign frontend_mem_read_valid =
        desc_data_valid && desc_data_last;
    assign frontend_mem_read_data = desc_data;

    axi_read_master #(
        .ADDR_WIDTH(ADDR_WIDTH),
        .DATA_WIDTH(MEM_WORD_WIDTH),
        .ID_WIDTH(ID_WIDTH)
    ) u_desc_reader (
        .clk(clk),
        .reset(reset),
        .req_valid(frontend_mem_read_req),
        .req_ready(desc_req_ready),
        .req_addr(ADDR_WIDTH'(frontend_mem_read_addr)),
        .req_beats(32'd1),
        .data_valid(desc_data_valid),
        .data_ready(1'b1),
        .data(desc_data),
        .data_last(desc_data_last),
        .busy(desc_axi_busy),
        .done(desc_axi_done),
        .error(desc_axi_error),
        .m_axi_arid(desc_ar.id),
        .m_axi_araddr(desc_ar.addr),
        .m_axi_arlen(desc_ar.len),
        .m_axi_arsize(desc_ar.size),
        .m_axi_arburst(desc_ar.burst),
        .m_axi_arvalid(desc_ar.valid),
        .m_axi_arready(desc_arready),
        .m_axi_rid(desc_r.id),
        .m_axi_rdata(desc_r.data),
        .m_axi_rresp(desc_r.resp),
        .m_axi_rlast(desc_r.last),
        .m_axi_rvalid(desc_r.valid),
        .m_axi_rready(desc_rready)
    );

    // Declare the full-width operand bus before any instance uses it.
    logic [ID_WIDTH-1:0] operand64_arid;
    logic [ADDR_WIDTH-1:0] operand64_araddr;
`ifdef NPU_IDMA
    // Internal logical length (words minus one). Physical AXI ARLEN stays 8 bits.
    logic [31:0] operand64_arlen;
`else
    logic [7:0] operand64_arlen;
`endif
    logic [2:0] operand64_arsize;
    logic [1:0] operand64_arburst;
    logic operand64_arvalid;
    logic operand64_arready;
    logic [ID_WIDTH-1:0] operand64_rid;
    logic [63:0] operand64_rdata;
    logic [1:0] operand64_rresp;
    logic operand64_rlast;
    logic operand64_rvalid;
    logic operand64_rready;

    // ============================================================
    // GEMM / Conv Executor
    // ============================================================

    logic [ID_WIDTH-1:0] mem64_arid;
    logic [ADDR_WIDTH-1:0] mem64_araddr;
    logic [7:0] mem64_arlen;
    logic [2:0] mem64_arsize;
    logic [1:0] mem64_arburst;
    logic mem64_arvalid;
    logic mem64_arready;
    logic [ID_WIDTH-1:0] mem64_rid;
    logic [63:0] mem64_rdata;
    logic [1:0] mem64_rresp;
    logic mem64_rlast;
    logic mem64_rvalid;
    logic mem64_rready;
    logic buf_ready, buf_launch, buf_done, buf_failed;
    logic engine_ready, engine_done, engine_busy, engine_error;
    logic [31:0] buf_m_start, buf_n_start, buf_m_count, buf_n_count;
    wire [31:0] offset_m = buf_enable ? buf_m_start : 0;
    wire [31:0] offset_n = buf_enable ? buf_n_start : 0;
    assign executor_cmd_ready = buf_enable ? buf_ready : engine_ready;
    assign executor_done = buf_enable ? buf_done : engine_done;
    assign executor_busy = buf_enable ? !buf_ready : engine_busy;
    assign executor_error = buf_enable ? buf_failed : engine_error;
`ifdef NPU_IDMA
    // Commands execute serially. Pool and ADD bypass CBUF and share its
    // external reader. Keep the owner until the command drains both streams.
    wire aux_active = pool_active_q || add_active_q;
    logic [63:0] aux_addr;
    logic [31:0] aux_len;
    logic aux_valid, aux_rready, fetch_ready, fetch_rvalid;
    assign mem64_arsize = 3'd3;
    assign mem64_arburst = 2'b01;
    assign aux_rd = add_active_q ? add_rd : pool_active_q ? pool_rd : '0;
    assign pool_rd_ack = pool_active_q ? aux_rd_ack : '0;
    assign add_rd_ack = add_active_q ? aux_rd_ack : '0;
    assign operand64_arready = !aux_active && fetch_ready;
    assign operand64_rvalid = !aux_active && fetch_rvalid;

    idma_read_align u_read_align (
        .clk, .reset, .rd(aux_rd), .ack(aux_rd_ack),
        .req_valid(aux_valid), .req_ready(aux_active && fetch_ready),
        .req_addr(aux_addr), .req_len(aux_len),
        .tvalid(aux_active && fetch_rvalid), .tready(aux_rready),
        .tdata(operand64_rdata), .tlast(operand64_rlast), .resp(operand64_rresp)
    );
`else
    assign mem64_arsize = buf_enable ? 3'd3 : operand64_arsize;
    assign mem64_arburst = buf_enable ? 2'b01 : operand64_arburst;

`endif
    // Sample the actual PE valid wavefront for simulation reports.
    logic [ROWS*COLS-1:0] buf_mac_fire;
`ifdef NPU_PERF_ENABLE
`ifndef SYNTHESIS
    for (genvar r=0; r<ROWS; r++) begin : gen_buf_perf_row
        for (genvar c=0; c<COLS; c++) begin : gen_buf_perf_col
            assign buf_mac_fire[r*COLS+c] =
                !u_npu_gemm_engine.u_gemm_tile_compute.u_gemm_array.clear &&
                u_npu_gemm_engine.u_gemm_tile_compute.u_gemm_array.array_a_valid[r][c] &&
                u_npu_gemm_engine.u_gemm_tile_compute.u_gemm_array.array_b_valid[r][c];
        end
    end
`else
    assign buf_mac_fire = '0;
`endif
`else
    assign buf_mac_fire = '0;
`endif

    conv_buf #(.BANKS(CONV_BUF_BANK_NUM), .BANK_BYTES(CONV_BUF_BANK_SIZE),
        .ID_WIDTH(ID_WIDTH), .MAX_BEATS(CONV_MAX_REQUEST_BEATS)) u_conv_buf (
        .clk, .reset, .enable(buf_enable), .start(executor_cmd_valid),
        .pe_active(|buf_mac_fire), .mac_fires($countones(buf_mac_fire)),
        .logical_k(frontend_cfg_k),
        .report_done(executor_done && conv_mode),
        .weight_outer(frontend_cmd_flags[11]), .data_banks(buf_banks),
        .ih(conv_input_h), .iw(conv_input_w), .ic(conv_input_c), .kh(conv_kernel_h),
        .stride_h(conv_stride_h), .pad_top(conv_pad_top), .oh(32'(conv_hout_calc)),
        .ow(conv_output_w), .oc(frontend_cfg_n), .b_stride(exec_b_stride),
        .tile_h(buf_h), .oc_tile(buf_n), .a_base(frontend_cfg_a_base), .b_base(frontend_cfg_b_base),
        .ready(buf_ready), .launch(buf_launch), .done(buf_done), .failed(buf_failed),
        .engine_ready, .engine_done, .engine_error,
        .m_offset(buf_m_start), .n_offset(buf_n_start), .m_count(buf_m_count), .n_count(buf_n_count),
`ifdef NPU_IDMA
        .s_addr(aux_active ? aux_addr : operand64_araddr),
        .s_len(aux_active ? aux_len : operand64_arlen),
        .s_id(aux_active ? '0 : operand64_arid),
        .s_valid(aux_active ? aux_valid : operand64_arvalid), .s_ready(fetch_ready),
        .s_rready(aux_active ? aux_rready : operand64_rready),
        .s_rvalid(fetch_rvalid), .s_last(operand64_rlast), .s_data(operand64_rdata),
`else
        .s_addr(operand64_araddr), .s_len(operand64_arlen), .s_id(operand64_arid),
        .s_valid(operand64_arvalid), .s_ready(operand64_arready), .s_rready(operand64_rready),
        .s_rvalid(operand64_rvalid), .s_last(operand64_rlast), .s_data(operand64_rdata),
`endif
        .s_rid(operand64_rid), .s_resp(operand64_rresp),
        .araddr(mem64_araddr), .arlen(mem64_arlen), .arid(mem64_arid),
        .arvalid(mem64_arvalid), .arready(mem64_arready), .rready(mem64_rready),
        .rvalid(mem64_rvalid), .rlast(mem64_rlast), .rid(mem64_rid),
        .rdata(mem64_rdata), .rresp(mem64_rresp)
    );

    npu_gemm_engine #(
        .ADDR_WIDTH(ADDR_WIDTH),
        .TILE_COUNT_WIDTH(TILE_COUNT_WIDTH),
        .ROWS(ROWS),
        .COLS(COLS),
        .DATA_WIDTH(DATA_WIDTH),
        .ACC_WIDTH(ACC_WIDTH),
        .MEM_WORD_WIDTH(MEM_WORD_WIDTH),
        .OPERAND_WORD_WIDTH(64),
        .ID_WIDTH(ID_WIDTH),
        .K_TILE_SIZE(K_TILE_SIZE),
        .A_BUFFER_COUNT(A_BUFFER_COUNT),
        .B_BUFFER_COUNT(B_BUFFER_COUNT),
        .PSUM_SLOT_COUNT(PSUM_SLOT_COUNT),
        .A_REUSE_BLOCK_SIZE(A_REUSE_BLOCK_SIZE),
        .CONV_MAX_REQUEST_BEATS(CONV_MAX_REQUEST_BEATS),
        .POOL_LINE_WORDS(POOL_LINE_WORDS),
        .POOL_OUTPUT_FIFO_DEPTH(POOL_OUTPUT_FIFO_DEPTH)
    ) u_npu_gemm_engine (
        .operand64_arid(operand64_arid),
        .operand64_araddr(operand64_araddr),
        .operand64_arlen(operand64_arlen),
        .operand64_arsize(operand64_arsize),
        .operand64_arburst(operand64_arburst),
        .operand64_arvalid(operand64_arvalid),
        .operand64_arready(operand64_arready),
        .operand64_rid(operand64_rid),
        .operand64_rdata(operand64_rdata),
        .operand64_rresp(operand64_rresp),
        .operand64_rlast(operand64_rlast),
        .operand64_rvalid(operand64_rvalid),
        .operand64_rready(operand64_rready),
        .clk(clk),
        .reset(reset),
        .cmd_valid(buf_enable ? buf_launch : executor_cmd_valid),
        .cmd_ready(engine_ready),
        .cmd_m(buf_enable ? buf_m_count : frontend_cfg_m),
        .cmd_n(buf_enable ? buf_n_count : frontend_cfg_n),
        .cmd_k(frontend_cfg_k),
        .cmd_a_base(ADDR_WIDTH'(frontend_cfg_a_base)),
        .cmd_b_base(ADDR_WIDTH'(frontend_cfg_b_base + 64'(offset_n)*exec_b_stride)),
        .cmd_c_base(ADDR_WIDTH'(frontend_cfg_c_base + 64'(offset_m)*exec_c_stride +
            64'(offset_n)*(frontend_requant_en ? 1 : 4))),
        .cmd_a_stride_bytes(exec_a_stride),
        .cmd_b_stride_bytes(exec_b_stride),
        .cmd_c_stride_bytes(exec_c_stride),
        .cmd_conv_mode(conv_mode),
        .conv_buf_m_offset(offset_m), .conv_buf_n_offset(offset_n),
        .cmd_conv_input_h(conv_input_h),
        .cmd_conv_input_w(conv_input_w),
        .cmd_conv_input_c(conv_input_c),
        .cmd_conv_kernel_h(conv_kernel_h),
        .cmd_conv_kernel_w(conv_kernel_w),
        .cmd_conv_stride_h(conv_stride_h),
        .cmd_conv_stride_w(conv_stride_w),
        .cmd_conv_pad_top(conv_pad_top),
        .cmd_conv_pad_left(conv_pad_left),
        .cmd_conv_output_w(conv_output_w),
        .cmd_conv_output_positions(buf_enable ? offset_m+buf_m_count : conv_output_positions),
        .cmd_bias_en(frontend_bias_en),
        .cmd_requant_en(frontend_requant_en),
        .cmd_relu_en(frontend_relu_en),
        .cmd_per_channel_en(frontend_per_channel_en),
        .cmd_multi_k_a_reuse(frontend_multi_k_a_reuse),
        .cmd_b_stationary(frontend_b_stationary),
        .cmd_fuse_maxpool(frontend_fuse_maxpool),
        .cmd_pool_config(frontend_cfg_pool_config),
        .cmd_param_base(
            ADDR_WIDTH'({
                frontend_cfg_param1,
                frontend_cfg_param0
            })
        ),
        .busy(engine_busy),
        .done(engine_done),
        .error(engine_error),
        .acc_out(acc_out),

        .m_axi_arid(exec_ar.id),
        .m_axi_araddr(exec_ar.addr),
        .m_axi_arlen(exec_ar.len),
        .m_axi_arsize(exec_ar.size),
        .m_axi_arburst(exec_ar.burst),
        .m_axi_arvalid(exec_ar.valid),
        .m_axi_arready(exec_arready),
        .m_axi_rid(exec_r.id),
        .m_axi_rdata(exec_r.data),
        .m_axi_rresp(exec_r.resp),
        .m_axi_rlast(exec_r.last),
        .m_axi_rvalid(exec_r.valid),
        .m_axi_rready(exec_rready),

`ifdef NPU_IDMA
        .wr(exec_wr), .ack(exec_wr_ack)
`else
        .m_axi_awid(exec_aw.id),
        .m_axi_awaddr(exec_aw.addr),
        .m_axi_awlen(exec_aw.len),
        .m_axi_awsize(exec_aw.size),
        .m_axi_awburst(exec_aw.burst),
        .m_axi_awvalid(exec_aw.valid),
        .m_axi_awready(exec_awready),
        .m_axi_wdata(exec_w.data),
        .m_axi_wstrb(exec_w.strb),
        .m_axi_wlast(exec_w.last),
        .m_axi_wvalid(exec_w.valid),
        .m_axi_wready(exec_wready),
        .m_axi_bid(exec_b.id),
        .m_axi_bresp(exec_b.resp),
        .m_axi_bvalid(exec_b.valid),
        .m_axi_bready(exec_bready)
`endif
    );

    // ============================================================
    // MaxPool Engine
    // ============================================================

`ifdef NPU_IDMA
    idma_pool_engine #(
        .ADDR_WIDTH(ADDR_WIDTH)
`else
    npu_pool_engine #(
        .ADDR_WIDTH(ADDR_WIDTH),
        .ID_WIDTH(ID_WIDTH)
`endif
    ) u_pool (
        .clk(clk),
        .reset(reset),
        .cmd_valid(pool_cmd_valid),
        .cmd_ready(pool_cmd_ready),
        .cmd_global_avg(
            frontend_cmd_opcode == OP_GLOBAL_AVGPOOL
        ),
        .cmd_input_base(
            ADDR_WIDTH'(frontend_cfg_a_base)
        ),
        .cmd_output_base(
            ADDR_WIDTH'(frontend_cfg_c_base)
        ),
        .cmd_input_h(frontend_cfg_m),
        .cmd_input_w(frontend_cfg_n),
        .cmd_channels(frontend_cfg_k),
        .cmd_pool_config(frontend_cfg_pool_config),
        .cmd_pool_padding(frontend_cfg_a_stride),
        .busy(pool_busy),
        .done(pool_done),
        .error(pool_error),

`ifdef NPU_IDMA
        .rd_req_valid(pool_rd.req_valid), .rd_req_ready(pool_rd_ack.req_ready),
        .rd_req_addr(pool_rd.req_addr), .rd_req_bytes(pool_rd.req_bytes),
        .rd_tvalid(pool_rd_ack.tvalid), .rd_tready(pool_rd.tready),
        .rd_tdata(pool_rd_ack.tdata), .rd_tlast(pool_rd_ack.tlast),
        .rd_error(pool_rd_ack.error),
        .wr_req_valid(pool_wr.req_valid), .wr_req_ready(pool_wr_ack.req_ready),
        .wr_req_addr(pool_wr.req_addr), .wr_req_bytes(pool_wr.req_bytes),
        .wr_tvalid(pool_wr.tvalid), .wr_tready(pool_wr_ack.tready),
        .wr_tdata(pool_wr.tdata), .wr_tkeep(pool_wr.tkeep), .wr_tlast(pool_wr.tlast),
        .wr_rsp_valid(pool_wr_ack.rsp_valid), .wr_rsp_ready(pool_wr.rsp_ready),
        .wr_rsp_error(pool_wr_ack.rsp_error)
`else
        .m_axi_arid(pool_ar.id),
        .m_axi_araddr(pool_ar.addr),
        .m_axi_arlen(pool_ar.len),
        .m_axi_arsize(pool_ar.size),
        .m_axi_arburst(pool_ar.burst),
        .m_axi_arvalid(pool_ar.valid),
        .m_axi_arready(pool_arready),
        .m_axi_rid(pool_r.id),
        .m_axi_rdata(pool_r.data),
        .m_axi_rresp(pool_r.resp),
        .m_axi_rlast(pool_r.last),
        .m_axi_rvalid(pool_r.valid),
        .m_axi_rready(pool_rready),

        .m_axi_awid(pool_aw.id),
        .m_axi_awaddr(pool_aw.addr),
        .m_axi_awlen(pool_aw.len),
        .m_axi_awsize(pool_aw.size),
        .m_axi_awburst(pool_aw.burst),
        .m_axi_awvalid(pool_aw.valid),
        .m_axi_awready(pool_awready),
        .m_axi_wdata(pool_w.data),
        .m_axi_wstrb(pool_w.strb),
        .m_axi_wlast(pool_w.last),
        .m_axi_wvalid(pool_w.valid),
        .m_axi_wready(pool_wready),
        .m_axi_bid(pool_b.id),
        .m_axi_bresp(pool_b.resp),
        .m_axi_bvalid(pool_b.valid),
        .m_axi_bready(pool_bready)
`endif
    );

    // ============================================================
    // ResNet Residual Add
    // ============================================================

`ifdef NPU_IDMA
    idma_add_engine #(
        .ADDR_WIDTH(ADDR_WIDTH)
`else
    npu_add_engine #(
        .ADDR_WIDTH(ADDR_WIDTH), .ID_WIDTH(ID_WIDTH)
`endif
    ) u_residual_add (
        .clk(clk), .reset(reset),
        .cmd_valid(add_cmd_valid), .cmd_ready(add_cmd_ready),
        .cmd_a_base(ADDR_WIDTH'(frontend_cfg_a_base)),
        .cmd_b_base(ADDR_WIDTH'(frontend_cfg_b_base)),
        .cmd_c_base(ADDR_WIDTH'(frontend_cfg_c_base)),
        .cmd_param_base(
            ADDR_WIDTH'({frontend_cfg_param1, frontend_cfg_param0})
        ),
        .cmd_elements(frontend_cfg_m),
        .cmd_relu(frontend_cmd_flags[0]),
        .busy(add_busy), .done(add_done), .error(add_error),
`ifdef NPU_IDMA
        .rd_req_valid(add_rd.req_valid), .rd_req_ready(add_rd_ack.req_ready),
        .rd_req_addr(add_rd.req_addr), .rd_req_bytes(add_rd.req_bytes),
        .rd_tvalid(add_rd_ack.tvalid), .rd_tready(add_rd.tready),
        .rd_tdata(add_rd_ack.tdata), .rd_tlast(add_rd_ack.tlast),
        .rd_error(add_rd_ack.error),
        .wr_req_valid(add_wr.req_valid), .wr_req_ready(add_wr_ack.req_ready),
        .wr_req_addr(add_wr.req_addr), .wr_req_bytes(add_wr.req_bytes),
        .wr_tvalid(add_wr.tvalid), .wr_tready(add_wr_ack.tready),
        .wr_tdata(add_wr.tdata), .wr_tkeep(add_wr.tkeep), .wr_tlast(add_wr.tlast),
        .wr_rsp_valid(add_wr_ack.rsp_valid), .wr_rsp_ready(add_wr.rsp_ready),
        .wr_rsp_error(add_wr_ack.rsp_error)
`else
        .m_axi_arid(add_ar.id), .m_axi_araddr(add_ar.addr),
        .m_axi_arlen(add_ar.len), .m_axi_arsize(add_ar.size),
        .m_axi_arburst(add_ar.burst), .m_axi_arvalid(add_ar.valid),
        .m_axi_arready(add_arready),
        .m_axi_rid(add_r.id), .m_axi_rdata(add_r.data),
        .m_axi_rresp(add_r.resp), .m_axi_rlast(add_r.last),
        .m_axi_rvalid(add_r.valid), .m_axi_rready(add_rready),
        .m_axi_awid(add_aw.id), .m_axi_awaddr(add_aw.addr),
        .m_axi_awlen(add_aw.len), .m_axi_awsize(add_aw.size),
        .m_axi_awburst(add_aw.burst), .m_axi_awvalid(add_aw.valid),
        .m_axi_awready(add_awready),
        .m_axi_wdata(add_w.data), .m_axi_wstrb(add_w.strb),
        .m_axi_wlast(add_w.last), .m_axi_wvalid(add_w.valid),
        .m_axi_wready(add_wready),
        .m_axi_bid(add_b.id), .m_axi_bresp(add_b.resp),
        .m_axi_bvalid(add_b.valid), .m_axi_bready(add_bready)
`endif
    );

    // ============================================================


    // Internal AXI32 side of the external AXI64 adapter.
    logic [ID_WIDTH-1:0] axi32_arid;
    logic [ADDR_WIDTH-1:0] axi32_araddr;
    logic [7:0] axi32_arlen;
    logic [2:0] axi32_arsize;
    logic [1:0] axi32_arburst;
    logic axi32_arvalid;
    logic axi32_arready;

    logic [ID_WIDTH-1:0] axi32_rid;
    logic [31:0] axi32_rdata;
    logic [1:0] axi32_rresp;
    logic axi32_rlast;
    logic axi32_rvalid;
    logic axi32_rready;


    logic [ID_WIDTH-1:0] compat_arid;
    logic [ADDR_WIDTH-1:0] compat_araddr;
    logic [7:0] compat_arlen;
    logic [2:0] compat_arsize;
    logic [1:0] compat_arburst;
    logic compat_arvalid, compat_arready;
    logic [ID_WIDTH-1:0] compat_rid;
    logic [63:0] compat_rdata;
    logic [1:0] compat_rresp;
    logic compat_rlast, compat_rvalid, compat_rready;

    axi_read_width_adapter #(
        .ADDR_WIDTH(ADDR_WIDTH),
        .ID_WIDTH(ID_WIDTH)
    ) u_axi_read_width_adapter (
        .clk(clk),
        .reset(reset),

        .s_arid(axi32_arid),
        .s_araddr(axi32_araddr),
        .s_arlen(axi32_arlen),
        .s_arsize(axi32_arsize),
        .s_arburst(axi32_arburst),
        .s_arvalid(axi32_arvalid),
        .s_arready(axi32_arready),

        .s_rid(axi32_rid),
        .s_rdata(axi32_rdata),
        .s_rresp(axi32_rresp),
        .s_rlast(axi32_rlast),
        .s_rvalid(axi32_rvalid),
        .s_rready(axi32_rready),

        .m_arid(compat_arid),
        .m_araddr(compat_araddr),
        .m_arlen(compat_arlen),
        .m_arsize(compat_arsize),
        .m_arburst(compat_arburst),
        .m_arvalid(compat_arvalid),
        .m_arready(compat_arready),

        .m_rid(compat_rid),
        .m_rdata(compat_rdata),
        .m_rresp(compat_rresp),
        .m_rlast(compat_rlast),
        .m_rvalid(compat_rvalid),
        .m_rready(compat_rready)
    );


    // Final AXI64 arbitration: native Operand reads versus AXI32 clients.
    axi_read_mux #(
        .ADDR_WIDTH(ADDR_WIDTH),
        .DATA_WIDTH(64),
        .ID_WIDTH(ID_WIDTH)
    ) u_axi64_arbiter (
        .clk(clk), .reset(reset),
        .desc_arid(compat_arid), .desc_araddr(compat_araddr),
        .desc_arlen(compat_arlen), .desc_arsize(compat_arsize),
        .desc_arburst(compat_arburst), .desc_arvalid(compat_arvalid),
        .desc_arready(compat_arready),
        .desc_rid(compat_rid), .desc_rdata(compat_rdata),
        .desc_rresp(compat_rresp), .desc_rlast(compat_rlast),
        .desc_rvalid(compat_rvalid), .desc_rready(compat_rready),
        .gemm_arid(mem64_arid), .gemm_araddr(mem64_araddr),
        .gemm_arlen(mem64_arlen), .gemm_arsize(mem64_arsize),
        .gemm_arburst(mem64_arburst),
        .gemm_arvalid(mem64_arvalid),
        .gemm_arready(mem64_arready),
        .gemm_rid(mem64_rid), .gemm_rdata(mem64_rdata),
        .gemm_rresp(mem64_rresp), .gemm_rlast(mem64_rlast),
        .gemm_rvalid(mem64_rvalid),
        .gemm_rready(mem64_rready),
        .m_axi_arid(m_axi_arid), .m_axi_araddr(m_axi_araddr),
        .m_axi_arlen(m_axi_arlen), .m_axi_arsize(m_axi_arsize),
        .m_axi_arburst(m_axi_arburst),
        .m_axi_arvalid(m_axi_arvalid), .m_axi_arready(m_axi_arready),
        .m_axi_rid(m_axi_rid), .m_axi_rdata(m_axi_rdata),
        .m_axi_rresp(m_axi_rresp), .m_axi_rlast(m_axi_rlast),
        .m_axi_rvalid(m_axi_rvalid), .m_axi_rready(m_axi_rready)
    );

    // Shared AXI Read Mux
    // ============================================================

`ifdef NPU_IDMA
    // Only descriptors and matrix parameters use the AXI32 read adapter.
    assign selected_ar = exec_ar;
    assign exec_arready = selected_arready;
    assign exec_r = selected_r;
    assign selected_rready = exec_rready;
`else
    assign selected_ar =
        add_active_q ? add_ar : (pool_active_q ? pool_ar : exec_ar);

    assign exec_arready =
        !pool_active_q && !add_active_q && selected_arready;

    assign pool_arready =
        pool_active_q && !add_active_q && selected_arready;
    assign add_arready = add_active_q && selected_arready;

    assign selected_rready =
        add_active_q ? add_rready :
        (pool_active_q ? pool_rready : exec_rready);

    assign exec_r =
        (pool_active_q || add_active_q) ? '0 : selected_r;

    assign pool_r =
        (pool_active_q && !add_active_q) ? selected_r : '0;
    assign add_r = add_active_q ? selected_r : '0;

`endif
    axi_read_mux #(
        .ADDR_WIDTH(ADDR_WIDTH),
        .DATA_WIDTH(MEM_WORD_WIDTH),
        .ID_WIDTH(ID_WIDTH)
    ) u_axi_read_mux (
        .clk(clk),
        .reset(reset),

        .desc_arid(desc_ar.id),
        .desc_araddr(desc_ar.addr),
        .desc_arlen(desc_ar.len),
        .desc_arsize(desc_ar.size),
        .desc_arburst(desc_ar.burst),
        .desc_arvalid(desc_ar.valid),
        .desc_arready(desc_arready),
        .desc_rid(desc_r.id),
        .desc_rdata(desc_r.data),
        .desc_rresp(desc_r.resp),
        .desc_rlast(desc_r.last),
        .desc_rvalid(desc_r.valid),
        .desc_rready(desc_rready),

        .gemm_arid(selected_ar.id),
        .gemm_araddr(selected_ar.addr),
        .gemm_arlen(selected_ar.len),
        .gemm_arsize(selected_ar.size),
        .gemm_arburst(selected_ar.burst),
        .gemm_arvalid(selected_ar.valid),
        .gemm_arready(selected_arready),
        .gemm_rid(selected_r.id),
        .gemm_rdata(selected_r.data),
        .gemm_rresp(selected_r.resp),
        .gemm_rlast(selected_r.last),
        .gemm_rvalid(selected_r.valid),
        .gemm_rready(selected_rready),

        .m_axi_arid(axi32_arid),
        .m_axi_araddr(axi32_araddr),
        .m_axi_arlen(axi32_arlen),
        .m_axi_arsize(axi32_arsize),
        .m_axi_arburst(axi32_arburst),
        .m_axi_arvalid(axi32_arvalid),
        .m_axi_arready(axi32_arready),
        .m_axi_rid(axi32_rid),
        .m_axi_rdata(axi32_rdata),
        .m_axi_rresp(axi32_rresp),
        .m_axi_rlast(axi32_rlast),
        .m_axi_rvalid(axi32_rvalid),
        .m_axi_rready(axi32_rready)
    );

    // ============================================================
    // Shared AXI Write Path
    // ============================================================

`ifdef NPU_IDMA
    // All producers send packed streams to one AXI64 backend. No writer
    // can issue new requests or consume another command's responses.
    assign wr = add_active_q ? add_wr : pool_active_q ? pool_wr : exec_wr;
    assign exec_wr_ack = aux_active ? '0 : ack;
    assign pool_wr_ack = pool_active_q ? ack : '0;
    assign add_wr_ack = add_active_q ? ack : '0;

    npu_idma_write #(.ADDR_WIDTH(ADDR_WIDTH), .ID_WIDTH(ID_WIDTH)) u_idma_write (
        .req_valid(wr.req_valid), .req_ready(ack.req_ready),
        .req_addr(wr.req_addr), .req_bytes(wr.req_bytes),
        .tdata(wr.tdata), .tkeep(wr.tkeep), .tlast(wr.tlast),
        .tvalid(wr.tvalid), .tready(ack.tready),
        .rsp_valid(ack.rsp_valid), .rsp_ready(wr.rsp_ready), .rsp_error(ack.rsp_error),
        .clk, .reset,
        .m_axi_awid, .m_axi_awaddr, .m_axi_awlen, .m_axi_awsize,
        .m_axi_awburst, .m_axi_awvalid, .m_axi_awready,
        .m_axi_wdata, .m_axi_wstrb, .m_axi_wlast, .m_axi_wvalid, .m_axi_wready,
        .m_axi_bid, .m_axi_bresp, .m_axi_bvalid, .m_axi_bready
    );
`ifndef SYNTHESIS
    always @(posedge clk) if (!reset) begin
        assert (!(pool_active_q && add_active_q));
        if (aux_active) assert (!buf_enable && !engine_busy);
    end
`endif
`else
    assign selected_aw =
        add_active_q ? add_aw : (pool_active_q ? pool_aw : exec_aw);
    assign selected_w =
        add_active_q ? add_w : (pool_active_q ? pool_w : exec_w);
    assign selected_bready =
        add_active_q ? add_bready : (pool_active_q ? pool_bready : exec_bready);

    assign exec_awready = !pool_active_q && !add_active_q && selected_awready;
    assign pool_awready = pool_active_q && !add_active_q && selected_awready;
    assign add_awready = add_active_q && selected_awready;

    assign exec_wready = !pool_active_q && !add_active_q && selected_wready;
    assign pool_wready = pool_active_q && !add_active_q && selected_wready;
    assign add_wready = add_active_q && selected_wready;

    assign exec_b = (pool_active_q || add_active_q) ? '0 : selected_b;
    assign pool_b = (pool_active_q && !add_active_q) ? selected_b : '0;
    assign add_b = add_active_q ? selected_b : '0;

    // Pool, ADD and the legacy result writer use the shared AXI32 path.
    if (AXI_WRITE_WIDTH == 64) begin : g_write64
        axi_write_width_adapter #(
            .ADDR_WIDTH(ADDR_WIDTH),
            .ID_WIDTH(ID_WIDTH)
        ) u_axi_write_width_adapter (
            .clk(clk), .reset(reset),
            .s_awid(selected_aw.id), .s_awaddr(selected_aw.addr),
            .s_awlen(selected_aw.len), .s_awsize(selected_aw.size),
            .s_awburst(selected_aw.burst), .s_awvalid(selected_aw.valid),
            .s_awready(selected_awready),
            .s_wdata(selected_w.data), .s_wstrb(selected_w.strb),
            .s_wlast(selected_w.last), .s_wvalid(selected_w.valid),
            .s_wready(selected_wready),
            .s_bid(selected_b.id), .s_bresp(selected_b.resp),
            .s_bvalid(selected_b.valid), .s_bready(selected_bready),
            .m_awid(m_axi_awid), .m_awaddr(m_axi_awaddr),
            .m_awlen(m_axi_awlen), .m_awsize(m_axi_awsize),
            .m_awburst(m_axi_awburst), .m_awvalid(m_axi_awvalid),
            .m_awready(m_axi_awready),
            .m_wdata(m_axi_wdata), .m_wstrb(m_axi_wstrb),
            .m_wlast(m_axi_wlast), .m_wvalid(m_axi_wvalid),
            .m_wready(m_axi_wready),
            .m_bid(m_axi_bid), .m_bresp(m_axi_bresp),
            .m_bvalid(m_axi_bvalid), .m_bready(m_axi_bready)
        );
    end else begin : g_write32
        assign {m_axi_awid, m_axi_awaddr, m_axi_awlen, m_axi_awsize,
                m_axi_awburst, m_axi_awvalid} = selected_aw;
        assign selected_awready = m_axi_awready;
        assign {m_axi_wdata, m_axi_wstrb, m_axi_wlast, m_axi_wvalid} = selected_w;
        assign selected_wready = m_axi_wready;
        assign selected_b = {m_axi_bid, m_axi_bresp, m_axi_bvalid};
        assign m_axi_bready = selected_bready;
    end

`endif
    // ============================================================
    // Top-Level Status
    // ============================================================

    assign busy =
        frontend_busy ||
        executor_busy ||
        pool_busy ||
        add_busy ||
        add_active_q ||
        pool_active_q ||
        desc_axi_busy ||
        desc_axi_done ||
        unsupported_pending_q;

    assign done = frontend_done;

    always_ff @(posedge clk) begin
        if (reset)
            error <= 1'b0;
        else if (start && !busy)
            error <= 1'b0;
        else if (
            // Child errors remain asserted until their next command. Sample
            // them with completion so a previous failure cannot poison a new
            // program while its first descriptor is still being fetched.
            (desc_axi_done && desc_axi_error) ||
            (executor_done && executor_error) ||
            (pool_done && pool_error) ||
            (add_done && add_error) ||
            unsupported_accept
        )
            error <= 1'b1;
    end

`ifdef NPU_PERF_ENABLE

    logic perf_run_start;
    logic perf_layer_start;
    logic perf_layer_done;

    assign perf_run_start = start && !busy;

    assign perf_layer_start =
        (executor_cmd_valid && executor_cmd_ready) ||
        (pool_cmd_valid && pool_cmd_ready) ||
        (add_cmd_valid && add_cmd_ready);

    assign perf_layer_done = frontend_exec_done;

    npu_perf_counters #(
        .DATA_WIDTH(AXI_WRITE_WIDTH)
    ) u_perf_monitor (
        .clk(clk),
        .reset(reset),

        .run_start(perf_run_start),
        .run_done(done),

        .layer_start(perf_layer_start),
        .layer_done(perf_layer_done),
        .layer_opcode(frontend_cmd_opcode),

        .executor_busy(executor_busy),
        .pool_busy(pool_busy),

        .arvalid(m_axi_arvalid),
        .arready(m_axi_arready),
        .rvalid(m_axi_rvalid),
        .rready(m_axi_rready),
        .rlast(m_axi_rlast),

        .awvalid(m_axi_awvalid),
        .awready(m_axi_awready),
        .wvalid(m_axi_wvalid),
        .wready(m_axi_wready),
        .wstrb(m_axi_wstrb),
        .wlast(m_axi_wlast),
        .bvalid(m_axi_bvalid),
        .bready(m_axi_bready),

        .total_cycles(perf_total_cycles),
        .executor_cycles(perf_executor_cycles),
        .pool_cycles(perf_pool_cycles),

        .ar_transactions(perf_ar_transactions),
        .r_beats(perf_r_beats),
        .aw_transactions(perf_aw_transactions),
        .w_beats(perf_w_beats),
        .written_bytes(perf_written_bytes),

        .ar_stall_cycles(perf_ar_stall_cycles),
        .r_wait_cycles(perf_r_wait_cycles),
        .aw_stall_cycles(perf_aw_stall_cycles),
        .w_stall_cycles(perf_w_stall_cycles),
        .b_wait_cycles(perf_b_wait_cycles),

        .layer_done_pulse(perf_layer_done_pulse),
        .completed_layer_index(perf_completed_layer_index),
        .completed_layer_opcode(perf_completed_layer_opcode),
        .completed_layer_cycles(perf_completed_layer_cycles),
        .completed_layer_executor_cycles(
            perf_completed_layer_executor_cycles
        ),
        .completed_layer_pool_cycles(
            perf_completed_layer_pool_cycles
        ),
        .completed_layer_ar(perf_completed_layer_ar),
        .completed_layer_r_beats(
            perf_completed_layer_r_beats
        ),
        .completed_layer_aw(perf_completed_layer_aw),
        .completed_layer_w_beats(
            perf_completed_layer_w_beats
        )
    );

`endif

    // Descriptor and quantization ABI: INT8 operands, INT32 parameters,
    // 32-bit descriptor/result words, 64-bit external reads and default writes.
    initial begin
`ifdef NPU_IDMA
        if (AXI_WRITE_WIDTH != 64)
            $fatal(1, "NPU_IDMA requires AXI_WRITE_WIDTH=64");
`endif
        if (AXI_WRITE_WIDTH != 32 && AXI_WRITE_WIDTH != 64)
            $fatal(1, "AXI_WRITE_WIDTH must be 32 or 64");
        if (DATA_WIDTH != 8 || ACC_WIDTH != 32 || MEM_WORD_WIDTH != 32)
            $fatal(1, "NPU descriptor ABI requires INT8/INT32 and 32-bit words");
    end

endmodule
