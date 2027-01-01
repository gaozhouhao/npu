from ctypes import CDLL,c_uint,c_ubyte,POINTER
import numpy as np
rng=np.random.default_rng(619)
fn=CDLL('./libvae.so').sc_vae_slice
fn.argtypes=[c_ubyte,c_ubyte,c_uint,c_uint,POINTER(c_uint)]
fn.restype=c_uint
total=0
def check(op,a,b,want,p=(0,0,0,1,1,0),relu=0):
    global total
    params=(c_uint*6)(*p)
    got=np.array([fn(op,relu,int(x),int(z),params) for x,z in zip(a,b)],dtype=np.uint32)
    bad=np.flatnonzero(got!=want)
    if len(bad):
        i=bad[0]
        raise AssertionError((op,hex(int(a[i])),hex(int(b[i])),hex(int(got[i])),hex(int(want[i])),p,relu,len(bad)))
    total+=len(a)
def half(x):
    z=x.astype(np.float16).view(np.uint16)
    z[np.isnan(x)]=0x7e00
    return z.view(np.uint32)
def i8(x,lanes=4):
    return x.clip(-128,127).astype(np.int8).view(np.uint32 if lanes==4 else np.uint16)
with np.errstate(all='ignore'):
    xx=np.arange(65536,dtype=np.uint16)
    x=xx.view(np.float16).astype(np.float64)
    for zz in (rng.integers(0,65536,xx.shape,dtype=np.uint16),xx^32768,np.zeros_like(xx),np.full_like(xx,0x3c00)):
        z=zz.view(np.float16).astype(np.float64)
        for op,w in enumerate((x+z,x-z,x*z),9):
            check(op,xx.view(np.uint32),zz.view(np.uint32),half(w))
    check(12,xx.view(np.uint32),xx.view(np.uint32),i8(np.nan_to_num(x),2))
    for p in [(0,0,0,1,1,0),(12,-23,95,1234567890,123687,30),(-128,127,-128,2147483647,2147483647,62),(-52,89,23,2147483647,51,6)]:
        za,zb,zc,ma,mb,s=p
        check(14,xx.view(np.uint32),xx.view(np.uint32),i8(np.rint(np.nan_to_num(np.ldexp(x*ma,-s)))+zc,2),p)
        x0=xx.view(np.int8).astype(np.int64)
        for op,w in [(13,x0),(15,np.ldexp((x0-za)*ma,-s))]:
            check(op,xx,xx,half(w),p)
        a=rng.integers(0,2**32,4000,dtype=np.uint32)
        b=rng.integers(0,2**32,4000,dtype=np.uint32)
        aa,bb=(k.view(np.int8).astype(np.int64) for k in (a,b))
        u=(aa-za)*ma
        v=(bb-zb)*mb
        for op,w in enumerate((u+v,u-v,u*(bb-zb),np.maximum(aa,bb),np.minimum(aa,bb),np.maximum(aa,0),np.clip(aa,za,zb),np.abs(aa),u)):
            if op in (0,1,2,8):
                if s: w=np.sign(w)*((np.abs(w)+(1<<(s-1)))>>s)
                w+=zc
                check(op,a,b,i8(np.maximum(w,zc)),p,1)
            if op!=6 or za<=zb: check(op,a,b,i8(w),p)
print('PASS', total,'DPI vectors')
