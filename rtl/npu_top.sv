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

    import npu_command_pkg::*;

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

    // Command dispatch and engine ownership. The engines never share a layer.
    descriptor_t cmd;
    dispatch_t cfg;
    engine_t active_q;
    logic run_start, frontend_busy, frontend_cmd_valid, frontend_cmd_ready;
    logic frontend_exec_done, frontend_exec_error;
    logic executor_cmd_ready, executor_busy, executor_done, executor_error;
    logic pool_cmd_ready, pool_busy, pool_done, pool_error;
    logic add_cmd_ready, add_busy, add_done, add_error;

    // AXI32 carries descriptor words and the matrix parameter stream.
    // ENGINE_NONE is reserved for the read-only descriptor client.
    axar_t ar [4];
    axr_t r [4];
    logic [3:0] rready;
`ifdef NPU_IDMA
    logic [1:0] arready;
    npu_idma_pkg::rd_cmd_t pool_rd, add_rd, aux_rd;
    npu_idma_pkg::rd_ret_t pool_rd_ack, add_rd_ack, aux_rd_ack;
    npu_idma_pkg::wr_cmd_t pool_wr, add_wr, exec_wr, wr;
    npu_idma_pkg::wr_ret_t pool_wr_ack, add_wr_ack, exec_wr_ack, ack;
`else
    logic [3:0] arready;
    axaw_t aw [4];
    axw_t w [4];
    axb_t b [1:3];
    logic [3:0] bready;
    logic [3:1] awready, wready;
    axaw_t selected_aw;
    axw_t selected_w;
    axb_t selected_b;
    logic selected_awready, selected_wready, selected_bready;
`endif
    logic desc_req, desc_ready, desc_valid, desc_last;
    logic desc_busy, desc_done, desc_error;
    logic [63:0] desc_addr;
    logic [31:0] desc_data;

`ifdef NPU_PROGRAM
    logic [63:0] pool_output_last;
    assign cfg = decode(cmd, ADDR_WIDTH, CONV_BUF_BANK_NUM, ROWS, COLS,
                        K_TILE_SIZE, TILE_COUNT_WIDTH);
`elsif NPU_FLEXCROSS
    // A single decoder serves the fill slot. Preserve the active geometry
    // while the word reader overwrites that slot with the next descriptor.
    descriptor_t next_cmd;
    dispatch_t decoded, active_cfg_q;
    logic next_valid;
    logic [63:0] next_addr, pool_output_last;
    assign decoded = decode(next_cmd, ADDR_WIDTH, CONV_BUF_BANK_NUM, ROWS, COLS,
                            K_TILE_SIZE, TILE_COUNT_WIDTH);
    assign cfg = active_q == ENGINE_NONE ? decoded : active_cfg_q;
`else
    assign cfg = decode(cmd, ADDR_WIDTH, CONV_BUF_BANK_NUM, ROWS, COLS,
                        K_TILE_SIZE, TILE_COUNT_WIDTH);
`endif
    assign busy = frontend_busy || desc_busy || desc_done ||
                  executor_busy || pool_busy || add_busy;
    assign run_start = start && !busy;

    always_comb begin
        case (cfg.engine)
            ENGINE_GEMM: frontend_cmd_ready = executor_cmd_ready;
            ENGINE_POOL: frontend_cmd_ready = pool_cmd_ready;
            ENGINE_ADD:  frontend_cmd_ready = add_cmd_ready;
            default:     frontend_cmd_ready = 1'b1; // consume a rejected descriptor
        endcase
    end

    // Child error flags may outlive a command. Sample only the engine which
    // owns the current layer, on its completion edge.
    always_comb begin
        case (active_q)
            ENGINE_GEMM: {frontend_exec_done, frontend_exec_error} = {executor_done, executor_error};
            ENGINE_POOL: {frontend_exec_done, frontend_exec_error} = {pool_done, pool_error};
            ENGINE_ADD:  {frontend_exec_done, frontend_exec_error} = {add_done, add_error};
            default:     {frontend_exec_done, frontend_exec_error} = '0;
        endcase
    end

`ifdef NPU_PROGRAM
    localparam int PROGRAM_BYTES = CONV_BUF_BANK_NUM * CONV_BUF_BANK_SIZE;
    logic [31:0] desc_beats;
    fc_task_t active_task_q;
    program_pkg::move_t move;
    logic move_done, move_error, program_gemv;
    assign active_q = engine_t'(active_task_q.read_dst);
    program_dispatch #(.DESC_COUNT_WIDTH(DESC_COUNT_WIDTH), .L1M_BYTES(PROGRAM_BYTES)) u_frontend (
        .clk, .reset, .start(run_start), .desc_base, .desc_count,
        .busy(frontend_busy), .done, .error,
        .mem_read_req(desc_req), .mem_read_addr(desc_addr), .mem_read_beats(desc_beats),
        .mem_read_ready(desc_ready), .mem_read_valid(desc_valid), .mem_read_last(desc_last),
        .mem_read_data(desc_data), .mem_read_done(desc_done), .mem_read_error(desc_error),
        .cmd, .cfg, .pool_output_last, .active_task(active_task_q),
        .cmd_valid(frontend_cmd_valid), .cmd_ready(frontend_cmd_ready),
        .select_gemv(program_gemv), .compute_done(frontend_exec_done),
        .compute_error(frontend_exec_error), .move, .move_done, .move_error
    );
`else
`ifdef NPU_FLEXCROSS
    // One ordered compute slot and one independent next-layer LOAD.
    // A prefetched descriptor cannot issue or overwrite cmd until retirement.
    logic [15:0] next_task_id_q;
    fc_task_t task_offer, active_task_q;
    fc_completion_t task_completion;
    wire task_valid = frontend_cmd_valid && cfg.engine != ENGINE_NONE;
    wire task_ready = frontend_cmd_ready;
    assign task_offer = route_task(next_task_id_q, cfg, cmd.flags[FUSE_POOL]);
    assign active_q = engine_t'(active_task_q.read_dst);
    wire task_issue = task_valid && task_ready;
    logic bg_busy, bg_error, compute_finished_q, compute_error_q;
    wire retire_task = (frontend_exec_done || compute_finished_q) && !bg_busy;
    wire task_failed = bg_error || (compute_finished_q ? compute_error_q : frontend_exec_error);
    assign task_completion = '{valid: retire_task, error: retire_task && task_failed,
                               task_id: active_task_q.task_id};
    always_ff @(posedge clk) begin
        if (reset || run_start) begin
            next_task_id_q <= '0;
            active_task_q <= '0;
        end else if (task_completion.valid) begin
            active_task_q <= '0;
            next_task_id_q <= task_completion.task_id + 16'd1;
        end else if (task_issue) begin
            active_task_q <= task_offer;
            active_cfg_q <= decoded;
        end
    end

    // The last weight beat can still be queued at P4 when compute finishes.
    always_ff @(posedge clk) begin
        if (reset || run_start || task_completion.valid) begin
            compute_finished_q <= 0;
            compute_error_q <= 0;
        end else if (frontend_exec_done) begin
            compute_finished_q <= 1;
            compute_error_q <= frontend_exec_error;
        end
    end

    // Guard both early reads against the current DDR write footprint. Use
    // half-open byte ranges including row gaps, with carry beyond 64 bits.
    // Fused pooling can only shrink the intermediate matrix.
    logic [65:0] output_end;
    always_comb begin
        case (active_q)
            ENGINE_ADD:  output_end = 66'(cmd.c_base) + 66'(cmd.m);
            ENGINE_POOL: output_end = 66'(pool_output_last) + 1;
            ENGINE_GEMM: output_end = 66'(cmd.c_base) + 66'(cmd.m-1)*cfg.c_stride +
                66'(cmd.n) * (cmd.flags[REQUANT] ? 66'd1 : 66'(ACC_WIDTH)/8);
            default: output_end = '0;
        endcase
    end
    function automatic logic independent_read(input logic [63:0] addr, bytes);
        return 66'(addr)+66'(bytes) <= 66'(cmd.c_base) || 66'(addr) >= output_end;
    endfunction
    wire prefetch_ok = independent_read(next_addr, 64'd64);
    wire [31:0] first_oc = decoded.oc_tile < next_cmd.n ? decoded.oc_tile : next_cmd.n;
    wire [63:0] bg_bytes = 64'(first_oc) * decoded.b_stride;
    wire bg_valid = next_valid && !frontend_exec_done && !compute_finished_q &&
        decoded.engine == ENGINE_GEMM && decoded.buffered &&
        independent_read(next_cmd.b_base, bg_bytes);
`else
    always_ff @(posedge clk) begin
        if (reset || frontend_exec_done) active_q <= ENGINE_NONE;
        else if (frontend_cmd_valid && frontend_cmd_ready) active_q <= cfg.engine;
    end
`endif

    npu_command_reader #(
        .ADDR_WIDTH(ADDR_WIDTH), .DESC_COUNT_WIDTH(DESC_COUNT_WIDTH)
    ) u_frontend (
        .clk, .reset, .start(run_start), .desc_base, .desc_count,
        .busy(frontend_busy), .done, .error,
        .mem_read_req(desc_req), .mem_read_addr(desc_addr), .mem_read_ready(desc_ready),
        .mem_read_valid(desc_valid && desc_last), .mem_read_data(desc_data),
        .mem_read_error(desc_done && desc_error),
        .cmd, .cmd_valid(frontend_cmd_valid), .cmd_ready(frontend_cmd_ready),
        .cmd_reject(cfg.engine == ENGINE_NONE),
`ifdef NPU_FLEXCROSS
        .prefetch_ok, .next_addr, .next_cmd, .next_valid,
        .exec_done(task_completion.valid), .exec_error(task_completion.error)
`else
        .exec_done(frontend_exec_done), .exec_error(frontend_exec_error)
`endif
    );

`endif
    axi_read_master #(
        .ADDR_WIDTH(ADDR_WIDTH), .DATA_WIDTH(MEM_WORD_WIDTH), .ID_WIDTH(ID_WIDTH)
    ) u_desc_reader (
        .clk, .reset, .req_valid(desc_req), .req_ready(desc_ready),
        .req_addr(ADDR_WIDTH'(desc_addr)),
`ifdef NPU_PROGRAM
        .req_beats(desc_beats),
`else
        .req_beats(32'd1),
`endif
        .data_valid(desc_valid), .data_ready(1'b1), .data(desc_data), .data_last(desc_last),
        .busy(desc_busy), .done(desc_done), .error(desc_error),
        .m_axi_arid(ar[ENGINE_NONE].id), .m_axi_araddr(ar[ENGINE_NONE].addr),
        .m_axi_arlen(ar[ENGINE_NONE].len), .m_axi_arsize(ar[ENGINE_NONE].size),
        .m_axi_arburst(ar[ENGINE_NONE].burst), .m_axi_arvalid(ar[ENGINE_NONE].valid),
        .m_axi_arready(arready[int'(ENGINE_NONE)]),
        .m_axi_rid(r[ENGINE_NONE].id), .m_axi_rdata(r[ENGINE_NONE].data),
        .m_axi_rresp(r[ENGINE_NONE].resp), .m_axi_rlast(r[ENGINE_NONE].last),
        .m_axi_rvalid(r[ENGINE_NONE].valid), .m_axi_rready(rready[ENGINE_NONE])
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

    // A buffered Conv retains its geometry across all subcommands.
    wire executor_cmd_valid = frontend_cmd_valid && cfg.engine == ENGINE_GEMM;
`ifdef NPU_PROGRAM
    wire buf_enable = 1'b0;
`elsif NPU_FLEXCROSS
    wire buf_enable = active_q == ENGINE_NONE ?
        frontend_cmd_valid && task_offer.buffered : active_task_q.buffered;
`else
    wire buf_enable = cfg.buffered && cfg.engine == ENGINE_GEMM;
`endif
`ifdef NPU_IDMA
    wire pool_active_q = active_q == ENGINE_POOL;
    wire add_active_q = active_q == ENGINE_ADD;
`endif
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
`ifdef NPU_FLEXCROSS
    // GEMV is another implementation of a P1 task. Decode only at issue,
    // then keep ownership through the final data and response handshakes.
    logic gemv_ready, gemv_busy, gemv_done, gemv_error;
    npu_idma_pkg::rd_cmd_t gemv_rd;
    npu_idma_pkg::rd_ret_t gemv_rd_ack;
    npu_idma_pkg::wr_cmd_t gemv_wr, gemm_wr;
    npu_idma_pkg::wr_ret_t gemv_wr_ack, gemm_wr_ack;
`ifdef NPU_PROGRAM
    wire select_gemv = program_gemv;
    initial if (ADDR_WIDTH != 64 || AXI_WRITE_WIDTH != 64 || DATA_WIDTH != 8 ||
                ACC_WIDTH != 32 || ROWS != 4 || COLS != 4 || K_TILE_SIZE < 8 ||
                TILE_COUNT_WIDTH < 9)
        $fatal(1, "Program v1 requires the INT8 4x4 AXI64 target");
`elsif NPU_DISABLE_GEMV
    wire select_gemv = 1'b0;
`else
    // Preserve GEMM's tile-count limits even for small simulation tiles.
    wire select_gemv = ADDR_WIDTH == 64 && AXI_WRITE_WIDTH == 64 &&
        DATA_WIDTH == 8 && ACC_WIDTH == 32 && ROWS == 4 && COLS == 4 &&
        K_TILE_SIZE >= 8 && TILE_COUNT_WIDTH >= 9 && gemv_eligible(cmd);
`endif
    wire gemv_active = !gemv_ready;
    wire gemm_start = buf_enable ? buf_launch : executor_cmd_valid && !select_gemv;
    assign executor_cmd_ready = select_gemv ? gemv_ready : buf_enable ? buf_ready : engine_ready;
    assign executor_done = gemv_active ? gemv_done : buf_enable ? buf_done : engine_done;
    assign executor_busy = gemv_active ? gemv_busy : buf_enable ? !buf_ready : engine_busy;
    assign executor_error = gemv_active ? gemv_error : buf_enable ? buf_failed : engine_error;
    assign exec_wr = gemv_active ? gemv_wr : gemm_wr;
    assign gemm_wr_ack = gemv_active ? '0 : exec_wr_ack;
    assign gemv_wr_ack = gemv_active ? exec_wr_ack : '0;
    flexcross_gemv u_gemv (
        .clk, .reset, .cmd, .cmd_valid(executor_cmd_valid && select_gemv),
        .cmd_ready(gemv_ready), .busy(gemv_busy), .done(gemv_done), .error(gemv_error),
        .rd(gemv_rd), .rd_ack(gemv_rd_ack), .wr(gemv_wr), .wr_ack(gemv_wr_ack)
    );
`else
    wire gemm_start = buf_enable ? buf_launch : executor_cmd_valid;
    assign executor_cmd_ready = buf_enable ? buf_ready : engine_ready;
    assign executor_done = buf_enable ? buf_done : engine_done;
    assign executor_busy = buf_enable ? !buf_ready : engine_busy;
    assign executor_error = buf_enable ? buf_failed : engine_error;
`endif
`ifdef NPU_IDMA
    // Commands share one external reader. Keep its owner until both streams drain.
    wire aux_active = pool_active_q || add_active_q;
    logic [63:0] aux_addr;
    logic [31:0] aux_len;
    logic aux_valid, aux_rready, fetch_ready, fetch_rvalid;
    assign mem64_arsize = operand64_arsize;
    assign mem64_arburst = operand64_arburst;
`ifndef NPU_FLEXCROSS
    assign aux_rd = add_active_q ? add_rd : pool_active_q ? pool_rd : '0;
    assign pool_rd_ack = pool_active_q ? aux_rd_ack : '0;
    assign add_rd_ack = add_active_q ? aux_rd_ack : '0;
    assign operand64_arready = !aux_active && fetch_ready;
    assign operand64_rvalid = !aux_active && fetch_rvalid;
`endif

`ifdef NPU_FLEXCROSS
    // Fixed dependencies stay in the matrix pipeline. Only transfers
    // between independently selected endpoints enter the crossbar.
    // Task headers still identify the four logical clients. P4 is a
    // physical memory endpoint selected internally on a per-task basis.
`ifdef NPU_PROGRAM
    localparam int FC_PORTS = 6;
    localparam int R_TRANS = 5;
`else
    localparam int FC_PORTS = 5;
`endif
    typedef logic [$clog2(FC_PORTS)-1:0] route_t;
    localparam route_t R_DMA = route_t'(P_DMA), R_MATRIX = route_t'(P_MATRIX),
                       R_POOL = route_t'(P_POOL), R_ADD = route_t'(P_ADD), R_L1M = 3'd4;

    logic [FC_PORTS-1:0] tx_valid, tx_ready, tx_last, rx_valid, rx_ready, rx_last;
    route_t [FC_PORTS-1:0] tx_dest, rx_src;
    logic [FC_PORTS-1:0][127:0] tx_data, rx_data;
    logic fc_busy;
    logic fc_fuse_valid, fc_fuse_ready, fc_pool_ready;
    logic [127:0] fc_fuse_data;
    wire fc_fusing = active_task_q.fused_pool;
    wire fc_port_t job_dest = active_task_q.read_dst;
    wire fc_port_t write_source = active_task_q.write_src;

    // A/B loads have a bank grant before they post. Pool reserves one
    // accumulator block. The ADD engine already limits its chunks to 128 B.
    logic [31:0] operand64_rows, operand64_stride;
    npu_idma_pkg::tensor_shape_t pool_shape, job_shape;
    npu_idma_pkg::rd_cmd_t tensor_job;
    npu_idma_pkg::rd_ret_t tensor_result;
    logic [1:0] read_target;
    logic tensor_busy;
    always_comb begin
        job_shape = npu_idma_pkg::LINEAR;
        tensor_job = '0;
        case (job_dest)
            P_POOL: begin
                tensor_job = pool_rd;
                job_shape = pool_shape;
            end
            P_ADD: tensor_job = add_rd;
            P_MATRIX: if (gemv_active) tensor_job = gemv_rd;
            else begin
                tensor_job.req_valid = operand64_arvalid;
                tensor_job.req_addr = operand64_araddr;
                tensor_job.req_bytes = (operand64_arlen + 32'd1) << 3;
                job_shape.rows = operand64_rows;
                job_shape.stride = 64'(operand64_stride);
            end
            default: tensor_job = '0;
        endcase
        case (read_target)
            P_POOL: tensor_job.tready = pool_rd.tready;
            P_ADD: tensor_job.tready = add_rd.tready;
            P_MATRIX: tensor_job.tready = gemv_active ? gemv_rd.tready : operand64_rready;
            default: tensor_job.tready = 1'b0;
        endcase
    end
    flexcross_tensor_reader u_tensor_read (
        .clk, .reset, .job(tensor_job), .shape(job_shape), .job_dest,
        .result(tensor_result), .segment(aux_rd), .response(aux_rd_ack),
        .dest(read_target), .busy(tensor_busy)
    );
    assign pool_rd_ack = read_target == P_POOL ? tensor_result : '0;
    assign add_rd_ack = read_target == P_ADD ? tensor_result : '0;
    assign gemv_rd_ack = read_target == P_MATRIX && gemv_active ? tensor_result : '0;
    assign operand64_arready = read_target == P_MATRIX && !gemv_active && tensor_result.req_ready;
    assign operand64_rvalid = read_target == P_MATRIX && !gemv_active && tensor_result.tvalid;
    assign operand64_rdata = tensor_result.tdata;
    assign operand64_rlast = tensor_result.tlast;
    assign operand64_rresp = {tensor_result.error, 1'b0};
    assign operand64_rid = '0;

`ifdef NPU_VAE
    vae_pkg::rd_ret_t vret;
    vae_pkg::wr_cmd_t vwr;
    npu_idma_pkg::rd_cmd_t vrd;
    npu_idma_pkg::wr_ret_t vack;
`ifdef NPU_SC_EVENTS
    assign sc_ports::tx_ready = tx_ready[R_ADD];
    assign sc_ports::p4_src = rx_src[R_L1M];
`endif
    vae_fabric u_vae_fabric (
        .vrd, .vret, .vwr, .vack,
`ifdef NPU_SC_EVENTS
        .rd(sc_ports::rd), .rd_ret(sc_ports::rd_ret),
        .wr(sc_ports::wr), .wr_ret(sc_ports::wr_ret),
        .raw_valid(sc_ports::rx_valid), .raw_last(sc_ports::rx_last),
        .raw_data(sc_ports::rx_data), .raw_ready(sc_ports::rx_ready),
`else
        .rd(add_rd), .rd_ret(add_rd_ack), .wr(add_wr), .wr_ret(add_wr_ack),
        .raw_valid(), .raw_last(), .raw_data(), .raw_ready(rx_ready[R_ADD]),
`endif
`else
    npu_flexcross #(.PORTS(FC_PORTS)) u_flexcross (
`endif
        .clk, .reset, .busy(fc_busy),
        .in_valid(tx_valid), .in_ready(tx_ready), .in_last(tx_last),
        .in_dest(tx_dest), .in_data(tx_data),
        .out_valid(rx_valid), .out_ready(rx_ready), .out_last(rx_last),
        .out_src(rx_src), .out_data(rx_data)
    );

    // The tensor reader holds read_port until the tail is consumed.
    logic [31:0] pool_reuse_bytes;
    wire route_t read_port = route_t'(read_target);
`ifdef NPU_PROGRAM
    npu_idma_pkg::wr_cmd_t ddr_wr;
    npu_idma_pkg::wr_ret_t ddr_ack;
    wire route_t result_port = cmd.c_base[63] ? R_L1M : R_DMA;
    program_fabric #(.ID_WIDTH(ID_WIDTH), .BANKS(CONV_BUF_BANK_NUM),
                     .BANK_BYTES(CONV_BUF_BANK_SIZE)) u_program_fabric (
        .clk, .reset, .move, .move_done, .move_error,
        .aux_valid, .aux_addr, .aux_len, .fetch_ready, .read_port,
        .local_write(cmd.c_base[63]), .writer_ready(tx_ready[route_t'(write_source)]),
        .wr, .ack, .ddr_wr, .ddr_ack,
        .tx_valid({tx_valid[R_TRANS],tx_valid[R_L1M],tx_valid[R_DMA]}),
        .tx_ready({tx_ready[R_TRANS],tx_ready[R_L1M],tx_ready[R_DMA]}),
        .tx_last({tx_last[R_TRANS],tx_last[R_L1M],tx_last[R_DMA]}),
        .tx_data({tx_data[R_TRANS],tx_data[R_L1M],tx_data[R_DMA]}),
        .tx_dest({tx_dest[R_TRANS],tx_dest[R_L1M],tx_dest[R_DMA]}),
        .rx_valid({rx_valid[R_TRANS],rx_valid[R_L1M],rx_valid[R_DMA]}),
        .rx_ready({rx_ready[R_TRANS],rx_ready[R_L1M],rx_ready[R_DMA]}),
        .rx_last({rx_last[R_TRANS],rx_last[R_L1M],rx_last[R_DMA]}),
        .rx_data({rx_data[R_TRANS],rx_data[R_L1M],rx_data[R_DMA]}),
        .araddr(mem64_araddr), .arlen(mem64_arlen), .arid(mem64_arid),
        .arvalid(mem64_arvalid), .arready(mem64_arready), .rready(mem64_rready),
        .rvalid(mem64_rvalid), .rlast(mem64_rlast), .rid(mem64_rid),
        .rdata(mem64_rdata), .rresp(mem64_rresp)
    );
`else
    localparam int L1M_BYTES = CONV_BUF_BANK_NUM * CONV_BUF_BANK_SIZE;
    wire route_t result_port = R_DMA;
    wire staged = pool_active_q && pool_reuse_bytes != 0 && pool_reuse_bytes <= L1M_BYTES;
    logic [ID_WIDTH-1:0] local_id;
    logic [1:0] local_resp;
    logic [63:0] local_data;
    assign tx_dest[R_L1M] = read_port;
    assign tx_data[R_L1M] = 128'({local_id, local_resp, local_data});

`endif
    logic [ID_WIDTH-1:0] raw_id;
    logic [1:0] raw_resp;
    logic [63:0] raw_data;
    assign rx_ready[R_MATRIX] = read_target == P_MATRIX && aux_rready;
    assign fetch_rvalid = rx_valid[read_port];
    assign {raw_id, raw_resp, raw_data} = rx_data[read_port][65+ID_WIDTH:0];
    assign rx_ready[R_POOL] = read_target == P_POOL ? aux_rready : fc_pool_ready;
    assign rx_ready[R_ADD] = read_target == P_ADD && aux_rready;

    // Fused pooling receives postprocessed rows before generating the
    // final writer stream. Only the selected writer owns the iDMA request.
    assign tx_dest[R_MATRIX] = fc_fusing ? R_POOL : result_port;
    assign tx_valid[R_MATRIX] = fc_fusing ? fc_fuse_valid : (write_source == P_MATRIX && exec_wr.tvalid);
    assign tx_data[R_MATRIX] = fc_fusing ? fc_fuse_data : 128'({exec_wr.tkeep, exec_wr.tdata});
    assign tx_last[R_MATRIX] = fc_fusing || exec_wr.tlast;
    assign fc_fuse_ready = fc_fusing && tx_ready[R_MATRIX];
    assign tx_dest[R_POOL] = result_port;
    assign tx_valid[R_POOL] = write_source == P_POOL && wr.tvalid;
    assign tx_data[R_POOL] = 128'({wr.tkeep, wr.tdata});
    assign tx_last[R_POOL] = wr.tlast;
    assign tx_dest[R_ADD] = result_port;
    assign tx_valid[R_ADD] = add_active_q && add_wr.tvalid;
    assign tx_data[R_ADD] = 128'({add_wr.tkeep, add_wr.tdata});
    assign tx_last[R_ADD] = add_wr.tlast;
`ifdef NPU_PROGRAM
`ifndef SYNTHESIS
    always @(posedge clk) if (!reset) begin
        if (tensor_busy) assert (read_target == job_dest);
        if (done) assert (!fc_busy && !tensor_busy && active_q == ENGINE_NONE && move.opcode == 0);
    end
`endif
`else
    assign ack.tready = tx_ready[route_t'(write_source)];

`ifndef SYNTHESIS
    always @(posedge clk) if (!reset) begin
        if (task_valid && task_ready) assert (active_q == ENGINE_NONE);
        if (gemv_active) assert (active_q == ENGINE_GEMM && !engine_busy && !buf_enable);
        if (task_completion.valid) assert (active_q != ENGINE_NONE && active_task_q == task_offer);
        if (rx_valid[R_DMA]) assert (rx_src[R_DMA] == route_t'(write_source));
        if (rx_valid[R_MATRIX]) assert (rx_src[R_MATRIX] == (buf_enable ? R_L1M : R_DMA) && !aux_active);
        if (rx_valid[R_ADD]) assert (rx_src[R_ADD] == R_DMA && add_active_q);
        if (tx_valid[R_L1M]) begin
            assert (buf_enable ^ staged);
            assert (tx_dest[R_L1M] == (staged ? R_POOL : R_MATRIX));
        end
        if (rx_valid[R_POOL]) assert (rx_src[R_POOL] ==
            (staged ? R_L1M : pool_active_q ? R_DMA : R_MATRIX));
        if (rx_valid[R_L1M]) begin
            assert (rx_src[R_L1M] == R_DMA && (buf_enable || staged || bg_busy));
            assert (rx_data[R_L1M][127] == (buf_enable || bg_busy));
        end
        if (tensor_busy) assert (read_target == job_dest);
        if (task_completion.valid) assert (!fc_busy && !tensor_busy && !bg_busy);
        if (bg_busy) assert (active_q != ENGINE_NONE && next_valid && !task_issue);
        assert ($onehot0({executor_busy, pool_busy, add_busy}));
    end
`ifdef NPU_PERF_ENABLE
    logic [31:0] routed [FC_PORTS];
    logic [31:0] parallel_cycles, stalled_cycles;
    always_ff @(posedge clk) begin
        if (reset || run_start || task_completion.valid) begin
            if (!reset && task_completion.valid) begin
                if (select_gemv)
                    $display("GEMV_TASK id=%0d k=%0d n=%0d error=%0d",
                        active_task_q.task_id, cmd.k, cmd.n, gemv_error);
                $display("FLEXCROSS_TASK header=%08h error=%0b", active_task_q, task_completion.error);
                $display("FLEXCROSS_LAYER dma=%0d matrix=%0d pool=%0d add=%0d parallel=%0d stalled=%0d l1m=%0d",
                    routed[0], routed[1], routed[2], routed[3],
                    parallel_cycles, stalled_cycles, routed[R_L1M]);
            end
            for (int i=0; i<FC_PORTS; i++) routed[i] <= 0;
            parallel_cycles <= 0;
            stalled_cycles <= 0;
        end else begin
            for (int i=0; i<FC_PORTS; i++)
                if (tx_valid[i] && tx_ready[i]) routed[i] <= routed[i]+1;
            if ($countones(rx_valid & rx_ready) > 1) parallel_cycles <= parallel_cycles+1;
            if (|(tx_valid & ~tx_ready)) stalled_cycles <= stalled_cycles+1;
        end
    end
`endif
`endif
`endif
`endif

    idma_read_align u_read_align (
        .clk, .reset, .rd(aux_rd), .ack(aux_rd_ack),
`ifdef NPU_FLEXCROSS
        .req_valid(aux_valid), .req_ready(fetch_ready),
        .req_addr(aux_addr), .req_len(aux_len),
        .tvalid(fetch_rvalid), .tready(aux_rready),
        .tdata(raw_data), .tlast(rx_last[read_port]),
        .resp(raw_id != '0 ? 2'b10 : raw_resp)
`else
        .req_valid(aux_valid), .req_ready(aux_active && fetch_ready),
        .req_addr(aux_addr), .req_len(aux_len),
        .tvalid(aux_active && fetch_rvalid), .tready(aux_rready),
        .tdata(operand64_rdata), .tlast(operand64_rlast), .resp(operand64_rresp)
`endif
    );
`else
    assign mem64_arsize = buf_enable ? 3'd3 : operand64_arsize;
    assign mem64_arburst = buf_enable ? 2'b01 : operand64_arburst;

`endif
`ifdef NPU_PROGRAM
    assign {buf_ready,buf_launch,buf_done,buf_failed} = 4'b1000;
    assign {buf_m_start,buf_n_start,buf_m_count,buf_n_count} = '0;
`else
    // Sample the actual PE valid wavefront for simulation reports.
    logic [ROWS*COLS-1:0] buf_mac_fire;
`ifdef NPU_PERF_ENABLE
`ifndef SYNTHESIS
    for (genvar row=0; row<ROWS; row++) begin : gen_buf_perf_row
        for (genvar c=0; c<COLS; c++) begin : gen_buf_perf_col
            assign buf_mac_fire[row*COLS+c] =
                !u_npu_gemm_engine.u_gemm_tile_compute.u_gemm_array.clear &&
                u_npu_gemm_engine.u_gemm_tile_compute.u_gemm_array.array_a_valid[row][c] &&
                u_npu_gemm_engine.u_gemm_tile_compute.u_gemm_array.array_b_valid[row][c];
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
        .logical_k(cmd.k),
        .report_done(executor_done && (cmd.opcode == OP_CONV)),
        .weight_outer(cmd.flags[11]), .data_banks(cmd.flags[15:12]),
        .ih(cfg.input_h), .iw(cfg.input_w), .ic(cfg.input_c), .kh(cfg.kernel_h),
        .stride_h(cfg.stride_h), .pad_top(cfg.pad_top), .oh(cfg.output_h),
        .ow(cfg.output_w), .oc(cmd.n), .b_stride(cfg.b_stride),
        .tile_h(cfg.tile_h), .oc_tile(cfg.oc_tile), .a_base(cmd.a_base), .b_base(cmd.b_base),
        .ready(buf_ready), .launch(buf_launch), .done(buf_done), .failed(buf_failed),
        .engine_ready, .engine_done, .engine_error,
        .m_offset(buf_m_start), .n_offset(buf_n_start), .m_count(buf_m_count), .n_count(buf_n_count),
`ifdef NPU_IDMA
`ifdef NPU_FLEXCROSS
        .staged, .stage_bytes(pool_reuse_bytes),
        .bg_clear(run_start || task_issue), .bg_valid, .bg_busy, .bg_error,
        .bg_base(next_cmd.b_base), .bg_bytes, .bg_banks(next_cmd.flags[15:12]),
        .s_addr(aux_addr), .s_len(aux_len), .s_id('0),
        .s_valid(aux_valid), .s_ready(fetch_ready),
        .fc_req_dest(buf_enable || staged ? R_L1M : read_port), .fc_rd_dest(tx_dest[R_DMA]),
        .fc_rd_valid(tx_valid[R_DMA]), .fc_rd_ready(tx_ready[R_DMA]),
        .fc_rd_data(tx_data[R_DMA]), .fc_rd_last(tx_last[R_DMA]),
        .fc_fill_valid(rx_valid[R_L1M]), .fc_fill_ready(rx_ready[R_L1M]),
        .fc_fill_data(rx_data[R_L1M]), .fc_fill_last(rx_last[R_L1M]),
        .s_rready(tx_ready[R_L1M]), .s_rvalid(tx_valid[R_L1M]), .s_last(tx_last[R_L1M]),
        .s_data(local_data), .s_rid(local_id), .s_resp(local_resp),
`else
        .s_addr(aux_active ? aux_addr : operand64_araddr),
        .s_len(aux_active ? aux_len : operand64_arlen),
        .s_id(aux_active ? '0 : operand64_arid),
        .s_valid(aux_active ? aux_valid : operand64_arvalid), .s_ready(fetch_ready),
        .s_rready(aux_active ? aux_rready : operand64_rready),
        .s_rvalid(fetch_rvalid), .s_last(operand64_rlast), .s_data(operand64_rdata),
`endif
`else
        .s_addr(operand64_araddr), .s_len(operand64_arlen), .s_id(operand64_arid),
        .s_valid(operand64_arvalid), .s_ready(operand64_arready), .s_rready(operand64_rready),
        .s_rvalid(operand64_rvalid), .s_last(operand64_rlast), .s_data(operand64_rdata),
`endif
`ifndef NPU_FLEXCROSS
        .s_rid(operand64_rid), .s_resp(operand64_rresp),
`endif
        .araddr(mem64_araddr), .arlen(mem64_arlen), .arid(mem64_arid),
        .arvalid(mem64_arvalid), .arready(mem64_arready), .rready(mem64_rready),
        .rvalid(mem64_rvalid), .rlast(mem64_rlast), .rid(mem64_rid),
        .rdata(mem64_rdata), .rresp(mem64_rresp)
    );

`endif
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
`ifdef NPU_FLEXCROSS
        .fc_fuse_valid, .fc_fuse_ready, .fc_fuse_data,
        .fc_pool_valid(fc_fusing && rx_valid[R_POOL]), .fc_pool_ready, .fc_pool_data(rx_data[R_POOL]),
`endif
        .operand64_arid(operand64_arid),
        .operand64_araddr(operand64_araddr),
`ifdef NPU_FLEXCROSS
        .operand64_rows, .operand64_stride,
`endif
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
        .cmd_valid(gemm_start), .cmd_ready(engine_ready),
        .cmd_m(buf_enable ? buf_m_count : cmd.m), .cmd_n(buf_enable ? buf_n_count : cmd.n),
        .cmd_k(cmd.k), .cmd_param_base(ADDR_WIDTH'(cmd.param_base)),
        .cmd_a_base(ADDR_WIDTH'(cmd.a_base)),
        .cmd_b_base(ADDR_WIDTH'(cmd.b_base + 64'(offset_n)*cfg.b_stride)),
        .cmd_c_base(ADDR_WIDTH'(cmd.c_base + 64'(offset_m)*cfg.c_stride +
            64'(offset_n)*(cmd.flags[REQUANT] ? 1 : 4))),
        .conv_buf_m_offset(offset_m), .conv_buf_n_offset(offset_n),
        .cmd_a_stride_bytes(cfg.a_stride), .cmd_b_stride_bytes(cfg.b_stride),
        .cmd_c_stride_bytes(cfg.c_stride),
        .cmd_conv_mode(cmd.opcode == OP_CONV),
        .cmd_conv_input_h(cfg.input_h), .cmd_conv_input_w(cfg.input_w),
        .cmd_conv_input_c(cfg.input_c), .cmd_conv_kernel_h(cfg.kernel_h),
        .cmd_conv_kernel_w(cfg.kernel_w), .cmd_conv_stride_h(cfg.stride_h),
        .cmd_conv_stride_w(cfg.stride_w), .cmd_conv_pad_top(cfg.pad_top),
        .cmd_conv_pad_left(cfg.pad_left), .cmd_conv_output_w(cfg.output_w),
        .cmd_conv_output_positions(buf_enable ? offset_m + buf_m_count : cmd.m),
        .cmd_bias_en(cmd.flags[BIAS]), .cmd_requant_en(cmd.flags[REQUANT]),
        .cmd_relu_en(cmd.flags[RELU]), .cmd_per_channel_en(cmd.flags[PER_CHANNEL]),
        .cmd_multi_k_a_reuse(cmd.flags[REUSE_A]),
        .cmd_b_stationary(cmd.flags[STATIONARY_B]),
        .cmd_fuse_maxpool(cmd.flags[FUSE_POOL]), .cmd_pool_config(cmd.pool_config),
        .busy(engine_busy), .done(engine_done), .error(engine_error), .acc_out,
        .m_axi_arid(ar[ENGINE_GEMM].id), .m_axi_araddr(ar[ENGINE_GEMM].addr),
        .m_axi_arlen(ar[ENGINE_GEMM].len), .m_axi_arsize(ar[ENGINE_GEMM].size),
        .m_axi_arburst(ar[ENGINE_GEMM].burst), .m_axi_arvalid(ar[ENGINE_GEMM].valid),
        .m_axi_arready(arready[int'(ENGINE_GEMM)]),
        .m_axi_rid(r[ENGINE_GEMM].id), .m_axi_rdata(r[ENGINE_GEMM].data),
        .m_axi_rresp(r[ENGINE_GEMM].resp), .m_axi_rlast(r[ENGINE_GEMM].last),
        .m_axi_rvalid(r[ENGINE_GEMM].valid), .m_axi_rready(rready[ENGINE_GEMM]),
`ifdef NPU_IDMA
`ifdef NPU_FLEXCROSS
        .wr(gemm_wr), .ack(gemm_wr_ack)
`else
        .wr(exec_wr), .ack(exec_wr_ack)
`endif
`else
        .m_axi_awid(aw[ENGINE_GEMM].id), .m_axi_awaddr(aw[ENGINE_GEMM].addr),
        .m_axi_awlen(aw[ENGINE_GEMM].len), .m_axi_awsize(aw[ENGINE_GEMM].size),
        .m_axi_awburst(aw[ENGINE_GEMM].burst), .m_axi_awvalid(aw[ENGINE_GEMM].valid),
        .m_axi_awready(awready[ENGINE_GEMM]),
        .m_axi_wdata(w[ENGINE_GEMM].data), .m_axi_wstrb(w[ENGINE_GEMM].strb),
        .m_axi_wlast(w[ENGINE_GEMM].last), .m_axi_wvalid(w[ENGINE_GEMM].valid),
        .m_axi_wready(wready[ENGINE_GEMM]),
        .m_axi_bid(b[ENGINE_GEMM].id), .m_axi_bresp(b[ENGINE_GEMM].resp),
        .m_axi_bvalid(b[ENGINE_GEMM].valid), .m_axi_bready(bready[ENGINE_GEMM])
`endif
    );

`ifdef NPU_IDMA
    idma_pool_engine #(
        .ADDR_WIDTH(ADDR_WIDTH)
`else
    npu_pool_engine #(
        .ADDR_WIDTH(ADDR_WIDTH), .ID_WIDTH(ID_WIDTH)
`endif
    ) u_pool (
        .clk, .reset,
        .cmd_valid(frontend_cmd_valid && cfg.engine == ENGINE_POOL),
        .cmd_ready(pool_cmd_ready), .cmd_global_avg(cmd.opcode == OP_GLOBAL_AVGPOOL),
        .cmd_input_base(ADDR_WIDTH'(cmd.a_base)), .cmd_output_base(ADDR_WIDTH'(cmd.c_base)),
        .cmd_input_h(cmd.m), .cmd_input_w(cmd.n), .cmd_channels(cmd.k),
        .cmd_pool_config(cmd.pool_config), .cmd_pool_padding(cmd.a_stride),
        .busy(pool_busy), .done(pool_done), .error(pool_error),
`ifdef NPU_IDMA
        .rd_req_valid(pool_rd.req_valid), .rd_req_ready(pool_rd_ack.req_ready),
        .rd_req_addr(pool_rd.req_addr), .rd_req_bytes(pool_rd.req_bytes),
`ifdef NPU_FLEXCROSS
        .rd_shape(pool_shape), .reuse_bytes(pool_reuse_bytes), .output_last(pool_output_last),
`endif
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
        .m_axi_arid(ar[ENGINE_POOL].id), .m_axi_araddr(ar[ENGINE_POOL].addr),
        .m_axi_arlen(ar[ENGINE_POOL].len), .m_axi_arsize(ar[ENGINE_POOL].size),
        .m_axi_arburst(ar[ENGINE_POOL].burst), .m_axi_arvalid(ar[ENGINE_POOL].valid),
        .m_axi_arready(arready[ENGINE_POOL]),
        .m_axi_rid(r[ENGINE_POOL].id), .m_axi_rdata(r[ENGINE_POOL].data),
        .m_axi_rresp(r[ENGINE_POOL].resp), .m_axi_rlast(r[ENGINE_POOL].last),
        .m_axi_rvalid(r[ENGINE_POOL].valid), .m_axi_rready(rready[ENGINE_POOL]),
        .m_axi_awid(aw[ENGINE_POOL].id), .m_axi_awaddr(aw[ENGINE_POOL].addr),
        .m_axi_awlen(aw[ENGINE_POOL].len), .m_axi_awsize(aw[ENGINE_POOL].size),
        .m_axi_awburst(aw[ENGINE_POOL].burst), .m_axi_awvalid(aw[ENGINE_POOL].valid),
        .m_axi_awready(awready[ENGINE_POOL]),
        .m_axi_wdata(w[ENGINE_POOL].data), .m_axi_wstrb(w[ENGINE_POOL].strb),
        .m_axi_wlast(w[ENGINE_POOL].last), .m_axi_wvalid(w[ENGINE_POOL].valid),
        .m_axi_wready(wready[ENGINE_POOL]),
        .m_axi_bid(b[ENGINE_POOL].id), .m_axi_bresp(b[ENGINE_POOL].resp),
        .m_axi_bvalid(b[ENGINE_POOL].valid), .m_axi_bready(bready[ENGINE_POOL])
`endif
    );

`ifdef NPU_VAE
    vae_engine u_residual_add (
        .clk, .reset, .rd(vrd), .rd_ret(vret), .wr(vwr), .wr_ret(vack),
`ifdef NPU_SC_EVENTS
        .cmd(sc_ports::add_cmd), .cmd_valid(sc_ports::add_start),
`else
        .cmd, .cmd_valid(frontend_cmd_valid && cfg.engine == ENGINE_ADD),
`endif
        .cmd_ready(add_cmd_ready), .busy(add_busy), .done(add_done), .error(add_error)
    );
`ifdef NPU_SC_EVENTS
    assign {sc_ports::add_ready,sc_ports::add_done,sc_ports::add_fault} =
        {add_cmd_ready,add_done,add_error};
    assign add_rd = '0;
    assign add_wr = '0;
`endif
`else
`ifdef NPU_IDMA
    idma_add_engine #(
        .ADDR_WIDTH(ADDR_WIDTH)
`else
    npu_add_engine #(
        .ADDR_WIDTH(ADDR_WIDTH), .ID_WIDTH(ID_WIDTH)
`endif
    ) u_residual_add (
        .clk, .reset,
        .cmd_valid(frontend_cmd_valid && cfg.engine == ENGINE_ADD),
        .cmd_ready(add_cmd_ready), .cmd_elements(cmd.m), .cmd_relu(cmd.flags[0]),
        .cmd_a_base(ADDR_WIDTH'(cmd.a_base)), .cmd_b_base(ADDR_WIDTH'(cmd.b_base)),
        .cmd_c_base(ADDR_WIDTH'(cmd.c_base)), .cmd_param_base(ADDR_WIDTH'(cmd.param_base)),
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
        .m_axi_arid(ar[ENGINE_ADD].id), .m_axi_araddr(ar[ENGINE_ADD].addr),
        .m_axi_arlen(ar[ENGINE_ADD].len), .m_axi_arsize(ar[ENGINE_ADD].size),
        .m_axi_arburst(ar[ENGINE_ADD].burst), .m_axi_arvalid(ar[ENGINE_ADD].valid),
        .m_axi_arready(arready[ENGINE_ADD]),
        .m_axi_rid(r[ENGINE_ADD].id), .m_axi_rdata(r[ENGINE_ADD].data),
        .m_axi_rresp(r[ENGINE_ADD].resp), .m_axi_rlast(r[ENGINE_ADD].last),
        .m_axi_rvalid(r[ENGINE_ADD].valid), .m_axi_rready(rready[ENGINE_ADD]),
        .m_axi_awid(aw[ENGINE_ADD].id), .m_axi_awaddr(aw[ENGINE_ADD].addr),
        .m_axi_awlen(aw[ENGINE_ADD].len), .m_axi_awsize(aw[ENGINE_ADD].size),
        .m_axi_awburst(aw[ENGINE_ADD].burst), .m_axi_awvalid(aw[ENGINE_ADD].valid),
        .m_axi_awready(awready[ENGINE_ADD]),
        .m_axi_wdata(w[ENGINE_ADD].data), .m_axi_wstrb(w[ENGINE_ADD].strb),
        .m_axi_wlast(w[ENGINE_ADD].last), .m_axi_wvalid(w[ENGINE_ADD].valid),
        .m_axi_wready(wready[ENGINE_ADD]),
        .m_axi_bid(b[ENGINE_ADD].id), .m_axi_bresp(b[ENGINE_ADD].resp),
        .m_axi_bvalid(b[ENGINE_ADD].valid), .m_axi_bready(bready[ENGINE_ADD])
`endif
    );
`endif

    // The width adapter accepts exactly one AXI32 transaction at a time.
    axar_t selected_ar;
    axr_t selected_r;
    logic selected_arready, selected_rready;

`ifdef NPU_FLEXCROSS
    // Parameter reads take priority at an idle boundary. Keep returning
    // data to the accepted client even if the active task changes.
    engine_t compat_owner_q;
    wire engine_t compat_client = ar[ENGINE_GEMM].valid ? ENGINE_GEMM : ENGINE_NONE;
    logic compat_inflight_q;
    assign selected_ar = compat_inflight_q ? '0 : ar[compat_client];
    assign selected_rready = rready[compat_owner_q];
    always_ff @(posedge clk) begin
        if (reset) begin
            compat_inflight_q <= 0;
            compat_owner_q <= ENGINE_NONE;
        end else if (selected_ar.valid && selected_arready) begin
            compat_inflight_q <= 1;
            compat_owner_q <= compat_client;
        end else if (selected_r.valid && selected_rready && selected_r.last)
            compat_inflight_q <= 0;
    end
`else
    assign selected_ar = ar[active_q];
    assign selected_rready = rready[active_q];
`endif
`ifdef NPU_IDMA
    // Pool and ADD use the 64-bit iDMA reader exclusively.
    assign ar[ENGINE_POOL] = '0;
    assign ar[ENGINE_ADD] = '0;
    assign rready[ENGINE_POOL] = 1'b0;
    assign rready[ENGINE_ADD] = 1'b0;
`endif
    for (genvar i=0; i<$bits(arready); i++) begin : gen_reader
`ifdef NPU_FLEXCROSS
        assign arready[i] = !compat_inflight_q && compat_client == engine_t'(i) && selected_arready;
        assign r[i] = compat_owner_q == engine_t'(i) ? selected_r : '0;
`else
        assign arready[i] = (active_q == engine_t'(i)) && selected_arready;
        assign r[i] = (active_q == engine_t'(i)) ? selected_r : '0;
`endif
    end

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

        .s_arid(selected_ar.id),
        .s_araddr(selected_ar.addr),
        .s_arlen(selected_ar.len),
        .s_arsize(selected_ar.size),
        .s_arburst(selected_ar.burst),
        .s_arvalid(selected_ar.valid),
        .s_arready(selected_arready),

        .s_rid(selected_r.id),
        .s_rdata(selected_r.data),
        .s_rresp(selected_r.resp),
        .s_rlast(selected_r.last),
        .s_rvalid(selected_r.valid),
        .s_rready(selected_rready),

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

`ifdef NPU_IDMA
    // All producers send packed streams to one AXI64 backend. No writer
    // can issue new requests or consume another command's responses.
    assign wr = add_active_q ? add_wr : pool_active_q ? pool_wr : exec_wr;
    assign exec_wr_ack = aux_active ? '0 : ack;
    assign pool_wr_ack = pool_active_q ? ack : '0;
    assign add_wr_ack = add_active_q ? ack : '0;

    npu_idma_write #(.ADDR_WIDTH(ADDR_WIDTH), .ID_WIDTH(ID_WIDTH)) u_idma_write (
`ifdef NPU_PROGRAM
        .req_valid(ddr_wr.req_valid), .req_ready(ddr_ack.req_ready),
        .req_addr(ddr_wr.req_addr), .req_bytes(ddr_wr.req_bytes),
        .tdata(ddr_wr.tdata), .tkeep(ddr_wr.tkeep), .tlast(ddr_wr.tlast),
        .tvalid(ddr_wr.tvalid), .tready(ddr_ack.tready),
        .rsp_valid(ddr_ack.rsp_valid), .rsp_ready(ddr_wr.rsp_ready), .rsp_error(ddr_ack.rsp_error),
`else
        .req_valid(wr.req_valid), .req_ready(ack.req_ready),
        .req_addr(wr.req_addr), .req_bytes(wr.req_bytes),
`ifdef NPU_FLEXCROSS
        .tdata(rx_data[R_DMA][63:0]), .tkeep(rx_data[R_DMA][71:64]), .tlast(rx_last[R_DMA]),
        .tvalid(rx_valid[R_DMA]), .tready(rx_ready[R_DMA]),
`else
        .tdata(wr.tdata), .tkeep(wr.tkeep), .tlast(wr.tlast),
        .tvalid(wr.tvalid), .tready(ack.tready),
`endif
        .rsp_valid(ack.rsp_valid), .rsp_ready(wr.rsp_ready), .rsp_error(ack.rsp_error),
`endif
        .clk, .reset,
        .m_axi_awid, .m_axi_awaddr, .m_axi_awlen, .m_axi_awsize,
        .m_axi_awburst, .m_axi_awvalid, .m_axi_awready,
        .m_axi_wdata, .m_axi_wstrb, .m_axi_wlast, .m_axi_wvalid, .m_axi_wready,
        .m_axi_bid, .m_axi_bresp, .m_axi_bvalid, .m_axi_bready
    );
`ifndef SYNTHESIS
    always @(posedge clk) if (!reset) begin
        if (aux_active) assert (!buf_enable && !engine_busy);
    end
`endif
`else
    assign aw[ENGINE_NONE] = '0;
    assign w[ENGINE_NONE] = '0;
    assign bready[ENGINE_NONE] = 1'b0;
    assign selected_aw = aw[active_q];
    assign selected_w = w[active_q];
    assign selected_bready = bready[active_q];
    for (genvar i=1; i<4; i++) begin : gen_writer
        assign awready[i] = (active_q == engine_t'(i)) && selected_awready;
        assign wready[i] = (active_q == engine_t'(i)) && selected_wready;
        assign b[i] = (active_q == engine_t'(i)) ? selected_b : '0;
    end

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

`ifdef NPU_PERF_ENABLE

    logic perf_layer_start;
    logic perf_layer_done;

    assign perf_layer_start = frontend_cmd_valid && frontend_cmd_ready &&
                              cfg.engine != ENGINE_NONE;
`ifdef NPU_PROGRAM
    assign perf_layer_done = frontend_exec_done;
`elsif NPU_FLEXCROSS
    assign perf_layer_done = task_completion.valid;
`else
    assign perf_layer_done = frontend_exec_done;
`endif

    npu_perf_counters #(
        .DATA_WIDTH(AXI_WRITE_WIDTH)
    ) u_perf_monitor (
        .clk(clk),
        .reset(reset),

        .run_start(run_start),
        .run_done(done),

        .layer_start(perf_layer_start),
        .layer_done(perf_layer_done),
        .layer_opcode(cmd.opcode),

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
