#include "Vqueue5_trans.h"
#define SC_EVENTS
#define SC_BUS256
#define SC_REPORT_FATAL(A,B) throw B
namespace sc_core {
  using sc_module_name=const char*;
  struct sc_module{sc_module(sc_module_name){}};
}
#include "reference_trans.cpp"
int main(int argc, char** argv){
    Verilated::commandArgs(argc,argv);
    init_trans();
    Vqueue5_trans q;
    unsigned cycles=0;
    for (int test=0;test<360;test++){
        unsigned mode=test%36+1;
        unsigned beats=mode==36?1:mode==1?2:mode<=3?1:mode-3;
        unsigned left=(1+rand()%12)*beats;
        bool waiting=false;
        for (unsigned t=0;t<10000;t++){
            q.mode=mode;
            q.reset=!cycles;
            q.out_ready=rand()%2;
            q.in_valid=!q.reset && left && (waiting || rand()%3);
            q.in_last=left==1;
            if (!waiting) for(int k=0;k<8;k++)q.in_data[k]=rand() ^ (rand()<<1);
            q.clk=0;q.eval();
            waiting=q.in_valid && !q.in_ready;
            if(q.in_valid && q.in_ready) --left;
            unsigned char ready,valid,last;
            unsigned data[8];
            sc_trans_tick(q.reset,mode,q.in_valid,q.in_last,&q.in_data[0],q.out_ready,&ready,&valid,&last,data);
            q.clk=1;q.eval();
            if(ready!=q.in_ready || valid!=q.out_valid || last!=q.out_last ||
                (valid && memcmp(&q.out_data[0],data,sizeof(data)))){
                printf("Mismatch mode %u t=%u\n",mode,t);return 1;
            }
            ++cycles;
            if(!left && !valid)break;
            if(t>=9999){puts("timeout");return 1;}
        }
    }
    report_trans();
    printf("PASS TRANS modes 1..36, 360 randomized packets, %u clock edges\n",cycles);
    return 0;
}
