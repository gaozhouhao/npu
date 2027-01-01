# NPU · INT8 和 FP16

先读[一页项目摘要](docs/CONTEXT.md)了解当前版本、验证口径和后续设计。

| 目标 | 入口 | 说明 |
|---|---|---|
| Queue 5，256 bit，INT8 DOT4 / FP16 DOT2 | `make queue5-recovery-check` | [当前架构和工具链](docs/queue5-recovery.md) · [手写数字示例](examples/digits/README.md) |
| ResNet-50 连续仿真 | `make queue5-resnet50-sc` 或 `make queue5-resnet50-softmax-sc` | [合成 INT8 主干、可选 FP16 Softmax 和预训练模型逐层结果](docs/queue5-vae-reduction.md) |
| V22 直连，64 bit | `make perf` | [原始整网基准](docs/axi64_litedram.md) |

## V22 与 AXI64 FlexCross

**快速探索设计空间可用 `make sc-dse`**。用 SystemC 对同一组 ResNet-50 描述符形状比较阵列、K 分块、片上缓冲、驻留策略和带宽。`make sc-perf` 估算单个配置，`make sc-check` 对照 V22 归档。模型跳过整数运算，入选方案再用 RTL 验证。[运行示例、逐层误差和适用范围](docs/systemc_perf.md)

**逐周期联仿使用 `make sc-cycle`**。NPU 使用 SystemC 性能模型，运行时只保留 PULP iDMA 与 LiteDRAM 的 RTL。`make sc-diff` 用独立的完整 RTL 程序生成对照轨迹，报告首个不一致周期和信号。[运行方式和已验证范围](docs/systemc_cycle.md)

**指令模式实验**　`PROGRAM=1` 启用 [64 位六端口 FlexCross](docs/flexcross_program.md)。编译器生成搬运、重排、计算和等待指令，P5 接入独立 TRANS。编译器默认[按行和通道分块复用 L1M](docs/flexcross_program.md#编译器分块)。用 `make program-check` 跑指令回归，`make perf PROGRAM=1` 测整网。ResNet-50 [分块整网实测](docs/flexcross_program.md#resnet-50-六端口分块整网实测)为 **322,481,209 周期，整网等效 PE 利用率 76.5210%**。原整张量策略的 ResNet-50 基线为 **364,720,016 周期，整网等效 PE 利用率 67.6590%**。[六端口基线与五端口对照](docs/flexcross_program.md#resnet-50-六端口指令基线)

[SystemC 逐拍模型](sim/systemc/README.md)可用 `make systemc-check` 快速检查。整网运行用 `make perf PROGRAM=1 SC_MODEL=1`，在 GCC 主机上默认开启反馈优化，设 `SC_PGO=0` 可关闭。加 `SC_LOCKSTEP=1` 可同步对照四个模块的 RTL。

**六端口 SC 事件版**　双 1 KiB TRANS、编译器事件依赖和多维搬运的 ResNet-50 周期优先程序实测 **312,424,672 周期，整网等效 PE 利用率 78.9841%**。该结果来自 SC 事件模型，包含末层 DOT4。见 [SC 验证记录](sim/systemc/README.md#双-1-kib-bank-的-resnet-50-整网对照)和[逐层统计](docs/reference/resnet50_sc_layer_profile.csv)。

**整机性能仿真使用 `make perf`**。默认回放完整 ResNet-50 的 72 条命令，使用 Verilator、[PULP iDMA](docs/idma.md)、AXI64 和原生 64 位 LiteDRAM（DDR3 x8）。输入和 INT8 权重由种子 8 生成，沿用 64 KiB 卷积缓冲与 `cycles` 调度。此基准用于测量周期和访存，未测分类精度。[运行方法和基准结果](docs/axi64_litedram.md)

[V22 将 C SRAM 分为四个 bank，部分和优先使用共享加法器](docs/validation.md#v22-c-sram-分-bank-与-psum-优先仲裁)。ResNet-50 实测 **311,942,546 周期，整网有效 PE 利用率 79.11%**。相对 V21，整网少用 4,693,859 周期（1.48%），有效 PE 利用率提高 1.17 个百分点。72 层输出和完整 DDR 回读均通过校验。[逐版本对照](docs/validation.md#resnet-50-整网复测) · [逐层周期、B 装载和计算与写回重叠数据](docs/reference/resnet50_versions_layers.csv)

[64 位五端口 FlexCross](docs/flexcross.md) 通过 `FLEXCROSS=1` 启用，默认仍为 V22 直连。P0–P3 保留 iDMA、矩阵、池化和 ADD，P4 将原有 64 KiB 卷积缓冲接入交换矩阵。卷积和符合条件的独立 MaxPool 共用这块 [L1M](docs/flexcross.md#共享-l1m)。计算按描述符顺序启动，硬件可在当前计算期间[预取下一条描述符和首组卷积权重](docs/flexcross.md#跨层预取与硬件等待)。

**四端口历史数据**　加入向量引擎前，专用编译器和 GEMM 调度器的 ResNet-50 实测为 **307,615,853 周期，整网有效 PE 利用率 80.2188%**。随后在矩阵端口加入 [8 路 INT8 GEMV](docs/flexcross.md#单行全连接的向量引擎)，单独回放末层时 GEMM 和 GEMV 分别耗时 606,215 和 313,618 周期。[四组实测对照](docs/flexcross.md#resnet-50-整网实测) · [逐层数据](docs/reference/resnet50_flexcross_p4_layers.csv)

**五端口整网实测**　卷积读响应统一通过 P4 → P1，ResNet-50 用时 **310,262,657 周期**，历史口径的整网等效 PE 利用率为 **79.5345%**。同样启用 GEMV 的改前五端口版本为 307,323,304 周期、80.2952%。两版 AXI 读写拍数相同，均通过 72 层校验和完整 DDR 回读。[五端口测量口径与差异](docs/flexcross.md#五端口卷积返回路径对照) · [逐层数据](docs/reference/resnet50_flexcross_p5_layers.csv)

运行 `make flexcross-check` 做回归，用 `make perf FLEXCROSS=1` 测整网。`GEMV=0` 仅关闭向量引擎，仍保留五个物理端口。

这是一个由 DDR 描述符驱动的 SystemVerilog NPU。卷积默认直接读取 DDR，也可由编译器逐层启用 [conv_buf 共享缓冲](docs/conv_buf.md)。默认 4×4 脉动阵列，执行 GEMM、Conv2D、MaxPool、全局平均池化和残差 ADD。全连接层沿用 GEMM 描述符。矩阵运算支持 Bias、逐通道重定量和 ReLU。

[![INT8 NPU 整机架构。默认性能仿真的共享读写 iDMA、片上卷积缓存、AXI32 控制读支路和外部 LiteDRAM。](docs/figures/npu-architecture.svg)](docs/architecture.md#数据怎样经过整机)

[整机架构原图](docs/figures/npu-architecture.svg) · [矩阵引擎详图](docs/figures/npu-matrix-engine.svg) · [两页可编辑的 draw.io 源文件](docs/figures/npu-architecture.drawio)

启用卷积缓冲后，编译器默认[按预估周期选择卷积分块和驻留策略](docs/conv_schedule.md)。通过 `CONV_BUF=1 CONV_BUF_POLICY=balanced` 可优先控制外部读取量，`traffic` 可复现旧规划。

先看[层级与修改入口](docs/architecture.md#层级与修改入口)，再按需查[实际实例树](docs/architecture.md#实际实例关系)、[模块接口](docs/module_interfaces.md)和[验证记录](docs/validation.md)。

主机在 `start && !busy` 时提交程序，允许在 `done` 同拍重新启动。取指、译码或执行失败会终止本段程序，主机在 `done` 时检查 `error`。运行期的总线错误可能留下部分写回，失败结果应丢弃。

不同命令之间保持独立执行、通过 DDR 交接，保留已有局部融合，不增加跨层特征驻留或片上/DDR混合溢出控制。[层间流式结构路线图](docs/streaming_roadmap.md) 保留此前的技术讨论；真实 ResNet 网络的整数执行与性能结果见下文。

融合池化计算结果先进入默认 16 项的输出 FIFO，每项保存目标地址和 32 位数据。默认性能配置下，FIFO 通过共享写 iDMA 把结果送往 DDR。源 tile 全部有效行交接后即可释放，整层完成仍等待池化、FIFO 和全部写响应排空。顶层通过 `POOL_OUTPUT_FIFO_DEPTH` 配置容量，支持深度 1 和非二次幂；运行 `make pool-fifo-check` 验证满队列反压和写回解耦。

卷积—池化融合通过描述符 flags bit7 选择，word15 定义窗口高宽和纵横步长，零配置兼容原 `2×2 / stride 2`。后处理结果经结果双缓冲送入池化原始输入行缓冲，窗口回放后再求最大值，只写回池化结果；全部通道状态放不下时按通道块复用缓冲，只有最小通道块仍放不下才回退到独立 Conv/Pool。通道分块可能增加卷积输入读取，需同时比较总流量与周期。融合目前只支持不补边，独立池化支持软件配置四侧补边，越界位置不读取、不参与最大值比较。描述符与状态机见 [最大池化补边](docs/maxpool_padding.md)，融合约束和对照记录见 [卷积—池化融合](docs/conv_pool_fusion.md)。

全连接也可按软件显式指定的高、宽、通道重排后流入同一池化模块。坐标转换只接收真实样本的输出，过滤为4行阵列补齐的其他行。该模式使用扩展参数头，支持单样本、INT8、不补边且完整池化状态可放入缓冲的配置；普通全连接和卷积描述符不变。运行 `make fc-pool-check`，接口和软件生成方式见 [全连接池化融合](docs/fc_pool_fusion.md)。

[NVIDIA 参考模型适配记录](docs/nvidia_reference_model.md)给出已下载 ResNet-50 的实际算子与逐层形状。ONNX入口支持真实权重的72条独立层命令，新增显式 `--benchmark-only` 整数性能模式；该模式使用固定尺度和合成输入，保持 `calibrated=false`，不声称分类精度。运行 `make resnet50-onnx-benchmark` 或 `make resnet50-compare`；原SmallCNN/ResNet8入口保留。ResNet-8可用 `make resnet8-benchmark` 做同输入、同DDR时序的版本对照。具体数据和复现方式见[ResNet性能测量](docs/resnet_performance.md)、[编译器说明](compiler/README.md)；ImageNet校准资料边界见[来源核查](docs/resnet50_quantization_sources.md)。

历史 FIFO 对照中，ResNet50 的72层与完整29,404,672字节DDR已通过整数RTL检查，503,021,224周期；原ResNet8的14层及完整1MiB DDR也通过，1,735,928周期。FIFO改动前后两网的周期和流量均相同，实测加速0%，因为均未使用融合池化输出路径。两网均未测数据集分类精度。

`make resnet50-readpath-benchmark` 固定读取旧版 `f7419986`，用真实ResNet50测量卷积缓存、片段前瞻与tile调度快路径的受控消融，保留相同native64、尾块和补边池化能力，复用相同部署包和黄金结果。实测四项开启后读字节减少9.36%，整网周期增加2.79%，两组均通过72层及完整DDR检查。对照边界与结果见[ResNet50读取优化消融](docs/resnet50_readpath_ablation.md)。

[分类层软件对齐](docs/fc_alignment.md)说明原TFLite入口的1×1001到物理4×1004布局，已通过真实分类层尺寸的整数硬件用例。新增ONNX入口使用尾块支持直接提交逻辑1×1001，保留同一硬件ABI。

此前的控制精简版本删除了旧卷积读缓存、片段前瞻和计算bank提前获取分支，功能RTL净少335行。相同条件下，ResNet50周期减少2.72%，ResNet8增加14.31%，MNIST普通/融合增加5.09%/6.79%；这些是按网络分别测得的取舍。完整功能、正确性和复现见[控制逻辑精简](docs/npu_control_cleanup.md)。

历史 ResNet-50 测量采用[Burst三组对照](docs/resnet50_burst_matrix.md)：相同Burst的无A/B双缓冲、有A/B双缓冲，以及当前精简优化版。三组均通过72层及完整DDR校验，周期为1,212,904,532→948,269,129→489,351,345；双缓冲减少21.82%，后续优化组合再减少48.40%，相对统一Burst串行基线总减少59.65%。

用户于2026-10-27取消旧卷积无Burst基线的未完成整网运行，状态为`CANCELLED_BY_USER`；旧源码与已通过的小图证据保留。[历史回退测量](docs/resnet50_rollback_benchmark.md)中legacy46→current的621,469,835→489,351,345周期、降低21.26%仍是有效的中间阶段结果；legacy46已含其他优化，不作为新三组的有双缓冲组。

## 从哪里开始

[GEMM 引擎](rtl/engine/npu_gemm_engine.sv)统一校验命令、调度 tile 和判断整层完成。沿着[三条数据通路](docs/architecture.md#gemm-引擎的三条数据通路)阅读时，依次看[输入搬运](rtl/engine/gemm_input_path.sv)、[矩阵计算](rtl/compute/gemm_tile_compute.sv)和[结果处理](rtl/engine/gemm_result_path.sv)。三个部分可以重叠工作。

```text
rtl/npu_top.sv                   整机接口、硬件默认参数、层分发与总线路由
rtl/control/npu_command_pkg.sv   64 字节指令的字段、标志位与译码
rtl/control/npu_command_reader.sv 取指、顺序执行与异常终止
rtl/engine/                      GEMM（含 Conv、FC）及原 DMA 的 Pool、ADD 引擎
rtl/control/gemm_tile_*.sv       tile 顺序与加载、计算调度
rtl/compute/                     本地计算、阵列、后处理、流式池化和 iDMA 的 Pool、ADD 引擎
rtl/dma/                         AXI 传输、矩阵与卷积读取、参数读取、结果写回
rtl/memory/                      操作数 bank、SRAM、参数与结果缓存
```

`sim/tb/` 分为 unit、integration、system 和 support。仿真与综合共用基础清单 `sim/filelists/rtl.f`。iDMA 仿真还会编译 `third_party/idma/rtl.f` 和 `sim/filelists/idma.f`。`compiler/` 包含共享描述符后端、ONNX与MNIST部署入口，`scripts/model/` 包含TFLite及模型检查工具，`scripts/analysis/` 处理性能日志。综合、DFT、ATPG、MBIST 的工具配置采用 Tcl；常用操作统一由根 Makefile 调用。生成文件都放在 `build/`。

学习 UVM 可以从 [单个 PE 的 UVM 入门实验](docs/uvm_pe_tutorial.md) 开始。`sim/uvm/pe/` 提供一个固定 8 位输入、32 位累加器的最小完整框架，先用定向输入理解 sequence、driver、monitor 和 scoreboard 的连接，再逐步扩展。

## 运行

`make` 显示帮助。`make perf`、`make memory-benchmark`、`make resnet50-benchmark` 和 `make conv-buf-benchmark` 共用上述性能入口，每次在 `build/memory-perf/` 下创建新目录。可用 `make perf-prepare` 单独核验输入和控制器，用 `make memory-smoke` 做五层功能检查。

默认性能配置由矩阵引擎、独立池化和残差 ADD 共用一对读写 iDMA。融合池化从片上接收矩阵结果，输出也使用共享写 iDMA。描述符和矩阵参数继续使用内部 AXI32 读通路。矩阵写回默认最多 4 行在途。用 `make idma-check` 检查流接口和错误恢复，用 `make idma-system-check` 检查整机算子及融合路径，用 `make perf DMA=legacy` 回放原 DMA。普通功能测试仍默认使用 VCS 和原 DMA。

```bash
make lint-rtl
make python-check
make test TEST=npu_fault_recovery_tb
make unit-check
make integration-check
make system-check
make regression
make unified-c-check
make parameter-check
make stress
make mnist-all
make mnist-fused
make fusion-check
make pool-fifo-check
make wave
make uvm-pe
make list-tests
make test TEST=gemm_tile_compute_tb
make test TEST=npu_top_tb CONFIG=small PARAMS="K_TILE_SIZE=16 PSUM_SLOT_COUNT=2 A_REUSE_BLOCK_SIZE=2 CONV_MAX_REQUEST_BEATS=8"
```

`make regression` 依次运行 `unit-check`、`integration-check` 和 `system-check`。单独调试时可按层运行，也可用 `make test TEST=...` 选一个测试台。iDMA 专项仍使用 `make idma-check idma-system-check`。

| 原测试台 | 当前入口 | 合并后仍检查的场景 |
|---|---|---|
| `gemm_tile_scheduler_early_done_tb` | `gemm_tile_scheduler_tb` | A 提前完成、B 延迟接收和尾块长度 |
| `mn_tiling_tb` | `gemm_tile_compute_tb` | 默认配置下检查 4 个 C 槽中全部 64 个结果 |
| `cnn_pool_npu_tb`、`cnn_pool_per_channel_npu_tb`、`cnn_pool_global_avg_npu_tb` | `conv2d_npu_tb` | 卷积后最大池化、逐通道量化和全局平均池化 |

软件侧可用 `make compiler-test` 快速检查编译器与数据流，或运行 `make python-check` 一并检查模型工具、历史版本适配和图性能比较。两者均使用 Python 3 和 NumPy。历史突发传输实验的 [原始报告与日志核验](scripts/analysis/test_compare_resnet50_burst_matrix.py) 单独运行，需要 `build/` 中的五层实验和整网回退对照产物。

使用 `SIM=verilator` 切换仿真器。部分老用例在 Verilator 5 下会触发警告，可用 `make regression SIM=verilator COMPILE_ARGS="-Wno-fatal --trace-depth 1"` 保留警告并继续仿真。`PARAMS` 覆盖所选 testbench 暴露的参数，`RUN_ARGS` 传递 plusargs，`DEFINES` 增加宏，`CONFIG` 区分输出目录。日志位于 `build/<SIM>/<TEST>/<CONFIG>/`。

## 配置与部署

可变硬件参数集中在 `rtl/npu_top.sv`，下层容量与索引位宽自动推导。模型工具通过 `compiler/target.py` 读取顶层默认值。模型的描述符、地址、padding 和物理 stride 必须与目标配置匹配，修改阵列形状后应重新生成部署数据。

完整模型使用 INT8 输入和 INT32 累加及参数，默认对外提供 64 位 AXI 读写接口。共享 iDMA 接收 64 位写流，原 DMA 由适配器将 32 位字打包。两者都通过 `WSTRB` 保护未写入的字节。局部计算模块支持其他位宽，测试覆盖 INT4/ACC24 和 INT16/ACC48。工艺 SRAM 宏为固定 32×64 规格，选用不同存储容量时需要匹配的工艺宏。

仓库提供四张 MNIST 的完整部署镜像与逐层黄金张量，预测分别为 7、2、1、0。部署格式和编译命令见 [compiler/README.md](compiler/README.md)。ResNet-8 需要本地 TFLite 模型和 Python3 依赖：

```bash
make resnet8 MODEL=models/resnet8/pretrainedResnet_quant.tflite
make resnet8-perf MODEL=models/resnet8/pretrainedResnet_quant.tflite
make resnet8-benchmark
```

EDA 入口包括 `make synth`、`make synth DESIGN=gemm_pe`、`make dft-precheck`、`make dft`、`make atpg` 和 `make mbist`，依赖本机工具与工艺库。`scripts/technology.tcl` 集中管理工艺路径；Makefile 可通过 `PDK_ROOT` 和 `BUILD_DIR` 指定位置。

历史审计、迁移和旧实验测量存放在 `docs/history/`。EDA 学习笔记保存实验背景，实际命令与目录以本说明和 Makefile 为准。
