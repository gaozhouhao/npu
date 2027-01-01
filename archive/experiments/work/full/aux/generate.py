import json, pathlib, target, numpy as np, struct
from reference_numpy import execute
from pathlib import Path
p=Path('/workspace/work/full/image/queue5')
q=Path('/workspace/work/full/aux')
cfg=json.loads((p/'program.json').read_text())
image=(p/'program.ddr.bin').read_bytes()
rng=np.random.default_rng(159)
def put(desc, wide, actual=False):
    local=1<<63
    raw=target.encode(desc)
    a,b,c,param=[desc[k] for k in ('a','b','c','param')]
    m,n,k=[desc[k] for k in ('m','n','k')]
    mode=desc['opcode']
    asz=k if mode==1 else m*n*k
    bsz=n*k if mode==1 else 0
    psz=16+n*12 if mode==1 else 0
    a_data=rng.integers(-128,128,asz,dtype=np.int8).tobytes()
    b_data=image[b:b+bsz] if actual else rng.integers(-128,128,bsz,dtype=np.int8).tobytes()
    p_data=b''
    if mode==1:
      if actual:p_data=image[param:param+psz]
      else:
        p_data=struct.pack('<4i',1,3,-1,-5)
        p_data+=b''.join(struct.pack('<3i',183-i*9,10+i,13) for i in range(n))
    csz=n if mode==1 else k if mode==4 else target.pool_output_shape(m,n,desc.get('pool_config'),desc['words10_12'][0])[0]*target.pool_output_shape(m,n,desc.get('pool_config'),desc['words10_12'][0])[1]*k
    mem=bytearray(a_data + b_data + p_data + bytes(csz))
    rewrite=dict(desc,a=0,b=asz if bsz else 0,c=asz+bsz+psz,param=asz+bsz if psz else 0)
    final,_=execute(mem,target.encode(rewrite))
    f.write(struct.pack('<5I',wide,asz,bsz,psz,csz)+raw+a_data+b_data+p_data+final[-csz:])
with open(q/'cases.bin','wb') as f:
 for k in (8,24,32,40,248,2048):
  for n in (1,2,4,7,8,9,15,16,17):
   for wide in (0,1):
    put(dict(opcode=1,flags=0xb,m=1,n=n,k=k,a=8,b=4096,c=65536,param=81920,words10_12=[0,k,(n+3)&~3]),wide)
 for k in (4,8,12,32,36,60,64,68,76,132):
  for op in (3,4):
   put(dict(opcode=op,flags=0,m=5,n=7,k=k,a=4,b=0,c=65540,param=0,words10_12=[0]*3,pool_config=0),0)
 for idx in (1,75,76):
     addr=cfg['config_base']+64*idx
     put(target.decode(image[addr:addr+64]),int(idx==76),True)
