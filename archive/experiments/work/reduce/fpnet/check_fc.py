from pathlib import Path
import numpy as np
import csv, json
import ast
from hashlib import sha256
from target import decode, validate_descriptor, QUEUE5_TARGET
from reference_numpy import execute
module=Path('scripts/model/resnet50_fp16_reference.py')
exp = next(node for node in ast.parse(module.read_text()).body if isinstance(node, ast.FunctionDef) and node.name=='export_fc')
exec(compile(ast.Module(body=[exp],type_ignores=[]),str(module),'exec'))
base=Path(__file__).parent
fc=base/'fc'
stage=base/'test-export'
data=(fc/'program.ddr.bin').read_bytes()
expected=(fc/'expected.ddr.bin').read_bytes()
raw=(fc/'output.fp32.bin').read_bytes()
meta=json.loads((fc/'meta.json').read_text())
export_fc(stage,meta,data,expected,raw)
for item in ('meta.json','program.ddr.bin','expected.ddr.bin','output.fp32.bin'):
    assert (fc/item).read_bytes()==(stage/item).read_bytes(),item
config=data[meta['config_base']:meta['base']]
assert len(config)==64
assert execute(data,config,retain_traces=False)[0]==expected
assert np.frombuffer(raw,'<f4').astype('<f2').tobytes()==(base/'final/logits.fp16.bin').read_bytes()
cfg=decode(config)
validate_descriptor(cfg,QUEUE5_TARGET)
assert sha256(data).hexdigest()==list(csv.DictReader((base/'final/layers.csv').open()))[-1]['image_sha256']
with open(stage/'tasks.csv') as f:
    rows=list(csv.reader(f))
assert len(rows)==2 and all(len(row)==19 for row in rows)
with open('/workspace/work/full/image/queue5/tasks.csv') as f:
    assert rows[0]==next(csv.reader(f))
assert rows[1][3]=='MATRIX' and rows[1][8]=='1000' and rows[1][14:17]==['4000','4000','2048000']
assert rows[1][-1]==sha256(raw).hexdigest()
(fc/'tasks.csv').write_bytes((stage/'tasks.csv').read_bytes())
print((fc/'tasks.csv').read_text(),meta['base'],meta['count'])
