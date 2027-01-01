from decimal import Decimal, localcontext
from bisect import bisect_right
import struct
from pathlib import Path
def real(u):
    return Decimal.from_float(struct.unpack('<e',struct.pack('<H',u))[0])
with localcontext() as c:
    c.prec=80
    # Binary16 RNE decision boundaries, including 65520.
    values=[real(u) for u in range(0x7c00)]+[Decimal(65536)]
    boundary=[(l+r)/2 for l,r in zip(values,values[1:])]
    out=bytearray()
    near=(Decimal('1'),0)
    for u in range(65536):
        mag=u&0x7fff
        if mag>0x7c00: result=0x7e00
        elif mag==0x7c00: result=0 if u>>15 else 0x7c00
        else:
            z=real(u).exp()
            result=bisect_right(boundary,z)
            if 0<result<len(boundary):
                gap=min(boundary[result]-z,z-boundary[result-1])/z
                near=min(near,(gap,u))
        out.extend(struct.pack('<H',result))
    assert out==Path('golden.bin').read_bytes()
    print('Decimal 80-digit cross-check matches binary64 golden for all 65,536 codes. Closest nontrivial relative gap',near)
