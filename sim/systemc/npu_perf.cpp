// Loosely timed SystemC model. One time-resolution unit represents one cycle.
#include <systemc>
#include <iostream>
#include "timing.hpp"

namespace npu {
using namespace sc_core;

// ADD uses 128-byte chunks. Reading the next A overlaps the previous C
// response. Pool processes up to 64 channels, coalescing complete pixels.
Count auxiliary(const Config &p, const Layer &d, Stats &s) {
    s.commands = 1;
    auto read = [&](Count address, Count bytes) {
        Read r;
        r.add(address, bytes);
        s.read_beats += r.words;
        return p.transfer(r.words) + p.latency*r.bursts + 8;
    };
    auto write = [&](Count address, Count bytes) {
        Count words = beats(address, bytes);
        s.written_bytes += bytes;
        s.write_beats += words;
        return p.transfer(words) + p.write_latency + 4;
    };
    Count duration = 8;
    if (d.op == 5) {
        duration += read(d.param, 24);
        Count pending = 0;
        for (Count i = 0; i < d.m; i += 128) {
            Count bytes = min<Count>(128, d.m-i);
            duration += max(pending, read(d.a+i, bytes)) + read(d.b+i, bytes) + 10;
            pending = write(d.c+i, bytes);
        }
        return duration + pending;
    }
    if (d.op == 4) {
        for (Count c = 0; c < d.k; c += 64) {
            Count bytes = min<Count>(64, d.k-c);
            for (Count i = 0; i < d.m*d.n; ++i)
                duration += read(d.a+i*d.k+c, bytes);
            duration += write(d.c+c, bytes);
        }
        return duration;
    }
    Count pack = d.k <= 64 && d.k%8 == 0 ? 32 : 1;
    for (Count y = 0; y < d.oh; ++y) {
        Count y0 = max(y*d.sh, d.top)-d.top;
        Count y1 = min(d.m, y*d.sh+d.kh-d.top);
        for (Count x = 0; x < d.ow; ++x) {
            Count x0 = max(x*d.sw, d.left)-d.left;
            Count x1 = min(d.n, x*d.sw+d.kw-d.left);
            for (Count c = 0; c < d.k; c += 64) {
                Count bytes = min<Count>(64, d.k-c);
                for (Count i = y0; i < y1; ++i)
                    for (Count j = x0; j < x1; j += pack)
                        duration += read(d.a+(i*d.n+j)*d.k+c, bytes*min(pack, x1-j));
                duration += write(d.c+(y*d.ow+x)*d.k+c, bytes);
            }
        }
    }
    return duration;
}

SC_MODULE(Npu) {
    Config cfg{};
    std::vector<Layer> program;
    Count finished = 0;

    SC_CTOR(Npu) {
        SC_THREAD(sequence);
        SC_THREAD(engine);
    }

private:
    const Layer *layer = nullptr;
    TileRange range{};
    Stats stats;
    sc_event launch, engine_done, prefetch_done;

    static Count now() { return sc_time_stamp().value(); }
    static sc_time cycles(Count n) { return sc_time::from_value(n); }

    void engine() {
        while (true) {
            wait(launch);
            Count duration = Matrix(cfg, *layer, stats, range).run();
            wait(cycles(duration));
            engine_done.notify(SC_ZERO_TIME);
        }
    }

    Count fill(Span span) {
        if (!span.bytes) return 0;
        Read r;
        r.add(span.start, span.bytes);
        stats.read_beats += r.words;
        return cfg.transfer(r.words) + r.bursts*cfg.latency + 5;
    }

    void matrix(const Layer &d) {
        stats.useful_macs = d.op == 1 ? d.m*d.n*d.k :
            taps(d.h, d.oh, d.kh, d.sh, d.top)*taps(d.w, d.ow, d.kw, d.sw, d.left)*d.ci*d.n;
        if (!d.cached()) {
            range = {0, 0, d.m, d.n};
            launch.notify(SC_ZERO_TIME);
            wait(engine_done);
            return;
        }
        Count nh = d.windows.size(), ng = ceil_div(d.n, d.oc_tile);
        auto weights = [&](Count g) {
            Count n = g*d.oc_tile;
            return Span{d.b+n*d.b_stride, min(d.oc_tile, d.n-n)*d.b_stride};
        };
        for (Count i = 0; i < nh*ng; ++i) {
            Count h = d.outer ? i%nh : i/ng, g = d.outer ? i/nh : i%ng;
            Count delay = 0;
            if (!i || (d.outer ? nh > 1 : g == 0)) {
                // Ring buffer retains the aligned overlap of consecutive strips.
                Span a = d.windows[h];
                if (h) {
                    Span prev = d.windows[h-1];
                    if (prev.bytes > a.start-prev.start) {
                        Count overlap = min(a.bytes, prev.bytes-(a.start-prev.start));
                        a.start += overlap;
                        a.bytes -= overlap;
                    }
                }
                delay += fill(a);
            }
            if (!i || (d.outer ? h == 0 && !d.prefetch : ng > 1))
                delay += fill(weights(g));
            stats.fill += delay;
            wait(cycles(delay));
            Count m = h*d.tile_h*d.ow, n = g*d.oc_tile;
            range = {m, n, min(d.tile_h*d.ow, d.m-m), min(d.oc_tile, d.n-n)};
            launch.notify(SC_ZERO_TIME);
            if (d.prefetch && h == 0 && g+1 < ng) {
                // Two weight slots. Only the first subcommand of this OC
                // group can hide the next fill before the shared port drains.
                prefetch_done.notify(cycles(fill(weights(g+1))));
                wait(engine_done & prefetch_done);
            } else {
                wait(engine_done);
            }
        }
    }

    void sequence() {
        std::cout << "index,cycles,fetch_cycles,fetch_beats,useful_macs,subcommands,grouped_tiles,"
                     "a_loads,b_loads,read_beats,write_beats,written_bytes,compute_cycles,"
                     "input_wait,output_wait,fill_cycles,startup_cycles,aux_cycles\n";
        for (const Layer &d : program) {
            stats = {};
            layer = &d;
            // The command reader issues 16 independent AXI32 reads.
            Count fetch = 16*(cfg.latency+cfg.transfer(1));
            wait(cycles(fetch));
            Count start = now();
            if (d.op <= 2) matrix(d);
            else {
                stats.aux = auxiliary(cfg, d, stats);
                wait(cycles(stats.aux));
            }
            Count elapsed = now()-start;
            Count body = stats.compute+stats.input_wait+stats.output_wait+stats.startup+stats.aux;
            sc_assert(elapsed >= body+stats.fill);
            stats.fill = elapsed-body; // Includes any exposed prefetch tail.
            std::cout << finished++ << ',' << elapsed << ',' << fetch << ",16," << stats.useful_macs
                      << ',' << stats.commands << ',' << stats.grouped_tiles << ',' << stats.a_loads
                      << ',' << stats.b_loads << ',' << stats.read_beats << ',' << stats.write_beats
                      << ',' << stats.written_bytes << ',' << stats.compute << ',' << stats.input_wait
                      << ',' << stats.output_wait << ',' << stats.fill << ',' << stats.startup
                      << ',' << stats.aux << '\n';
        }
    }
};
} // namespace npu

int sc_main(int, char **) {
    npu::Npu model("npu");
    auto &p = model.cfg;
    npu::Count count;
    // Internal protocol from run.py, which validates descriptors and hardware.
    if (!(std::cin >> p.rows >> p.cols >> p.k_tile >> p.a_buffers >> p.b_buffers >> p.group
                   >> p.latency >> p.bandwidth >> p.write_latency >> p.outstanding >> count)
        || !count || count > 65535) return 2;
    model.program.resize(count);
    for (auto &layer : model.program)
        if (!(std::cin >> layer)) return 2;
    sc_core::sc_start();
    return model.finished == count ? 0 : 1;
}
