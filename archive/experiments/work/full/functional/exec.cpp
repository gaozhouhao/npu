// Functional QUEUE5 ResNet50 instruction replay, serialized in program order.
// No DDR latency, queue timing, bank conflicts or other cycle predictions.
#include <systemc>
#include <svdpi.h>
#include "array.hpp"
#include <algorithm>
#include <cassert>
#include <chrono>
#include <cstring>
#include <fstream>
#include <iostream>
#include <sstream>
#include <vector>

extern "C" void sc_array_tick(svBit,svBit,svBit,const unsigned*,const unsigned*,unsigned,unsigned,unsigned,unsigned*,unsigned*,unsigned*);
extern "C" unsigned sc_vae_slice(unsigned char,svBit,unsigned,unsigned,const unsigned*);
using namespace std;
using u=uint32_t; using U=uint64_t; using i=int32_t; using I=int64_t;
using Byte=int8_t; using Bytes=vector<Byte>;
using Clock=chrono::steady_clock;
constexpr U tag=1ULL<<63;
const string path="/workspace/work/full/image/queue5/";
Bytes load(string name) {
    ifstream in(path+name,ios::binary|ios::ate);
    if (!in || in.tellg()<=0) throw runtime_error(name);
    Bytes out(in.tellg()); in.seekg(0);
    if(!in.read((char*)out.data(),out.size())) throw runtime_error(name);
    return out;
}
Bytes ddr,local(1<<20);
Byte* ptr(U a,size_t len) {
    auto& m=a&tag ? local:ddr; a&=~tag;
    if(a>=m.size() || len>m.size()-a) throw runtime_error("OOB "+to_string(a));
    return &m[a];
}
struct Cmd { u op,m,n,k; U a,b,c; u x,y,z,pl,ph,pool; U p()const{return U(ph)<<32|pl;} u flags()const{return op>>8;} u type()const{return op&255;} };
struct Inst { u op,mode; U src,dst; u size,deps; };
static_assert(sizeof(Cmd)==64 && sizeof(Inst)==32);
u word(const Byte* p) {u x; memcpy(&x,p,4);return x;}
int lane(u w,u i=0) {return (w>>(8*i))&255;}
U moved[4]={},macs[2]={},total[256]={},checked=0,vae=0,nd=0;
void move(const Inst& ins,u op) {
    U a=ins.src, b=ins.dst;
    u sx=0,sy=0,dx=0,dy=0,nx=1,ny=1,n=ins.size,pad=0;
    assert((op==1 || op==3) && !(ins.mode&127));
    if(ins.mode&128) {
        nx=lane(ins.mode,1)+1; ny=lane(ins.mode,2)+1; pad=lane(ins.mode,3)*8;
        sx=u(b); sy=b>>32; dx=(n&65535)*8; dy=(n>>16)*8;
        b=((a>>32)&0x1ffff)*8; n=((a>>49)+1)*8; a=u(a); nd++;
    }
    if(op==3) a|=tag;
    b|=tag;
    for(u y=0;y<ny;y++) for(u x=0;x<nx;x++) {
        auto dst=ptr(b+x*dx+y*dy,n+pad);
        memcpy(dst,ptr(a+x*sx+y*sy,n),n); memset(dst+n,0,pad);
        moved[op]+=n;
    }
}
struct Mesh {
    u a[4]={},b[4]={},ma[4],mb[4],sums[16];
    void step(u n=0,bool clear=false,bool reset=false) {
        sc_array_tick(reset,clear,0,a,b,n?15:0,n?15:0,n,ma,mb,sums);
    }
} mesh;
struct Result {u width,rows,pitch;};
Result compute(const Cmd& d, const Inst& ins,bool gemv) {
    const bool conv=d.type()==2;
    const u m=d.m,n=d.n,k=d.k,sa=conv?(k+7)&~7:d.x,sb=conv?(k+7)&~7:d.y,sc=conv?n:d.z;
    assert((d.flags()&11)==11 && (conv||d.type()==1));
    auto p=ptr(d.p(),16+n*12), b=ptr(d.b,n*sb), c=ptr(d.c,(m-1)*sc+n);
    auto out=[&](u r,u j,u raw) {
        auto param=p+16+j*12;
        I ret=(I(i(raw))+i(word(param)))*word(param+4); u shift=word(param+8);
        if(shift) ret=(ret<0?-1:1)*((abs(ret)+(1LL<<(shift-1)))>>shift);
        I zero=i(word(p+12)); ret+=zero;
        if(d.flags()&4) ret=max(ret,zero);
        c[r*sc+j]=clamp<I>(ret,-128,127);
    };
    Bytes patches;
    if(conv) {
        int h=d.x&65535,w=d.x>>16,ci=d.y&65535,kh=lane(d.y,2),kw=lane(d.y,3);
        int sh=lane(d.z),sw=lane(d.z,1),pt=lane(d.z,2),pl=lane(d.z,3);
        int ow=d.flags()&16?(w+sw-1)/sw:(w+2*pl-kw)/sw+1;
        auto hwc=ptr(d.a,h*w*ci);
        patches.assign(m*sa,Byte(word(p+8)));
        for(u r=0;r<m;r++) for(int y=0;y<kh;y++) for(int x=0;x<kw;x++) {
            int yy=int(r/ow)*sh+y-pt,xx=int(r%ow)*sw+x-pl;
            if(yy>=0 && yy<h && xx>=0 && xx<w)
                memcpy(&patches[r*sa+(y*kw+x)*ci],hwc+(yy*w+xx)*ci,ci);
        }
    }
    auto a=conv?patches.data():ptr(d.a,(m-1)*sa+k);
    macs[gemv]+=U(m)*n*k;
    if(gemv) {
        assert(m==1 && k%4==0 && ins.mode==1);
        for(u j=0;j<n;j++) {
            u sum=0;
            for(u t=0;t<k;t+=4) for(u v=0;v<4;v++) sum+=a[t+v]*b[j*sb+t+v];
            out(0,j,sum);
        }
    } else {
        u mt=ins.dst&65535, nt=ins.dst>>16&65535, kt=ins.dst>>32&65535;
        assert(mt==(m+3)/4 && nt==(n+3)/4 && kt==(k+255)/256 && ((ins.size&255)+1)==k-256*(kt-1));
        for(u ri=0;ri<mt;ri++) for(u ji=0;ji<nt;ji++) {
            u sum[16]={},r=4*ri,j=4*ji;
            for(u tile=0;tile<kt;tile++) {
                mesh.step(0,true);
                auto end=min(k,256*(tile+1));
                for(u t=256*tile;t<end;t+=4) {
                    for(u v=0;v<4;v++) {
                        mesh.a[v]=r+v<m ? word(a+(r+v)*sa+t) : 0;
                        mesh.b[v]=j+v<n ? word(b+(j+v)*sb+t) : 0;
                    }
                    mesh.step(min(4U,end-t));
                }
                for(u f=0;f<6;f++) mesh.step();
                for(u q=0;q<16;q++) sum[q]+=mesh.sums[q];
            }
            for(u v=0;v<4 && r+v<m;v++) for(u w=0;w<4 && j+w<n;w++) out(r+v,j+w,sum[4*v+w]);
        }
    }
    return {n,m,sc};
}
Result add(const Cmd& d) {
    assert(d.type()==5 && !(d.m%4) && d.flags()<=1);
    auto a=ptr(d.a,d.m), b=ptr(d.b,d.m), c=ptr(d.c,d.m);
    u params[6]; memcpy(params,ptr(d.p(),24),24);
    for(u j=0;j<d.m;j+=4) {
        u v=sc_vae_slice(0,d.flags()&1,word(a+j),word(b+j),params); vae++;
        memcpy(c+j,&v,4);
    }
    return {d.m,1,d.m};
}
Result pool(const Cmd& d) {
    int h=d.m,w=d.n,k=d.k;
    auto a=ptr(d.a,h*w*k);
    if(d.type()==4) {
        auto c=ptr(d.c,k);
        for(int z=0;z<k;z++) {
            int sum=0;
            for(int x=0;x<h*w;x++) sum+=a[x*k+z];
            c[z]=(sum<0?-1:1)*((abs(sum)+h*w/2)/(h*w));
        }
        return {d.k,1,d.k};
    }
    assert(d.type()==3);
    int kh=lane(d.pool),kw=lane(d.pool,1),sh=lane(d.pool,2),sw=lane(d.pool,3);
    int pt=lane(d.x),pl=lane(d.x,1),oh=(h+pt+lane(d.x,2)-kh)/sh+1,ow=(w+pl+lane(d.x,3)-kw)/sw+1;
    u n=oh*ow*k; auto c=ptr(d.c,n); memset(c,128,n);
    for(int y=0;y<oh;y++) for(int x=0;x<ow;x++)
        for(int yy=max(0,y*sh-pt);yy<min(h,y*sh-pt+kh);yy++)
            for(int xx=max(0,x*sw-pl);xx<min(w,x*sw-pl+kw);xx++)
                for(int z=0;z<k;z++) {
                    auto& o=c[(y*ow+x)*k+z]; o=max(o,a[(yy*w+xx)*k+z]);
                }
    return {n,1,n};
}
void verify(string name,U a,Result r) {
    auto golden=load(name);
    if(golden.size()!=r.width*r.rows) throw runtime_error("shape "+name);
    for(u y=0;y<r.rows;y++) {
        auto out=ptr(a+y*r.pitch,r.width);
        auto cmp=golden.data()+y*r.width;
        if(memcmp(out,cmp,r.width)) {
            u j=0;while(out[j]==cmp[j])++j;
            throw runtime_error(name+" byte="+to_string(j+y*r.width)+" got="+to_string(out[j])+" expected="+to_string(cmp[j]));
        }
    }
}
int sc_main(int,char**) {
    ddr=load("program.ddr.bin"); auto code=load("program.bin");
    U base=ddr.size()-code.size(); assert(code.size()%32==0 && !memcmp(ptr(base,code.size()),code.data(),code.size()));
    init_array();mesh.step(0,false,true);
    auto begin=Clock::now(); clock_t cpu=clock();
    u task=0,events=0,layer=0; bool ended=false;
    ifstream layers(path+"layers.csv");string line;getline(layers,line);
    u last=0; U addr=0; u span=0;
    auto read_layer=[&](){
        if(!getline(layers,line))return;
        istringstream row(line); vector<string> f; string x;
        while(getline(row,x,','))f.push_back(x);
        assert(stoul(f.at(0))==layer); last=stoul(f[5]);addr=stoull(f[6]);span=stoul(f[7]);
    };
    read_layer();
    for(u pc=0;pc<code.size()/32;pc++) {
        Inst ins; memcpy(&ins,ptr(base+pc*32,32),32);
        u op=ins.op&255; assert((ins.op&~255U)==0x4e500100 && !ended);
        total[op]++;
        if(op==5){assert(!pc && ins.mode==5);continue;}
        if(op==4){events=0;continue;}
        if(op==255){ended=true;continue;}
        assert(events<32 && (U(ins.deps)<(1ULL<<events)));events++;
        if(op==1||op==3){move(ins,op);continue;}
        Cmd d;memcpy(&d,ptr(ins.src,64),64);
        assert(op>=16 && op<=19);
        auto r=op==17 ? add(d) : op==18 ? pool(d) : compute(d,ins,op==19);
        verify("task"+to_string(task)+".bin",d.c,r);
        checked+=r.width*r.rows;
        cout<<"PASS pc="<<pc<<" op="<<op<<" task="<<task<<" bytes="<<r.width*r.rows;
        if(task==last) {
            verify("golden"+to_string(layer)+".bin",addr,{span,1,span});
            cout<<" layer="<<layer++;
            read_layer();
        }
        ++task;cout<<endl;
    }
    assert(ended&&task==77&&layer==72);
    if(ddr!=load("expected.ddr.bin")) throw runtime_error("final DDR mismatch");
    report_array();
    cout<<"PASS independent functional replay instructions="<<code.size()/32<<" task_checks="<<task<<" layer_checks="<<layer
        <<" task_bytes="<<checked<<" DDR_checked="<<ddr.size()<<" MATRIX="<<total[16]<<" VAE="<<total[17]
        <<" POOL="<<total[18]<<" GEMV="<<total[19]<<" LOAD="<<total[1]<<" TRANS="<<total[3]<<" ND="<<nd
        <<" WAIT="<<total[4]<<" LOAD_bytes="<<moved[1]<<" TRANS_bytes="<<moved[3]<<" VAE_slices="<<vae
        <<" MATRIX_useful_MAC="<<macs[0]<<" GEMV_useful_MAC="<<macs[1]<<" cpu_s="<<double(clock()-cpu)/CLOCKS_PER_SEC
        <<" wall_s="<<chrono::duration<double>(Clock::now()-begin).count()<<endl;
    return 0;
}
