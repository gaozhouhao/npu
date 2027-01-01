# Queue 5 的 FP16 与 VAE 功能恢复版

## 版本与边界

基点为 `explore/flexcross-program` 的 `d2f78035d58b7c495c086f0ab002cc66a12d2a98`。此提交本身使用较早的存储通路。旧版 Queue 5 和 FP16 还包含未提交改动。此次从早期工具输出、差分和文件副本中找回可核对的部分，重建部分连接，再将 VAE 接入恢复版。缺少历史完整压缩包和最终源码树的校验值，无法断言与当时的源码或时序完全相同。

| 部分 | 恢复情况 |
|---|---|
| PE 与计算阵列 | 找回 INT8 DOT4 / FP16 DOT2 的 PE、FP32 打包和加法、SystemC 独立参考运算。依据 INT8 阵列恢复 FP16 引脚和排空控制 |
| 数据通路 | 找回 iDMA、共享 SRAM、L1M、TRANS 和部分 fabric。接入原有六端口 FlexCross IP，重建原生读写接口。 P3 使用完整 256 位 |
| 调度 | 找回 Queue 5 分发器、MATRIX 调度器和驻留控制。重新接入取指、执行和回写。MATRIX 与 VAE 独立发射，事件控制依赖，共享读写通路分别仲裁，保留 MATRIX 内预取 |
| 编译器 | 旧快照中 target、onnx_frontend、reference_int8、conv_buf 可匹配历史 Git 对象前缀。另有完整的 FP16 程序生成器及事件编码。部分图编译、驻留代价估计和校验由片段重建 |
| VAE | 沿用本次 VAE 的运算与缓冲控制，修改编译输出和描述符校验。地址最高位标记 L1M。按实际字节数访问，尾拍支持四字节粒度 |
| ResNet-50 | 补写 HWC 卷积输入收集和填零、按通道量化、MaxPool、GlobalAveragePool、复用 A/B SRAM 的 DOT16 GEMV 及相应调度和返回路径 |
| 版本限制 | 原始 npu_top 连接、queue5_ports、queue5_switch、完整 SC 前端及其构建链没有原件。此分支提供可单独编译和测试的重建顶层 |

独立入口为 `rtl/queue5_recovery_top.sv`，RTL 文件清单为 `sim/filelists/queue5.f`。默认 `npu_top` 仍是旧版入口。请勿将本目录的仿真周期计入旧版性能序列。

## S600 的公开分工与本项目的映射

本次改动基于恢复分支的 `51c1058`。地瓜 [OpenExplorer 性能调优手册的 Timeline](https://developer.d-robotics.cc/oe_s_doc/guide/tuning_guide/performance_tune/performance_tune.html) 把卷积和矩阵计算归到 TAE，把逐元素运算和查表归到 VAE，把池化归到 AAE。[平台差异说明](https://developer.d-robotics.cc/oe_s_doc/guide/platform_diff.html) 确认 S600 的 TAE 可直接输出 FP32。公开列表未单列可调度的 PP，无法由此确定芯片内部的后处理模块名称、位宽和电路。

```text
P1  MATRIX 的 4 路结果  ──→ TAE 本地输出级 ×4 ──→ 按行写回
    GEMV  的 1 路结果   ──→ TAE 本地输出级 ×1 ──→ 按通道打包写回
P2  POOL               ──→ MaxPool / GlobalAveragePool
P3  VAE 的输入双缓冲   ──┬→ 4 个 Slice，普通向量运算 ─┬→ 输出双缓冲
                         └→ 共享的 EXP 或 RECIP 流水 ─┘
```

[tae_postprocess](../rtl/compute/tae_postprocess.sv) 是本项目的本地输出级。MATRIX、DOT16 和兼容 DOT8 实例复用同一份定义，各有独立电路。该级解码按通道的 96 位记录或整层共用的倍率、移位参数，将偏置、重量化、零点、ReLU 和饱和交给原 `gemm_postprocess`，再紧凑打包输出。禁用偏置和量化时保留 32 位原始字，包括 DOT2 的 FP32 结果。融合后处理无需单独发指令或让中间结果多走一趟 Crossbar。P2 继续用现有 POOL 电路，覆盖 AAE 的一部分功能。

## 数据通路

| 接口 | 实际含义 |
|---|---|
| P0 | PULP iDMA，AXI 256 位，32 位写掩码。短回归使用 LiteDRAM DDR3 x32，控制器内部 256 位 |
| P1 | 4×4 阵列，每个 PE 每拍 4 个 INT8 乘积或 2 个 FP16 乘积。A、B SRAM 各读 128 位，GEMV 与 MATRIX 互斥使用此端口 |
| P2 | MaxPool 和全局平均池化，也用于程序取指、配置和空闲时的测试主机读写 |
| P3 | VAE 每拍可传输 32 字节。4 个 64 位 Slice，普通运算峰值每拍 16 路 INT8 或 8 路 FP16。指数或倒数每拍 1 路 FP16 |
| P4 | 1 MiB L1M，共 256 个 4 KiB 单端口 Bank，每个字 256 位，支持跨行拼接 |
| P5 | TRANS，两个 1 KiB 暂存槽 |

交换机每个端口的载荷为 256 位。320 位内部总线还包含 32 位字节掩码和状态、预留字段，路由、握手、包尾独立。VAE 每个二元 Slice 消耗 A、B 各 32 位，两个输入就绪后发射。Slice 的等宽运算每拍生成 128 位结果，合并两次后写出。缓冲区中的装载、运算、写回可重叠。单次发射的峰值不能代表持续端到端吞吐。

MATRIX 的 FP16 标志为 flags[8]。K 和行距按字节编码，每个 K 块最多 256 字节。单个 PE 用 88 位定点格式精确累加每块内的有限乘积，最后按行转为 FP32。跨 K 块使用 FP32 相加。SC 的数学模型独立计算块内精确结果，L1M 使用 SystemC 存储，VAE 使用独立的 C++ 运算模型。短回归的两条仿真共用调度、交换机、iDMA 和 LiteDRAM。SC 与 RTL 对拍不属于两份独立的整机实现。

## VAE 指令

`compiler/vae.py` 支持 Python 图接口 `compile_vae(inputs, tasks)` 和命令行 `python compiler/vae.py graph.json --out build/vector`。文件开头有 JSON 样例。输入是小端的 INT8 或 IEEE binary16 原始数据。编译器生成程序、DDR 镜像及包含分配地址和依赖掩码的 JSON 清单。原残差 ADD 的 flags=0 或 1 继续有效。使用新描述符时，目标配置为 `vae256=True`。

程序指令为 I_ADD，配置描述符为 OP_ADD=5。m 为元素数，须大于零且是 4 的倍数。地址按 4 字节对齐。无用的 B 和参数地址填零。输入输出范围和事件依赖按各自数据类型的字节数计算。最高地址位表示 L1M。参数在 DDR，主接口自动分配 DDR 张量。可以用 `descriptor()` 显式指定 L1M 张量。

| flags[5:1] | 运算 | 规则 |
|---|---|---|
| 0、1 | add、sub | (A−za)×ma ± (B−zb)×mb |
| 2 | mul | (A−za)×(B−zb)×ma |
| 3、4 | max、min | 原始有符号 INT8 比较，输入须同尺度 |
| 5、6、7 | relu、clamp、abs | 以零为下界、限制至 [za,zb]、饱和绝对值 |
| 8 | requant | (A−za)×ma |
| 9、10、11 | fadd、fsub、fmul | FP16 加、减、乘，输出 FP16 |
| 12、13 | to_i8、to_f16 | FP16 向零截断并饱和，或 INT8 精确转半精度 |
| 14 | quant | 对 A×ma×2^(−shift) 就近舍入，平局取偶，加 zc 并饱和 |
| 15 | dequant | 将 (A−za)×ma×2^(−shift) 舍入为 FP16 |
| 16 | exp | FP16 输入，计算 e^A，输出 FP16，完整 flags 为 0x20 |
| 17 | recip | FP16 输入，计算 1/A，输出 FP16，完整 flags 为 0x22 |
| 18、19、20 | reduce_max、reduce_min、reduce_sum | 对一整行 m 个 FP16 元素归约。结果复制成 4 个相同的 FP16，共写 8 字节 |
| 21、22、23 | fsub_scalar、fmul_scalar、fadd_scalar | A 向量分别与 B[0] 做减、乘、加。B 只读一个 8 字节槽 |

参数块为六个小端 32 位字，依次为 za、zb、zc、ma、mb、shift。零点为有符号 INT8，倍率为非负 31 位整数，shift 范围为 0 到 62。0、1、2、8 的表中结果统一右移 shift 位，平局远离零，随后加 zc。仅这四种允许 flags[0] 开启以 zc 为下界的 ReLU，最终饱和至 INT8。浮点结果采用就近舍入、平局取偶，支持次正规数、无穷和带符号零，NaN 规范化为 0x7e00。NaN 转整数时输出 0，量化时输出 zc。

## 指数和倒数

`exp` 和 `recip` 是一元函数。B、参数地址和 ReLU 位必须为零。输入和输出均为 2m 字节。两条五级流水各一套，共用一个发射位置，每条指令选其中一条。第 1 个上升沿采样，第 5 个上升沿后结果有效，下一沿写入输出 Bank。每个 128 字节块至多 64 个 FP16，连续发射完毕后等待最后一个结果写入，才切到下一块。满块占用计算侧 69 拍，搬运和写响应的等待另计。流水内部无需反压，整个输出块在开始前已预留。复位或错误清除有效位，避免残留结果被下一任务采用。

| 功能 | 上游及授权 | RTL 移植 |
|---|---|---|
| [exp](../rtl/compute/queue5_exp.sv) | [Arm optimized-routines，MIT](../third_party/arm-optimized-routines/README.md) | 按 32·log₂(e) 缩放输入，32 项表与三次多项式并行求值，恢复二进制指数并舍入。±0 输出 1，−∞ 输出 0，+∞ 输出 +∞ |
| [recip](../rtl/compute/queue5_recip.sv) | [Berkeley SoftFloat 3e，BSD 三条款](../third_party/berkeley-softfloat-3/README.md) | 固定分子为 1，用 16 组系数插值，按余数修正末位。±0 输出同号无穷，±∞ 输出同号零 |

各目录保留上游提交、相应 C 源文件、授权和改写说明。RTL 使用定点电路，SC 在 C++ 中用 binary64 运算并直接舍入至 FP16，控制器对齐五级延迟。特殊值按上述规则处理，无浮点异常状态寄存器。

`sim/recovery/graph_cases.py` 中的 `graph_sigmoid` 用 68 个 FP16 输入和显式全零和全一向量检查 `fsub → exp → fadd → recip`。一次 LOAD 装入输入和常量，两个工作区交替复用，最后一次 STORE 写出结果。中间结果按每条指令的输出精度分别舍入。

## VAE 归约和广播

归约属于 P3 的一种执行模式，沿用现有队列、双缓冲和读写接口。单行长度 m 必须为 4 的倍数，取值范围为 4 至 65504。上限保证所有元素都等于 1 时，指数和仍能用 FP16 表示。普通求和的数学结果仍可能超出 FP16 范围。

```text
128 B 输入块 → 逐个取 FP16 → Slice 0 的低半字通路
                               ├─ 对阶减法 → 选择较大或较小值 → 16 位极值寄存器
                               └─ 对阶加法 → 57 位部分和寄存器，另存 NaN 和 ±∞ 标志
                                      ↓ 最后一块的最后一个元素
                              单个 FP16 结果 → 复制 4 份 → 8 B 标量槽
                                                            ↓ 下一条广播指令读取一次
                                     4 个 Slice ← 8 路 FP16 广播
```

- 每拍归约 1 个元素，与共享指数流水的发射速率一致。每 64 个元素切换输入 Bank，寄存器保持上一块的结果，行结束前无部分和写回。极值用原 FP16 对阶减法的符号判断大小，遇到 NaN 输出规范 NaN。比较 +0 和 −0 时，最大值取 +0，最小值取 −0。
- 只有 Slice 0 的首条通路需要将 49 位加法器扩至 57 位。有限数以 2⁻²⁴ 为单位精确相加，最坏幅度为 65504 × 65504 × 2²⁴，小于 2⁵⁶。反馈寄存器不截断，最终使用原有 FP16 就近取偶逻辑。正、负无穷相消输出 NaN。有限数相消输出 +0。
- 标量槽沿用最短 4 元素命令。广播先取 B 的低 16 位，再分发到普通向量通路，每拍最多 8 个 FP16。槽内重复值可直接交给已有的 `recip` 指令。该指令仍执行 4 次相同倒数。编译器对 B 的访问范围只计 8 字节。
- 单行 Softmax 按下表展开。每条指令写回 FP16，分母从已舍入的指数计算。支持有限输入及部分 −∞ 掩码，整行均为 −∞、含 +∞ 或 NaN 时按 IEEE 运算传播 NaN。常规 `compile_vae` 使用 DDR 临时空间，整网示例显式分配 L1M。此分工参考[地瓜 LLM 编译参数](https://developer.d-robotics.cc/oe_llm_doc/guide/llm_compression/detailed_function_specification/compilation_parameter_configuration.html)中的 VAE 方案，内部电路和数值约定由本项目定义。

| 次序 | VAE 操作 | 表达式 | 完整 flags |
|---|---|---|---|
| 1 | reduce_max | M = max(x) | 0x24 |
| 2 | fsub_scalar | t = x − M | 0x2a |
| 3 | exp | e = exp(t) | 0x20 |
| 4 | reduce_sum | S = sum(e) | 0x28 |
| 5 | recip | r = 1/S | 0x22 |
| 6 | fmul_scalar | p = e × r | 0x2c |

```python
from vae import compile_vae
meta, image, code = compile_vae(
    {"logits": ("fp16", raw_little_endian_bytes)},
    [{"op": "softmax", "inputs": ["logits"], "output": "probability"}],
)
```

[本轮 ResNet-50 的验证方法与结果](queue5-vae-reduction.md)

## 复现

在仓库根目录，准备好 Verilator、SystemC、Python 3.11 和 NumPy。生成仿真 DDR 还需 `sim/litedram/requirements.txt` 中锁定的依赖。支持通过环境变量指定 `PYTHON`、`DDR_PYTHON`、`VERILATOR`、`SYSTEMC_INCLUDE` 和 `SYSTEMC_LIBDIR`。已有 256 位 LiteDRAM 仿真核时可设置 `QUEUE5_CORE`。

```sh
make queue5-recovery-check
```

此目标只运行编译器单测、VAE 接口测试和短程序。默认目录为 `build/queue5-recovery`。短程序使用同一批 DDR 镜像，按字节核对全部写回区域和未修改的地址，并比较周期及端口拍数。每个程序开始前复位 NPU 并重新加载镜像。回归中的 `vae_matrix` 通过 LOAD 把输入和权重从 DDR 送入 L1M，P3 转 FP16，P1 读取后执行 DOT2，写回 DDR 的值应为 −2.0。`vae_high` 覆盖 L1M 的最后两个 Bank 和 DDR 4 KiB 边界。`mixed_header` 在标量重量化头之后写入非零字节，用于发现多读和错误零点。

## 原指数和倒数版本的验证（加入归约之前）

[26 个短程序的 SC 与 RTL 明细](reference/queue5-vae-sfu/short.csv) 中，每个程序的 DDR 镜像均按字节匹配参考，两个模型的周期、任务和端口计数相同。下表记录本批次的整段程序周期，包含取指和访存。

| 程序 | 计算任务 | 整段周期 | 说明 |
|---|---:|---:|---|
| graph_sigmoid | 4 | 542 | 68 个 FP16，1 次 LOAD 和 1 次 STORE。以实际 FP16 输入求双精度 Sigmoid 作对照，最大绝对误差约 0.0005524 |
| vae_exp_recip | 2 | 533 | 132 个 FP16，含极值、特殊值和 4 元素尾块 |
| vae_all | 18 | 4592 | 18 种 VAE 操作各 260 个元素，覆盖 321 拍 P3 返回流量 |

VAE 流接口测试通过 382 条命令，含 26 条负例。指数和倒数各遍历全部 65,536 个 FP16 位型，按本项目 NaN 约定比对，零差异。普通 Slice 的 16 种运算各测试 65,536 组。编译器测试通过 207 项，跳过 1 项未下载的可选 NVIDIA 模型。另通过 `gemm_postprocess_tb` 和兼容路径 `flexcross_gemv_tb`。

为对比原版本，另用新构建按原顺序重放 `51c1058` 的 24 个短程序，包含原来的 16 操作 `vae_all`。两种模型逐条重现[原短程序记录](reference/queue5-resnet50-vae/short.csv)，原 `vae_all` 为 3820 拍。批处理复位 NPU，LiteDRAM 继续运行。变更程序先后顺序或镜像长度可能改变后续测试的访存时序，跨版本比较须使用相同批次。此次没有重跑整网。

## 整网运行

```sh
make queue5-resnet50-sc
```

在 `build/queue5-resnet50` 生成种子为 8 的合成 INT8 输入、权重及程序。准备脚本检查存档的基础描述符哈希，将未拆分图与分块程序按层核对，输出 `image/queue5/reference.json` 和任务参考文件。编译器为 72 层生成 143 条指令，其中 77 个计算任务包括 58 个 MATRIX、16 个残差 ADD、两次池化和一次 GEMV。其中五层分块，按各自的输出通道步幅校验。分类向量共 1001 字节。该用例用于检查硬件和程序的功能，合成权重不用于评价分类准确率。FP16 DOT2 和其他 VAE 运算另有短程序覆盖。

`graph_build.sh` 定义 `NPU_SC_FAST_MEM`。在这个目标里，256 位的请求、数据拍、字节掩码和应答连接到行为级 DDR。该模型对取指、事件、仲裁、六端口交换机、L1M、操作数装载、阵列、池化、VAE 和 GEMV 逐拍求值，略去 iDMA、AXI、DDR 刷新及 Bank 时序。短回归和 RTL 文件清单默认仍接真实 iDMA。长仿真不用于与历史 LiteDRAM 周期对比。

`graph.cpp` 以启动所在上升沿为第 1 拍，结束计入 done 所在拍。在每个写回应答完成后读取实际 L1M 或 DDR 数据逐字节核对，最后比较全部 DDR。参考文件仅用于检查。输出为 `results/graph.csv`、`layers.csv`、`graph.log` 和 `summary.json`。任务周期从发射到完成，流水重叠时不能直接相加。整网有效阵列利用率按 MATRIX 的逻辑 MAC 数除以整网周期和 64 MAC/拍计算，独立 GEMV 不计入阵列 MAC。需要测试额外反压时可给 `graph_run.py` 传入 `--stall`。

## 51c1058 的重建结果（加入指数和倒数之前）

在上述流接口 DDR 模型下，整网完成 103,304,689 拍。按 4,087,136,256 个有效 MATRIX MAC 计算，整网 PE 利用率为 61.82%。阵列实际接收了 64,549,888 组输入，占整网的 62.48%，该计数包含边缘无效通道。各任务共校验 16,837,097 字节，全部 29,446,624 字节的最终 DDR 内容也与参考一致。最终 INT8 输出的 SHA-256 为 `3e57350a695762bf0af921da722ee73e17495a158fb5fdfba09cd91c349a75a8`。

| 引擎 | 任务数 | 从发射到完成的周期总和 |
|---|---:|---:|
| MATRIX | 58 | 101,841,648 |
| VAE 残差相加 | 16 | 560,896 |
| POOL | 2 | 295,514 |
| GEMV | 1 | 139,781 |

本程序中 MATRIX 和 VAE 的活动重叠为 0 拍。独立双分支短例 `graph_parallel` 在带 iDMA 和 LiteDRAM 的两种仿真中都用了 1,265 拍，其中 348 拍两个引擎同时工作。24 组短回归的全部 DDR 字节、周期和端口计数一致。

## 尚未验证

没有做综合或时序签核。卷积补丁地址目前有可变除法。构建使用 Verilator 的非致命警告选项。第三方 iDMA、LiteDRAM 和恢复后的握手路径存在警告，包括 UNOPTFLAT。功能测试通过不能替代对组合路径的时序检查。
