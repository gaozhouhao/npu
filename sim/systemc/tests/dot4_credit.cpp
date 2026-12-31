// Eager DMA peer. Check credit at request time, before returning any data.
#include "../dot4.cpp"
#include <cassert>

unsigned sc_pe4_pitch(bool) { return 0; }

int sc_main(int, char**) {
    init_operands();
    Dot4 d("credit");
    constexpr unsigned k=1056, n=4, a=4096, b=8192, p=256;
    constexpr unsigned request=1u<<4, ready=1u<<5;
    sc_dispatch::Config cmd{0xb01,1,n,k,a,0,b,0,16384,0,k,k,n,p};
    d.tick(false,true,cmd.data(),false,false,false,false,0,false,false,false,false,0);
    unsigned cycle=0, release[2]{}, compute_free=0, chunks=0;
    bool both_full=false;
    auto step=[&](bool accept=true, bool valid=false, bool last=false, u64 data=0) {
        ++cycle;
        assert(cycle<4096 && !(d.flags()&8));
        const unsigned ch=d.s.channel;
        d.tick(false,false,cmd.data(),accept,valid,last,false,data,true,true,d.flags()&(1u<<8),false,0);
        if (d.s.channel!=ch) // distinct weights detect premature overwrite of either slot
            assert(d.s.sum==int(1024*(2*ch+1)+(k-1024)*(2*ch+2)));
    };
    auto read=[&](unsigned addr, unsigned size, unsigned byte) {
        while (!(d.flags()&request)) {
            assert(!(d.flags()&ready)); // req_ready alone must never start a transfer
            step();
        }
        const unsigned bank=chunks%2;
        if (addr>=b) assert(cycle>=release[bank]); // no offer while both slots are busy
        for (unsigned stall=addr%3;;--stall) {
            assert((d.flags()&request) && d.address()==addr && d.bytes()==size);
            step(!stall);
            if (!stall) break;
        }
        for (unsigned offset=0;offset<size;) {
            assert((d.flags()&ready) && !(d.flags()&request));
            const bool valid=cycle%9!=0;
            step(false,valid,valid && offset+8==size,byte*0x0101010101010101ull);
            if (valid) offset+=8;
        }
        if (addr>=b) {
            // Earliest possible reuse: after the tail handshake and one
            // four-byte read per cycle, behind all prior chunks.
            both_full |= cycle<compute_free;
            compute_free=std::max(compute_free,cycle)+size/4;
            release[bank]=compute_free;
            ++chunks;
        }
    };
    read(p,16,0);
    read(a,k,1);
    read(p+16,12*n,0);
    for (unsigned i=0;i<n;++i) {
        read(b+i*k,1024,2*i+1);
        read(b+i*k+1024,k-1024,2*i+2);
    }
    while (!(d.flags()&4)) {
        assert(!(d.flags()&request));
        step();
    }
    assert(!(d.flags()&8) && both_full && d.steps==k*n/4);
    assert(d.s.channel==n && d.weight_requests==chunks && d.credit_wait>0);
    std::puts("SC DOT4 credit PASS");
    return 0;
}
