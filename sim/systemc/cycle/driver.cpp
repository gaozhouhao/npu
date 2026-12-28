// Both executables have their own fresh LiteDRAM and identical host timing.
// Only the offline trace producer links the original NPU hierarchy.
#include "Vdram.h"
#include "ports.hpp"
#ifdef RTL_ORACLE
#include "Vreference.h"
#else
#include "device.hpp"
#endif
#include <systemc>
#include <fstream>
#include <iostream>
#include <memory>
#include <tuple>

namespace cycle {
#ifdef RTL_ORACLE
struct Device {
    Vreference rtl;
    Probe probe;
    Device(const Config &, const std::vector<Layer> &program, const std::vector<uint64_t> &, Count base) {
        rtl.desc_base = base;
        rtl.desc_count = program.size();
    }
    void prepare(Count, bool reset, bool start) {
        rtl.clk = 0;
        rtl.reset = reset;
        rtl.start = start;
    }
    void drive(Vdram &m) {
#define IN(name) rtl.m_axi_##name = m.user_port_npu_##name
        IN(arready); IN(rvalid); IN(rlast); IN(rresp); IN(rid); IN(rdata);
        IN(awready); IN(wready); IN(bvalid); IN(bresp); IN(bid);
#undef IN
        rtl.eval();
        if (rtl.m_axi_arvalid)
            check_burst(rtl.m_axi_araddr,rtl.m_axi_arlen,rtl.m_axi_arid,
                        rtl.m_axi_arsize,rtl.m_axi_arburst);
        if (rtl.m_axi_awvalid)
            check_burst(rtl.m_axi_awaddr,rtl.m_axi_awlen,rtl.m_axi_awid,
                        rtl.m_axi_awsize,rtl.m_axi_awburst);
#define OUT(name) m.user_port_npu_##name = rtl.m_axi_##name
        OUT(arvalid); OUT(araddr); OUT(arlen); OUT(rready);
        OUT(awvalid); OUT(awaddr); OUT(awlen); OUT(wvalid); OUT(wlast); OUT(wdata);
        OUT(wstrb); OUT(bready);
#undef OUT
    }
    void tick(Vdram &, Count, bool, bool) {
        probe = {rtl.events,rtl.stream,rtl.tile,{rtl.rd_addr,rtl.rd_bytes},{rtl.wr_addr,rtl.wr_bytes},
                 bool(rtl.busy),bool(rtl.done),bool(rtl.error)};
        rtl.clk = 1;
        rtl.eval();
    }
};
#endif

struct Monitor {
    std::ofstream trace, report;
    Count reads = 0, writes = 0, launched = 0, layers = 0, begin = 0;
    Count old_reads = 0, old_writes = 0;
    Count ar_count = 0, aw_count = 0, written_bytes = 0;
    Count ar_stall = 0, aw_stall = 0, w_stall = 0, r_wait = 0, b_wait = 0;
    Count aw_pending = 0, w_pending = 0;
    bool reading = false;
    void open(const std::string &path, bool tracing) {
        report.open(path+".csv");
        check(bool(report), "cannot open layer report");
        report << "index,cycles,read_beats,write_beats\n";
        if (tracing) {
            trace.open(path+".trace");
            check(bool(trace), "cannot open trace");
            trace << "cycle events tile stream rd_addr rd_bytes wr_addr wr_bytes axi araddr arlen awaddr awlen wstrb status\n";
        }
    }
    void finish(Count now) {
        check(!reading && !aw_pending && !w_pending, "AXI not drained");
        report.flush();
        check(bool(report), "cannot write layer report");
        if (trace.is_open()) {
            trace.flush();
            check(bool(trace), "cannot write trace");
        }
        std::cout << "cycles=" << now << " layers=" << layers << " tiles=" << launched
                  << " ar=" << ar_count << " read_beats=" << reads << " aw=" << aw_count
                  << " write_beats=" << writes << " written_bytes=" << written_bytes
                  << "\nar_stall=" << ar_stall << " r_wait=" << r_wait << " aw_stall=" << aw_stall
                  << " w_stall=" << w_stall << " b_wait=" << b_wait << '\n';
    }
    void sample(Count n, const Vdram &m, const Probe &p) {
        check(!p.error && !m.init_error, "device reported an error");
        bool ar = m.user_port_npu_arvalid, aw = m.user_port_npu_awvalid;
        bool r = m.user_port_npu_rvalid, w = m.user_port_npu_wvalid;
        // Same pre-edge count conventions as npu_perf_counters.sv.
        ar_stall += ar && !m.user_port_npu_arready;
        aw_stall += aw && !m.user_port_npu_awready;
        w_stall += w && !m.user_port_npu_wready;
        r_wait += reading && m.user_port_npu_rready && !r;
        b_wait += aw_pending && w_pending && !m.user_port_npu_bvalid;
        if (ar && m.user_port_npu_arready) {
            check(!reading, "overlapping physical reads");
            reading = true;
            ++ar_count;
        }
        if (r && m.user_port_npu_rready) {
            check(reading && !m.user_port_npu_rid && !m.user_port_npu_rresp, "bad AXI R");
            if (m.user_port_npu_rlast) reading = false;
            ++reads;
        }
        if (aw && m.user_port_npu_awready) { ++aw_count; ++aw_pending; }
        if (w && m.user_port_npu_wready) {
            ++writes;
            written_bytes += __builtin_popcount(m.user_port_npu_wstrb);
            if (m.user_port_npu_wlast) ++w_pending;
        }
        if (m.user_port_npu_bvalid && m.user_port_npu_bready) {
            check(aw_pending && w_pending && !m.user_port_npu_bid && !m.user_port_npu_bresp,
                  "bad AXI B");
            --aw_pending;
            --w_pending;
        }
        if (p.events & Launch) ++launched;
        if (p.events & Issue) { begin = n; old_reads = reads; old_writes = writes; }
        if (p.events & LayerDone) {
            report << layers++ << ',' << n-begin << ',' << reads-old_reads << ',' << writes-old_writes << '\n';
            report.flush();
        }
        if (!trace.is_open()) return;
        unsigned axi = ar | m.user_port_npu_arready<<1 | r<<2 | m.user_port_npu_rready<<3 |
            (r && m.user_port_npu_rlast)<<4 | aw<<5 | m.user_port_npu_awready<<6 |
            w<<7 | m.user_port_npu_wready<<8 | (w && m.user_port_npu_wlast)<<9 |
            m.user_port_npu_bvalid<<10 | m.user_port_npu_bready<<11;
        trace << n << ' ' << p.events << ' ' << ((p.events & Launch) ? p.tile : 0)
              << ' ' << p.stream << ' ' << (p.stream & 1 ? p.rd.addr : 0)
              << ' ' << (p.stream & 1 ? p.rd.bytes : 0) << ' ' << (p.stream & 8 ? p.wr.addr : 0)
              << ' ' << (p.stream & 8 ? p.wr.bytes : 0) << ' ' << axi
              << ' ' << (ar ? m.user_port_npu_araddr : 0) << ' ' << (ar ? m.user_port_npu_arlen : 0)
              << ' ' << (aw ? m.user_port_npu_awaddr : 0) << ' ' << (aw ? m.user_port_npu_awlen : 0)
              << ' ' << (w ? m.user_port_npu_wstrb : 0) << ' ' << (p.busy | p.done<<1) << '\n';
    }
};

SC_MODULE(Simulation) {
    Vdram m;
    std::vector<uint64_t> image;
    std::vector<Layer> program;
    Config cfg{};
    Count base = 0, limit = 0;
    Monitor monitor;
    bool success = false;

    SC_CTOR(Simulation) { SC_THREAD(run); set_stack_size(1<<20); }

    void edge() {
        m.clk = 1;
        m.eval();
        wait(10, sc_core::SC_NS);
        m.clk = 0;
        m.eval();
    }
    void preload() {
        m.user_port_npu_awsize = m.user_port_npu_arsize = 3;
        m.user_port_npu_awburst = m.user_port_npu_arburst = 1;
        m.user_port_npu_wstrb = 255;
        Count timeout = image.size()*128 + 100000;
        // Establish the initial clock level before Verilator detects edges.
        m.clk = 0;
        m.eval();
        for (int i = 0; i < 8; ++i) edge();
        unsigned ready = 0;
        while (ready < 3) {
            check(timeout--, "LiteDRAM startup timed out");
            ready = m.user_rst ? 0 : ready+1;
            edge();
        }
        // Same 128-byte host bursts as sim/litedram/graph_backend.svh.
        for (Count i = 0; i < image.size(); i += 16) {
            Count count = min<Count>(16,image.size()-i), j = 0;
            m.user_port_npu_awaddr = i*8;
            m.user_port_npu_awlen = count-1;
            m.user_port_npu_awvalid = 1;
            while (m.user_port_npu_awvalid || j < count) {
                check(timeout--, "host write timed out");
                m.user_port_npu_wvalid = j < count;
                m.user_port_npu_wlast = j+1 == count;
                if (j < count) m.user_port_npu_wdata = image[i+j];
                m.eval();
                bool addr = m.user_port_npu_awready;
                bool data = m.user_port_npu_wvalid && m.user_port_npu_wready;
                edge();
                if (addr) m.user_port_npu_awvalid = 0;
                j += data;
            }
            m.user_port_npu_wvalid = 0;
            m.user_port_npu_bready = 1;
            m.eval();
            while (!m.user_port_npu_bvalid) { check(timeout--, "host B timed out"); edge(); }
            check(!m.user_port_npu_bresp, "host preload failed");
            edge();
            m.user_port_npu_bready = 0;
        }
    }
    auto feedback() const {
        return std::make_tuple(m.user_port_npu_arready,m.user_port_npu_rvalid,
            m.user_port_npu_rlast,m.user_port_npu_rdata,m.user_port_npu_awready,
            m.user_port_npu_wready,m.user_port_npu_bvalid);
    }
    void run() {
        try {
            auto dev = std::make_unique<Device>(cfg,program,image,base);
            preload();
            for (Count step = 0; step < limit+7; ++step) {
                bool reset = step < 5, start = step == 6;
                Count now = step < 6 ? 0 : step-6;
                dev->prepare(now,reset,start);
                for (int iter = 0; ; ++iter) {
                    check(iter < 8, "AXI combinational loop");
                    auto before = feedback();
                    dev->drive(m);
                    m.eval();
                    if (before == feedback()) break;
                }
                dev->tick(m,now,reset,start);
                if (step >= 6) monitor.sample(now,m,dev->probe);
                if (dev->probe.done) {
                    check(!dev->probe.busy && monitor.layers == program.size(), "incomplete run");
                    monitor.finish(now);
                    success = true;
                    return;
                }
                edge();
            }
            throw std::runtime_error("inference timed out");
        } catch (const std::exception &e) { std::cerr << e.what() << '\n'; }
    }
};
} // namespace cycle

int sc_main(int argc, char **argv) {
    using namespace cycle;
    if (argc != 5) return 2;
    Verilated::randReset(0);
    Verilated::threadContextp()->threads(1);
    auto sim = std::make_unique<Simulation>("simulation");
    std::ifstream input(argv[1]);
    std::ifstream data(argv[2],std::ios::binary|std::ios::ate);
    auto &p = sim->cfg;
    unsigned count;
    if (!(input >> sim->base >> count >> sim->limit >> p.rows >> p.cols >> p.k_tile >>
          p.a_buffers >> p.b_buffers >> p.group >> p.outstanding) || !count || count > 65535) return 2;
    sim->program.resize(count);
    for (auto &layer : sim->program) if (!(input >> layer)) return 2;
    auto size = data.tellg();
    if (size <= 0 || size > (1<<28) || size%8) return 2;
    sim->image.resize(size/8);
    data.seekg(0);
    if (!data.read(reinterpret_cast<char *>(sim->image.data()),size)) return 2;
    sim->monitor.open(argv[3],std::string(argv[4]) == "trace");
    sc_core::sc_start();
    return sim->success ? 0 : 1;
}
