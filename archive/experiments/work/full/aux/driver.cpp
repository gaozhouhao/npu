#include "Vaux_tb.h"
#include <cstdio>
#include <cstdint>
#include <vector>
#include <algorithm>
#include <cstdlib>
#include <cassert>
#include <random>
#include <cstring>
using u32=uint32_t;
using u64=uint64_t;
struct Region {
  std::vector<unsigned char> data;
  u64 addr;
  Region(u64 addr,int count):data(count),addr(addr){
    if(count) assert(fread(data.data(),1,count,stdin)==size_t(count));
  }
  unsigned char *get(u64 off, u32 n) {
    return addr<=off && addr+data.size()>=off+n ? &data[off-addr] : nullptr;
  }
};
static void tick(Vaux_tb &v){v.clk=1;v.eval();v.clk=0;v.eval();}
int main(){
  std::mt19937 gen(805);
  Vaux_tb v;
  v.clk=0;v.reset=1;tick(v);v.reset=0;
  int n=0; u32 head[5];
  while(fread(head,sizeof head,1,stdin)){
    assert(fread(&v.cmd[0],1,64,stdin)==64);
    auto addr=[&](int ix){return v.cmd[ix]+(u64(v.cmd[ix+1])<<32);};
    Region a(addr(4),head[1]), b(addr(6),head[2]), param(addr(13),head[3]), out(addr(8),head[4]);
    v.start=1;v.gemv=(v.cmd[0]&255)==1;v.dot_wide_mode=head[0];
    v.ready_r=v.ready_data_w=v.ready_w=v.valid_r=v.valid_rsp=v.err_r=v.err_rsp=0;
    tick(v);v.start=0;
    int nr=0,nw=0;
    unsigned char *r=nullptr, *w=nullptr;
    u32 left=0,dest=0;
    bool response=false;
    for(int cyc=0;;cyc++){
      if(cyc>3000000) {printf("timeout %d\n",n); return 1;}
      v.ready_r=!left && (gen()%5);
      v.ready_w=!(dest || response) && (gen()%5);
      v.ready_data_w=dest && (gen()%5);
      if(response && gen()%5) v.valid_rsp=1;
      if(left && !v.valid_r && gen()%4){
        int bytes=std::min(32u,left);
        memset(&v.data_r[0],0xe5,32);
        memcpy(&v.data_r[0],r,bytes);
        v.valid_r=1;
        v.keep_r=~u32(0)>>(32-bytes);
        v.last_r=(left<=32);
      }
      v.eval();
      if(v.done){
        if(v.error || left || dest || response || nw!=int(head[4]) || nr!=int(head[1]+head[2]+head[3]) && v.gemv)
            {printf("bad done case=%d err=%d r=%d w=%d expectedR=%d expectedW=%d rem=%u/%u\n",n,v.error,nr,nw,head[1]+head[2]+head[3],head[4],left,dest);return 2;}
        if(n>=128)printf("case=%d op=%d (%d,%d,%d) cycles=%d rd=%d wr=%d OK\n",n,v.cmd[0]&255,v.cmd[1],v.cmd[2],v.cmd[3],cyc,nr,nw);
        tick(v); n++; break;
      }
      bool vr=v.valid_r&&v.ready_data_r, rsp=v.valid_rsp&&v.ready_rsp;
      if(v.valid_req_r && v.ready_r){
        left=v.bytes_r;
        r=a.get(v.addr_r,left);
        if(!r) r=b.get(v.addr_r,left);
        if(!r) r=param.get(v.addr_r,left);
        if(!r || !left){printf("bad read request case=%d @%lx left=%u\n",n,v.addr_r,left);return 3;}
        nr+=left;
      }
      if(v.valid_req_w && v.ready_w){
        dest=v.bytes_w;
        w=out.get(v.addr_w,dest);
        if(!w || !dest || v.addr_w!=out.addr+nw){printf("bad write request case=%d @%lx left=%u\n",n,v.addr_w,dest);return 4;}
      }
      if(v.valid_w && v.ready_data_w){
        u32 bytes=std::min(32u,dest);
        if(v.keep_w!=~u32(0)>>(32-bytes) || v.last_w!=(bytes==dest)){printf("bad keep case=%d, bytes=%u got=%08x last=%d\n",n,bytes,v.keep_w,v.last_w);return 5;}
        for(u32 i=0;i<bytes;i++){
          unsigned got=((unsigned char*)&v.data_w[0])[i];
          if(got!=w[i]){printf("wrong byte! case=%d (%d,%d,%d) @%d got=%d expect=%d\n",n,v.cmd[1],v.cmd[2],v.cmd[3],nw+i,got,w[i]);return 6;}
        }
        nw+=bytes; w+=bytes; dest-=bytes;
        if(!dest) response=true;
      }
      tick(v);
      if(vr){u32 bytes=std::min(left,32u);left-=bytes;r+=bytes;v.valid_r=0;}
      if(rsp){response=false;v.valid_rsp=0;}
    }
  }
  printf("PASS %d pool/GEMV cases\n", n);
}
