// Software-visible 64-byte descriptor and its combinational interpretation.
// Packed fields are listed from word 15 down to word 0 (little endian).
package npu_command_pkg;
    localparam logic [7:0] OP_GEMM = 1, OP_CONV = 2, OP_MAXPOOL = 3,
                           OP_GLOBAL_AVGPOOL = 4, OP_ADD = 5;
    typedef enum int unsigned {
        BIAS = 0, REQUANT = 1, RELU = 2, PER_CHANNEL = 3,
        SAME = 4, REUSE_A = 5, STATIONARY_B = 6, FUSE_POOL = 7
    } flag_index_t;

    typedef struct packed {
        logic [31:0] pool_config;
        logic [63:0] param_base;
        logic [31:0] c_stride, b_stride, a_stride; // Conv geometry or MaxPool pads
        logic [63:0] c_base, b_base, a_base;
        logic [31:0] k, n, m;
        logic [23:0] flags;
        logic [7:0] opcode;
    } descriptor_t;

    // No active engine also selects the descriptor fetch path.
    typedef enum logic [1:0] {ENGINE_NONE, ENGINE_GEMM, ENGINE_POOL, ENGINE_ADD} engine_t;
    typedef struct packed {
        engine_t engine;
        logic [31:0] a_stride, b_stride, c_stride;
        logic [31:0] input_h, input_w, input_c, kernel_h, kernel_w;
        logic [31:0] stride_h, stride_w, pad_top, pad_left, output_h, output_w;
        logic buffered;
        logic [31:0] tile_h, oc_tile;
    } dispatch_t;

`ifdef NPU_FLEXCROSS
    // Internal task sideband, paired with the unmodified 64-byte descriptor.
    // Port numbers match engine_t for the three compute destinations.
    typedef enum logic [1:0] {P_DMA, P_MATRIX, P_POOL, P_ADD} fc_port_t;
    typedef struct packed {
        logic [8:0] reserved;
        logic wait_prev, fused_pool, buffered;
        fc_port_t write_src, read_dst;
        logic [15:0] task_id;
    } fc_task_t;
    typedef struct packed {
        logic valid, error;
        logic [15:0] task_id;
    } fc_completion_t;

    // The vector unit shares P1 with GEMM. Keep the descriptor, task header
    // and DDR layout identical. Unsupported layouts stay on the GEMM path.
    function automatic logic gemv_eligible(input descriptor_t d);
        logic [64:0] a_end, b_end, c_end, p_end;
        logic [22:0] weight_bytes;
        weight_bytes = 23'(d.n[10:0]) * 23'(d.k[11:0]);
        a_end = 65'(d.a_base) + 65'(d.k);
        b_end = 65'(d.b_base) + 65'(weight_bytes);
        c_end = 65'(d.c_base) + 65'(d.n);
        p_end = 65'(d.param_base) + 16 + 12 * 65'(d.n[10:0]);
        return d.opcode == OP_GEMM && d.m == 1 && d.pool_config == 0 &&
            // Bias + per-channel requant, optional ReLU and REUSE_A.
            (d.flags & ~24'h24) == 24'h0b &&
            d.n > 0 && d.n <= 1024 && d.k > 0 && d.k <= 2048 && d.k[2:0] == 0 &&
            d.b_stride == d.k && d.a_stride[2:0] == 0 && d.c_stride >= d.n &&
            {d.a_base[2:0],d.b_base[2:0],d.c_base[2:0],d.param_base[2:0]} == 0 &&
            !a_end[64] && !b_end[64] && !c_end[64] && !p_end[64] &&
            // Different traversal orders are unsafe for in-place writes.
            (c_end <= 65'(d.a_base) || 65'(d.c_base) >= a_end) &&
            (c_end <= 65'(d.b_base) || 65'(d.c_base) >= b_end) &&
            (c_end <= 65'(d.param_base) || 65'(d.c_base) >= p_end);
    endfunction

    function automatic fc_task_t route_task(input logic [15:0] id,
                                            input dispatch_t decoded,
                                            input logic fuse_pool);
        fc_task_t header;
        header = '0;
        header.task_id = id;
        header.wait_prev = id != 0;
        header.read_dst = fc_port_t'(decoded.engine);
        header.buffered = decoded.engine == ENGINE_GEMM && decoded.buffered;
        header.fused_pool = decoded.engine == ENGINE_GEMM && fuse_pool;
        header.write_src = header.fused_pool ? P_POOL : header.read_dst;
        return header;
    endfunction
`endif

    // Conv accepts strides 1 and 2. SAME uses the encoded leading padding
    // for sampling, but ceil(input / stride) for the number of positions.
    function automatic logic [31:0] conv_extent(
        input logic [31:0] size, kernel, stride, pad,
        input logic same
    );
        logic [31:0] padded;
        padded = size + (pad << 1);
        if (size == 0 || kernel == 0 || (stride != 1 && stride != 2)) return 0;
        if (same) return stride == 2 ? (size + 1) >> 1 : size;
        if (padded < kernel) return 0;
        return ((padded - kernel) >> (stride == 2)) + 1;
    endfunction

    // Engines check each command. A buffered Conv is split before reaching
    // GEMM, so validate its full layer here, before CBUF can prefetch.
    function automatic dispatch_t decode(input descriptor_t d, input int unsigned addr_width,
                                         input int unsigned buf_banks, rows, cols, k_tile, count_width);
        dispatch_t cfg;
        logic [2:0] mode;
        logic [64:0] address_limit, param_bytes;
        logic [63:0] max_tiles;
        logic [63:0] b_stride, c_stride;
        logic valid;
        cfg = '0;
        valid = 1'b0;
        mode = d.flags[10:8];
        address_limit = 65'd1 << addr_width;
        max_tiles = (64'd1 << count_width) - 1;
        case (d.opcode)
            OP_GEMM, OP_CONV: begin
                cfg.engine = ENGINE_GEMM;
                cfg.a_stride = d.a_stride;
                cfg.b_stride = d.b_stride;
                cfg.c_stride = d.c_stride;
                cfg.buffered = d.opcode == OP_CONV && d.flags[23:16] == 8'ha5;
                valid = (cfg.buffered || d.flags[23:8] == 0) &&
                    (cfg.buffered || d.flags[FUSE_POOL] || d.pool_config == 0) &&
                    (d.flags[BIAS] || d.flags[REQUANT] || d.param_base == 0) &&
                    (!d.flags[SAME] || d.opcode == OP_CONV);
                if (d.opcode == OP_CONV) begin
                    cfg.input_h  = 32'(d.a_stride[15:0]);
                    cfg.input_w  = 32'(d.a_stride[31:16]);
                    cfg.input_c  = 32'(d.b_stride[15:0]);
                    cfg.kernel_h = 32'(d.b_stride[23:16]);
                    cfg.kernel_w = 32'(d.b_stride[31:24]);
                    cfg.stride_h = 32'(d.c_stride[7:0]);
                    cfg.stride_w = 32'(d.c_stride[15:8]);
                    cfg.pad_top  = 32'(d.c_stride[23:16]);
                    cfg.pad_left = 32'(d.c_stride[31:24]);
                    cfg.output_h = conv_extent(cfg.input_h, cfg.kernel_h,
                        cfg.stride_h, cfg.pad_top, d.flags[SAME]);
                    cfg.output_w = conv_extent(cfg.input_w, cfg.kernel_w,
                        cfg.stride_w, cfg.pad_left, d.flags[SAME]);

                    b_stride = (64'(d.k) + 7) & ~64'd7;
                    c_stride = 64'(d.n) << (d.flags[REQUANT] ? 0 : 2);
                    cfg.a_stride = 0;
                    cfg.b_stride = b_stride[31:0];
                    cfg.c_stride = c_stride[31:0];
                    valid = valid && cfg.input_c != 0 && cfg.output_h != 0 && cfg.output_w != 0 &&
                        64'(d.m) == 64'(cfg.output_h) * cfg.output_w &&
                        64'(d.k) == 64'(cfg.kernel_h) * cfg.kernel_w * cfg.input_c &&
                        b_stride[63:32] == 0 && c_stride[63:32] == 0 &&
                        d.c_base[1:0] == 0;
                    // A5 extends the Conv ABI. Word 15 describes only the
                    // dimensions split by the plan. Fused mode keeps its pool word.
                    if (cfg.buffered) begin
                        cfg.tile_h = mode <= 2 ? cfg.output_h : 32'(d.pool_config[15:0]);
                        cfg.oc_tile = mode == 1 || mode == 3 ? d.n : 32'(d.pool_config[31:16]);
                        // Bias/quant records follow a 16-byte header. Scalar
                        // requant alone reads only two words.
                        if (d.flags[PER_CHANNEL] || d.flags[BIAS])
                            param_bytes = 16 + 65'(d.n) * (d.flags[PER_CHANNEL] ? 12 : 4);
                        else
                            param_bytes = d.flags[REQUANT] ? 8 : 0;
                        // Check full ranges before any prefetch or subcommand
                        // offset can wrap. Fused output is checked by GEMM.
                        valid = valid && mode >= 1 && mode <= 4 &&
                            d.flags[15:12] != 0 && 32'(d.flags[15:12]) < buf_banks &&
                            (!d.flags[FUSE_POOL] || mode == 1) &&
                            cfg.tile_h != 0 && cfg.oc_tile != 0 && d.n != 0 &&
                            (cfg.oc_tile >= d.n || cfg.oc_tile[1:0] == 0) &&
                            64'(d.m) <= max_tiles * rows && 64'(d.n) <= max_tiles * cols &&
                            64'(d.k) <= max_tiles * k_tile &&
                            !(d.flags[REUSE_A] && d.flags[STATIONARY_B]) &&
                            (!d.flags[FUSE_POOL] || !d.flags[STATIONARY_B] || d.k <= k_tile) &&
                            (d.flags[REQUANT] || !(d.flags[PER_CHANNEL] || d.flags[RELU] || d.flags[FUSE_POOL])) &&
                            d.param_base[1:0] == 0 && 65'(d.param_base) + param_bytes <= address_limit &&
                            d.b_base[2:0] == 0 &&
                            65'(d.a_base) + 65'(cfg.input_h)*cfg.input_w*cfg.input_c <= address_limit &&
                            65'(d.b_base) + 65'(d.n)*cfg.b_stride <= address_limit &&
                            (d.flags[FUSE_POOL] ||
                             65'(d.c_base) + 65'(d.m)*cfg.c_stride <= address_limit);
                    end
                end
            end
            OP_MAXPOOL, OP_GLOBAL_AVGPOOL: begin
                cfg.engine = ENGINE_POOL;
                valid = d.flags == 0 && d.b_base == 0 && d.param_base == 0 &&
                    d.b_stride == 0 && d.c_stride == 0 &&
                    (d.opcode == OP_MAXPOOL || (d.a_stride == 0 && d.pool_config == 0));
            end
            OP_ADD: begin
                cfg.engine = ENGINE_ADD;
`ifdef NPU_VAE
                valid = vae_pkg::encoding_ok(d.flags,d.b_base,d.param_base) &&
                    d.m != 0 && d.m[1:0] == 0 && d.pool_config == 0 &&
`else
                valid = d.flags[23:1] == 0 && d.pool_config == 0 &&
`endif
                    d.n == 0 && d.k == 0 &&
                    d.a_stride == 0 && d.b_stride == 0 && d.c_stride == 0;
            end
            default: valid = 1'b0;
        endcase
        // No address may be silently truncated by the physical bus.
        if (((d.a_base | d.b_base | d.c_base | d.param_base) >> addr_width) != 0)
            valid = 1'b0;
        if (!valid) cfg.engine = ENGINE_NONE;
        return cfg;
    endfunction
endpackage
