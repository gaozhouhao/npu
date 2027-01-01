import csv, json, pathlib, sys
from scripts.analysis.report_conv_buf import measure, records
root=pathlib.Path('build/conv_buf/final')
rows=[]
for name in ['case1','case2','case3','resnet8','resnet8seed','partial','both','tiny','point','tail','fused','ring','unaligned','fallback','smoke']:
    for opt in ['off']+(['a','b'] if name=='both' else ['on']):
        p=root/(name+'-'+opt)
        if not (p/'dump').exists(): continue
        row=measure(p)
        if opt=='off':
            base=row
            raw=(p/'dump').read_text().splitlines()
        else:
            modified=(p/'dump').read_text().splitlines()
            desc_start=265984//4 if name.startswith('resnet8') else 64 if name=='smoke' else 0
            count=len(json.loads((p/'plan.json').read_text()))
            assert len(raw)==len(modified)
            assert all(x==y or (desc_start<=i<desc_start+16*count and (i-desc_start)%16 in (0,15)) for i,(x,y) in enumerate(zip(raw,modified)))
        speed=base['cycles']/row['cycles']
        reduction=100*(1-row['read_bytes']/base['read_bytes'])
        ab=100*(1-row['operand_bytes']/base['operand_bytes'])
        print(row['name'],row['a_bytes'],row['b_bytes'],row['read_bytes'],row['cycles'],f"{row['conv_pe_pct']:.2f}%",f"{speed:.4f}",f"{reduction:.2f}%", f"{ab:.2f}%")
        mode=row.get('mode','混合')
        allocation=('%d/%d'%(row['data_banks'],row['weight_banks'])) if mode and mode!='混合' else '—'
        pe=("%.2f%%"%row['conv_pe_pct']) if mode!='混合' else '见下文'
        if opt=='off': mode=0
        rows.append('| %s | %s | %s | %s | %s | %d | %d | %d | %d | %s | %d | %.3f | %.2f%% |'%(row['name'],mode,allocation,row.get('buf_rows','—'),row.get('oc_tile','—'),row['a_bytes'],row['b_bytes'],row['read_bytes'],row['conflict_stall'],pe,row['cycles'],speed,reduction))
if '--write' in sys.argv:
    assert len(rows)==31
    p=pathlib.Path('docs/conv_buf.md')
    with p.open('a') as f:
        print('''## RTL 对照记录

Verilator 5.38，C++ graph_driver，读首拍延迟 20 周期，B 响应无附加延迟，AXI 读 64 位、写 32 位，4×4 阵列，装载 burst 最多 64 拍。各对照组使用相同输入、量化及地址，同组完整 DDR 除描述符控制字外逐字节相同。A/B 仅含卷积操作数的物理传输字节，总读含参数、命令和其他算子。PE 为实际卷积 MAC 次数除以总周期和 16，含无效尾通道占用。行数是容量上限。网络的层间分区会变化。加速比为直读周期除以本次周期。

| 测试 | 模式 | Bank A/B | 行 | OC | A 字节 | B 字节 | 总读字节 | 冲突拍 | PE | 周期 | 加速比 | 总读降幅 |
|---|---|---|---|---|---|---|---|---|---|---|---|---|''',file=f)
        print('\n'.join(rows),file=f)
