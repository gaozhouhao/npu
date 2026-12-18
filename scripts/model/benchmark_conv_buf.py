"""Build identical DDR fixtures, check each layer and compare all DDR bytes."""
from pathlib import Path
import os, json, struct, subprocess, sys
import numpy as np

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT/'compiler'))
import conv_buf, target, reference_numpy, reference_int8

OUT = ROOT/os.environ.get('CONV_BUF_OUT','build/conv_buf')
CASES = dict(unaligned=(85,47,19,3,9,1,1), fallback=(1,17,4096,1,4,1,0),
             early=(56,56,64,1,256,1,0), late=(7,7,2048,1,512,1,0),
             tiny=(7,7,3,3,8,1,1), case1=(56,56,64,3,64,1,1),
             case2=(56,56,64,3,256,1,1), case3=(96,96,64,3,64,1,1),
             ring=(19,96,64,3,8,1,1), tail=(19,16,13,5,7,2,1),
             point=(5,7,5,1,8,1,0), partial=(4,4,256,3,32,1,1),
             both=(16,16,128,3,52,1,1), fused=(8,8,4,3,8,1,1))


def fixture(name):
    if name == 'smoke' or name.startswith('resnet'):
        if name == 'resnet50':
            path = OUT/'r50-model'
        elif name == 'smoke':
            path = ROOT/'build/conv_buf/smoke'
        else:
            path = OUT/('seed' if name == 'resnet8seed' else 'model')
        manifest = json.loads((path/'manifest.json').read_text())
        return (bytearray((path/'ddr.bin').read_bytes()),
                manifest.get('descriptor_base', manifest.get('descriptor_addr')),
                manifest['descriptor_count'])
    h,w,ci,k,n,s,p = CASES[name]
    m = ((h+2*p-k)//s+1)*((w+2*p-k)//s+1)
    depth = k*k*ci
    a = 68 if name == "unaligned" else 64
    b = target.align(a+h*w*ci, 8)
    param = b+n*target.align(depth, 8)
    c = target.align(param+16+12*n, 8)
    d = dict(opcode=2, flags=15 | (128 if name == 'fused' else 32 if depth > 256 else 0),
             m=m,n=n,k=depth,a=a,b=b,c=c,param=param,
             words10_12=[h | w<<16,ci | k<<16 | k<<24,s*257+p*0x1010000])
    image = bytearray(target.align(c+m*n+64,64))
    image[:64] = target.encode(d)
    image[a:param] = np.random.RandomState(8).randint(-8,9,param-a).astype('i1').tobytes()
    struct.pack_into('<4i',image,param,0,0,-3,2)
    for i in range(n):
        struct.pack_into('<3i',image,param+16+12*i,i-16,1+i%3,5)
    return image, 0, 1


def hexfile(path, data):
    np.savetxt(path,np.frombuffer(data,dtype='<u4'),fmt='%08x')


def run(name, variant):
    if variant not in ('off', 'on', 'cycles', 'balanced', 'traffic', 'a', 'b'):
        raise ValueError('Unknown schedule: ' + variant)
    path = OUT/(name+'-'+variant)
    path.mkdir(parents=True,exist_ok=True)
    image, base, count = fixture(name)
    decisions = []
    cfg = target.hardware_defaults()
    for i in range(count):
        pos = base+64*i
        d = target.decode(image[pos:pos+64])
        decision = dict(mode=0)
        if d['opcode'] == 2:
            d.pop('conv_buf', None)
            image[pos:pos+64] = target.encode(d)
        if variant != 'off' and d['opcode']==2:
            if variant in ('a','b'):
                decision = min((x for x in conv_buf.candidates(d,{}) if x['mode']==4 and
                                x['weight_outer']==(variant=='b')),key=lambda x:x['total'])
            else:
                policy = os.environ.get('CONV_BUF_POLICY', 'cycles') if variant == 'on' else variant
                decision = conv_buf.plan(d, dict(cfg, conv_buf_policy=policy),
                                         preference=os.environ.get('CONV_DATAFLOW', 'auto'))
            conv_buf.configure(d,decision)
            target.validate_descriptor(d, cfg)
            image[pos:pos+64] = target.encode(d)
            assert target.decode(image[pos:pos+64]) == d
        decisions.append(decision)
    (path/'plan.json').write_text(json.dumps(decisions,indent=2))
    ref = reference_int8 if name == 'fused' else reference_numpy
    expected, traces = ref.execute(image,image[base:base+64*count])
    with (path/'checks').open('w') as checks:
        for i,t in enumerate(traces):
            address = t['output_address']
            size = len(t['values'])
            gold = path/str(i)
            values = np.asarray(t['values'], dtype=np.int8).tobytes()
            hexfile(gold,values+bytes((-size)%4))
            print(i,t['opcode'],format(address,'x'),size,gold,file=checks)
    hexfile(path/'image', image)
    args = dict(DDR_HEX=path/'image', IMAGE_WORDS=len(image)//4,DESC_BASE=format(base,'x'),
                DESC_COUNT=count,LOGITS_BASE=format(address,'x'),LOGITS_COUNT=1001 if name == 'resnet50' else min(size,10),
                LAYER_CHECKS=path/'checks',DDR_DUMP=path/'dump',DDR_RD_LATENCY=20,MAX_CYCLES=2000000000 if name == 'resnet50' else 200000000)
    with (path/'log').open('w') as log:
        subprocess.run([OUT/'obj/Vnpu_top']+['+%s=%s'%v for v in args.items()],
                       stdout=log,stderr=subprocess.STDOUT,check=True,timeout=14400 if name == 'resnet50' else 1800)
    actual = (path/'dump').read_text().split()
    if np.array([int(x,16) for x in actual],dtype='<u4').tobytes()!=expected:
        raise ValueError('Complete DDR mismatch')
    events = [dict(field.split('=') for field in line.split(',')[1:])
              for line in (path/'log').read_text().splitlines() if line.startswith('CONV_BUF,')]
    for i in range(count):
        if target.decode(image[base+64*i:base+64*(i+1)])['opcode'] != 2:
            continue
        event = events.pop(0)
        if decisions[i]['mode']:
            for key in ('a_bytes', 'b_bytes', 'a_ar', 'b_ar'):
                if int(event[key]) != decisions[i][key]:
                    raise ValueError('Layer %d %s differs from plan' % (i,key))
    if events:
        raise ValueError('Extra performance records')
    print(name,variant,'PASS',decisions[0],flush=True)


if __name__=='__main__':
    for case in sys.argv[1:]:
        for option in (case.split(':')[1:] or ['off','on']):
            run(case.split(':')[0], option)
