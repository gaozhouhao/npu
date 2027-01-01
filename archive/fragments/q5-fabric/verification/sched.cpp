#include "Vqueue5_scheduler.h"
#include <cstdlib>
#include <cstdio>
#include <cstring>
#include <algorithm>
#include <cstdint>
#include "issue.hpp"
static sc_dispatch::Loop plan;
const sc_dispatch::Loop& sc_dispatch::active_loop(){ return plan; }
#include "reference_loop.cpp"
int main(int argc,char** argv){
  Verilated::commandArgs(argc,argv);
  Vqueue5_scheduler q;
  unsigned total_ticks=0;
  for(unsigned i=0;i<240;++i){
    unsigned m=rand()%7+1,n=rand()%8+1,k=rand()%4+1;
    unsigned res=k==1?1+rand()%2:rand()%3,inner=res==2?m:n;
    unsigned group=k==1?inner:res==0?1:rand()%std::min(inner,4u)+1;
    unsigned lead=rand()%std::min(group,4u)+1,tail=rand()%256+1;
    plan={m,n,k,group,tail,res,lead};
    q.loop_plan[0]=m+n*65536;q.loop_plan[1]=k+group*65536;
    q.loop_plan[2]=tail-1+(res<<8)+(lead<<10)+8192;
    q.m_tile_count=m;q.n_tile_count=n;q.k_tile_count=k;q.last_k_size=tail;
    int ad=0,bd=0,op=0,mat=0,wr=0;
    for (int t=0;t<20000;t++){
      q.reset=t==0;q.start=t==1;
      q.a_load_accept=t>1 && q.a_load_req && rand()%2;
      q.b_load_accept=t>1 && q.b_load_req && rand()%2;
      if(q.a_load_accept)ad=rand()%12+1;
      if(q.b_load_accept)bd=rand()%12+1;
      q.a_load_done=ad && !--ad;
      q.b_load_done=bd && !--bd;
      if(q.matrix_start){
        op=3+rand()%8;
        mat=op+rand()%6;
        if(q.writeback_en)wr=mat+1+rand()%6;
      }
      q.operand_done=op && !--op;
      q.matrix_done=mat && !--mat;
      q.writeback_done=wr && !--wr;
      q.clk=0;q.eval();
      q.a_compute_grant=t>1 && q.a_compute_req && rand()%2;
      q.b_compute_grant=t>1 && q.b_compute_req && rand()%2;
      unsigned ref[5];
      sc_loop_tick(q.reset,q.start,q.a_load_accept,q.b_load_accept,q.a_load_done,
        q.b_load_done,q.a_compute_grant,q.b_compute_grant,q.operand_done,q.matrix_done,q.writeback_done,ref);
      q.clk=1;q.eval();
      if(t>0){
        unsigned r=ref[4];
        bool reserve=(r&16)&&((r&32)||q.a_load_done)&&((r&64)||q.b_load_done);
        if(q.busy!=bool(r&1)||q.done!=bool(r&2)||q.a_load_req!=bool(r&4)||q.b_load_req!=bool(r&8)
         ||q.a_compute_req!=(reserve&&!(r&128))||q.b_compute_req!=(reserve&&!(r&256))
         ||q.a_compute_done!=bool((r&512)&&q.operand_done)||q.b_compute_done!=bool((r&512)&&q.operand_done)
         ||q.a_release_bank!=bool(r&1024)||q.b_release_bank!=bool(r&2048)||q.matrix_start!=bool(r&4096)
         ||q.clear_acc!=bool(r&8192)||q.writeback_en!=bool(r&16384)
         ||q.load_m_tile_idx!=(ref[0]&65535)||q.load_n_tile_idx!=ref[0]>>16||q.load_k_tile_idx!=(ref[1]&65535)
         ||q.load_k_size!=ref[1]>>16||q.compute_m_tile_idx!=(ref[2]&65535)||q.compute_n_tile_idx!=ref[2]>>16
         ||q.compute_k_size!=ref[3]){printf("mismatch plan %u t=%d at %x\n",i,t,r);return 1;}
      }
      ++total_ticks;
      if(q.done)break;
      if(t>=19999){printf("timeout at %u\n",i);return 1;}
    }
  }
  printf("PASS 240 randomized MATRIX plans, %u clock edges\n",total_ticks);
  return 0;
}
