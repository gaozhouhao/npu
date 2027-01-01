// Six native ports. The host may upload or inspect an image only when idle.
module queue5_recovery_top (
    input logic clk, reset, start, host,
    input logic [63:0] base,
    input logic [31:0] count,
    output logic done, error,
    input npu_idma_pkg::rd_cmd_t host_rd,
    output npu_idma_pkg::wide_read_t host_resp,
    input npu_idma_pkg::wide_write_t host_wr,
    output npu_idma_pkg::wr_ret_t host_ack,
    output logic [63:0] araddr, awaddr,
    output logic [7:0] arlen, awlen,
    output logic arid, arvalid, rready,
    input logic arready, rvalid, rlast, rid,
    input logic [255:0] rdata,
    input logic [1:0] rresp,
    output logic awid, awvalid, wvalid, wlast, bready,
    output logic [2:0] awsize,
    output logic [1:0] awburst,
    output logic [255:0] wdata,
    output logic [31:0] wstrb,
    input logic awready, wready, bvalid, bid,
    input logic [1:0] bresp
);
    import npu_idma_pkg::*;
    import npu_command_pkg::*;
    program_pkg::move_t move, issued_move;
    descriptor_t cmd, add_cmd;
    logic [95:0] plan;
    wire [31:0] main_id, add_id;
    wire launch, add_launch, fetching, move_done, move_error, shared_p4;
    wire gemv, dot_wide_mode;
    wire vdone, verror, vready, mdone, merror, aux_done, aux_error;
    rd_cmd_t fetch, vrd, mrd, ard, rd;
    wide_read_t resp, main_resp, fetch_ret;
    wide_write_t mwr, awr, wr;
    vae_pkg::wr_cmd_t vwr;
    wr_ret_t ack, main_ack, vack;
    queue5_operand_pkg::request_t gemv_req;
    wire [127:0] gemv_a_data, gemv_b_data;
    wire pool = cmd.opcode==OP_MAXPOOL || cmd.opcode==OP_GLOBAL_AVGPOOL;
    wire aux = pool || gemv;
    wire main_done = aux ? aux_done : mdone;
    wire main_error = aux ? aux_error : merror;
    wire rd_cmd_t main_rd = aux ? ard : mrd;
    wire wide_write_t main_wr = aux ? awr : mwr;
    wire [2:0] main_port = pool ? 3'd2 : 3'd1;
    wire [2:0] read_client, write_client;
    vae_pkg::rd_ret_t vresp;

    queue5_program frontend (
        .clk, .reset, .start, .base, .count, .done, .error,
        .fetch, .fetch_ret, .fetching, .launch, .cmd, .plan, .shared_p4,
        .main_id, .add_id, .add_cmd, .add_launch, .gemv, .dot_wide_mode,
        .add_done(vdone), .add_error(verror),
        .compute_done(main_done), .compute_error(main_error),
        .move(issued_move), .move_done, .move_error
    );
    queue5_matrix matrix (
        .clk, .reset, .start(launch && !aux), .cmd, .plan,
        .gemv_req, .gemv_a_data, .gemv_b_data,
        .done(mdone), .error(merror), .rd(mrd), .resp(aux ? '0 : main_resp),
        .wr(mwr), .ack(aux ? '0 : main_ack)
    );
    queue5_aux other (
        .clk, .reset, .start(launch && aux), .cmd, .gemv, .dot_wide_mode,
        .gemv_req, .gemv_a_data, .gemv_b_data,
        .done(aux_done), .error(aux_error), .rd(ard), .resp(aux ? main_resp : '0),
        .wr(awr), .ack(aux ? main_ack : '0)
    );
    vae_engine vae (
        .clk, .reset, .cmd_valid(add_launch), .cmd(add_cmd), .cmd_ready(vready),
        .busy(), .done(vdone), .error(verror), .rd(vrd), .rd_ret(vresp),
        .wr(vwr), .wr_ret(vack)
    );

    // Read and write locks are independent. Read credit returns on the last
    // accepted beat, write credit on the response. The route cannot change
    // during a stalled burst. LOAD cannot redirect a pending DDR read to P4.
    logic reading, writing, local_read, local_write, prefer_v_read, prefer_v_write;
    typedef enum logic [1:0] {MAIN, VECTOR, CODE, HOST} owner_t;
    owner_t read_owner, write_owner;
    wire load = issued_move.opcode==program_pkg::I_LOAD;
    wire store = issued_move.opcode==program_pkg::I_STORE;
    wire wait_move = (load && reading && !local_read) ||
                     (store && writing && !local_write);
    assign move = wait_move ? '0 : issued_move;
    wire vector_pending = vrd.req_valid && (!load || vrd.req_addr[63]);
    wire matrix_pending = main_rd.req_valid && (!load || main_rd.req_addr[63]);
    wire owner_t reader = reading ? read_owner : host ? HOST :
        (fetch.req_valid && !load) ? CODE :
        (vector_pending && (prefer_v_read || !matrix_pending)) ? VECTOR : MAIN;
    wire owner_t writer = writing ? write_owner : host ? HOST :
        (vwr.req_valid && (prefer_v_write || !main_wr.req_valid)) ? VECTOR : MAIN;
    assign read_client = reader==MAIN ? main_port : reader==VECTOR ? 3'd3 : 3'd2;
    assign write_client = writer==MAIN ? main_port : writer==VECTOR ? 3'd3 : 3'd2;
    always_comb begin
        case (reader)
            HOST: rd = host_rd;
            CODE: rd = fetch;
            VECTOR: rd = vrd;
            default: rd = main_rd;
        endcase
        if (reading || (load && !rd.req_addr[63])) rd.req_valid = 0;
        case (writer)
            HOST: wr = host_wr;
            VECTOR: wr = wide_write_t'(vwr);
            default: wr = main_wr;
        endcase
        if (writing) wr.req_valid = 0;
        if (!writing) begin
            wr.tvalid = 0;
            wr.rsp_ready = 0;
        end else wr.req_addr[63] = local_write;
    end
    wide_read_t reply;
    wr_ret_t completion;
    assign reply = '{req_ready:resp.req_ready && rd.req_valid,
        tvalid:resp.tvalid && reading, tdata:resp.tdata, tkeep:resp.tkeep,
        tlast:resp.tlast, error:resp.error};
    assign completion = '{req_ready:ack.req_ready && wr.req_valid, tready:ack.tready && writing,
                          rsp_valid:ack.rsp_valid && writing, rsp_error:ack.rsp_error && writing};
    assign main_resp = reader==MAIN ? reply : '0;
    assign fetch_ret = reader==CODE ? reply : '0;
    assign host_resp = reader==HOST ? reply : '0;
    assign vresp = '{req_ready:reader==VECTOR && reply.req_ready,
        tvalid:reader==VECTOR && reply.tvalid, tdata:reply.tdata,
        tlast:reply.tlast, error:reply.error};
    assign vack = writer==VECTOR ? completion : '0;
    assign main_ack = writer==MAIN ? completion : '0;
    assign host_ack = writer==HOST ? completion : '0;

    always_ff @(posedge clk) begin
        if (reset) begin
            reading <= 0;
            writing <= 0;
            prefer_v_read <= 0;
            prefer_v_write <= 0;
        end else begin
            if (reply.req_ready) begin
                reading <= 1;
                read_owner <= reader;
                local_read <= rd.req_addr[63];
                if (reader==MAIN || reader==VECTOR) prefer_v_read <= reader==MAIN;
            end else if (reply.tvalid && rd.tready && reply.tlast) reading <= 0;
            if (completion.req_ready) begin
                writing <= 1;
                write_owner <= writer;
                local_write <= wr.req_addr[63];
                prefer_v_write <= writer==MAIN;
            end else if (completion.rsp_valid && wr.rsp_ready) writing <= 0;
        end
    end
    queue5_native bus (.*);
`ifndef SYNTHESIS
    always @(posedge clk) if (!reset) begin
        if (launch) assert (!host && (aux || |plan));
        if (add_launch) assert (!host && vready);
        if (reading) assert (reader==read_owner);
        if (writing) assert (writer==write_owner);
    end
`endif
endmodule
