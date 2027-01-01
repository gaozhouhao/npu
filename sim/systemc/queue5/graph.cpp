// Run a complete compiled package. Golden bytes are consulted only on
// retirement, never used as an input to an engine or the DDR endpoint.
#include <verilated.h>
#include "Vqueue5_graph.h"
#include <systemc>
#include <svdpi.h>
#include "array.hpp"
#include "l1m.hpp"
#include <algorithm>
#include <chrono>
#include <cstring>
#include <fstream>
#include <sstream>
#include <stdexcept>
#include <vector>
#include <string>

const unsigned char* graph_l1m();
namespace {
using Bytes = std::vector<unsigned char>;
using Clock = std::chrono::steady_clock;
Bytes ddr;
std::string root;
std::ofstream results;
uint64_t ticks, read_bytes, written_bytes;
struct Task {
    std::string layer, engine, file;
    uint64_t address, stride, bytes, width, macs;
    bool dot2;
    uint64_t begin=0, end=0;
};
std::vector<Task> tasks;
Bytes load(const std::string& file) {
    std::ifstream f(root+"/"+file,std::ios::binary|std::ios::ate);
    if (!f || f.tellg()<=0) throw std::runtime_error("missing "+file);
    Bytes b(static_cast<size_t>(f.tellg()));
    f.seekg(0);
    if (!f.read(reinterpret_cast<char*>(b.data()),b.size())) throw std::runtime_error("short "+file);
    return b;
}
void load_tasks() {
    std::ifstream table(root+"/tasks.csv");
    std::string line;
    std::getline(table,line);
    while (std::getline(table,line)) {
        std::istringstream row(line);
        std::vector<std::string> f;
        for (std::string s; std::getline(row,s,','); ) f.push_back(s);
        if (f.size()!=19 || std::stoul(f[0])!=tasks.size()) throw std::runtime_error("tasks.csv");
        auto bytes=std::stoull(f[15]);
        // MATRIX.N is in elements. DOT2 and non-requantized integer
        // matrices write four bytes per element. Other engines are flat.
        const unsigned flags=std::stoul(f[6]);
        const bool dot2=f[3]=="MATRIX" && (flags & 0x100);
        const unsigned element_bytes=(flags & 2) ? 1 : 4;
        auto width=f[3]=="MATRIX" ? std::stoull(f[8])*element_bytes : bytes;
        tasks.push_back({f[1],f[3],f[17],std::stoull(f[12]),std::stoull(f[14]),bytes,width,std::stoull(f[16]),dot2});
    }
    if (tasks.empty()) throw std::runtime_error("no tasks");
}
void bounds(uint64_t addr, unsigned n) {
    if (!n || n>32 || addr>=ddr.size() || n>ddr.size()-addr)
        throw std::runtime_error("DDR request out of range "+std::to_string(addr)+"+"+std::to_string(n));
}
}
extern "C" void graph_read(unsigned long long addr,unsigned n,svBitVecVal* data) {
    bounds(addr,n);
    if (n<32) std::memset(data,0,32);
    std::memcpy(data,ddr.data()+addr,n);
    read_bytes+=n;
}
extern "C" void graph_write(unsigned long long addr,unsigned n,const svBitVecVal* data) {
    bounds(addr,n);
    std::memcpy(ddr.data()+addr,data,n);
    written_bytes+=n;
}
extern "C" void graph_event(unsigned id,svBit finished) {
    auto& task=tasks.at(id);
    if (!finished) {
        if (task.begin) throw std::runtime_error("duplicate launch");
        task.begin=ticks;
        std::cout<<"launch "<<id<<" "<<task.engine<<" cycle="<<ticks<<std::endl;
        return;
    }
    if (!task.begin || task.end) throw std::runtime_error("unexpected retirement");
    task.end=ticks;
    const bool local=task.address>>63;
    const uint64_t addr=task.address & ~(uint64_t(1)<<63);
    const auto* memory=local ? graph_l1m() : ddr.data();
    const auto golden=load(task.file);
    if (golden.size()!=task.bytes || !task.width || task.bytes%task.width ||
        addr+(task.bytes/task.width-1)*task.stride+task.width>(local ? sc_geometry::wide_l1m : ddr.size()))
        throw std::runtime_error("invalid output layout");
    for (size_t i=0;i<task.bytes;i++) {
        auto offset=addr+(i/task.width)*task.stride+i%task.width;
        if (memory[offset]!=golden[i]) {
            std::cerr<<"Mismatch task "<<id<<" byte "<<i<<(local?" L1M ":" DDR ")<<offset
                     <<" actual="<<int(memory[offset])<<" expected="<<int(golden[i])<<std::endl;
            throw std::runtime_error("output mismatch");
        }
    }
    std::cout<<"PASS "<<id<<" layer="<<task.layer<<" bytes="<<task.bytes<<" end="<<ticks<<std::endl;
    results<<id<<','<<task.layer<<','<<task.engine<<','<<task.begin<<','<<ticks<<','
           <<ticks-task.begin<<','<<task.bytes<<','<<task.macs<<std::endl;
}
int sc_main(int argc,char** argv) {
    if (argc<5) { std::cerr<<"usage: Vqueue5_graph image-dir base count output.csv\n"; return 2; }
    root=argv[1];
    ddr=load("program.ddr.bin");
    load_tasks();
    results.open(argv[4]);
    if (!results) return 2;
    results<<"task,layer,engine,begin,end,cycles,bytes_checked,macs\n";
    VerilatedContext ctx;
    ctx.threads(1);
    ctx.commandArgs(argc,argv);
    init_l1m();
    init_array();
    Vqueue5_graph top(&ctx);
    top.base=std::stoull(argv[2],nullptr,0);
    top.count=std::stoul(argv[3]);
    auto cycle=[&]() {
        top.clk=0;
        top.eval();
        ctx.timeInc(1);
        top.clk=1;
        top.eval();
        ctx.timeInc(1);
    };
    top.reset=1;
    top.start=0;
    for (int i=0;i<4;i++) cycle();
    top.reset=0;
    auto begin=Clock::now();
    auto seconds=[&](){return std::chrono::duration<double>(Clock::now()-begin).count();};
    for (ticks=1;ticks<=1000000000;++ticks) {
        top.start=ticks==1;
        cycle();
        if (top.done || top.error || ctx.gotFinish()) break;
        if (ticks%1000000==0 || ticks==10000)
            std::cout<<"cycle="<<ticks<<" feeds="<<top.feeds<<" debug=0x"<<std::hex<<top.debug
                     <<std::dec<<" wall="<<seconds()<<std::endl;
    }
    top.final();
    if (!top.done || top.error || ctx.gotError()) {
        std::cerr<<"failed cycle="<<ticks<<" debug=0x"<<std::hex<<top.debug<<std::endl;
        return 1;
    }
    uint64_t macs=0, equivalent_lanes=0;
    for (const auto& t:tasks) {
        if (!t.end) throw std::runtime_error("unexecuted task");
        if (t.engine=="MATRIX") {
            macs+=t.macs;
            // DOT2 has two products per PE and DOT4 has four.
            equivalent_lanes+=t.macs*(t.dot2 ? 2 : 1);
        }
    }
    if (ddr!=load("expected.ddr.bin")) throw std::runtime_error("final DDR mismatch");
    report_array();
    std::cout<<"PASS GRAPH cycles="<<ticks<<" feeds="<<top.feeds<<" overlap="<<top.overlap
             <<" matrix_macs="<<macs<<" useful_pe_pct="<<(100.0*equivalent_lanes/64/ticks)
             <<" read_bytes="<<read_bytes<<" written_bytes="<<written_bytes
             <<" ddr_checked="<<ddr.size()<<" tasks="<<tasks.size()<<" wall="<<seconds()<<std::endl;
    return 0;
}
