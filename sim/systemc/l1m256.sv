// Simulation-only P4 adapter. The SystemC RAM accepts one 32-byte access
// per bank per edge. A crossing read joins adjacent lines over two edges.
module program_l1m #(parameter int BANKS=256, BANK_BYTES=4096) (
    input logic clk, reset,
    input npu_idma_pkg::rd_cmd_t rd,
    output npu_idma_pkg::wide_read_t rd_ack,
    input npu_idma_pkg::wide_write_t wr,
    output npu_idma_pkg::wr_ret_t wr_ack
);
    import "DPI-C" function void sc_ram256(
        input bit read_en, input int unsigned rword, input bit write_en,
        input int unsigned wword, mask, input bit [255:0] data, output bit [255:0] result);
    localparam int CAPACITY = BANKS * BANK_BYTES;
    localparam int ADDR_WIDTH = $clog2(CAPACITY), WORD_WIDTH = ADDR_WIDTH-5;
    localparam int BANK_LSB = $clog2(BANK_BYTES)-5;
    initial assert (BANKS==256 && BANK_BYTES==4096);
    function automatic logic invalid(input logic [63:0] addr, input logic [31:0] bytes);
        return bytes==0 || 65'(addr)+65'(bytes)>65'(CAPACITY);
    endfunction
    function automatic logic [31:0] keep(input logic [31:0] bytes);
        return bytes>=32 ? '1 : 32'hffffffff >> (32-bytes);
    endfunction

    logic reading, prime, rd_bad;
    logic [31:0] left;
    logic [4:0] offset;
    logic [WORD_WIDTH-1:0] next_word;
    logic [255:0] current, prev;
    wire rd_start = !reset && !reading && rd.req_valid;
    wire rd_invalid = invalid(rd.req_addr,rd.req_bytes) || |rd.req_addr[1:0] || |rd.req_bytes[1:0];
    wire consume = reading && !prime && rd.tready;
    wire join_line = 32'(offset)+left > 32 && offset!=0;
    wire read_en = rd_start ? !rd_invalid :
        !reset && !rd_bad && (prime || (consume && left>32 && (offset==0 || 32'(offset)+left>64)));
    wire [WORD_WIDTH-1:0] rword = rd_start ? rd.req_addr[ADDR_WIDTH-1:5] : next_word;
    wire [511:0] pair_data = join_line ? {current,prev} : {256'd0,current};
    assign rd_ack = '{req_ready:!reset && !reading, tvalid:reading && !prime,
        tdata:rd_bad ? 256'b0 : 256'(pair_data >> (8*offset)), tkeep:keep(left),
        tlast:reading && left<=32, error:rd_bad && left<=32};

    typedef enum logic [1:0] {IDLE, PAYLOAD, FLUSH, RESPONSE} phase_t;
    phase_t phase;
    logic [WORD_WIDTH-1:0] wword;
    logic [31:0] wr_left, carry_mask;
    logic [4:0] shift;
    logic [255:0] carry;
    logic wr_bad;
    wire conflict = read_en && rword[WORD_WIDTH-1:BANK_LSB]==wword[WORD_WIDTH-1:BANK_LSB];
    assign wr_ack = '{req_ready:!reset && phase==IDLE, tready:!reset && phase==PAYLOAD && !conflict,
                      rsp_valid:phase==RESPONSE, rsp_error:phase==RESPONSE && wr_bad};
    wire take = wr.tvalid && wr_ack.tready;
    wire bad_beat = wr.tkeep!=keep(wr_left) || wr.tlast!=(wr_left<=32);
    wire [511:0] shifted = {256'd0,wr.tdata} << (8*shift);
    wire [63:0] mask = {32'd0,wr.tkeep} << shift;
    wire [31:0] enables = carry_mask | (phase==FLUSH ? '0 : mask[31:0]);
    wire [255:0] wdata = carry | (phase==FLUSH ? '0 : shifted[255:0]);
    wire write_en = !reset && ((phase==FLUSH && !conflict) || (take && !wr_bad && !bad_beat));

    always @(posedge clk) begin
        bit [255:0] result;
        if (read_en || write_en)
            sc_ram256(read_en,32'(rword),write_en,32'(wword),enables,wdata,result);
        if (read_en) begin
            current <= result;
            prev <= current;
            next_word <= rword+1'b1;
        end
        if (reset) begin
            reading <= 0;
            prime <= 0;
            phase <= IDLE;
        end else begin
            if (rd_start) begin
                reading <= 1;
                rd_bad <= rd_invalid;
                left <= rd.req_bytes;
                offset <= rd.req_addr[4:0];
                prime <= !rd_invalid && |rd.req_addr[4:0] && 32'(rd.req_addr[4:0])+rd.req_bytes>32;
            end else if (prime) prime <= 0;
            else if (consume) begin
                if (left<=32) reading <= 0;
                else left <= left-32;
            end
            if (wr.req_valid && wr_ack.req_ready) begin
                phase <= PAYLOAD;
                wword <= wr.req_addr[ADDR_WIDTH-1:5];
                shift <= wr.req_addr[4:0];
                wr_left <= wr.req_bytes;
                carry <= 0;
                carry_mask <= 0;
                wr_bad <= invalid(wr.req_addr,wr.req_bytes);
            end else if (take) begin
                wr_bad <= wr_bad || bad_beat;
                wword <= wword+1'b1;
                wr_left <= wr_left-32;
                carry_mask <= mask[63:32];
                for (int i=0; i<32; i++)
                    carry[8*i+:8] <= mask[i+32] ? shifted[256+8*i+:8] : 0;
                if (wr.tlast) phase <= write_en && |mask[63:32] ? FLUSH : RESPONSE;
            end else if (phase==FLUSH && write_en) phase <= RESPONSE;
            else if (phase==RESPONSE && wr.rsp_ready) phase <= IDLE;
        end
    end
endmodule
