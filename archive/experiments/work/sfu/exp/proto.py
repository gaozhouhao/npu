import numpy as np, re, struct
from pathlib import Path
src=Path('upstream/math/scalar/ha/exp2f_data.c').read_text()
entries=re.findall('0x[0-9a-f]{16}',src.split('#elif N == 32')[1].split('#elif N == 64')[0])
vals=[struct.unpack('>d',struct.pack('>Q',int(entry,0)+(i<<47)))[0] for i,entry in enumerate(entries)]
poly=[float.fromhex(c) / 32**(3-i) for i,c in enumerate(re.findall('0x[0-9a-f.]+p-?[0-9]',src.split('#elif N == 32')[3].split('#elif N == 64')[0]))]
inv=float.fromhex('0x1.71547652b82fep+0')
u=np.arange(65536,dtype=np.int64)
hi=((u&0x7fff)>=0x498c)&(u<0x8000)
lo=(u>=0xcc56)
nans=((u&0x7fff)>0x7c00)
x=u.astype(np.uint16).view(np.float16).astype(np.float64)
with np.errstate(all='ignore'):
    y=np.exp(x).astype(np.float16).view(np.uint16)
    y[nans]=0x7e00
    y.tofile('golden.bin')
E=u>>10&31
M=(u&1023)+((E>0)<<10)
def rnd(a,b): return (a+(1<<(b-1)))>>b
def evaluate(A=30,R=22,F=27,S=14,verbose=False):
    C3,C2,C1 = [round(c * (1<<F)) for c in poly]
    tab=np.array([round(t*(1<<F)) for t in vals])
    K=round(inv*(1<<A))
    Z=rnd(M*K,A+20-R-E.clip(1,19))
    Z=np.where(u<0x8000,Z,-Z)
    k=rnd(Z,R)
    r=Z-(k<<R)
    # polynomial: 1 + c1*r + (c2 + c3*r)*r^2
    h=r>>(R-S)
    w=rnd(C3*h,S)+C2
    p=rnd(C1*r,R)+rnd(w*h*h,2*S)
    m=tab[k&31]*((1<<F)+p)
    adj=m<(1<<(2*F))
    exp=(k>>5)-adj
    shift=2*F-10+np.maximum(-14-exp,0)-adj
    out=((exp+14).clip(0,30)<<10)+((m+((1<<(shift-1))-1)+((m>>shift)&1))>>shift)
    out[hi]=0x7c00; out[lo]=0; out[nans]=0x7e00
    err=np.flatnonzero(out!=y)
    if verbose:
        print('size',A,R,F,S, 'inv',K, 'coeffs', C3,C2,C1, 'err',len(err))
        print(*[(hex(i),x[i],y[i],out[i]) for i in err[:3]])
    return len(err)
if __name__=='__main__':
    evaluate(verbose=True)
    for a in [27,28,29,30]:
        for f in range(24,30):
            print(a,f,[evaluate(a,r,f,15) for r in range(18,24)])
