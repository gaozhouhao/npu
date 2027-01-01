#include <verilated.h>
#include "Vgemm_pe.h"
#include <cassert>
#include <cmath>
#include <cstdint>
#include <cstring>
#include <random>
#include <iostream>
using i128=__int128_t;
using u128=__uint128_t;
void tick(Vgemm_pe& v) { v.clk=0; v.eval(); v.clk=1; v.eval(); }
static int64_t fixed(uint16_t bits){
    _Float16 value;
    std::memcpy(&value,&bits,sizeof value);
    return int64_t(std::ldexp(double(value),24));
}
int main(int argc,char**argv){
 Verilated::commandArgs(argc,argv);
 Vgemm_pe pe;
 std::mt19937 gen(371);
 pe.reset=1; tick(pe); pe.reset=0;
 unsigned passed[2]{},accepted[2]{};
 for(int k=0;k<512;k++){
   int fp=k%2;
   pe.fp16=fp; pe.clear=1; tick(pe); pe.clear=0;
   i128 expected=0;
   for(int n=0;n<64;n++){
     uint32_t a=gen(),b=gen();
     if(fp) for(int off=0;off<32;off+=16){
       for(auto p:{&a,&b}) if(((*p>>off)&0x7c00)==0x7c00) *p^=0x0400u<<off;
     }
     if (k<8) {
        a=fp? (k<4?0x00010002:0x7bfffbff):0x80808080;
        b=fp? (k<4?0x00030004:0x7bff7bff):0x80808080;
     }
     pe.a_in=a;pe.b_in=b;
     pe.a_valid_in=k%5!=0 || gen()%4!=0;
     pe.b_valid_in=k%5!=0 || gen()%4!=0;
     tick(pe);
     assert(pe.a_out==a && pe.b_out==b && pe.a_valid_out==pe.a_valid_in && pe.b_valid_out==pe.b_valid_in);
     if(!pe.a_valid_in || !pe.b_valid_in) continue;
     accepted[fp]++;
     if(fp) for(int i=0;i<2;i++)expected+=i128(fixed(a>>(16*i)))*fixed(b>>(16*i));
     else for(int i=0;i<4;i++)expected+=int8_t(a>>(8*i))*int8_t(b>>(8*i));
   }
   pe.a_valid_in=pe.b_valid_in=0;
   for(int i=0;i<4;i++)tick(pe);
   u128 got=(u128(pe.fp_sum[2])<<64)|(u128(pe.fp_sum[1])<<32)|pe.fp_sum[0];
   if(fp ? (pe.fp_special || got!=(u128(expected)&((u128(1)<<88)-1))) : (pe.acc_out!=uint32_t(expected))){
      std::cerr<<"Mismatch at group "<<k<<" fp="<<fp<<"\n";return 1;
   }
   passed[fp]++;
 }
 std::cout<<"PASS INT8 DOT4 groups="<<passed[0]<<" accepted="<<accepted[0]<<" FP16 DOT2 groups="<<passed[1]<<" accepted="<<accepted[1]<<"\n";
}
