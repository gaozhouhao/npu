#pragma once
#include "../timing.hpp"
#include <stdexcept>

namespace cycle {
using namespace npu;
inline void check(bool ok, const char *what) {
    if (!ok) throw std::runtime_error(what);
}

// Check the entire address before connecting to LiteDRAM's 28-bit port.
inline void check_burst(Count addr, unsigned len, unsigned id, unsigned size, unsigned burst) {
    check(addr < (1ULL<<28) && !(addr&7) && (addr&4095)+8*(len+1) <= 4096 &&
          !id && size == 3 && burst == 1, "invalid LiteDRAM AXI64 burst");
}

struct Request {
    Count addr = 0, bytes = 0;
    explicit operator bool() const { return bytes != 0; }
};
struct Port {
    Request read, write;
    bool take = false, send = false, last = false, respond = false;
    unsigned keep = 0;
};
struct Fires {
    bool read, data, last, write, send, response;
};

// Pre-edge interface observations. Invalid payloads are masked by the monitor.
struct Probe {
    unsigned events = 0, stream = 0;
    Count tile = 0;
    Request rd, wr;
    bool busy = false, done = false, error = false;
};
enum Event {
    Issue = 1, LayerDone = 2, BufLaunch = 4, EngineDone = 8, Schedule = 16,
    Scheduled = 32, Launch = 64, CoreDone = 128, MatrixDone = 256, Retired = 512,
    AcceptA = 1024, AcceptB = 2048, DoneA = 4096, DoneB = 8192,
    PsumRead = 16384, PsumWrite = 32768
};

// AXI32 control master and synchronous 64->32 adapter. The parameter
// loader and descriptor reader never own the control port concurrently.
struct Control {
    enum Kind { None, Descriptor, Header, Records } kind = None;
    unsigned setup = 0, words = 0, burst = 0;
    Count addr = 0, data = 0;
    bool receiving = false, valid = false, upper = false, finished = false;

    void request(Kind k, Count a, unsigned count, unsigned delay) {
        check(kind == None, "overlapping control requests");
        kind = k;
        addr = a;
        words = count;
        setup = delay;
        split();
    }
    void split() { burst = min<unsigned>(words, (4096-(addr & 4095))/4); }
    bool ar() const { return kind != None && !setup && !receiving && !finished; }
    bool ready() const { return receiving && (!valid || (upper && burst > 1)); }
    unsigned len() const { return burst ? (burst + ((addr>>2)&1) - 1)/2 : 0; }
    unsigned word() const { return unsigned(data >> (upper ? 32 : 0)); }

    void tick(bool accepted, bool r, Count payload) {
        if (finished) { *this = {}; return; }
        if (setup) --setup;
        if (accepted) receiving = true;
        if (valid) {
            --words;
            --burst;
            addr += 4;
            valid = !upper && burst;
            upper = true;
            if (!burst) {
                receiving = false;
                if (!words) finished = true;
                else { split(); setup = 1; }
            }
        }
        if (r) {
            valid = true;
            data = payload;
            upper = addr & 4;
        }
    }
};
} // namespace cycle
