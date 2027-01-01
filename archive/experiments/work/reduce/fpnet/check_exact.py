from pathlib import Path
import sys
import numpy as np
import reference_numpy
import resnet50_fp16_reference as script
original = reference_numpy.fp16_dot
def checked_dot(a,b):
    result = np.zeros((a.shape[0],b.shape[0]),dtype=np.float32)
    for i in range(0,a.shape[1],128):
        aa=a[:,i:i+128]; bb=b[:,i:i+128]
        left = np.ascontiguousarray(aa,dtype=np.float64)
        right = np.ascontiguousarray(bb,dtype=np.float64)
        assert np.isfinite(left).all() and np.isfinite(right).all()
        left = (left * 2.**24).astype(np.int64)
        right = (right * 2.**24).astype(np.int64)
        bound=int(np.abs(left).max())*int(np.abs(right).max())*left.shape[1]
        if bound >= 2**63:
            print('Unbounded fallback',a.shape,b.shape,i,flush=True)
            part = original(aa,bb)
        else:
            part = (left @ right.T).astype(np.float32)*np.float32(2.**-48)
        result += part
    first=original(a[:2],b[:3])
    assert np.array_equal(first,result[:2,:3]),(first,result[:2,:3])
    return result
reference_numpy.fp16_dot=checked_dot
script.main()
