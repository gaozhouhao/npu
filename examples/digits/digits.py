"""Compile a reproducible digits classifier with FP16 DOT2 and INT8+VAE paths."""
import os
import sys
import json
import csv
import struct
import argparse
import hashlib
from importlib.util import find_spec
from pathlib import Path
import numpy as np
import onnx
from onnx import helper as h, numpy_helper as nh, TensorProto as T
from onnx.reference import ReferenceEvaluator

root=Path(__file__).resolve().parents[2]
sys.path[:0]=[str(root/'compiler'),str(root/'sim/recovery')]
from fp16_matrix import operands_from_onnx, compile_matrix
from graph_cases import Graph
from vectors import program, hex_words, CFG
from check_program import run_serial
from reference_numpy import execute
from program import validate_events, disassemble
from vae import descriptor
from program_conv import wide_flow

def train(x, y):
    # Fit multinomial logistic regression. The holdout is never used for fitting.
    w=np.zeros((64,10),np.float64)
    b=np.zeros(10)
    t=np.eye(10)[y]
    for _ in range(850):
        z=x@w+b
        p=np.exp(z-z.max(axis=1,keepdims=True))
        err=(p/p.sum(axis=1,keepdims=True)-t)/len(x)
        w -= 0.8*(x.T@err+0.0003*w)
        b -= 0.8*err.sum(axis=0)
    return w.T.astype('<f4'), b.astype('<f4')

def export(w,b,path):
    g=h.make_graph([h.make_node('Flatten',['x'],['flat'],axis=1),
                    h.make_node('Gemm',['flat','W','B'],['scores'],transB=1)],
                   'digits64',[h.make_tensor_value_info('x',T.FLOAT,[1,64,1,1])],
                   [h.make_tensor_value_info('scores',T.FLOAT,[1,10])],
                   initializer=[nh.from_array(w,'W'),nh.from_array(b,'B')],
                   value_info=[h.make_tensor_value_info('flat',T.FLOAT,[1,64])])
    m=h.make_model(g,opset_imports=[h.make_opsetid('',13)],ir_version=8)
    onnx.checker.check_model(m,full_check=True)
    onnx.save(m,path)

def mixed(x,xt,w,b):
    # X is a multiple of 1/16. Scaling by 112 gives exact INT8 inputs.
    # Per-output-channel W scales. Align the score rows to 12 elements.
    m=len(x)
    wscale=np.max(abs(w),axis=1)/127
    qw=np.clip(np.rint(w/wscale[:,None]),-127,127).astype('i1')
    a=(x*112).astype('i1')
    cal=(xt*112).astype('i4') @ qw.astype('i4').T
    shift=int(max(0,np.ceil(np.log2(np.abs(cal).max()/127))))
    def pad(t):
        return np.pad(t,((0,2),(0,0))) if t.ndim==2 else np.pad(t,(0,2))
    # No hardware vector broadcasting required. Keep the tiled constants in DDR.
    scales=np.tile(pad(wscale*(2**shift/112)),(m,1)).astype('<f2')
    biases=np.tile(pad(b),(m,1)).astype('<f2')
    g=Graph()
    ia=g.put(a.tobytes())
    iw=g.put(pad(qw).tobytes())
    param=g.put(struct.pack('<II',1,shift))
    raw=g.put(bytes(m*12))
    matrix=dict(opcode=1,flags=2,m=m,n=12,k=64,a=ia,b=iw,c=raw,
                param=param,words10_12=[64,64,12])
    g.issue('MATRIX',wide_flow(matrix,4,4))
    cast=g.put(bytes(m*24))
    g.issue('ADD',descriptor('to_f16',m*12,raw,cast))
    scaled=g.put(bytes(m*24))
    g.issue('ADD',descriptor('fmul',m*12,cast,scaled,b=g.put(scales.tobytes())))
    out=g.put(bytes(m*24))
    g.issue('ADD',descriptor('fadd',m*12,scaled,out,b=g.put(biases.tobytes())))
    meta,data,code=program(g.data,g.tasks)
    meta.update(listing=disassemble(code,sc_pe4=True),shift=shift,output=dict(address=out,dtype='float16',shape=[m,12]),
                operators=['int8_dot4','to_f16','fmul','fadd'],input_scale=112)
    val=a.astype('i4')@qw.astype('i4').T
    rounded=np.sign(val)*((abs(val)+(1<<(shift-1)))>>shift) if shift else val
    meta['saturations']=int(((rounded>127)|(rounded<-128)).sum())
    ref=(np.clip(rounded,-128,127).astype('<f2')*scales[:,:10]+biases[:,:10]).astype('<f2')
    return (meta,data,code),ref

def emit(folder,compiled,ref):
    folder.mkdir(exist_ok=True)
    meta,data,code=compiled
    validate_events(code,data,CFG)
    expected=run_serial(data,code)
    assert expected==run_serial(data,code,execute)
    out=meta['output']
    result=np.ndarray(out['shape'],out['dtype'],expected,offset=out['address'])[:,:10]
    np.testing.assert_array_equal(result,ref)
    hex_words(folder/'input.hex',data)
    hex_words(folder/'expected.hex',expected)
    (folder/'program.bin').write_bytes(code)
    (folder/'program.json').write_text(json.dumps(meta,indent=2)+'\n')
    (folder/'args').write_text(f"+BASE={meta['base']:x}\n+COUNT={meta['count']}\n+WORDS={(len(data)+31)//32}\n")
    print(folder.name,len(data),meta['count'],out,'shift',meta.get('shift'),flush=True)
    return result.astype('f4')

def main():
    parser=argparse.ArgumentParser()
    parser.add_argument('out',type=Path)
    args=parser.parse_args()
    out=args.out
    out.mkdir(parents=True,exist_ok=True)
    # Read the UCI hand-written digits subset bundled with scikit-learn, no extra download.
    data_path=Path(find_spec('sklearn').origin).parent/'datasets/data/digits.csv.gz'
    raw=np.loadtxt(data_path,delimiter=',',dtype='i4')
    assert raw.shape==(1797,65)
    idx=np.random.default_rng(51).permutation(len(raw))
    train_id,test_id=idx[:-360],idx[-360:]
    xt=raw[train_id,:64].astype('f4')/16
    x=raw[test_id,:64].astype('f4')/16
    y=raw[test_id,-1]
    w,b=train(xt,raw[train_id,-1])
    model=out/'digits.onnx'
    export(w,b,model)
    session=ReferenceEvaluator(str(model))
    inputs=x.reshape(-1,64,1,1)
    base=np.vstack([session.run(None,{'x':row[None]})[0] for row in inputs])
    # Import via the actual batch-one FC frontend. Stack the independent A rows for throughput.
    unpacked=[operands_from_onnx(model,row[None]) for row in inputs]
    a=np.vstack([p[0] for p in unpacked])
    w,b=unpacked[0][1:]
    assert np.array_equal(a,x)
    # For these bounded values all 65 binary16 products sum exactly in binary64.
    def half(v):return v.astype('f2').astype('f8')
    fpref=(half(a)@half(w).T+half(b)).astype('<f4')
    np.save(out/'example.npy',inputs[:1])
    emit(out/'single',compile_matrix(*unpacked[0]),fpref[:1])
    fp=emit(out/'dot2',compile_matrix(a,w,b),fpref)
    mix,ref=mixed(a,xt,w,b)
    hybrid=emit(out/'hybrid',mix,ref)
    pred=base.argmax(1)
    metrics=dict(train=len(train_id),holdout=len(test_id),dataset_sha256=hashlib.sha256(data_path.read_bytes()).hexdigest())
    for key,z in [('onnx_fp32',base),('dot2',fp),('hybrid',hybrid)]:
        metrics[key]=dict(correct=int((z.argmax(1)==y).sum()),changed=int((z.argmax(1)!=pred).sum()),
                          max_abs_error=float(abs(z-base).max()),mae=float(abs(z-base).mean()))
    with (out/'predictions.csv').open('w') as handle:
        wr=csv.writer(handle)
        wr.writerow(['id','label','onnx_fp32','fp16_dot2','int8_dot4_fp16_vae'])
        wr.writerows(zip(test_id,y,pred,fp.argmax(1),hybrid.argmax(1)))
    (out/'metrics.json').write_text(json.dumps(metrics,indent=2)+'\n')
    print(json.dumps(metrics))
if __name__=='__main__':main()
