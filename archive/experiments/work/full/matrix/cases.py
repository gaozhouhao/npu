import random, struct
from reference_int8 import execute
from target import encode
from program_events import matrix_loop,pack_loop
from pathlib import Path
random.seed(12345)
instructions=[]
def gen(d,l1=True):
    t=len(instructions)
    mem=bytearray(random.randrange(-8,9)&255 for _ in range(65536))
    p=d["param"]
    struct.pack_into("<iiii",mem,p,1,6,-5,6)
    for i in range(d["n"]):
        bias=random.randrange(-700,700)
        if d["flags"] & 8:
            struct.pack_into("<iii",mem,p+16+i*12,bias,1+i%5,5+i%4)
        else:
            struct.pack_into("<i",mem,p+16+i*4,bias)
    exp,_=execute(mem,encode(d))
    for nm,data in [('in',mem),('out',exp)]:
        Path(f'{nm}{t}.hex').write_text(data.hex('\n'))
    dest,size=pack_loop(matrix_loop(d,dict(pe_rows=4,pe_cols=4,k_tile_size=256)))
    if l1: d['a']|=1<<63
    inst=encode(d)+struct.pack('<QI',dest,size)
    instructions.append(inst[::-1].hex())
def conv(h,w,ic,kh,st,p,n,f,l1=True):
    m=((h+2*p-kh)//st+1)*((w+2*p-kh)//st+1)
    gen(dict(opcode=2,flags=f,m=m,n=n,k=kh*kh*ic,a=0,b=16384,c=32768,param=49152,words10_12=[h|w<<16,ic|kh<<16|kh<<24,st|st<<8|p<<16|p<<24]),l1)
def dense(m,n,k,f):
    pitch=(k+7)&~7
    gen(dict(opcode=1,flags=f,m=m,n=n,k=k,a=0,b=16384,c=32768,param=49152,words10_12=[pitch,pitch,(n+5)*(1 if f&2 else 4)]))
conv(7,9,3,7,2,3,7,0x4f)
conv(4,4,64,3,1,1,9,0x2f)
conv(4,5,64,3,1,1,9,0x4b)
conv(5,4,37,3,1,1,17,0x2b)
conv(6,6,3,7,2,3,5,0xb,False)
conv(4,5,37,3,1,1,5,0x1)
conv(4,5,37,3,1,1,5,0)
for f in [1,2,3,0xb,0x2f,0x4f]: dense(9,13,331,f)
dense(13,13,24,0xb)
Path('inst.hex').write_text('\n'.join(instructions)+'\n')
print('ncase',len(instructions))
