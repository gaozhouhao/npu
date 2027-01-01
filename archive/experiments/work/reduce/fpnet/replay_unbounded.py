"""Independent rerun using the pre-int64 DOT2 numerical kernel and PyTorch residuals."""
import sys
import csv
from pathlib import Path
import numpy as np
root=Path(__file__).resolve().parent
sys.path[:0]=[str(root/'deps'),str(Path('scripts/model').resolve())]
import resnet50_fp16_reference as runner
import reference_numpy as oracle

def unbounded(a,b):
    result=np.zeros((len(a),len(b)),dtype='<f4')
    fixed=np.frompyfunc(oracle._half_integer,1,1)
    rounded=np.frompyfunc(oracle._round_block,1,1)
    with np.errstate(invalid='ignore'):
        for k in range(0,a.shape[1],128):
            products=fixed(a[:,k:k+128]) @ fixed(b[:,k:k+128]).T
            result+=rounded(products).astype('<f4')
    result.view('<u4')[np.isnan(result)]=0x7fc00000
    return result
oracle.fp16_dot=unbounded
def add(self,name,x,residual):
    self.layers.append(dict(name=name,kind='Host',macs=0))
    return x+residual
runner.DescriptorRun.add=add
dst=root/'full'
sys.argv=[sys.argv[0],str(root/'resnet50-11ad3fa6.pth'),str(root/'dog.jpg'),'--out',str(dst)]
runner.main()
rows=[r for r in csv.DictReader((dst/'layers.csv').open()) if r['kind']=='MATRIX']
for r in rows:
    r['output_fp32_sha256']=r.pop('output_sha256')
with (dst/'layers.csv').open('w',newline='') as fp:
    w=csv.DictWriter(fp,fieldnames=rows[0],lineterminator='\n')
    w.writeheader()
    w.writerows(rows)
