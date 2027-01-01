"""Verify all matrix descriptor and direct output bytes against original reference."""
from pathlib import Path
import sys
import csv
import json
import hashlib
root=Path(__file__).resolve().parent
candidate=root/'final'
original=root/sys.argv[1]
assert (candidate/'logits.fp16.bin').read_bytes()==(original/'logits.fp16.bin').read_bytes()
assert (candidate/'reference.fp32.bin').read_bytes()==(original/'reference.fp32.bin').read_bytes()
def read(folder): return list(csv.DictReader((folder/'layers.csv').open()))
matrix=[row for row in read(candidate) if row['kind']=='MATRIX']
old=read(original)
assert len(matrix)==len(old)==54
report=[]
for i,(new,base) in enumerate(zip(matrix,old),1):
    for key in ('name','m','n','k','k_bytes','macs','image_bytes','image_sha256','descriptor_hex','program_hex'):
        assert new[key]==base[key],(new['name'],key)
    assert new['output_dtype']=='float32'
    assert new['output_sha256']==base['output_fp32_sha256'],(new['name'],'fp32')
    report.append(dict(ordinal=i,layer=new['name'],macs=new['macs'],program_image_sha256=new['image_sha256'],
                       unaccelerated_fp32_sha256=base['output_fp32_sha256'],bounded_fp32_sha256=new['output_sha256'],
                       equal=1))
if sys.argv[1]=='full':
    with (candidate/'crosscheck.csv').open('w', newline='') as stream:
        writer=csv.DictWriter(stream,fieldnames=list(report[0]),lineterminator='\n')
        writer.writeheader();writer.writerows(report)
print(f'All {len(matrix)} matrices match {original.name} descriptors, input and output digests, and final FP16 logits')
print('Total FP32 elements',sum(int(row['m'])*int(row['n']) for row in matrix))
print('Total VAE FADD elements',sum(int(row['m']) for row in read(candidate) if row['kind']=='VAE_FADD'))
