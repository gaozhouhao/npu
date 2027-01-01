// Reactive one-read / one-write iDMA peer. Requests and responses can stall
// independently. A write response can also precede its final data handshake.
#include "Vvae_stream_tb.h"
#include <algorithm>
#include <array>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <random>
#include <vector>

namespace {
using Word = std::uint32_t;
using Address = std::uint64_t;
constexpr Address base = Address{1} << 32;
unsigned id, cycle, cycles, overlap, tails, faults;
std::mt19937 random_bits(0x256);
bool ready() { return (random_bits() & 3) != 0; }

void check(bool ok, const char *what) {
    if (!ok) {
        std::fprintf(stderr, "VAE request %u cycle %u: %s\n", id, cycle, what);
        std::exit(1);
    }
}
void get(void *p, size_t size) {
    check(std::fread(p, 1, size, stdin) == size, "truncated input");
}
void step(Vvae_stream_tb &d) {
    d.clk = 1; d.eval();
    d.clk = 0; d.eval();
}
struct Region {
    Address address;
    Word left;
    bool fits(Address addr, Word n) const {
        return address == addr && n && n <= 128 && n <= left;
    }
    void consume(Word n) { left -= n; address += n; }
};

struct Request {
    bool stalled = false;
    Address address = 0;
    Word bytes = 0;
    void sample(bool valid, bool accept, Address addr, Word n) {
        if (stalled) check(valid && address == addr && bytes == n, "request changed under stall");
        stalled = valid && !accept;
        address = addr;
        bytes = n;
    }
};

void run(Vvae_stream_tb &d, unsigned fault) {
    Word image_size, sizes[4];
    get(&image_size, 4); get(sizes, sizeof sizes); get(&d.cmd[0], 64);
    std::vector<unsigned char> image(image_size), golden(sizes[3]);
    get(image.data(), image.size()); get(golden.data(), golden.size());
    auto addr = [&](int word) { return d.cmd[word] | (Address{d.cmd[word+1]} << 32); };
    Region sources[] = {{addr(4), sizes[0]}, {addr(6), sizes[1]}, {addr(13), sizes[2]}};
    Region output{addr(8), sizes[3]};
    const Address output_start = output.address;
    d.cmd_valid = 1;
    d.rd_accept = d.wr_accept = d.rd_valid = d.wr_ready = d.rsp_valid = 0;
    d.eval();
    check(d.cmd_ready && !d.done, "engine did not rearm");
    step(d);
    d.cmd_valid = 0;
    for (int i=0; i<16; ++i) d.cmd[i] = random_bits(); // Must use the captured descriptor.
    Request read, write;
    Region r{}, w{};
    unsigned reads = 0, writes = 0, responses = 0;
    bool held_r = false, held_w = false, held_rsp = false;
    std::array<Word,8> data{};
    const bool fast = id % 16 == 0;
    for (cycle=0; !d.done; ++cycle) {
        check(cycle < 10000 + sizes[0], "timeout");
        check(!d.cmd_ready && d.busy, "command dropped");
        d.rd_accept = !r.left && (fast || ready());
        d.rd_valid = r.left && (held_r || fast || ready());
        d.rd_last = r.left <= 32;
        d.rd_error = !d.rd_last || (fault >= 3 && fault <= 6 && reads == fault-2);
        if (d.rd_valid) {
            const unsigned n = std::min(32u, r.left);
            std::memset(&d.rd_data[0], 0x5a, 32);
            std::memcpy(&d.rd_data[0], image.data()+(r.address-base), n);
        }
        d.wr_accept = !w.left && writes == responses && (fast || ready());
        d.wr_ready = fast || ready();
        d.rsp_error = (fault == 7);
        const bool early = id%3 == 0 && !d.rsp_error;
        const bool same = id%3 == 1 && w.left <= 32 && d.wr_ready && !d.rsp_error;
        d.rsp_valid = writes != responses && (held_rsp || early || same || (!w.left && ready()));
        d.eval();
        read.sample(d.rd_req, d.rd_accept, d.rd_addr, d.rd_bytes);
        write.sample(d.wr_req, d.wr_accept, d.wr_addr, d.wr_bytes);
        if (d.rd_req && d.rd_accept) {
            auto src = std::find_if(std::begin(sources), std::end(sources),
                [&](auto &s) { return s.fits(d.rd_addr, d.rd_bytes); });
            check(src != std::end(sources) && d.rd_addr-base+d.rd_bytes <= image.size(),
                  "out-of-range or duplicate read");
            src->consume(d.rd_bytes);
            r = {d.rd_addr, d.rd_bytes};
            ++reads;
        }
        if (d.wr_req && d.wr_accept) {
            check(output.fits(d.wr_addr, d.wr_bytes), "out-of-range or duplicate write");
            output.consume(d.wr_bytes);
            w = {d.wr_addr, d.wr_bytes};
            ++writes;
        }
        held_r = d.rd_valid && !d.rd_ready;
        if (d.rd_valid && d.rd_ready) r.consume(std::min(32u, r.left));
        if (held_w)
            check(d.wr_valid && !std::memcmp(data.data(), &d.wr_data[0], 32),
                  "write data changed under backpressure");
        held_w = d.wr_valid && !d.wr_ready;
        if (d.wr_valid) {
            check(w.left != 0, "write data without request");
            const unsigned n = std::min(32u, w.left);
            check(d.wr_last == (n == w.left) && d.wr_keep == (0xffffffffu >> (32-n)),
                  "invalid write mask or last flag");
            check(!std::memcmp(golden.data()+(w.address-output_start), &d.wr_data[0], n),
                  "payload differs from compiler reference");
            if (held_w) std::memcpy(data.data(), &d.wr_data[0], 32);
            if (d.wr_ready) {
                tails |= 1u << (n/4-1);
                w.consume(n);
                overlap += d.rd_valid && d.rd_ready;
            }
        }
        held_rsp = d.rsp_valid && !d.rsp_ready;
        if (d.rsp_valid && d.rsp_ready) ++responses;
        step(d);
    }
    check(!r.left && !w.left && responses == writes && !read.stalled && !write.stalled,
          "premature completion");
    check(!d.cmd_ready && !d.busy && d.error == bool(fault), "wrong completion status");
    if (fault) {
        ++faults;
        if (fault <= 2) check(reads == fault-1 && !writes, "access after invalid command");
        if (fault >= 3 && fault <= 5) check(!writes, "published incomplete result");
    } else {
        for (auto &s : sources) check(!s.left, "missing reads");
        check(!output.left, "missing writes");
    }
    cycles += cycle;
    step(d);
}
} // namespace

int main() {
    Vvae_stream_tb d;
    d.reset = 1;
    step(d); step(d);
    d.reset = 0;
    Word fault;
    while (std::fread(&fault, 4, 1, stdin) == 1) {
        ++id;
        run(d, fault);
    }
    check(std::feof(stdin) && faults && overlap && tails == 255, "incomplete coverage");
    std::printf("PASS VAE stream: %u commands, %u negative cases, %u busy cycles, "
                "%u concurrent transfers, all 8 byte masks\n", id, faults, cycles, overlap);
}
