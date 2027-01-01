import re, pathlib
for n,mac in [('early',56**2*64*256),('case1',56**2*64*64*9),('late',49*2048*512)]:
 for v in ['off','on']:
  log=pathlib.Path('build/conv_buf/final/'+n+'-'+v+'/log').read_text()
  def sums(prefix,key):
   return sum(int(re.search(r'\b'+key+r'=(\d+)',l)[1]) for l in log.splitlines() if l.startswith(prefix))
  t=sums('PERF_TOTAL','cycles')
  if t:print(n,v,t,sums('PERF_TOTAL','read_beats'),sums('PERF_TOTAL','write_beats'),round(mac*100/(16*t),2),*[sums('NPU_OPERAND_PERF',k) for k in ('core','operand_only','neither')],*[sums('CONV_BUF',k) for k in ('a_wait','b_wait','local_read','conflict_stall')])
