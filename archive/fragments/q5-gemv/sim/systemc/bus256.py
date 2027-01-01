"""Bind the event platform to the 256-bit LiteDRAM user port in the build tree.

Specialize the simulation interfaces and operand loader. Keep the PULP backend,
AXI arbitration, monitors and scoreboard active on the physical wide bus.
"""
from pathlib import Path
import re


def edit(build, src, *changes):
    path = Path(src)
    text = path.read_text()
    for old, new in changes:
        if old not in text:
            raise ValueError(f'{src}: missing SC binding {old!r}')
        text = text.replace(old, new)
    (build/path.name).write_text(text)


def bind_loader(build):
    # Keep addresses, strides and request lengths in the existing ABI.
    # Only the return stream, local assembler and SRAM words widen.
    edit(build, build/'npu_top.sv',
         ('.OPERAND_WORD_WIDTH(64)', '.OPERAND_WORD_WIDTH(256)'),
         ('[63:0] operand64_rdata', '[255:0] operand64_rdata'),
         ('assign operand64_rdata = tensor_result.tdata;',
          """assign sc_ports::matrix_wide = read_target == P_MATRIX && !gemv_active;
    assign operand64_rdata = sc_ports::p1_beat[255:0];"""))
    port = ('[63:0] operand64_rdata', '[OPERAND_WORD_WIDTH-1:0] operand64_rdata')
    edit(build, 'rtl/engine/gemm_input_path.sv', port)
    edit(build, 'rtl/engine/npu_gemm_engine.sv', port,
         ('OPERAND_BYTES = OPERAND_WORD_WIDTH / 8;', 'OPERAND_BYTES = 8;'))
    edit(build, 'rtl/dma/matrix_operand_reader.sv',
         ('MEM_WORD_BYTES = MEM_WORD_WIDTH / 8;', 'MEM_WORD_BYTES = 8;'),
         ("""assign rd_data_ready = reader_out_ready;
    assign reader_out_valid = rd_data_valid;
    assign reader_out_data = rd_data;""", '`include "row_unpack.svh"'))

    patch = Path('rtl/dma/conv_patch_reader.sv')
    src = patch.read_text()
    assembler = src[src.index('// 64-bit word assembler'):src.index('// State and count updates')]
    edit(build, patch,
         (assembler, '`include "patch256.svh"\n    '),
         ('[2:0]  fill_q', '[4:0]  fill_q'),
         ("fill_q != 3'd0", "fill_q != 0"),
         ('merged_count[2:0]', 'merged_count[4:0]'),
         ('merged_bytes[127:64]', 'merged_bytes[511:256]'),
         ('merged_bytes[63:0]', 'merged_bytes[255:0]'),
         ('stream_beats_left_q <= request_beats_q;', 'stream_beats_left_q <= (request_beats_q + 3) >> 2;'))


def bind_dot4(build):
    # The RTL now owns the DOT4 group counter and tail mask. Keep the
    # SystemC mesh adapter as the independent arithmetic reference.
    edit(build, 'rtl/compute/gemm_tile_compute.sv')


def bind(build, core, dot=1):
    source = Path(core).read_text()
    for name, width in [('user_port_npu_rdata', 256), ('user_port_npu_wdata', 256),
                        ('user_port_npu_wstrb', 32), ('user_port_npu_araddr', 30),
                        ('soc_litedramcore_interface_rdata', 256)]:
        if not re.search(rf'\[{width-1}:0\]\s+{name}\b', source):
            raise ValueError(f'Expected DDR3 x32 native AXI256 LiteDRAM core, check {name}')

    if dot == 4:
        bind_dot4(build)
        edit(build, 'rtl/npu_top.sv', ('4x4 AXI64', '4x4 DOT4 AXI64'))
    # The descriptor/parameter AXI64 port is narrow before the final mux.
    edit(build, build/'npu_top.sv',
         ('CONV_BUF_BANK_NUM = 16,', 'CONV_BUF_BANK_NUM = 256,'),
         ('AXI_WRITE_WIDTH != 64', 'AXI_WRITE_WIDTH != 256'),
         ('AXI_WRITE_WIDTH=64', 'AXI_WRITE_WIDTH=256'),
         ('must be 32 or 64', 'must be 256'), ('INT8 4x4 DOT4 AXI64' if dot == 4 else 'INT8 16x16 AXI64',
                                        'INT8 4x4 DOT4 AXI256' if dot == 4 else 'INT8 16x16 AXI256'),
         ('[63:0] m_axi_rdata', '[255:0] m_axi_rdata'),
         ('[63:0] mem64_rdata', '[255:0] mem64_rdata'),
         ('assign mem64_arsize = operand64_arsize;', "assign mem64_arsize = 3'd5;"),
         ('assign mem64_arburst = operand64_arburst;', "assign mem64_arburst = 2'd1;"),
         ('.fc_pool_data(rx_data[R_POOL])', '.fc_pool_data(rx_data[R_POOL][127:0])'),
         ('[127:0] tx_data, rx_data', '[319:0] tx_data, rx_data'),
         ('npu_flexcross #(.PORTS(FC_PORTS))', 'npu_flexcross #(.PORTS(FC_PORTS), .DATA_WIDTH(320))'),
         ('npu_idma_pkg::wr_cmd_t ddr_wr', 'sc_ports::wide_write_t ddr_wr'),
         ('fc_fusing ? fc_fuse_data : 128\'(', "fc_fusing ? 320'(fc_fuse_data) : 320'("),
         ("= 128'({wr.tkeep", "= 320'({wr.tkeep"), ("= 128'({add_wr.tkeep", "= 320'({add_wr.tkeep"),
         ('// Final AXI64 arbitration:', '`include "fetch256.svh"\n    // Final AXI256 arbitration:'),
         ('.DATA_WIDTH(64),\n        .ID_WIDTH(ID_WIDTH)\n    ) u_axi64_arbiter',
          '.DATA_WIDTH(256),\n        .ID_WIDTH(ID_WIDTH)\n    ) u_axi64_arbiter'),
         *[(f'.desc_{field}(compat_{field})', f'.desc_{field}(wide_{field})')
           for field in ['araddr','arlen','arsize','rdata','rlast','rready']])
    edit(build, build/'program_fabric_ports.svh',
         ('[127:0]', '[319:0]'), ('[63:0] rdata', '[255:0] rdata'),
         ('npu_idma_pkg::wr_cmd_t ddr_wr', 'sc_ports::wide_write_t ddr_wr'))

    bind_loader(build)

    # P0 wrappers. The compute-side ABI still counts
    # eight-byte segments. iDMA packs a possibly partial final stream beat.
    def widths(data, masks):
        return [(f'[63:0] {x}', f'[255:0] {x}') for x in data.split()] + [
                (f'[7:0] {x}', f'[31:0] {x}') for x in masks.split()]
    edit(build, 'rtl/dma/npu_idma_channel.sv',
         *widths('in_data out_data rdata wdata', 'in_keep out_keep wstrb'),
         ('.DataWidth(64)', '.DataWidth(256)'), ('size == 3', 'size == 5'))
    edit(build, 'rtl/dma/npu_idma_write.sv', *widths('tdata m_axi_wdata', 'tkeep m_axi_wstrb'))
    edit(build, 'rtl/dma/npu_idma_read.sv', *widths('tdata rdata axis_data','axis_keep'),
         ('output logic tlast,', 'output logic [31:0] tkeep, output logic tlast,'),
         ('logic [31:0] remaining;', '''logic [31:0] remaining;
    logic [31:0] tail_keep;
    wire [31:0] expected_keep = remaining == 0 ? tail_keep : '1;'''),
         ('remaining <= req_len;', """remaining <= req_len >> 2;
                tail_keep <= 32'hffffffff >> (8*(3-32'(req_len[1:0])));"""),
         ('tdata <= axis_data;', 'tdata <= axis_data; tkeep <= axis_keep;'),
         ('!(&axis_keep)', 'axis_keep != expected_keep'), ('assert (&axis_keep &&', 'assert (axis_keep == expected_keep &&'))

    edit(build, 'sim/litedram/npu_litedram.sv',
         ('[63:0] rdata', '[255:0] rdata'), ('[63:0] wdata', '[255:0] wdata'),
         ('[7:0] wstrb', '[31:0] wstrb'), ('[27:0]', '[29:0]'), ('[63:28]', '[63:30]'),
         ('addr[2:0]', 'addr[4:0]'), ("size == 3'd3", "size == 3'd5"),
         ("{1'b0,addr[11:3]} + {2'b0,len} < 10'd512", "10'(addr[11:5]) + 10'(len) < 10'd128"))
    # Keep host preload/readback independent of the DUT. An image ends in
    # 32-byte instructions, so even the final host burst uses whole beats.
    line = lambda idx: '{' + ','.join(f'mem[{idx}+{i}]' for i in reversed(range(8))) + '}'
    edit(build, 'sim/litedram/graph_backend.svh',
         ('[63:0] h_addr, h_data;', '[63:0] h_addr; logic [255:0] h_data;'),
         ('[63:0] data;', '[255:0] data;'), ('[7:0] strb;', '[31:0] strb;'),
         ('[63:0] expected;', '[255:0] expected;'),
         ("host_mode ? 3'd3", "host_mode ? 3'd5"), ("host_mode ? 8'hff", "host_mode ? 32'hffffffff"),
         ('base += 32', 'base += 128'), ('>= 32) ? 16 : ((image_words_cfg-base)/2)', '>= 128) ? 16 : ((image_words_cfg-base)/8)'),
         ('idx = base+2*beat', 'idx = base+8*beat'), ('{mem[idx+1],mem[idx]}',line('idx')),
         ("{mem[int'(rd_addr_q>>2)+1],mem[int'(rd_addr_q>>2)]}",line("int'(rd_addr_q>>2)")),
         ('len)+1)*8', 'len)+1)*32'), ('rd_addr_q+8', 'rd_addr_q+32'),
         ('lane<8;', 'lane<32;'), ("addr.addr+64'd8", "addr.addr+64'd32"))
    edit(build, build/'event_graph.sv',
         ('l1m [0:65535]', 'l1m [0:1048575]'),
         ('[63:0] araddr, awaddr, rdata;', '[63:0] araddr, awaddr; logic [255:0] rdata;'),
         ('W_BYTES != 8 || image_words_cfg[0]', 'W_BYTES != 32 || |image_words_cfg[2:0]'),
         ('AXI64 and an 8-byte', 'AXI256 and a 32-byte'),
         ('lane<8;', 'lane<32;'), ('memory.wword)*8', 'memory.wword)*32'),
         ("64'(u_dut.u_program_fabric.reader.req_len) + 1",
          "(64'(u_dut.u_program_fabric.reader.req_len) + 4 + 64'(u_dut.u_program_fabric.reader.req_addr[4:3])) >> 2"))


if __name__ == '__main__':
    import sys
    bind(Path(sys.argv[1]), sys.argv[2], int(sys.argv[3]) if len(sys.argv)>3 else 1)
