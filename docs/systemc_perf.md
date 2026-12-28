# 用 SystemC 快速探索 NPU 设计空间

`make sc-perf` 默认重建与 V22 相同的 72 条 ResNet-50 描述符。它只处理命令、地址、传输量和时间，不生成 INT8 权重、DDR 快照或分类结果。一次编译后，扫描硬件参数无需重新编译 RTL。用 `make perf` 复核当前默认硬件的周期、整数结果和完整 DDR。其他配置需要先在 RTL 与部署包中同步参数和调度。

V22 的候选调度还可用 [`make sc-cycle` 逐周期联仿](systemc_cycle.md)。它在 SystemC NPU 外运行真实的 iDMA 和 LiteDRAM RTL，可与独立生成的 RTL 轨迹逐拍比对。

## 运行

需要 C++17、Make、Python 3 和 SystemC。内置 ResNet-50 通过现有回放脚本导入 NumPy。Debian 可用 `apt install g++ make pkg-config libsystemc-dev python3-numpy`。本地安装可传 `SYSTEMC_HOME=/path/to/systemc`，该目录应包含 `include/systemc` 和对应库。非标准库目录可另设 `SC_LIBDIR`。已用 SystemC 2.3.4 和 3.0.1 测试。

```bash
make sc-check
make sc-perf
make sc-dse
```

默认扫描 4×4、8×4，K 分块 256、128，CBUF 64、32 KiB 的 8 种组合。结果分别在 `build/sc-perf/single/` 和 `build/sc-perf/sweep/`。每次运行会更新目标目录下的两个 CSV。自定义扫描可指定单独目录。

```bash
# 各轴取笛卡尔积。每个轴的第一个取值组成对照组。
make sc-dse SC_SWEEP="--sweep rows=4,8 --sweep cols=4,8 --sweep k_tile=256,128"

# 在已编译的模型上比较两种阵列、三种调度和两档有效带宽
python3 sim/systemc/run.py --sweep rows=4,8 --sweep policy=cycles,balanced,traffic \
  --sweep bandwidth=8,4 --out build/sc-perf/policies

# 单独分析第 21 号卷积的 A/B 驻留
python3 sim/systemc/run.py --layer 21 --sweep flow=a,b --out build/sc-perf/flow-21

# 回放仓库内的 5 条 MNIST 命令，固定原有调度
python3 sim/systemc/run.py --commands artifacts/npu/commands.bin --out build/sc-perf/mnist
```

`--commands` 接受原始小端 64 字节命令的连续序列，包括图编译器输出的 `descriptors.bin`。直接传入文件时默认 `policy=keep`、`flow=keep`，保留描述符原有分块和驻留标志。扫描新 CBUF 时可加 `--sweep policy=cycles --sweep flow=auto` 重新规划。原文件不会改变。内置工作负载先生成直读描述符，再为每个配置分别规划 CBUF 和驻留策略。支持 GEMM、FC、Conv2D、MaxPool、GlobalAveragePool 和 ADD。当前拒绝融合池化描述符，需使用独立池化命令。

## 可调参数

每个参数用一次 `--sweep 名称=值1,值2`，只给一个值可固定配置。阵列及缓冲默认值来自 [npu_top.sv](../rtl/npu_top.sv)。

| 参数 | 默认 | 含义 |
|---|---|---|
| `rows`、`cols` | 4、4 | PE 行列数，各 1 到 256。改变阵列后重新计算 M/N 尾块 |
| `k_tile` | 256 | K 分块深度，8 的倍数，范围 8 到 65536 |
| `a_buffers`、`b_buffers` | 2、2 | 各自选择单 bank 或双 bank |
| `group` | 4 | 多 K 驻留组长，1 到 256。假设 PSUM 槽数同步调整 |
| `banks`、`bank_bytes` | 16、4096 | CBUF 的 bank 数和单 bank 字节数。2 到 16 个 bank，大小为 16 到 2²⁴ 的 2 次幂 |
| `latency` | 20 | 每个读突发的等效首拍等待周期，也传给卷积规划器 |
| `bandwidth` | 8 | AXI64 每方向的有效字节数/周期，1 到 8。物理拍宽固定 8 字节 |
| `write_latency`、`outstanding` | 16、4 | 写响应等待周期和矩阵在途行数，后者范围 1 到 256 |
| `policy` | cycles | [编译器策略](conv_schedule.md) cycles、balanced、traffic，另有 direct 直读、keep 保留 |
| `flow` | auto | auto 自动选择，a 或 b 指定驻留偏好，keep 保留标志。实际复用取决于子命令形状 |

内置规划器只支持 4 列的 CBUF 候选。探索其他列数时，保留其 4 列分组和卷积候选评分，再按目标列数模拟每个子命令。此类结果可能受分组不匹配影响。改变有效带宽或写响应只改变计时，不改变编译器选择。时延、带宽和控制开销是模型假设，参数范围也不代表工艺 SRAM 和顶层 RTL 已支持所有组合。

## 怎样看结果

- `summary.csv` 按 `total_cycles` 升序排列。`point` 是原始枚举序号。`speedup_vs_first` 用第 0 组总周期除以当前总周期，假设同频。`sim_ms` 统计 SystemC 进程启动、输入输出和模拟，终端总时间另含图规划、参数扫描和 CSV 写入。
- `layers.csv` 用 `point,index` 定位某组的某层，序号从 0 开始。`mode=0` 表示直接访问 DDR。`subcommands` 统计引擎启动次数，`grouped_tiles` 统计经过 PSUM 路径的 K 切片。`a_loads`、`b_loads` 统计操作数 bank 装载，命中 CBUF 也要装载。
- `cycles` 是层执行周期，等于 `compute_cycles + input_wait + output_wait + fill_cycles + startup_cycles + aux_cycles`。依次表示矩阵与本地控制、等操作数、等参数/结果槽/写回、未被隐藏的 CBUF 填充、子命令启动和独立池化/ADD。已重叠的时间只算一次。
- `total_cycles` 再加取指，`total_read_beats` 包含描述符的 `fetch_beats`。逐层 `read_beats` 不含取指，与 RTL 的层级统计口径一致。`write_beats` 乘 8 是物理总线字节数，`written_bytes` 只计有效载荷。
- `pe_pct` 用剔除卷积补零和阵列尾块的有效 MAC 数除以 PE 数和周期数。整网口径包含取指、池化和 ADD。GEMM 按描述符声明的 M/N/K 计数。若软件已在描述符中补齐样本，模型无法区分额外样本。
- `operand_bytes`、`psum_bytes`、`cbuf_bytes` 分别给出 A/B 操作数、C 结果槽和 CBUF 的逻辑容量，不包含其他 SRAM、寄存器、面积或频率变化。

## V22 对照和设计取舍

只有完整命令摘要和硬件、时延参数均与基准一致时，运行器才附上 [V22 整网](reference/resnet50_versions_summary.csv)和[逐层](reference/resnet50_versions_layers.csv)误差。参考周期只参与运行后的对照。以下数据来自当前工作区的一次运行。

| 指标 | SystemC | V22 RTL 归档 |
|---|---:|---:|
| 总周期 | 311,211,134 | 311,942,546 |
| 整网有效 PE 利用率 | 79.29% | 79.11% |
| 有效 MAC | 3,948,253,952 | 3,948,253,952 |
| A / B 装载 | 893,940 / 803,128 | 893,940 / 803,128 |
| AXI64 读 / 写拍 | 29,471,728 / 3,494,011 | 29,471,728 / 3,494,011 |

整网周期偏差 −0.23%，72 层平均绝对百分比误差 1.87%，最大 8.87%（第 31 号 ADD）。各层正负偏差会抵消。这是默认配置的同一工作负载对照，无法推断其他硬件或网络的误差上限。

上面的调度扫描在 K 分块 256、64 KiB CBUF、每方向 8 B/周期下得到以下估算。

| 阵列 | 策略 | 总周期 | AXI 读取 | 相对首组 |
|---|---|---:|---:|---:|
| 4×4 | cycles | 311,211,134 | 224.85 MiB | 1.000× |
| 4×4 | balanced | 311,359,449 | 104.30 MiB | 1.000× |
| 8×4 | cycles | 187,370,214 | 312.64 MiB | 1.661× |
| 8×4 | balanced | 187,226,333 | 88.49 MiB | 1.662× |

建议优先用 RTL 验证 `balanced` 的读取量。两种策略的周期差均不到 0.1%，远小于模型误差，但外部读量差别很大。例如 8×4 的 `cycles` 将第 33、35、57 层切换到直读。若带宽降至 4 B/周期，模型估算 8×4 的 `cycles` 和 `balanced` 分别需要 2.18 亿和 1.96 亿周期。实际收益还要结合 RTL、DDR 时序和布局后的时钟频率确认。

## 模型实现与边界

[Python 前端](../sim/systemc/workloads.py)复用描述符解码、几何校验、图布局和卷积规划。[SystemC 序列控制器和矩阵引擎](../sim/systemc/npu_perf.cpp)通过事件同步。每个模拟时间单位表示一个周期。CBUF 的环形窗口只加载增量区间，双槽预取与当前子命令并行，两者都结束后才能切换。独立 ADD 每块最多 128 B，模拟写 C 与下块读 A 重叠。池化按 64 通道分块，按有效窗口读取。

[矩阵计时](../sim/systemc/timing.hpp)在子命令内部用局部时间戳推进，避免逐拍唤醒 SystemC。按 RTL 的外层、驻留组、K、组内消费者排序，重算尾块、补零、共享读口等待、波前排空、部分和读改写、结果槽占用和响应排空。普通输出使用双快照，多 K 分组输出按槽锁定，直到写回完成。

该模型用固定开销近似仲裁与握手。例如默认每组操作数装载另加 9 拍调度开销，矩阵写回按在途行数分批估计。读请求按 2 KiB 边界拆分。未逐拍模拟 LiteDRAM 的行命中、刷新、读写切换、预取和参数的细粒度竞争或 PSUM 与 Bias 的逐拍仲裁。对小层、低带宽或极端参数应查看逐层误差。预测差异很小时，保留多个候选进行 RTL 复测。
