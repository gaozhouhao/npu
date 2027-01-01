import numpy as np
import subprocess
np.seterr(all='ignore')
rng=np.random.default_rng(12471)
N=65536
def rnd(low,high):
 return rng.integers(low,high,size=(N,1),dtype=np.int64)
def check(op):
 v=np.zeros((N,11),dtype=np.uint32)
 v[:,0]=op
 p,q=rnd(0,1<<32).astype(np.uint32),rnd(0,1<<32).astype(np.uint32)
 if op in (12,14):p[:,0]=np.arange(N)
 if op in (9,10,11):
  ss=[0,0x8000,1,3,5,0x1ff,0x380,0x400,0x4000,0x7bff,0x7c00,0x7e00,0x8001,0x8400,0xfc00,0xfffe,0x8000,0x3c00,0x7fff]
  combos=np.array([(a,b) for a in ss for b in ss])
  p[:len(combos),0]=combos[:,0]
  q[:len(combos),0]=combos[:,1]
 v[:,2:3]=p;v[:,3:4]=q
 a,b=p.view(np.int8).astype(np.int64),q.view(np.int8).astype(np.int64)
 f,g=p.view(np.float16).astype(np.float64),q.view(np.float16).astype(np.float64)
 za,zb,zc=rnd(-128,128),rnd(-128,128),rnd(-128,128)
 if op==6:za,zb=np.minimum(za,zb),np.maximum(za,zb)
 ma,mb=rnd(1,1<<31),rnd(1,1<<31)
 sh=rnd(0,63)
 ma[:32768]=rng.integers(1,64,size=(32768,1))
 mb[:32768]=rng.integers(1,64,size=(32768,1))
 sh[:32768]=rng.integers(0,18,size=(32768,1))
 ma[::17]=(1<<31)-1;mb[::13]=(1<<31)-1
 relu=rnd(0,2) if op in (0,1,2,8) else np.zeros((N,1),dtype=np.int64)
 v[:,1:2]=relu
 v[:,4:10]=np.column_stack([za,zb,zc,ma,mb,sh])
 if op in (0,1,2,8):
  x=(a-za)*ma
  if op==0:x+=(b-zb)*mb
  if op==1:x-=(b-zb)*mb
  if op==2:x*=b-zb
  y=((np.abs(x)+((1<<sh)>>1))>>sh)*np.sign(x)+zc
  y=np.where(relu,np.maximum(y,zc),y)
 elif op==3:y=np.maximum(a,b)
 elif op==4:y=np.minimum(a,b)
 elif op==5:y=np.maximum(a,0)
 elif op==6:y=np.clip(a,za,zb)
 elif op==7:y=np.abs(a)
 elif op==9:y=f+g
 elif op==10:y=f-g
 elif op==11:y=f*g
 elif op==12:y=np.nan_to_num(np.trunc(f),nan=0.)
 elif op==13:y=a[:,:2]
 elif op==14:y=np.nan_to_num(np.rint(np.ldexp(f*ma,-sh)),nan=0.)+zc
 elif op==15:y=np.ldexp((a[:,:2]-za)*ma,-sh)
 if op in (9,10,11,13,15):
  z=np.ascontiguousarray(y,np.float16).view(np.uint16)
  z[np.isnan(y)]=0x7e00
  v[:,10:]=z.view(np.uint32)
 else:
  z=np.clip(y,-128,127).astype(np.int8)
  if op in (12,14):v[:,10:]=z.view(np.uint16)
  else:v[:,10:]=z.view(np.uint32)
 print(f'{op:2d}', end=' ',flush=True)
 return subprocess.run(['./obj_dir/Vvae_slice'],input=v.tobytes()).returncode
assert sum(check(op) for op in range(16))==0
