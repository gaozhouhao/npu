"""Read the HDL comparison logs and recompute holdout accuracy from the checked scores."""
from pathlib import Path
import argparse
import csv
import hashlib
import re
import json
import numpy as np
import onnx
from onnx.reference import ReferenceEvaluator
from importlib.util import find_spec

parser=argparse.ArgumentParser(description=__doc__)
parser.add_argument('output', type=Path)
root=parser.parse_args().output
stats=json.loads((root/'metrics.json').read_text())
rows=list(csv.DictReader((root/'predictions.csv').open()))
test_idx=[int(row['id']) for row in rows]
assert len(set(test_idx))==len(rows)==stats['holdout']==360
dataset=Path(find_spec('sklearn').origin).parent/'datasets/data/digits.csv.gz'
assert hashlib.sha256(dataset.read_bytes()).hexdigest()==stats['dataset_sha256']
raw=np.loadtxt(dataset,delimiter=',',dtype='i4')[test_idx]
labels=raw[:,-1]
assert np.array_equal([int(r['label']) for r in rows],labels)
net=onnx.load(root/'digits.onnx')
onnx.checker.check_model(net,full_check=True)
session=ReferenceEvaluator(net)
fp32=np.vstack([session.run(None,{'x':item.reshape(1,64,1,1)})[0] for item in raw[:,:64].astype('f4')/16])
assert np.array_equal([int(r['onnx_fp32']) for r in rows],fp32.argmax(1))
def ddr(file):
    return b''.join(bytes.fromhex(line)[::-1] for line in file.read_text().splitlines())
summary={}
for name in ['single','dot2','hybrid']:
    case=root/name
    meta=json.loads((case/'program.json').read_text())
    golden=ddr(case/'expected.hex')
    image=ddr(case/'input.hex')
    assert len(image)==len(golden)
    assert image[meta['base']:meta['base']+32*meta['count']]==(case/'program.bin').read_bytes()
    checks=[]
    for mode in ['sc','rtl']:
        log=(case/(mode+'.log')).read_text()
        match=re.findall(r'^PASS DDR256 XBAR256 L1M256 (.+)$',log,flags=re.M)
        assert len(match)==1 and 'Error' not in log,(name,mode)
        checks.append(dict((k,int(v)) for k,v in re.findall(r'(\w+)=(\d+)',match[0])))
    assert checks[0]==checks[1] and checks[0]['bytes']==len(golden) and checks[0]['P1']
    assert checks[0]['tasks']==(4 if name=='hybrid' else 1)
    assert bool(checks[0]['P3'])==(name=='hybrid')
    trace=(case/'sc.log').read_text()
    assert ('dot_lanes=2' if name!='hybrid' else 'dot_lanes=4') in trace
    if name=='hybrid':
        assert len(re.findall('add_launch',trace))==3
    out=meta['output']
    scores=np.ndarray(out['shape'],out['dtype'],golden,offset=out['address'])[:,:10].astype('f4')
    expected=[int(r['int8_dot4_fp16_vae' if name=='hybrid' else 'fp16_dot2']) for r in rows[:len(scores)]]
    assert np.array_equal(scores.argmax(1),expected)
    if name!='single':
        assert (scores.argmax(1)==labels).sum()==stats[name]['correct']
        assert float(abs(scores-fp32).mean())==stats[name]['mae']
    summary[name]=dict(**checks[0],samples=len(scores),matching_sc_rtl=True,
                       ddr_sha256=hashlib.sha256(golden).hexdigest())
print(json.dumps(summary,indent=2))
(root/'hardware.json').write_text(json.dumps(summary,indent=2)+'\n')
