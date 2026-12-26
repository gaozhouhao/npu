module axi_read_mux #(
    parameter int unsigned ADDR_WIDTH = 64,
    parameter int unsigned DATA_WIDTH = 32,
    parameter int unsigned ID_WIDTH   = 1
) (
    input logic clk,
    input logic reset,

    // ============================================================
    // Descriptor read master
    // ============================================================

    input  logic [ID_WIDTH-1:0]   desc_arid,
    input  logic [ADDR_WIDTH-1:0] desc_araddr,
    input  logic [7:0]            desc_arlen,
    input  logic [2:0]            desc_arsize,
    input  logic [1:0]            desc_arburst,
    input  logic                  desc_arvalid,
    output logic                  desc_arready,

    output logic [ID_WIDTH-1:0]   desc_rid,
    output logic [DATA_WIDTH-1:0] desc_rdata,
    output logic [1:0]            desc_rresp,
    output logic                  desc_rlast,
    output logic                  desc_rvalid,
    input  logic                  desc_rready,

    // ============================================================
    // GEMM read master
    // ============================================================

    input  logic [ID_WIDTH-1:0]   gemm_arid,
    input  logic [ADDR_WIDTH-1:0] gemm_araddr,
    input  logic [7:0]            gemm_arlen,
    input  logic [2:0]            gemm_arsize,
    input  logic [1:0]            gemm_arburst,
    input  logic                  gemm_arvalid,
    output logic                  gemm_arready,

    output logic [ID_WIDTH-1:0]   gemm_rid,
    output logic [DATA_WIDTH-1:0] gemm_rdata,
    output logic [1:0]            gemm_rresp,
    output logic                  gemm_rlast,
    output logic                  gemm_rvalid,
    input  logic                  gemm_rready,

    // ============================================================
    // Shared external AXI read interface
    // ============================================================

    output logic [ID_WIDTH-1:0]   m_axi_arid,
    output logic [ADDR_WIDTH-1:0] m_axi_araddr,
    output logic [7:0]            m_axi_arlen,
    output logic [2:0]            m_axi_arsize,
    output logic [1:0]            m_axi_arburst,
    output logic                  m_axi_arvalid,
    input  logic                  m_axi_arready,

    input  logic [ID_WIDTH-1:0]   m_axi_rid,
    input  logic [DATA_WIDTH-1:0] m_axi_rdata,
    input  logic [1:0]            m_axi_rresp,
    input  logic                  m_axi_rlast,
    input  logic                  m_axi_rvalid,
    output logic                  m_axi_rready
);
    // Fixed descriptor priority applies only to an idle bus. Once ARVALID is
    // presented, the selected master must hold its payload until ARREADY. Keep
    // that grant during an address stall and throughout all response beats.
    typedef enum logic [1:0] {IDLE, HOLD_AR, RECEIVE} state_t;
    state_t state_q;
    logic owner_desc_q, select_desc;

    assign select_desc = state_q == IDLE ? desc_arvalid : owner_desc_q;
    assign m_axi_arvalid = state_q != RECEIVE &&
        (select_desc ? desc_arvalid : gemm_arvalid);
    assign desc_arready = m_axi_arvalid && select_desc && m_axi_arready;
    assign gemm_arready = m_axi_arvalid && !select_desc && m_axi_arready;

    always_comb begin
        m_axi_arid = '0;
        m_axi_araddr = '0;
        m_axi_arlen = '0;
        m_axi_arsize = '0;
        m_axi_arburst = '0;
        if (m_axi_arvalid) begin
            m_axi_arid = select_desc ? desc_arid : gemm_arid;
            m_axi_araddr = select_desc ? desc_araddr : gemm_araddr;
            m_axi_arlen = select_desc ? desc_arlen : gemm_arlen;
            m_axi_arsize = select_desc ? desc_arsize : gemm_arsize;
            m_axi_arburst = select_desc ? desc_arburst : gemm_arburst;
        end
    end

    assign m_axi_rready = state_q == RECEIVE &&
        (owner_desc_q ? desc_rready : gemm_rready);
    assign {desc_rid, desc_rdata, desc_rresp, desc_rlast, desc_rvalid} =
        state_q == RECEIVE && owner_desc_q ?
        {m_axi_rid, m_axi_rdata, m_axi_rresp, m_axi_rlast, m_axi_rvalid} : '0;
    assign {gemm_rid, gemm_rdata, gemm_rresp, gemm_rlast, gemm_rvalid} =
        state_q == RECEIVE && !owner_desc_q ?
        {m_axi_rid, m_axi_rdata, m_axi_rresp, m_axi_rlast, m_axi_rvalid} : '0;

    always_ff @(posedge clk) begin
        if (reset) begin
            state_q <= IDLE;
            owner_desc_q <= 1'b0;
        end else begin
            case (state_q)
                IDLE: if (m_axi_arvalid) begin
                    owner_desc_q <= select_desc;
                    state_q <= m_axi_arready ? RECEIVE : HOLD_AR;
                end
                HOLD_AR: if (m_axi_arvalid && m_axi_arready)
                    state_q <= RECEIVE;
                RECEIVE: if (m_axi_rvalid && m_axi_rready && m_axi_rlast)
                    state_q <= IDLE;
                default: state_q <= IDLE;
            endcase
        end
    end
endmodule
