from scripts.model.benchmark_conv_buf import *
for p in sorted(OUT.glob('*-*/plan.json')):
 name,variant=p.parent.name.split('-')
 if variant=='off': continue
 im,base,count=fixture(name)
 events=[dict(pair.split('=') for pair in line.split(',')[1:]) for line in (p.parent/'log').read_text().splitlines() if line.startswith('CONV_BUF,')]
 for i,old in enumerate(json.loads(p.read_text())):
  d=target.decode(im[base+64*i:base+64*(i+1)])
  if d['opcode']!=2: continue
  ch=conv_buf.plan(d,{})
  if variant in ('a','b'):
   ch=min((x for x in conv_buf.candidates(d,{}) if x['mode']==4 and x['weight_outer']==(variant=='b')),key=lambda x:x['total'])
  assert all(ch[k]==v for k,v in old.items()),(name,i,ch,old)
  if events:
   ev=events.pop(0)
   if ch['mode']:
    for k in ['a_ar','b_ar','a_bytes','b_bytes']:
     assert int(ev[k])==ch[k],(name,k,ev[k],ch[k])
 print(name,variant,'plan verified')
