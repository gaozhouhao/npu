# NPU 模型编译与部署工具

该目录把已有 SmallCNN 整数模型编译为 NPU 描述符、权重、量化参数和 DDR 镜像，并提供软件解释器与黄金数据核对。硬件默认值由 `target.hardware_defaults()` 从 `rtl/npu_top.sv` 读取；`npu_config.json` 仅设置 HWC 布局、8 字节分配对齐与 DDR 地址范围。

编译过程检查描述符格式、实际物理读写范围、stride 和容量。源码文字及其 SHA256 快照不参与编译准入。模型文件的 SHA256 保存在部署 manifest 中，用于校验实际部署数据。

新增 ONNX 图入口适配 NVIDIA 参考 ResNet-50，原 SmallCNN 与 TFLite ResNet8 入口和产物格式继续保留。三者共用 `target.py` 的硬件默认值与描述符 ABI；原模型解释器仍服务 SmallCNN，新 `reference_int8.py` 直接解释五种操作的序列化描述符，供通用图验证。

## AXI64 FlexCross 指令模式

构建硬件时选择 `PROGRAM=1`。接口和运行方式见[指令模式](../docs/flexcross_program.md)。在 Python 3.7 以上使用 `compile_onnx.py compile --program` 可同时输出指令程序。已有图编译包也能直接转换，以下命令用小型残差网络演示。

```bash
python3 compiler/check_graph_compiler.py generate --out build/residual
python3 compiler/program.py compile build/residual --out build/program
python3 compiler/program.py disasm build/program/program.bin > build/program/listing.json
python3 compiler/program.py asm build/program/listing.json --out build/program/roundtrip.bin
```

加载 `program.ddr.bin`，从 `program.json` 读取程序起始字节地址 `base`、含 END 的指令数 `count`，以及输出区 `output`。单独的 `program.bin` 仅含每条 32 字节的指令。计算指令引用 DDR 中的 64 字节配置，A/B/C 地址最高位选择 L1M，量化参数保留在 DDR。原图编译包仍可独立使用。

六端口 SystemC 模型另有可选的 [PE4 布局实验](../sim/systemc/README.md#pe4-布局实验)。已有图包使用 `program.py compile PACKAGE --sc-pe4 --out OUT`，ONNX 入口使用 `compile_onnx.py compile --program --program-sc-pe4`。要做强制暂存和 P5 重排对照，可分别追加 `--force-trans` 或 `--program-force-trans`。软件逐层核对使用 `python3 compiler/check_program.py --package PACKAGE --sc-pe4`，汇编和反汇编扩展程序也须传入 `--sc-pe4`。

扩展程序的 `program.json` 包含 `target_isa=systemc-pe4-v1`、`pe4_policy` 和逐层 `layout_plan`。整体预算不足时 `pe4_fallback` 标记回退。该格式只适用于扩展 SystemC 模型，原 RTL 和锁步验证继续使用默认程序。

**输入约定**　新编译的 SC 程序始终保留 `input_layout=hwc`。首次加载完整的 `program.ddr.bin`，之后每次等上次推理结束并取走结果，再从 `input.address` 开始写入 `input.logical_bytes` 个字节。图像按 H、W、C 顺序紧密排列，通道连续，使用模型规定的通道顺序和有符号 INT8 量化。单个全连接向量沿 K 连续。无需在主机上打包输入。旧镜像若标有 `input_layout=pe4`，需重新编译一次才能使用此约定。相机的 RAW、NV12、带行填充的帧仍需上游转换。

### 单行全连接的引擎选择

`program.py compile` 和 `check_program.py --package` 接受 `--fc-engine`，ONNX 入口对应 `--program-fc-engine`。Python API 使用 `compile_program(..., sc_pe4=True, fc_engine='dot4')`。以下选项只影响符合原有 GEMV 条件的指令，要求单行、K 为 8 的倍数且不超过 2048、N 不超过 1024，并满足既有的步长、地址、量化和驻留限制。其他全连接层继续使用 MATRIX。

| 选项 | 指令 | 行为 |
|---|---|---|
| `auto` | 由目标决定 | SC PE4 选 DOT4，普通目标选 DOT8 |
| `dot4` | GEMV mode=1 | 仅 SC PE4，使用共享 A/B SRAM 和单个四路点积 |
| `dot8` | GEMV mode=0 | 保留原有八路点积 |
| `gemm` | MATRIX mode=0 | 直接交给 4×4 阵列 |

三条路径共用相同的地址、量化参数和 LOAD 计划。激活按 `X[K]`、权重按 `W[N][K]` 连续存放，64 位字的低、高半字各对应连续四个 K 元素。DOT4 直接读取这个顺序，无需 TRANS。SC 的 `layout_plan` 记录每个匹配层的 `engine` 和 `mode`。DOT4 还记录 A 驻留字节数、B 两组缓冲的单组容量和 K 分块大小。以 K=2048 为例，A 两组合计保存 2048 字节激活，每个输出通道的权重按 1024 字节切成两块，在两块之间保留部分和。

### PE4 多分支布局与搬运

- 权重可离线打包。直接读取图输入的兼容 1×1 卷积由 LOAD 把 HWC 搬到 L1M，P5 TRANS 在另一段 L1M 生成 PE4，MATRIX 1 消费它。按四个像素一组分块，最小窗口放不下时自动策略用 MATRIX 2 读 HWC 和预排权重。三通道输入、普通空间卷积等不满足 PE4 条件的层保留原计算路径。
- 中间结果仍为 HWC，下游兼容的 1×1 卷积默认用 MATRIX 2 直读。`--force-trans` 也对兼容的中间结果执行 P5 重排，空间不足时回退原计划。
- 首个兼容任务执行 TRANS 后，用张量名、M、K 和布局标识完整的 L1M 副本。后续兼容任务直接引用同一地址，直到 `retain_until` 指定的最后一个读者完成。普通读者需要的 HWC 副本单独保留到 `retain_hwc_until`。分块窗口仅在当前块有效。
- 连续的兼容分支若有足够的 L1M 且常量区连续、独占，编译器会在程序镜像内将 W0、P0、W1、P1 改排为 W0、W1、P0、P1，并修正各层量化参数地址。DDR 源地址和 L1M 目的地址都相邻的普通 LOAD 可合成一次，保留末尾 WAIT。含计算依赖的 WAIT 9 不参与合并。合并减少发射次数，权重有效字节数不变。`merged_loads` 记录省去的 LOAD 数。

用 `python3 -m unittest discover -s compiler -p test_program.py` 检查双分支、混合读者及容量边界。小型双分支用例可按下列方式复现，`SC_EXE` 指向开启 PE4 的六端口 SystemC + LiteDRAM 仿真器。

```bash
PYTHONPATH=compiler python3 -c "from test_program import ProgramTests as T; from graph_compiler import write_package; write_package('build/fork', *T.branch_package())"
python3 sim/systemc/tests/pe4.py "$SC_EXE" --package build/fork --out build/fork-auto
python3 sim/systemc/tests/pe4.py "$SC_EXE" --package build/fork --out build/fork-force --force-trans
```

将 `branch_package()` 换为 `branch_package(stem=True)` 可测试上游卷积产生的动态输入。统计显式搬运时，LOAD 和 STORE 各计一次有效载荷，TRANS 分别计读和写。AXI 实际读写拍和 Crossbar 传输量独立统计。

六端口 SC 的[独立任务队列](../sim/systemc/README.md#独立任务队列)使用 `program.py compile PACKAGE --sc-pe4 --queued --out OUT`。ONNX 入口使用 `--program --program-sc-pe4 --program-queued`。软件检查可在 `check_program.py --package PACKAGE --sc-pe4` 后加 `--queued`。默认程序保持原时序。

编译器先完成原有布局、分块和 LOAD 合并，再移除自动生成的 WAIT，插入首条 `QUEUE`（操作码 0x05，其余字段为零）。`program.json` 标记 `target_isa=systemc-pe4-queued-v1` 和 `removed_waits`。指令或 DDR 预算超限会报错。手写的 WAIT 依然有效。队列程序仅供非锁步 SystemC 模型使用。

#### 编译器生成事件依赖

在独立队列基础上加入 `--events` 可生成六端口事件程序，仅适用于 `SC_EVENTS=1` 构建的 SystemC 模型。包含 MATRIX 循环计划的程序标为 `systemc-pe4-events-v2`，其余保留 v1。ONNX 入口在 `--program --program-sc-pe4 --program-queued` 后追加 `--program-events` 和可选的 `--program-event-tiles N`。用上面的双分支图包可生成程序并检查每层的输出与依赖。

```bash
python3 compiler/program.py compile build/fork --out build/fork-events --sc-pe4 --queued --events
python3 compiler/check_program.py --package build/fork --sc-pe4 --queued --events
python3 -m unittest discover -s compiler -p test_events.py
```

首条 `QUEUE mode=1` 选择事件模式。每条搬运或计算指令的最后一个 32 位字为 `deps`，置位的第 i 位要求本组第 i 个任务已完成。任务按程序顺序从 0 编号，控制指令不占编号。一组最多 32 个任务。跨组时 `WAIT 15` 排空所有引擎并清除完成位，END 排空最后一组。汇编器拒绝越界组、自依赖、前向依赖及局部 WAIT。给定完整 DDR 镜像时，`program.validate_events(code, image, target)` 还会检查是否漏掉直接依赖。

`program_events.py` 对每个任务比较同组所有更早任务的读写区间。DDR 与 L1M 地址分开处理，计算配置只读，量化参数也计入读取范围。只读共享不需要等待。只要重叠区域有一方写入，就记录 RAW、WAR 或 WAW 边。对带步长的矩阵，区间包含行间空隙，可能保守地多等待。引擎是否空闲以及共享端口的仲裁仍由运行时决定。

**MATRIX 循环计划**　编译器完成空间分块和残差切分后，为每条非融合 MATRIX 生成 `loop`。驻留方向沿用编译器原来的配置。A 驻留沿 N 连续计算，B 驻留沿 M 连续计算。单 K 遍历完整的内层，多 K 每组最多四个输出块，在组内完成所有 K 后换组。无驻留时每组只算一个输出块。组尾按实际块数截短。

| 编译选项 | 效果 |
|---|---|
| `--gemm-group 1..4` | 限制多 K 驻留组大小，默认 4 |
| `--gemm-prefetch auto` | 单 K 保持原时机，多 K 驻留 A 选 4、驻留 B 选 2，受组长限制 |
| `--gemm-prefetch 1..4` | 还剩多少次使用当前驻留块时请求下一块，含本次。1 为原时机。始终只提前一块 |
| `--gemm-prefetch legacy` | 整条程序关闭循环扩展，用于原版 SC 或周期对照。组大小须保持默认 |

这些选项供 `program.py compile` 和 `check_program.py --package` 使用。ONNX 对应 `--program-gemm-group` 和 `--program-gemm-prefetch`。自动距离根据局部测试选取，不保证所有层都最优。融合池化保留原调度。

#### 4×4 DOT4、256 位事件程序

`program.py compile` 和 `check_program.py --package` 均接受 `--sc-pe4 --queued --events --nd-moves --sc-pe-size 4 --sc-dot-lanes 4 --sc-bus-bits 256 --sc-l1m-kib 1024`。`--sc-dot-lanes` 默认为 1。DOT4 模式使用 `QUEUE mode=5` 和 1 MiB L1M，沿用模式 4 的多维搬运编码。需要独立的池化任务。

- 每个 PE 每步处理 K 维上连续的 4 个 INT8，阵列峰值为 64 MAC/周期。M、N 按 4 切块。K 分块上限为 256 个 INT8，`tail_k` 仍为元素数。K 为 261 时，两个 K 块各有 256 和 5 个元素，需要 64 和 2 步。最后一步只有一个乘积有效。
- 输入张量为 HWC，权重每个输出通道占一行，行跨度按 8 字节对齐。所有 MATRIX 使用模式 0。对齐的 1×1 直接用 GEMM，空间卷积保留窗口取数。此处 `--sc-pe4` 用于打开 SC 指令扩展，禁止强制 PE4 转置。独立 GEMV 仍默认选择 DOT16。
- `program.json` 的 `matrix_k_steps` 累计每个 MATRIX 的 `ceil(M/4) × ceil(N/4) × ceil(K/4)`，包括尾块，不含流水线首尾、等待和其他引擎周期。

#### QUEUE 5 的 FP16 DOT2

`fp16_matrix.py` 接受 NumPy 矩阵 A[M,K]、B[N,K] 和可选偏置 [N]，也可把单层 ONNX 全连接或无填充 1×1 卷积编译成一条 MATRIX。ONNX 输入为批量 1 的 NCHW，主机按卷积步长选取空间位置并排成 A。激活和权重都转为 FP16，直接从 DDR 读取。输出是 FP32 的 A × Bᵀ，未接整数后处理。该入口只验证单层数值和执行时序。

```sh
python compiler/fp16_matrix.py --input A.npy --weights B.npy --bias bias.npy --out build/cases/matrix
python compiler/fp16_matrix.py --input L70_GlobalAveragePool.npy --onnx fc71.onnx --out build/cases/fc71
python compiler/test_fp16_matrix.py --fixtures build/cases
python compiler/test_fp16_matrix.py --mixed build/cases
```

- GEMM 描述符的 `flags[8]` 选择 FP16。K、尾块和行距都按字节计。每拍每个 PE 接收两对 FP16，奇数 K 的最后一对补零。偏置以额外一项 `1 × bias` 参与同一规约。原 K=2048 时，共有 2049 项，分为 17 个 K 块。
- `reference_numpy.py` 用 Python 整数精确计算每块至多 128 个乘积的和，按最近偶数舍入到 FP32，再按 K 块顺序做 FP32 加法。NaN 统一为 `0x7fc00000`。每个样例输出逐层校验文件和完整的 `expected.ddr.bin`。
- `--mixed` 生成一组独立张量上的 INT8 → FP16 → INT8 指令，验证运行时切换。两种输入精度在单条指令中保持一致。`matrix_k_steps` 统计所有 MATRIX 步数，`fp16_k_steps` 单独统计 DOT2 步数。

#### 16×16、256 位事件程序

`--sc-pe4 --queued --events --sc-pe-size 16 --sc-bus-bits 256 --nd-moves` 默认使用 1 MiB L1M、每拍 32 字节的搬运通路和四个部分和槽。指定 `--sc-l1m-kib 64` 可以生成原 64 KiB 程序。64 位通路仍为 64 KiB。软件逐层校验 `check_program.py --package` 使用相同参数。

每条指令仍占 32 字节。按小端 32 位字从 0 编号，字 4 的低、高半字分别为 M、N 块数，字 5 为 K 块数和组长。字 6 的位 7..0 编码尾 K 长度减一，9..8 为驻留方向（0 无、1 A、2 B），12..10 为预取距离，31..13 固定为 1。三个字全零时无计划。配置指针和字 7 的事件依赖掩码保持原义。`validate_events` 会核对分块、尾 K 和驻留方向与计算配置一致。

**L1M 软件双缓冲**　事件模式下，编译器按层为分块 TRANS 的 PE4 结果分配地址。已有的 64 KiB L1M 和 GEMM 内部 A/B SRAM 保持不变。使用 `program.py compile` 或 `check_program.py` 时可在 `--sc-pe4 --queued --events` 后加 `--l1m-buffering auto|single|double`。ONNX 对应 `--program-l1m-buffering`。

| 选项 | 分配规则 |
|---|---|
| `auto`（默认） | 能整张驻留时保留一份供多任务复用。需要分块时，双缓冲能放下且不增加 MATRIX 条数才采用 |
| `single` | 使用原有单个重排窗口，便于对照 |
| `double` | 分块时允许为两个窗口多发计算任务。空间不足时保留单窗口 |

编译器先扣除仍在使用的张量、输出和权重，在剩余连续空间的两端放置 A0、A1，按完整 bank 分隔。DDR 输入的原始窗口可以在首块借用尚未写入的 A1 空间。已有 HWC 驻留张量按行偏移直接读。每次 TRANS 的源、目的都与上一块 MATRIX 正在读的区域分开。再次覆盖同一地址前，事件掩码要求相应读者完成，跨事件组由 WAIT 15 排空。

`program.json` 中 `layout_plan` 的 `a_slots` 列出实际使用的 PE4 窗口偏移。单缓冲按 `m_step` 分块，双缓冲按 `windows` 记录每块的起始行、行数、原始地址和重排地址。`buffer_fallback` 的 `extra_tiles` 表示需要更多计算块，`l1m_capacity` 表示完整 bank 不足。

例如 16×16×256 → 8 的 1×1 卷积，C 和 B 各占 2 KiB。下表地址为 L1M 内的 KiB 偏移，区间不含右端点。

| 块 | 像素数 | HWC 窗口 | PE4 窗口 |
|---|---:|---|---|
| 0 | 112 | [32, 60) | A0 [4, 32) |
| 1 | 64 | [32, 48) | A1 [48, 64) |
| 2 | 80 | [24, 44) | A0 [4, 24) |

第 1 块 TRANS 可以在数据依赖上独立于第 0 块 MATRIX。第 2 块 LOAD 和 TRANS 都涉及第 0 块的 A0，因此都保留对第 0 块 MATRIX 的等待。关闭 P4 并发时单缓冲 63,814 周期，自动双缓冲 63,854 周期。启用[共享 P4](../sim/systemc/README.md#trans-与-gemm-流水)后分别为 60,395 和 50,646 周期，两者均发出 3 条 MATRIX。

默认 `--event-tiles 2` 在图尾匹配完整的 PE4 MATRIX、残差 ADD 和 STORE，要求操作数与结果均在 L1M。编译器沿 M 维按四个像素对齐分块，依次发出右支块 0、ADD 块 0、右支块 1、ADD 块 1，最后统一 STORE。若提前写 ADD 会覆盖后续块的输入或权重，编译器尝试为结果另找连续空间。空间不足或形状不满足时保留原计算顺序。`program.json` 的 `event_tiles` 为实际分块数，`config_layers` 可以交错，例如 `[0,1,2,1,2]`。用 `--event-tiles 1` 可单独验证事件依赖，关闭末端分块。

两块时，设尾块有 t 个像素。按 ADD 两读一写、每拍 8 字节估计首块耗时为 `3*(M-t)*N/8`，按 4×4 阵列峰值估计尾块 GEMM 耗时为 `t*N*K/16`。令两者接近，取 `t ≈ 6*M/(K+6)`，向下对齐到 4，最少 4。这个估算用于缩短流水尾部，实际周期仍受读写仲裁、取指和启动开销影响。M=64、K=32 得到 56+8。显式指定三块及以上时按四行一组均分。

编译器按图的最后一次消费释放 L1M 空间。能够保留的中间结果直接交给下游。卷积占用剩余连续空间，分批加载输入行或权重，并保留已有的 GEMM A/B 驻留标志。空间或指令预算不足时可以继续从 DDR 取数。若上一条 MATRIX 或 POOL 从 L1M 读取并写到 DDR，下一层的权重 LOAD 可以在不覆盖活跃数据时提前发出，随后用 WAIT 同时等待两个任务完成。验证时请比较最终输出，保留在 L1M 的中间张量不会更新对应 DDR 地址。

同一层可以生成多条 MATRIX。`program.json` 的 `config_count` 是计算配置条数，`config_layers[i]` 是第 i 条配置对应的原始层序号，`layer_outputs` 是每层完整结果的带标记基址。使用 `python3 compiler/check_program.py --package build/residual` 按层核对数值和写回覆盖范围。若要对比原有整张量策略，在 `program.py compile` 后加 `--whole-tensors`。详见[编译器分块](../docs/flexcross_program.md#编译器分块)。

默认输入是紧凑 HWC。对于 `H` 为 4 的倍数、`W*C=8` 且输入不超过 32 KiB 的 INT8 张量，独立转换可加 `--input-layout tiles4x4`，ONNX 入口使用 `--program-input-layout tiles4x4`。编译器把程序镜像中的输入按每 4 行分成左右两个 4×4 块，生成 LOAD 和 TRANS 模式 2 恢复连续 4×8 行，再启动计算。外部更新程序镜像的输入时也要遵循该布局。

手写 JSON 指令列表使用 `op`、`src`、`dst`、`size`、`mode`，省略字段默认为 0。LOAD、STORE 和 TRANS 使用未加标记的字节地址和字节数，均按 8 字节对齐。TRANS 模式 1 转置各 8×8 块，模式 2 合并左右 4×4 块，模式 3 执行逆操作。WAIT 掩码按位组合 LOAD、STORE、TRANS、计算，对应 1、2、4、8。汇编器检查编码和地址范围，手写程序需自行安排依赖及代码和数据的隔离。

## ResNet-50 ONNX 入口

面向 64 位四端口路由器时，可在 `prepare` 和 `compile` 两个入口加 `--flexcross`。该选项开启卷积分块规划，并在输出目录写入 `flexcross_tasks.json`，记录路由、串行执行约束和输入生产者。任务表用于[核对 RTL 执行顺序](../docs/flexcross.md#全局任务接口)，不占用 DDR。默认编译流程与 64 字节指令格式保持原样。

只依赖标准库，支持 Python 2.7/3，当前环境无需安装 NumPy 或 ONNX 包即可准备图：

```bash
make resnet50-prepare
# 或指定模型和输出目录：
python compiler/compile_onnx.py prepare \
  --model build/nvidia_reference_models/resnet50/resnet50_v1.onnx \
  --out build/resnet50-compiler
make compiler-check
```

`prepare` 输出 `manifest.json` 和 `quantization.template.json`，完成图转换、逻辑形状检查、全部描述符校验和残差分支内存规划，不产生可执行的假量化权重。当前真实模型融合49个ReLU、折入FC偏置、消除Squeeze别名后为72条命令：53个Conv、16个ADD、1个MaxPool、1个GAP、1个FC。保留1001类输出；卷积保持紧凑HWC，GEMM使用原生 `M=1,N=1001,K=2048`，输出行占1004字节，只有前1001项为分类分数。默认规划需要29,404,672字节DDR，其中激活区域按最后使用位置复用；每条命令先分配输出，完成后才回收输入，残差数据保留到ADD完成。

模板中的激活 `scale` 必须用实际校准值补齐，同时记录模型SHA256、校准方法、样本来源/数量和预处理。MaxPool/GAP的 `shared_with` 表示其输入输出必须使用相同尺度和零点。模板的 `input_layout=HWC` 和 `input_shape` 描述部署输入字节布局；校准框架内部仍可用NCHW。编译会拒绝空尺度、错误模型哈希、量化域不一致、输入布局不符以及数值/地址溢出。

```bash
python compiler/compile_onnx.py compile \
  --model build/nvidia_reference_models/resnet50/resnet50_v1.onnx \
  --quantization /path/to/calibrated-profile.json \
  --input-bin /path/to/signed-int8-hwc.bin \
  --out build/resnet50-int8
```

生成 `ddr.bin`、32位小端字格式的 `ddr.hex`、`descriptors.bin` 和manifest。部署控制端从manifest取 `descriptor_base`、`descriptor_count`；此入口使用与原ResNet8相同的DDR/命令装载方式，原SmallCNN的 `NPUMV0` 封装不变。未指定输入文件时输入区按量化零点初始化，manifest明确记录 `input_provided=false`。

Conv权重从ONNX的OIHW转为 `[N,KH,KW,C]`，FC权重转为 `[N,K]`，每行K按8字节对齐。权重使用逐输出通道对称INT8；偏置折入输入零点补偿，输出采用独立逐通道定点倍率。ADD允许两路尺度和零点不同，以公共shift重定标；舍入遵循RTL的半值远离零。GAP直接对原始INT8编码求平均，保持硬件舍入语义；非零零点下不保证与其他量化框架逐位相同，须测模型精度。

原 `npu_config.json` 的32KiB容量继续用于小模型。ONNX入口默认64MiB，可以用 `--ddr-capacity` 或 `--config` 指定；这是外存规划，不增加片上SRAM。新入口接受已折叠BN的Conv、可融合ReLU、无广播ADD、MaxPool、空间GAP、单样本FC及合法别名，明确拒绝其他算子。带补边MaxPool保持独立命令；此版ONNX入口不启用Conv/Pool融合。

`compiler-check` 包含原四张SmallCNN的20份逐层golden对照、旧TFLite生产代码的尾块兼容检查、真实ONNX图准备及一个8命令小残差图的RTL逐字节对照。小图使用明确标注的确定性测试尺度。真实ResNet-50另有下面的整数性能入口，匹配模型的ImageNet校准和分类精度仍需后续验证。所有新manifest的 `deployment_ready` 均保持false，编译成功本身不构成精度验证。官方资料见[量化来源核查](../docs/resnet50_quantization_sources.md)。

### 显式整数性能模式

当前选择保持每层独立、DDR交接，先验证真实网络的整数执行和性能，分类精度后续处理。`--benchmark-only` 使用原ONNX的全部真实权重和原始形状，按既有逐输出通道规则量化权重；激活使用明确的固定尺度和确定性合成INT8输入。它不使用随机权重，不缩小网络，也不填造校准记录。

```bash
make resnet50-model
make resnet50-onnx-benchmark
# 与指定旧版本比较，两个版本复用同一部署包、golden和DDR时序：
make resnet50-compare BENCH_BASELINE_REF=9d3ccce BENCH_CANDIDATE_REF=HEAD
```

等价的包生成命令：

```bash
python compiler/compile_onnx.py compile \
  --model build/nvidia_reference_models/resnet50/resnet50_v1.onnx \
  --out build/resnet50-benchmark/model \
  --benchmark-only --benchmark-scale 0.0625 --input-seed 8
```

生成的 `quantization.benchmark.json` 和manifest保留 `purpose=integer_performance`、`calibrated=false`、`accuracy_not_measured=true`，不包含校准数据集/样本数。普通 `compile` 仍拒绝这类profile，必须显式指定性能模式；真实校准profile也不能误用为性能profile。另保存 `input.bin` 和输入生成方式。更改种子、尺度或输入文件会改变整数工作负载，版本对照必须使用同一部署包。

完整模型验证使用Python3和NumPy。`reference_numpy.py` 独立解释序列化DDR和描述符，以INT64整数矩阵乘法加速计算，按照硬件规则处理INT32回绕、33位Bias加法、重定量、补边、残差和GAP；已与标准库 `reference_int8.py` 对照。`scripts/model/run_graph_model.py prepare` 逐层生成golden，`run` 在VCS中逐层核对，再由 `check` 对比最终完整DDR。残差激活区域复用前就检查该层，避免只核对最后分类输出漏掉中间错误。

`graph_model_npu_tb` 的外存和golden缓存容量由包尺寸推导，使用64位超时计数，检查所有1001个输出。`DDR_RD_LATENCY` 表示每个读burst首拍等待，`DDR_WR_LATENCY` 表示WLAST之后的B响应延迟，默认20/0。实际写入字节按WSTRB计数，末尾1001类输出不按1004个有效字节误报。模型可能需要较长RTL仿真时间，逐层结果会及时写入日志。

默认产物在 `build/resnet50-benchmark/`：模型包在 `model/`，golden和报告在 `check/`，其中 `current-report.json`、`current-per_layer.csv` 保存整网/逐层周期和外部读写字节，版本对照另生成 `comparison.json`。比较工具会拒绝模型、输入、参考结果、testbench或DDR时序不同的报告。测量结果见[ResNet性能记录](../docs/resnet_performance.md)。

报告分别记录完整卷积窗口的 `nominal_macs` 和排除边界补零的 `useful_macs`；FC按逻辑M/N/K计数，均不按权重或输入是否为零裁减。`effective_useful_mac_utilization` 使用后者除以默认16个PE与整网周期，和ResNet8的有效MAC口径一致。

## 命令

```bash
python3 compiler/compile_model.py --help
python3 compiler/compile_model.py --model-dir /path/to/mnist_npu --out artifacts/npu
python3 compiler/compile_model.py --model-dir /path/to/mnist_npu --out build/mnist_fused --fuse-conv-pool
python3 compiler/verify_model.py --help
make compiler-test
make fc-alignment-check
make mnist-all
```

编译需要 Python3、NumPy 和原 SmallCNN 模型目录中的训练/PTQ工具、checkpoint、权重、参数和数据集；不会重新训练。参数以 `--help` 显示的实际接口为准。`make mnist-all` 直接使用仓库已提供的四张部署镜像，不需要重新编译模型。

## 文件含义

| 文件 | 内容 |
|---|---|
| `compile_model.py` | 权重布局转换、地址分配、descriptor生成、部署导出及原模型对照 |
| `target.py` | 顶层硬件默认值、描述符编码/解码、内存规划与访问检查 |
| `verify_model.py` | manifest校验、序列化DDR软件执行、逐层golden及RTL dump比较 |
| `test_pool_channel_tiling.py` | 描述符字节布局、尾块、池化融合与容量边界，可独立运行，无需 NumPy |
| `test_compiler.py` | SmallCNN 数值、内存布局、部署文件完整性和错误检测回归 |
| `npu_config.json` | 模型内存与布局配置 |
| `fc_layout.py` | 标准库FC物理布局、输入/权重/参数打包、描述符生成与逻辑输出提取，兼容Python2.7/3 |
| `test_fc_layout.py` | 无NumPy依赖的FC对齐与裁剪检查 |
| `compile_onnx.py` / `onnx_frontend.py` | ONNX准备与编译入口、标准库图解析和按需权重读取 |
| `graph_compiler.py` | 通用HWC图的命令生成、量化检查、残差内存复用与DDR导出 |
| `reference_int8.py` | 从真实DDR和描述符执行的独立整数参考 |
| `reference_numpy.py` | 全网络整数参考，分块矩阵乘法并可流式输出逐层golden；不预测周期 |

`artifacts/npu/commands.bin` 是连续的描述符；`weights.bin`、`params.bin` 是聚合数据；`model.bin` 是48字节 `NPUMV0` 头加零输入DDR模板。`ddr/image_XXXX.bin` 已包含各图输入，仿真时从地址0装入。`memory_map.json` 给出每个区域的地址、shape、大小和布局，`manifest.json` 给出每个文件的长度和SHA256，`golden/` 保存逐层输出及中间累加值。

## 描述符格式

每条64字节，16个小端32位字。地址字段固定为64位。

| 字索引 | 内容 |
|---|---|
| 0 | 低8位opcode，高24位flags |
| 1 / 2 / 3 | M / N / K；Pool为H / W / channels；ADD以M表示元素数 |
| 4～5 / 6～7 / 8～9 | A / B / C基址，低字在前 |
| 10～12 | GEMM的A/B/C物理stride；Conv的输入几何、kernel和空间参数 |
| 13～14 | 量化参数基址，低字在前 |
| 15 | `pool_config`：MaxPool 或融合 Conv/MaxPool 的池化窗口与步长；0兼容原2×2、步长2 |

opcode 1/2/3/4/5 分别为 GEMM/Conv/MaxPool/GAP/ADD。GEMM/Conv的flags位0～6依次为Bias、Requant、ReLU、逐通道参数、SAME、跨K的A复用、B驻留；GEMM/Conv 的 flags 位7为 `FUSE_MAXPOOL`，FC融合另需扩展参数头。SAME仅用于Conv。不同opcode的flags语义由对应引擎定义。

V21 沿用 bit 5 和 bit 6，二者互斥。K 超过一个块时，bit 5 按 N 分组复用 A，bit 6 按 M 分组复用 B。两位都为 0 时在 PE 中完成同一个输出块的跨 K 累加。多 K 的 B 驻留支持非融合 GEMM 和 Conv。详见[编译器的驻留选择规则](../docs/conv_schedule.md#v21-多-k-块的驻留选择)。

非零 `pool_config` 的位7:0、15:8、23:16、31:24依次为窗口高度、窗口宽度、纵向步长、横向步长，每个字段均为1～255。步长可为1、3、5等任意正整数，也可大于窗口，并允许纵横不同。其他运算的字15必须为0。

独立 MaxPool 的字10新增四侧补边，最低到最高字节为上、左、下、右，字11/12仍须为0。`pack_pool_padding(top=0, left=0, bottom=0, right=0)` 生成该字，各字段为0～255且必须小于对应窗口尺寸。输出高度为 `(输入高度+上补边+下补边−窗口高度)//纵向步长+1`，宽度同理。越界位置不读取、不参加最大值比较；有效数据全负时仍保留真实负数最大值。全零补边兼容旧任务。全局平均池化要求字10为0。完整状态机说明见 [最大池化补边](../docs/maxpool_padding.md)。

外部模型转换工具可调用公开配置接口，再把结果写入池化描述符；融合过程直接继承该层配置：

```python
from target import pack_pool_config, unpack_pool_config, pack_pool_padding, pool_output_shape, pool_line_words

pool_descriptor['pool_config'] = pack_pool_config(3, 2, 1, 5)
assert unpack_pool_config(pool_descriptor['pool_config']) == (3, 2, 1, 5)
height, width = pool_output_shape(28, 28, pool_descriptor['pool_config'])
words = pool_line_words(28, 28, 8, pool_descriptor['pool_config'])

# 独立池化：ResNet-50首个池化右/下各补1。
pool_descriptor['pool_config'] = pack_pool_config(3, 3, 2, 2)
pool_descriptor['words10_12'] = [pack_pool_padding(bottom=1, right=1), 0, 0]
assert pool_output_shape(112, 112, pool_descriptor['pool_config'],
                         pool_descriptor['words10_12'][0]) == (56, 56)
```

`encode()` 缺省把字15写成0；`decode()` 仅在该字非零时返回 `pool_config`，因此原部署报告和原描述符可继续逐字段比对。这里的 SmallCNN 导出入口仍按原模型的2×2、步长2生成池化，后续全连接层形状与原黄金数据保持一致；通用配置用于具有相应层参数和内存布局的模型描述符，不通过全局开关改变已有模型语义。

## 可选的卷积—池化融合

`--fuse-conv-pool` 将符合条件的相邻 Conv 与 MaxPool 合为一条描述符，默认仍导出原来的五条命令。融合描述符保留未池化卷积的 M/N/K 与输入几何，C 基址改为原池化输出地址，flags 位7置1，并继承池化描述符的字15。例如原本 flags=7 的卷积，其描述符字0由 `0x00000702` 变为 `0x00008702`。

融合需要卷积输出为重定量后的 INT8，N满足完整COLS通道组约束，M允许尾块，阵列列数不小于4且为4的倍数，通道为四通道组。卷积输出高宽可为奇数，只要容得下配置的池化窗口。

融合池化仍只支持不补边的 VALID 规则。独立池化字10非零时，融合 pass 明确保留原 Conv 与 Pool 任务和补边字段，并记录回退原因；`pool_line_words(..., pool_padding=...)` 也拒绝非零补边，不能用融合缓存公式表示已支持补边融合。

池化入口保存后处理后的原始 INT8 输入，缓冲和窗口读取不提前计算最大值。令窗口高度为 KH、输入宽度为 W、通道数为 C，全部通道的 KH 行原始数据需要 `KH × W × (C/4)` 个32位字，容量与池化步长无关。全量不超过顶层 `POOL_LINE_WORDS` 时沿用原调度；全量超限但 `KH × W × (pe_cols/4)` 可容纳时，每次完成一组 `pe_cols` 通道的全部空间位置，复用缓冲处理下一组，仍只发一条融合命令。只有最小通道块也放不下才保留原 Conv 与独立 MaxPool 两条命令及原池化配置。FC 按 HWC 输出，仍要求全通道原始行缓冲能够容纳。

`pool_line_words` 继续返回全通道需求；`pool_fusion_buffer_plan` 返回 `full_words`、`minimum_words`、`active_words`、`channel_tiled` 和 `fits`。融合报告增加 `channel_tiled`、`pool_full_line_words`、`pool_active_line_words`、`pool_channel_block_channels`，最终完整输出张量的地址和布局不变。分块模式可能增加卷积输入读取，并关闭跨N块的多K输入复用；容量可容纳不代表总流量或周期一定下降，见[实测取舍](../docs/conv_pool_fusion.md)。

编译器还检查池化输入形状、地址及卷积中间结果是否存在其他消费者或重叠读取，读取范围包括完整池化输入、量化参数头与Bias；池化目的区域按实际池化输出高宽计算，也不得与尚在使用的卷积输入、权重或参数区域重叠，以避免流式提前写回引入读写竞争。不满足的候选保持原两条命令，并在 `compilation_report.json` 的 `fusion.skipped_pairs` 中记录原因。

运行期间，下游写回暂时不能接收数据时，通过 ready/valid 握手暂停池化和上游卷积，已占用缓存不被覆盖；下游恢复后继续。最小通道块仍超限的配置在执行前回退，不依赖执行到一半向DDR溢写，也不修改软件指定的步长。

默认4×4配置下，SmallCNN的两组 Conv/Pool 可将五条命令缩为三条。`memory_map.json`、模型头和 `commands.bin` 使用实际描述符数量；逻辑层到硬件命令的映射存放于 `descriptor_layers`。报告区分 `fused_pair_count`、`original_descriptor_count` 与 `descriptor_count`。

每个融合对分别报告省去的卷积中间写出 `avoided_intermediate_write_bytes = 输入池化的H×W×C`，以及独立池化逐窗口逻辑读取 `avoided_pool_input_read_bytes = 池化输出H×W×KH×KW×C`；`avoided_intermediate_bytes` 为两者之和。重叠窗口会重复读取同一元素，间隔窗口则跳过部分输入，因此通用配置不能简单按两倍完整特征图计算。原 SmallCNN 的偶数高宽、2×2、步长2仍对应两倍完整中间特征图。以上是逻辑字节统计，不表示实测周期、能耗或实际 AXI 读拍数。

原中间特征图的DDR分配暂时保留，以稳定其余地址；融合时不会写入该区域。软件解释器仍生成卷积及池化的逐层 golden，但被省去的卷积中间结果没有硬件 `load_address`，RTL DDR dump 比较只检查实际写回的输出。该路径不改变原量化参数、执行顺序或池化的有符号比较语义。

权重保存为 `BT[N][aligned_K]`，矩阵A为行优先，激活为HWC。64位操作数DMA要求物理行以8字节对齐；例如逻辑K=9的权重行占16字节。逻辑K决定参与计算的元素数，padding不参与乘加。普通量化参数头为16字节，包含multiplier、shift、输入零点和输出零点；Bias从+16开始，逐通道模式按Bias/multiplier/shift记录保存。

当前SmallCNN编译器面向正方形阵列、相同A/B bank数量；硬件和通用描述符准入已支持逻辑M/N尾块、矩形阵列和独立bank数量。每条真实A/B的K行仍按8字节对齐，通用GEMM的C stride按4字节对齐；卷积输出维持紧凑HWC。无效源lane本地补零，写回按有效行列屏蔽。融合池化允许M尾块，但N仍要求完整COLS通道组。细节见[通用计算尾块](../docs/tail_tiles.md)。完整模型ABI固定INT8/INT32，改变阵列形状或K分块后要重新生成布局。当前环境的Python3编译器回归状态见[验证记录](../docs/validation.md)。

共享FC工具以逻辑尺寸规划完整物理空间，独立保存逻辑行列和物理跨度。`make_fc_descriptor()` 对8位输出生成逐通道量化模式，参数校验允许对应flag并要求启用重定量。TFLite入口已复用权重和参数打包、完整输出分配；动态batch-1输入用行步长0重复读取真实向量，避免在编译时复制尚未产生的上一层输出。分类只取真实行列。逐段代码与真实1×1001×2048验证见 [分类层软件对齐](../docs/fc_alignment.md)。

### 多维搬运和窗口复用（六端口 SystemC）

编译已有图包可用 `python3 compiler/program.py compile "$PACKAGE" --out build/nd --sc-pe4 --queued --events --nd-moves`。ONNX 编译对应 `--program --program-sc-pe4 --program-queued --program-events --program-nd-moves`。默认关闭多维扩展。下面两种选择都沿用图包中已有的 `target.conv_buf_policy`，不需要切换硬件。

- **cycles**。步长 2×2、2×1 或 1×2 的无补边 1×1 INT8 投影按可用连续 L1M 空间分行。窗口只保留采样点。源在 DDR 时发 LOAD，在 L1M 时发 TRANS。中间窗口的输出位置数为 4 的倍数，尾块按实际尺寸计算。纵向单独下采样时按整行取数。对单 K 且 A 驻留、需要额外切窗的层，保留原路径。之前的一次采样就能装下的层仍可直接使用整个采样窗口。
- **traffic**。在图包生成阶段通过 `--conv-buf --conv-buf-policy traffic` 选择。对超出窗口的投影，A 已在片上时优先驻留 DDR 权重 B，符合对齐要求的单 K 块可按普通 GEMM 读取。卷积行分块发生重叠时，在覆盖旧窗口前，使用 P5 把仍有用的行复制到新窗口开头。只加载新行，边界延用输入零点常量。若源、目标区间重叠或指令字段放不下，保留普通加载。额外片上操作有时会增加周期。

`program.json` 中的 `layout_plan` 记录分块的 `windows`，`sampled_bytes` 为采样后的总字节数，`halo_bytes` 为通过片上复制替代的 DDR 输入字节数。事件依赖保护每次覆盖。没有新增引擎、指令字段或 SRAM。执行模型参见 [SystemC 说明](../sim/systemc/README.md)。

在之前的 ResNet-50 描述符上仅切换程序规划策略时，cycles 生成 1,486 条指令、715 个计算任务，traffic 生成 1,533 条指令、718 个计算任务。两者都已用整数参考逐层比对。按第 0 层起算，traffic 在 0、3、8、12、16、21、25、29 层复用 268,128 字节重叠行，并在 18、35、60 层执行采样。实际指令数与输入图包的调度提示有关。
