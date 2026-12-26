// Stream aligned, contiguous words in page-safe AXI4 INCR bursts. The caller
// keeps each data beat stable until data_ready. One burst can be outstanding.
module axi_write_master #(
    parameter int unsigned ADDR_WIDTH = 64,
    parameter int unsigned DATA_WIDTH = 32,
    parameter int unsigned ID_WIDTH = 1,
    // Row and ADD controllers can retire directly on the last B handshake.
    parameter bit REGISTER_RESPONSE = 1'b1,
    // A result row must consume its full stream even if one burst fails.
    parameter bit DRAIN_ON_ERROR = 1'b0
) (
    input  logic clk,
    input  logic reset,

    input  logic                  req_valid,
    output logic                  req_ready,
    input  logic [ADDR_WIDTH-1:0] req_addr,
    input  logic [31:0]           req_beats,
    input  logic                  data_valid,
    output logic                  data_ready,
    input  logic [DATA_WIDTH-1:0] data,

    output logic busy,
    output logic done,
    output logic error,

    output logic [ID_WIDTH-1:0]   m_axi_awid,
    output logic [ADDR_WIDTH-1:0] m_axi_awaddr,
    output logic [7:0]            m_axi_awlen,
    output logic [2:0]            m_axi_awsize,
    output logic [1:0]            m_axi_awburst,
    output logic                  m_axi_awvalid,
    input  logic                  m_axi_awready,

    output logic [DATA_WIDTH-1:0]     m_axi_wdata,
    output logic [(DATA_WIDTH/8)-1:0] m_axi_wstrb,
    output logic                      m_axi_wlast,
    output logic                      m_axi_wvalid,
    input  logic                      m_axi_wready,

    input  logic [ID_WIDTH-1:0] m_axi_bid,
    input  logic [1:0]          m_axi_bresp,
    input  logic                m_axi_bvalid,
    output logic                m_axi_bready
);
    localparam int unsigned DATA_BYTES = DATA_WIDTH / 8;
    localparam int unsigned BYTE_SHIFT = $clog2(DATA_BYTES);
    localparam logic [ADDR_WIDTH-1:0] ALIGN_MASK = ADDR_WIDTH'(DATA_BYTES - 1);

    typedef enum logic [1:0] {ST_IDLE, ST_SEND, ST_WAIT_B, ST_DONE} state_t;
    state_t state_q;
    logic [ADDR_WIDTH-1:0] addr_q;
    logic [31:0] remaining_q;
    logic [8:0] sent_q, burst_beats;
    logic aw_sent_q, error_q;
    logic aw_fire, w_fire, b_fire, bad_response, final_response;
    logic sending_data;

    // The burst address and size stay fixed until B, even if the last W beat
    // arrives before AW. Nine bits distinguish 256 accepted beats from zero.
    always_comb begin
        logic [31:0] page_beats;
        page_beats = (32'd4096 - 32'(addr_q[11:0])) >> BYTE_SHIFT;
        burst_beats = remaining_q > 32'd256 ? 9'd256 : remaining_q[8:0];
        if (32'(burst_beats) > page_beats)
            burst_beats = page_beats[8:0];
    end

    assign req_ready = state_q == ST_IDLE;
    assign m_axi_awid = '0;
    assign m_axi_awaddr = addr_q;
    assign m_axi_awlen = 8'(burst_beats - 9'd1);
    assign m_axi_awsize = 3'(BYTE_SHIFT);
    assign m_axi_awburst = 2'b01;
    assign m_axi_awvalid = state_q == ST_SEND && !aw_sent_q;
    assign aw_fire = m_axi_awvalid && m_axi_awready;

    assign sending_data = state_q == ST_SEND && sent_q < burst_beats;
    assign m_axi_wdata = data;
    assign m_axi_wstrb = '1;
    assign m_axi_wvalid = sending_data && data_valid;
    assign m_axi_wlast = sending_data && sent_q == burst_beats - 9'd1;
    assign data_ready = sending_data && m_axi_wready;
    assign w_fire = m_axi_wvalid && m_axi_wready;

    assign m_axi_bready = state_q == ST_WAIT_B;
    assign b_fire = m_axi_bvalid && m_axi_bready;
    assign bad_response = m_axi_bresp != 2'b00 || m_axi_bid != '0;
    assign final_response = b_fire && (remaining_q == 32'(burst_beats) ||
        (bad_response && !DRAIN_ON_ERROR));

    assign done = state_q == ST_DONE || (!REGISTER_RESPONSE && final_response);
    assign busy = state_q != ST_IDLE && !done;
    assign error = error_q || (!REGISTER_RESPONSE && b_fire && bad_response);

    always_ff @(posedge clk) begin
        if (reset) begin
            state_q <= ST_IDLE;
            addr_q <= '0;
            remaining_q <= '0;
            sent_q <= '0;
            aw_sent_q <= 1'b0;
            error_q <= 1'b0;
        end else begin
            case (state_q)
                ST_IDLE: if (req_valid) begin
                    addr_q <= req_addr;
                    remaining_q <= req_beats;
                    sent_q <= '0;
                    aw_sent_q <= 1'b0;
                    error_q <= 1'b0;
                    if (req_beats == 0)
                        state_q <= ST_DONE;
                    else if ((req_addr & ALIGN_MASK) != '0) begin
                        error_q <= 1'b1;
                        state_q <= ST_DONE;
                    end else
                        state_q <= ST_SEND;
                end
                ST_SEND: begin
                    if (aw_fire) aw_sent_q <= 1'b1;
                    if (w_fire) sent_q <= sent_q + 9'd1;
                    if ((aw_sent_q || aw_fire) &&
                        (sent_q == burst_beats || (w_fire && m_axi_wlast)))
                        state_q <= ST_WAIT_B;
                end
                ST_WAIT_B: if (b_fire) begin
                    if (bad_response) error_q <= 1'b1;
                    if (final_response)
                        state_q <= REGISTER_RESPONSE ? ST_DONE : ST_IDLE;
                    else begin
                        addr_q <= addr_q + (ADDR_WIDTH'(burst_beats) << BYTE_SHIFT);
                        remaining_q <= remaining_q - 32'(burst_beats);
                        sent_q <= '0;
                        aw_sent_q <= 1'b0;
                        state_q <= ST_SEND;
                    end
                end
                ST_DONE: state_q <= ST_IDLE;
                default: state_q <= ST_IDLE;
            endcase
        end
    end
endmodule
