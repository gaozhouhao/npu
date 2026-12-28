#pragma once
#include "Vdma.h"
#include "matrix.hpp"
#include "aux.hpp"

namespace cycle {
// Two instances of the upstream PULP backend. All state outside those
// instances and LiteDRAM belongs to this timing model.
struct Device {
    Vdma rx{"rx"}, tx{"tx"};
    Control ctrl;
    enum Grant { Free, HoldControl, HoldDma, ReturnControl, ReturnDma } grant = Free;
    bool active = false, full = false, got_rsp = false, last = false;
    bool response = false;
    unsigned remaining = 0, pending = 0;
    enum Front { Reset, Fetch, Dispatch, Execute, Advance, Done } front = Reset;
    std::optional<MatrixPath> matrix;
    Auxiliary aux{};
    const Config &cfg;
    const std::vector<Layer> &program;
    const std::vector<uint64_t> &image;
    Count base, index = 0, word = 0;
    Port port;
    Probe probe;
    bool control_owner = false;
    // The shared operand arbiter is reset only by hardware reset.
    int next_owner = 0;

    Device(const Config &config, const std::vector<Layer> &layers,
           const std::vector<uint64_t> &ddr, Count address)
        : cfg(config), program(layers), image(ddr), base(address) {
        // Unused ports are zero (randReset(0) in the driver).
        for (Vdma *dma : {&rx,&tx}) {
            dma->req_src_burst_i = dma->req_dst_burst_i = 1;
            dma->req_decouple_aw_i = dma->req_decouple_rw_i = 1;
            dma->rsp_ready_i = dma->req_last_i = 1;
        }
        rx.req_dst_protocol_i = tx.req_src_protocol_i = 5; // idma_pkg::AXI_STREAM
    }
    bool valid() const { return full && (!last || got_rsp); }
    void prepare(Count now, bool reset, bool) {
        port = {};
        probe = {};
        probe.busy = front != Reset && front != Done;
        probe.done = front == Done;
        if (front == Execute) {
            if (matrix) matrix->drive(now,port);
            else aux.drive(port);
        }
        rx.clk_i = tx.clk_i = 0;
        rx.rst_ni = tx.rst_ni = !reset;
        rx.req_valid_i = !reset && port.read && !active;
        rx.req_src_addr_i = port.read.addr;
        rx.req_length_i = port.read.bytes;
        rx.axis_write_tready_i = active && (!full || (valid() && port.take && !last));
        tx.req_valid_i = !reset && port.write && pending < cfg.outstanding;
        tx.req_dst_addr_i = port.write.addr;
        tx.req_length_i = port.write.bytes;
        tx.axis_read_keep_i = tx.axis_read_strb_i = port.keep;
        tx.axis_read_last_i = port.last;
        tx.axis_read_tvalid_i = port.send;
        control_owner = grant == Free ? ctrl.ar() : grant == HoldControl || grant == ReturnControl;
    }

    // The physical read arbiter holds its owner from AR stall to RLAST.
    // This function is combinational. tick() alone commits C++ registers.
    void drive(Vdram &m) {
        rx.axi_r_valid_i = grant == ReturnDma && m.user_port_npu_rvalid;
        rx.axi_r_last_i = m.user_port_npu_rlast;
        rx.axi_r_data_i = m.user_port_npu_rdata;
        rx.axi_r_resp_i = m.user_port_npu_rresp;
        rx.axi_r_id_i = m.user_port_npu_rid;
        rx.axi_ar_ready_i = !control_owner && grant != ReturnDma && m.user_port_npu_arready;
        tx.axi_aw_ready_i = m.user_port_npu_awready;
        tx.axi_w_ready_i = m.user_port_npu_wready;
        tx.axi_b_valid_i = m.user_port_npu_bvalid && (!response || port.respond);
        tx.axi_b_resp_i = m.user_port_npu_bresp;
        tx.axi_b_id_i = m.user_port_npu_bid;
        rx.eval();
        tx.eval();
        bool ar = grant != ReturnDma && grant != ReturnControl &&
                  (control_owner ? ctrl.ar() : rx.axi_ar_valid_o);
        if (ar && !control_owner)
            check_burst(rx.axi_ar_addr_o,rx.axi_ar_len_o,rx.axi_ar_id_o,
                        rx.axi_ar_size_o,rx.axi_ar_burst_o);
        if (ar && control_owner) check_burst(ctrl.addr & ~7ULL,ctrl.len(),0,3,1);
        if (tx.axi_aw_valid_o)
            check_burst(tx.axi_aw_addr_o,tx.axi_aw_len_o,tx.axi_aw_id_o,
                        tx.axi_aw_size_o,tx.axi_aw_burst_o);
        m.user_port_npu_arvalid = ar;
        m.user_port_npu_araddr = control_owner ? ctrl.addr & ~7ULL : rx.axi_ar_addr_o;
        m.user_port_npu_arlen = control_owner ? ctrl.len() : rx.axi_ar_len_o;
        m.user_port_npu_rready = grant == ReturnControl ? ctrl.ready() :
                                 grant == ReturnDma && rx.axi_r_ready_o;
        m.user_port_npu_awvalid = tx.axi_aw_valid_o;
        m.user_port_npu_awaddr = tx.axi_aw_addr_o;
        m.user_port_npu_awlen = tx.axi_aw_len_o;
        m.user_port_npu_wvalid = tx.axi_w_valid_o;
        m.user_port_npu_wstrb = tx.axi_w_strb_o;
        m.user_port_npu_wlast = tx.axi_w_last_o;
        m.user_port_npu_wdata = 0; // payload-independent timing
        m.user_port_npu_bready = tx.axi_b_ready_o && (!response || port.respond);
    }

    void fetch() {
        front = Fetch;
        ctrl.request(Control::Descriptor,base+64*index+4*word,1,2);
    }
    void tick(Vdram &m, Count now, bool reset, bool start) {
        Fires f{bool(rx.req_valid_i && rx.req_ready_o),valid() && port.take,last,
                bool(tx.req_valid_i && tx.req_ready_o),bool(port.send && tx.axis_read_tready_o),
                response && port.respond};
        probe.stream = bool(port.read) | (f.read<<1) | (f.data<<2) | (bool(port.write)<<3) |
                       (f.write<<4) | (port.send<<5) | (f.send<<6) | (f.response<<7);
        probe.rd = port.read;
        probe.wr = port.write;
        if (!reset) {
            check(!rx.rsp_error_o && !tx.rsp_error_o, "iDMA error");
            if (f.read) { active = true; got_rsp = false; remaining = port.read.bytes/8; }
            if (rx.rsp_valid_o) got_rsp = true;
            if (f.data) { full = false; if (last) active = false; }
            if (rx.axis_write_tvalid_o && rx.axis_write_tready_i) {
                check(remaining && rx.axis_write_keep_o == 255, "invalid iDMA stream");
                full = true;
                last = !--remaining;
                check(rx.axis_write_last_o == last, "unexpected TLAST");
            }
            pending += f.write;
            if (f.response) { check(pending, "unexpected write response"); --pending; response = false; }
            if (tx.rsp_valid_o) response = true;

            bool ar = m.user_port_npu_arvalid && m.user_port_npu_arready;
            bool r = m.user_port_npu_rready && m.user_port_npu_rvalid;
            auto ack = ctrl.finished ? ctrl.kind : Control::None;
            bool descriptor = ctrl.kind == Control::Descriptor && ctrl.valid;
            if (descriptor) {
                Count a = base+64*index+word*4;
                check(ctrl.word() == unsigned(image.at(a/8) >> ((a&4)*8)), "DDR descriptor changed");
            }
            ctrl.tick(ar && control_owner,r && control_owner,m.user_port_npu_rdata);
            if (m.user_port_npu_arvalid)
                grant = control_owner ? (ar ? ReturnControl : HoldControl)
                                      : (ar ? ReturnDma : HoldDma);
            if (r && m.user_port_npu_rlast) grant = Free;
            switch (front) {
            case Reset: if (start) fetch(); break;
            case Fetch:
                if (descriptor && ++word == 16) front = Dispatch;
                else if (ack == Control::Descriptor) fetch();
                break;
            case Dispatch: {
                probe.events |= Issue;
                const Layer &d = program.at(index);
                if (d.op <= 2) matrix.emplace(cfg,d,ctrl,next_owner);
                else aux.start(d);
                front = Execute;
                break;
            }
            case Execute: {
                bool done = matrix ? matrix->done() : aux.state == Auxiliary::Done;
                if (matrix) matrix->tick(now,f,ctrl,ack,probe);
                else aux.tick(f);
                if (done) {
                    probe.events |= LayerDone;
                    matrix.reset();
                    front = Advance;
                }
                break;
            }
            case Advance:
                word = 0;
                if (++index == program.size()) front = Done;
                else fetch();
                break;
            case Done:
                check(!active && !pending && grant == Free, "inference finished before drain");
                break;
            }
        }
        rx.clk_i = tx.clk_i = 1;
        rx.eval();
        tx.eval();
    }
};
} // namespace cycle
