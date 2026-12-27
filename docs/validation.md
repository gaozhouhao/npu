# 当前验证记录

## 版本核对

版本号沿用 [V1–V19 设计记录](NPU-V1-V19.pptx)。下文的 A 跨组预取位于 V19 之后，独立于早期的 V1 计算核心。历史实验的测试环境和基准有变化，周期降幅不能直接相加。

| 阶段 | 对应提交或记录 | 当前实现 |
|---|---|---|
| V1–V3 | `04e62ce`、`5d053cc`、`785d353`、`1dc5b2d`、`7d1c161` | 4×4 INT8 阵列、INT32 累加、矩阵分块和 A/B 双缓冲 |
| V4–V6 | `2af3b2c`、`58fc92f`、`5ab663a`、`46f756e` | 描述符串联算子、[驻留和部分和](architecture.md#四类缓存的生命周期)、64 位读取和结果写回重叠 |
| V7–V8 | `e6293a5`、`34358ce` | [撤回卷积读缓存等四项实验](npu_control_cleanup.md)，保留双缓冲和 64 位读取 |
| V9 | `5eee25d` | C 和跨 K 部分和共用结果 SRAM |
| V10–V12 | `0c144b4` | [64 KiB CBUF](conv_buf.md)、[残差突发](add_burst.md)、[周期感知调度](conv_schedule.md) |
| V13 | [历史回放记录](https://github.com/gaozhouhao/my-website/blob/687059b4047d7ba9b80d924e29e3fe4fb4267d75/app/projects/int8-systolic-npu/performance.json#L10-L11) | 未找到独立的历史 RTL 提交。按功能在 [conv_patch_reader](module_interfaces.md#conv_patch_reader) 恢复每次最多补 8 字节，覆盖两种 DMA |
| V14–V16 | `d94d02b`、`3d1aad0` | [AXI64 读写与 LiteDRAM](axi64_litedram.md)，默认 DDR3 x8，保留 [x16 对照配置](../sim/litedram/ddr3_x16.yml) |
| V17–V19 | `e9db5f7`、`39121a9`、`029c926` | [PULP iDMA](idma.md) 拆分连续请求，矩阵、独立池化和 ADD 共享读写通路 |
| V20 | `f76a650`、`ac90c46`、`8ec9301` | [GEMM 分层](architecture.md#gemm-引擎的三条数据通路)、异常恢复、A 跨组预取和并行补零 |
| V21 | `808d6e2` [多 K 块 B 驻留修复](#v21-多-k-块-b-驻留修复) | 补齐早期遗漏的 B 分组复用、部分和寻址和双 bank 预取 |
| V22 | `d9b082d` [C SRAM 分 bank 与 PSUM 优先仲裁](#v22-c-sram-分-bank-与-psum-优先仲裁) | 四个 C bank 独立访问，允许多 K 分组计算与最终结果写回重叠 |

并行补零可用 `make test SIM=verilator TEST=conv_patch_reader_tb` 验证，追加 `DMA=idma CONFIG=idma` 检查 iDMA 配置。测试覆盖非零量化零点、卷积窗口四角、非对齐 K 分块、尾部无效 M lane 和纯补零时的周期上限。

## ResNet-50 整网复测

周五最后的 `617319f` 与 V19 代码提交 `029c926` 只差一份架构幻灯片。[仅增加 A 跨组预取的对照分支](https://github.com/gaozhouhao/npu/compare/617319f...098387a)直接从 `617319f` 派生，只修改 `gemm_tile_scheduler.sv` 和原路径下的 `npu_gemm_engine.sv`。这两版的卷积读取器均逐字节补零。

| 源码 | 相对 V19 的变化 | 整网周期 | 整网有效 PE | 矩阵层有效 PE |
|---|---|---:|---:|---:|
| `617319f` | V19 基线 | 345,180,896 | 71.49% | 72.56% |
| `098387a` | 只加 A 预取 | 335,235,493 | 73.61% | 74.74% |
| `f76a650` | GEMM 分层与异常恢复 | 345,180,896 | 71.49% | 72.56% |
| `ac90c46` | 分层与异常恢复、A 预取 | 335,235,493 | 73.61% | 74.74% |
| `8ec9301` | V20 分层与异常恢复、A 预取、并行补零 | 317,899,335 | 77.62% | 78.88% |
| `808d6e2` | V21 补齐多 K 块 B 驻留 | 316,636,405 | 77.93% | 79.20% |
| `d9b082d` | V22 C SRAM 分 bank、PSUM 优先仲裁 | 311,942,546 | 79.11% | 80.41% |

前五次均在对应源码下执行 `make perf`。逐份校对 `runs.json` 中的构建文件与对应 Git 提交。两份 V19 对照分别包含 78 个文件，重构后的三版各含 82 个文件。`ac90c46` 到 `8ec9301` 的构建清单只变更了卷积读取器。部署包、种子 8 的合成 INT8 输入与权重、描述符、参考输出、LiteDRAM 配置和生成的控制器核均相同。共享 iDMA 最多 4 行写在途，AXI64 和 DDR3 x8，使用 64 KiB CBUF 与 `cycles` 调度。

- V19 上只加预取节省 9,945,403 拍（2.88%）。两组重构前后的逐层周期分别完全一致。主线再加并行补零节省 17,336,158 拍（5.17%）。最终比 V19 少 7.90%，同频吞吐提高 8.58%。
- 这五版的 AXI 读写量均为 29,471,728 和 3,494,011 拍。每版都通过 72 层整数校验、性能计数器检查和 29,404,672 字节的完整 DDR 回读。主线通过原 DMA 42 项和 iDMA 18 项回归。
- 两种利用率均以 3,948,253,952 次有效乘加除以 16 和对应周期数。整网使用 `PERF_TOTAL.cycles`，包括残差、池化和层间开销。矩阵层只累计 53 个卷积和 1 个全连接的层周期。该测试不衡量分类准确率。
- [汇总表](reference/resnet50_versions_summary.csv)包含输出镜像摘要。[逐层数据](reference/resnet50_versions_layers.csv)中的 `prefetch_saved` 和 `parallel_padding_saved` 分别用 `617319f` 减 `098387a` 和 `ac90c46` 减 `8ec9301`。原 `main_cycles` 列现标为 `v20_cycles`。`v21_saved` 和 `v22_saved` 各为上一版周期减本版周期。逐层合计不含层间开销。

**单独核对历史补零实验**　使用 `0c144b4` 的原 DMA、64 位读口、32 位写口和固定读写延迟 20/0。按该提交的 [cycles 回放流程](https://github.com/gaozhouhao/npu/blob/0c144b4/docs/conv_schedule.md#复现整网比较)先跑原版，再仅将 `rtl/dma/conv_patch_reader.sv` 换成 `8ec9301` 中的同名文件。实测 360,964,211 → 341,978,625 周期，均通过完整校验。重建版比 V13 历史记录少 4,228 拍，两者利用率均为 72.16%。没有找到历史 V13 的原始提交，不能据此认定两者逐拍相同。

## V22 C SRAM 分 bank 与 PSUM 优先仲裁

V22（`d9b082d`）把 256 字节 C SRAM 分为四个独立 bank。多 K 分组路径在最后一个 K 块完成一个 tile 后即可从对应 bank 写回，其他 bank 继续更新部分和。PSUM 和 Bias 争用四路加法器时，PSUM 优先。普通路径仍使用结果快照，PE、A/B 双缓冲和编译器调度选择保持不变。详见[结果槽和参数的生命周期](architecture.md#四类缓存的生命周期)。

**整网复测**　执行 `make perf MEMORY_MODES=litedram64 MEMORY_WORKLOAD=resnet50 DMA=idma IDMA_OUTSTANDING=4`。相对 V21（`808d6e2`），整网从 316,636,405 降至 **311,942,546 周期**，节省 **4,693,859 拍（1.4824%）**。整网有效 PE 利用率从 77.9335% 升至 **79.1062%**，提高 1.1727 个百分点。矩阵层合计用时 306,865,827 拍，利用率从 79.2034% 升至 **80.4149%**。

| 分组方式 | 层数 | V21 周期 | V22 周期 | 节省周期 |
|---|---:|---:|---:|---:|
| 多 K，A 驻留，按 N 分组 | 17 | 115,159,713 | 111,080,961 | 4,078,752 |
| 多 K，B 驻留，按 M 分组 | 3 | 25,143,033 | 24,528,387 | 614,646 |
| 多 K，子命令仅一个 N 块，PE 内累加 | 14 | 83,409,097 | 83,409,028 | 69 |
| 单 K 矩阵层 | 20 | 87,847,989 | 87,847,451 | 538 |
| 残差加法和池化 | 18 | 5,052,877 | 5,052,935 | −58 |
| 层间开销 | — | 23,696 | 23,784 | −88 |

[逐层表](reference/resnet50_versions_layers.csv)中 `v22_path` 按 CBUF 切分后的实际计算路径分类。14 层虽指定 A 驻留，每条子命令却只有 4 个输出通道，正好一个 N 块，直接在 PE 内跨 K 累加。进入分组部分和通路的 20 层中，A 驻留层合计少用 3.54%，B 驻留层合计少用 2.44%。这些层的 `compute_dma_overlap` 从 0 增至 4,658,804 拍，统计的是计算核和写回端同时忙的周期，包含写回等待。整网收益还包括部分和行更新时序的缩短。

**版本和结果核验**　V22 的 82 个构建输入均与 `d9b082d` 一致，其中 7 个 RTL 文件与 V21 不同。两次回放的调度清单仅有周期估算字段变化，实际描述符、DDR 输入镜像、逐层参考和 LiteDRAM 控制器核逐字节相同。A 和 B 装载次数分别保持在 893,940 和 803,128 次，AXI 读写保持在 29,471,728 和 3,494,011 拍。72 层整数输出、性能计数器和完整 DDR 回读全部通过。两版的 29,404,672 字节最终镜像完全一致。

**定向验证**　运行 `make unified-c-check SIM=verilator COMPILE_ARGS=-Wno-fatal`。11 个用例通过。K=257 时，A 驻留用 M=8、N=20、写等待 10 拍，B 驻留用 M=20、N=8、写等待 12 拍。两个用例各出现 6 次不同 bank 并发访问和 6 次加法器竞争。每次 PSUM 均优先完成，40 个后处理行均成功交付，160 个 INT8 输出逐个匹配。写等待 256 拍的用例还覆盖了下一组回到正在排空的 bank，确认计算结果能等待并续写。

**存储结构**　使用 sv2v 和 Yosys 0.52 对 `gemm_tile_compute` 执行 `flatten; proc; opt; memory -nomap; check -assert`。四个 `gen_result_bank[i].mem` 分别保留为 4×128 位存储阵列，地址和写使能独立，每个 bank 内部共用读写地址。该检查只验证通用综合结构，尚未做 TSMC28 宏映射或时序签核。

**ResNet-50 单层对照**　只运行从 0 计数的描述符 21，3×3 卷积，M=784、N=128、K=1152，B 驻留。两次使用 V21 的合成 INT8 镜像（种子 8）和相同的 64 位 LiteDRAM、共享 iDMA 配置。把第 20 号描述符的参考输出写入本层输入地址，保持权重、参数和描述符原址，设置 `DESC_BASE=640`（十六进制）、`DESC_COUNT=1`。按 `PERF_LAYER` 比较层周期，按 64 条子命令合计 `compute_dma_overlap`。

| 单层指标 | V21 | V22 |
|---|---:|---:|
| 层周期 | 8,381,114 | 8,176,256 |
| 计算与写回同时忙的周期 | 0 | 170,219 |
| 读拍 / 写拍 | 87,168 / 25,088 | 87,168 / 25,088 |
| 逐字节校验通过的输出 | 100,352 | 100,352 |

独立启动该层节省 204,858 周期（2.44%）。整网连续运行时控制器初始状态不同，描述符 21 实测从 8,381,063 降至 8,176,079 周期（−2.45%）。整网统计采用连续运行的数据。

## V21 多 K 块 B 驻留修复

**问题**　引入运行时 A/B 选择的 `0c4fc4d` 只支持单 K 块 B 驻留。多 K 下指定 B 会被编译器改回 A 或普通累加，直接提交 bit 6 的命令又会被硬件拒绝。V21 将这项遗漏记为调度功能缺失的 bug，原有 A 路径的数值结果未受影响。

**修复**　从 V20 的 `105a0df` 开始，沿用 64 字节描述符、4×4 PE 和 4 个部分和槽。非融合 GEMM 和 Conv 可用 bit 6 指定 B，bit 5 和 bit 6 仍互斥。B 用 (K,N) 识别操作数，每组沿 M 遍历，按 M 选择部分和槽。组长和 A 共用同一参数，尾组只写有效输出。见[遍历顺序和释放条件](architecture.md#四类缓存的生命周期)及[编译器选择规则](conv_schedule.md#v21-多-k-块的驻留选择)。

**整网复测**　实测 `make perf` 从 317,899,335 降到 **316,636,405 周期**，节省 1,262,930 拍（0.3973%）。整网有效 PE 利用率从 77.6239% 升至 77.9335%，提高 0.3096 个百分点。矩阵层口径从 78.88% 升至 79.20%。V21 运行使用的 82 份构建输入均与 `808d6e2` 一致。和 V20 相比仅 4 个 RTL 文件不同，LiteDRAM 控制器核完全一致。

| 描述符序号（从 0 开始） | V20 周期 | V21 周期 | 节省周期 | B 装载次数变化 |
|---|---:|---:|---:|---:|
| 21 | 8,801,964 | 8,381,063 | 420,901 | 31,360 → 8,000 |
| 25 | 8,802,108 | 8,380,989 | 421,119 | 31,360 → 8,000 |
| 29 | 8,801,955 | 8,380,981 | 420,974 | 31,360 → 8,000 |

这三层均为 3×3 卷积，M=784、N=128、K=1152。各层沿高度拆两次，沿输出通道拆成 32 组，每条子命令有 98 个 M 块、1 个 N 块、5 个 K 块。V20 在 PE 内完成单个输出块的 K 累加，每条子命令加载 B 共 98×5=490 次。V21 让 B 在 4 个 M 块内复用，最后一组有两个 M 块，加载次数降至 25×5=125。三层合计少用 4.78% 的周期。其余 69 层合计多 1 拍，层间开销从 23,633 拍变为 23,696 拍，故三层节省量与整网净节省量相差 64 拍。

`NPU_OPERAND_EVENTS` 统计的全网 B 装载从 873,208 降到 803,128 次（−8.03%），A 装载仍为 893,940 次。三层权重均由 CBUF 供给，外部 AXI 读写仍为 29,471,728 和 3,494,011 拍。性能计数器检查、72 层整数输出和 29,404,672 字节 DDR 回读均通过。V20 与 V21 的输入镜像和最终回读镜像各自仅相差三个描述符的标志字节（`0x2F → 0x4F`），所有输出逐字节一致。单测 `scripts/model/test_prepare_resnet50_replay.py` 验证还原这三个字节即可重现 V20 的描述符与输入镜像摘要。

**定向验证**　`gemm_tile_scheduler_tb` 在单、双 bank 下覆盖早到和迟到响应。M、N、K 块数为 5、2、3 时，M 分为 4+1 两组，30 次局部计算共加载 B 12 次。`tail_tiles_npu_tb` 在两种 DMA 下分别校验 54 例、5,177 个结果字节，包括 INT32、逐通道 INT8、卷积以及 M/N/K 尾块。测试同时核对实际加载握手和权重读拍。`gemm_output_tb` 的 `+CHECK_B_PREFETCH` 要求计算期间向另一个 B bank 写入，并核对各部分和槽的读写次数。

**异常恢复**　`npu_fault_recovery_tb` 在 8×8、K=264 的 GEMM 上向 B 的第二个 K 切片注入读错误。检查首个 K 块的部分和没有提前写出、`done` 时报告 `error` 且未发出下条描述符，再换一组权重立即重启，逐项检查 64 个 INT32 输出。读错后当前命令仍会排空，软件应丢弃失败命令的输出。

**回归**　运行 `make regression` 的 42 项原 DMA 测试、`make idma-check idma-system-check` 的 18 项 iDMA 测试及 `make parameter-check stress` 的 17 项参数与压力测试，均通过。异常恢复覆盖 AXI32、AXI64 和 iDMA AXI64，各自使用 `WRITE_GAP=0/3/19`，9 轮每轮 112 项通过。编译器 164 项和模型脚本 53 项通过，另有 1 项因本地缺少可选 NVIDIA ONNX 文件跳过。

## A 跨组预取

对照基线为 `f76a650`。保持阵列、存储容量、指令和编译器选项一致，仅调整双 bank 下调度器允许下一组 A 装载的时机。单 bank 仍等待物理释放。

| 工作负载 | 基线周期 | 预取后周期 | 周期降幅 |
|---|---:|---:|---:|
| `make perf` 完整 ResNet-50 | 345,180,896 | 335,235,493 | 2.88% |
| `make memory-smoke` 五层小图 | 90,003 | 86,595 | 3.79% |
| MNIST 普通模型，每图 | 72,029 | 67,997 | 5.60% |
| MNIST 融合模型，每图 | 54,805 | 50,773 | 7.36% |
| 3×3 卷积，K=576，外部直读 | 97,115 | 91,141 | 6.15% |
| 同一卷积，CBUF 全驻留 | 84,974 | 77,091 | 9.28% |

小图和卷积使用共享 iDMA、原生 64 位 LiteDRAM，MNIST 使用普通 AXI 仿真模型。两条卷积记录取 `PERF_LAYER`，输入 6×8×64，输出通道 32，步长 1，四边补 1，多 K 复用 A。全驻留时仍装载 A 72 次、B 288 次，读取 3,266 个外部数据拍。相邻计算之间的间隙从 22,670 拍降到 14,787 拍。

两版整网都使用种子 8、`cycles` 调度、共享 iDMA、AXI64 与原生 64 位 LiteDRAM。72 条命令、性能计数器和 29,404,672 字节 DDR 回读全部通过。矩阵任务间隙总计从 58,601,880 降到 48,657,508 拍，AXI 读写拍数不变，整网有效 PE 利用率从 71.49% 提高到 73.61%。

本轮 Verilator 回归通过原 DMA 42 项、iDMA 18 项、参数组合 13 组。原生 AXI32、原生 AXI64 和 iDMA AXI64 各跑 `WRITE_GAP=0/3/19`，9 轮异常恢复每轮 110 项通过。

调度器测试覆盖下一组 A 在当前计算结束之前和之后完成装载的两种情况。`gemm_output_tb` 统计实际 SRAM 写入，检查计算期间不会覆盖在用的 bank。`+CHECK_A_PREFETCH` 要求至少一次向另一块 A bank 写入。异常测试在第二个 M 块的 A 首拍注入读错误，紧接着换数据免复位重启并核对输出。

```sh
make regression SIM=verilator COMPILE_ARGS=-Wno-fatal
make parameter-check SIM=verilator COMPILE_ARGS=-Wno-fatal
make unified-c-check stress SIM=verilator COMPILE_ARGS=-Wno-fatal
make idma-check idma-system-check
make memory-smoke
```

## 共享 iDMA 与 GEMM 分层合并（预取前）

本轮以 `617319f` 为基础，迁入异常恢复与 GEMM 三条通路，保留共享 iDMA、AXI64 写回、卷积缓冲和 LiteDRAM。下文的 72 条命令基准来自 `029c926`，本次未重测整网周期。

| 合并验证 | 结果 |
|---|---|
| 原 DMA 和 iDMA | `make regression` 的 42 个测试通过。iDMA 的 12 个定向测试和 6 个整机测试通过 |
| `make parameter-check` | 12 组配置通过，覆盖 1×1 和 3×5 GEMM、不同 bank 数、INT4/INT16 计算及 2 至 5 列写回 |
| MNIST | 普通模型和融合模型各 4 张图逐层通过，预测均为 7、2、1、0。每图分别为 72,029 和 54,805 周期 |
| 卷积缓冲 | 分块和下一组权重预取覆盖末字节恰好在 64 位上限及越界两种情况，检查拒绝后的恢复 |
| `make memory-smoke` | 共享 iDMA、AXI64、原生 64 位 LiteDRAM。5 层输出和 59,072 字节 DDR 回读通过，共 90,003 周期，最多 4 笔写在途 |
| [异常恢复](../sim/tb/system/npu_fault_recovery_tb.sv) | 原 DMA 的 AXI32、AXI64 写，以及共享 iDMA 的 AXI64 写。各自覆盖 `WRITE_GAP=0/3/19`，每轮 108 项检查 |
| 编译器和模型工具 | 编译器 158 项通过，缺少可选 NVIDIA ONNX 模型的 1 项跳过。数据流优化 2 项和访存基准脚本 8 项通过 |

缓冲 Conv 在首次预取前拒绝零通道、非法复用模式和整层参数越界。运行时出现读写错误后，当前程序终止，可以免复位重启。已完成的写回不会回滚。测试要求从设备按协议结束突发并返回响应，不覆盖从设备永久停顿。

使用 Verilator 5.38 分别检查默认、`NPU_PERF_ENABLE`、`SYNTHESIS` 和两者同时启用的配置。原 DMA 运行 `make lint-rtl`。iDMA 使用 `make lint-rtl DMA=idma COMPILE_ARGS=-Wno-fatal`，保留第三方源码和封装未连接端口等告警。相同设置下，未定义额外宏时，iDMA 告警从 `617319f` 的 188 条降至 161 条，其中 116 条来自第三方 RTL，45 条是封装留空的端口。功能回归使用 `make regression SIM=verilator COMPILE_ARGS=-Wno-fatal`。

## 共享后端与整网基准

整机性能基准使用 [ResNet-50 与原生 64 位 LiteDRAM](axi64_litedram.md)，执行 `make perf`。Verilator 回放使用合成 INT8 权重，逐层比对 72 条命令，并通过 AXI 回读整个 29,404,672 字节镜像。

使用 `make idma-check` 运行 [iDMA 定向自检](idma.md)。`make idma-system-check` 用 Verilator 检查独立池化、ADD、融合池化、尾块和异常恢复的整机读写。整网的 `make perf` 默认共享读写 iDMA，矩阵结果最多 4 行在途，`make perf DMA=legacy` 选择原 DMA。

共享后端的测试覆盖以下路径。

- `idma_read_align_tb` 每轮检查 80 个逻辑请求，覆盖首地址偏移 0/4 字节、跨页、尾拍停顿与注错。独立 Pool 测试含完整 112×112×64 MaxPool 及 7×7×2048 全局平均池化。iDMA ADD 单测每轮 49 条命令，原 DMA ADD 每轮 43 条命令，检查量化、原位写回、读写重叠和错误恢复。
- `idma_aux_npu_tb` 以描述符启动 ADD 和全局平均池化，核对每次客户端请求与真实 iDMA 握手、外部写掩码及内存。补边测试包括 12 和 68 通道、4 字节偏移和跨页。尾块测试共 49 例，检查 4,482 个字节。
- Conv 和 FC 融合测试将单条融合命令与拆开的两条命令逐字节对照，检查中间结果没有访问 DDR。融合写回 FIFO 测试还覆盖独立 AW/W 反压、B 响应延迟、错误与复位。

iDMA 读通路的定向测试覆盖 76 组请求，最大请求 64 KiB。卷积缓冲测试检查 5 条连续请求对应的 14 个 AXI 突发和 2,049 拍数据，其中包括预取与 SRAM 回读重叠。直读测试核对了超过 256 拍的矩阵和卷积请求、卷积补边、停顿期间的仲裁及读错误恢复。读事务划分方式见 [iDMA 读操作](idma.md#读操作)。

## 迁移前的验证（基于 `5eee25d`）

### GEMM 三条数据通路

本轮以完成异常恢复后的工作区为基线，使用 Verilator 5.38。保留 `npu_gemm_engine` 的全部外部参数和端口，增加 [输入搬运](../rtl/engine/gemm_input_path.sv) 和 [结果处理](../rtl/engine/gemm_result_path.sv) 两个模块，直接复用 [矩阵计算](../rtl/compute/gemm_tile_compute.sv)。详见[通路交接与实例树](architecture.md#gemm-引擎的三条数据通路)。

| 验证 | 结果 |
|---|---|
| 功能回归 | 按 Makefile 的 `REGRESSION_TESTS` 清单分批运行 `make regression`，37/37 通过。去除仿真器统计行后，37 份自检输出与基线一致 |
| 逐周期对照 | 临时测试台将同一组输入同时送给新旧引擎。检查 124,284 个非复位时钟、173 条命令（含 63 条预期报错），命令握手、状态、两路读口、写口和全部 PE 累加值均一致。覆盖多 K 复用、B 驻留、快照、尾块和故障恢复 |
| 存储和反压 | `make unified-c-check` 7 组、`make stress` 3 组通过。额外覆盖 2,000 周期写响应延迟、卷积通道分块、FC 融合反压、3×4 和 4×8 尾块。异常恢复在 `WRITE_GAP=0、3、19` 下各 80 项通过 |
| 参数化 | `make parameter-check` 12 组通过。新增的 1×1 与 3×5 整引擎用例均检查 64 个输出，分别观察到 256/64/64 和 80/16/64 次 AR/AW/W 握手 |
| 严格 RTL lint | 9 组通过，含默认、性能监视、综合宏、两种宏同时启用，以及非默认行列数和 PSUM 槽数 |
| MNIST | 普通与融合分别跑 4 张图，预测为 7、2、1、0，每张分别为 72,029 与 54,805 周期，逐层结果和性能计数保持一致 |
| ResNet-8 | 两组输入均通过 14 层整数检查，每组 1,984,411 周期。两份 1 MiB DDR 转储和逐层性能计数均与基线一致 |

本轮验证属于 RTL 仿真与静态检查，未运行形式等价、VCS、工艺综合或时序签核。验证摘要与日志保存在本地 `build/gemm-path-check/`。常用复测命令如下。

```bash
make lint-rtl
make lint-rtl DEFINES="SYNTHESIS NPU_PERF_ENABLE"
make regression SIM=verilator COMPILE_ARGS="-Wno-fatal"
make parameter-check SIM=verilator COMPILE_ARGS="-Wno-fatal"
make unified-c-check stress SIM=verilator COMPILE_ARGS="-Wno-fatal"
```

### 指令、引擎层级与异常恢复

本轮在 `5eee25d` 基础上调整，使用 Verilator 5.38、Python 3.11。旧版 VCS 和工艺结果保留在后面的历史记录中。整机启动端口与 64 字节指令布局保持兼容。单独例化 `npu_command_reader` 的测试需要改用 `npu_command_pkg::descriptor_t` 和错误握手，源文件顺序见 [rtl.f](../sim/filelists/rtl.f)。

| 检查 | 实测结果 |
|---|---|
| 功能回归 | 该阶段验证 37 个测试台，包含 36 项回归及随后单独通过的宽度适配测试 |
| 顶层 lint | 默认、`NPU_PERF_ENABLE`、`SYNTHESIS` 三种配置均通过 `-Wall -Wno-TIMESCALEMOD` |
| [异常恢复](../sim/tb/system/npu_fault_recovery_tb.sv) | `WRITE_GAP=0、3、19` 各 80 项通过。覆盖完成同拍重启、忙时启动、首末字取指错误、非法命令与地址、DMA 失败、ADD 参数跨页和 AW/W 各种先后顺序 |
| [读仲裁](../sim/tb/unit/dma/axi_read_mux_tb.sv)与[读宽度适配](../sim/tb/unit/dma/axi_read_width_adapter_tb.sv) | AR 受阻后新的高优先级请求不能抢占，最后一个返回握手后才释放。非法请求本地拒绝、RLAST 提前或迟到、反压与恢复均通过 |
| 三层残差图 | 两层 1×1 Conv 加 ADD，24 字节参数从 `0xff8` 开始。正常与读地址节流两次均无 DDR 差异、跨页突发或阻塞期地址变化 |
| 计算与存储 | 顶层小配置通过。默认尾块 49 例，共 4,482 次字节比较。共用 C/PSUM SRAM 检查 7 组通过，参数槽压力测试在开启和关闭 A 复用时均通过 |
| MNIST | 普通、融合各 4 张逐层通过。预测均为 7、2、1、0，每张分别为 72,029、54,805 周期，与改动前相同 |
| ResNet-8 | 读首拍等待 20 周期，零点和非零输入均为 1,984,411 周期。每组 14 层及部署镜像 266,880 字节与整数参考一致。两份完整 1 MiB DDR 转储与改动前分别逐字节相同 |
| Python | 编译器 146 项通过，缺少可选 NVIDIA 模型跳过 1 项。模型工具 38 项通过 |

可从仓库根目录运行下列命令。使用系统 Verilator 时命令名默认为 `verilator`，本次环境通过 `VERILATOR=verilator-cli` 选择安装的可执行文件。完整回归中的部分历史测试台带有告警，功能仿真使用 `-Wno-fatal` 并保留断言，独立 RTL lint 保持严格。

```bash
make lint-rtl
make lint-rtl DEFINES=SYNTHESIS
make lint-rtl DEFINES=NPU_PERF_ENABLE
make test SIM=verilator TEST=npu_fault_recovery_tb RUN_ARGS="+WRITE_GAP=19"
make regression SIM=verilator COMPILE_ARGS="-Wno-fatal"
make compiler-test
python3 -m unittest discover -s scripts/model
```

错误恢复依赖从设备最终返回响应。运行期 DMA 故障可能留下部分写回，下一条独立程序可以直接启动。没有实现内存回滚或总线超时。整网检查用于确认整数结果与周期，本轮未跑 ResNet-50、数据集精度、VCS/UVM 或工艺综合与时序签核。

## 历史记录

下方保留截至 2026-10-26 的历史验证记录。命令从项目根目录运行，仿真器为 VCS O-2018.09-SP2。

## 2026-10-26：删除卷积缓存与简化调度控制

已实际删除卷积读缓存及其参数、失效和中间接口，Conv请求直接进入共享读仲裁器；删除片段前瞻与CP_IDLE快速获取bank分支，B驻留等待当前N释放。保留双Bank、原生64位读取、输入/权重复用、PSUM、量化、尾块、残差及池化/FIFO。功能RTL净删除335行，活动模块39→38；当前不再支持 `CONV_CACHE_LINES`、`CONV_CACHE_ENABLE` 参数，下文相关命令保留为旧版历史记录。

冻结源码前后两组完整ResNet50均通过72层和29,404,672字节DDR，503,021,224→489,351,345周期，减少2.72%；读取增加10.32%。ResNet8零输入及seed8输入前后四次均通过14层/完整1MiB DDR，1,735,928→1,984,411周期，增加14.31%。MNIST普通和融合前后四图都通过，预测7、2、1、0；周期分别68,542→72,029（+5.09%）、51,318→54,805（+6.79%）。这是简化后的不同网络取舍，不是普遍加速。

统一功能回归34/34、融合专项19组、FIFO专项7组、顶层小参数配置均通过；Python编译器145项、模型38项、分析7项，共190项通过。Design Compiler分析、展开、连接通过，仍有check_design lint提示，未进行映射后面积/时序/功耗或新DFT。详细边界和复现见[精简报告](npu_control_cleanup.md)，全部哈希与分层结果见[机器摘要](reference/npu_control_cleanup_summary.json)，完整日志在 `build/npu-control-cleanup/`。

## 2026-10-26：ResNet50读取与调度受控消融

共同RTL固定为 `f7419986f24fb7a2ba9902eb5e451e147d6b7abc`，基线只在隔离源码副本中关闭卷积读缓存、片段前瞻、B驻留下一N块预取及计算bank快速获取，原配置不改功能RTL。两组均保留native64读取、逻辑尾块和带补边MaxPool，复用同一真实ResNet50部署包及独立整数黄金结果，DDR读首拍等待20周期、额外写响应等待0。

两次实际VCS整网运行均通过全部72层、累计16,837,097字节层输出和完整29,404,672字节DDR检查。基线489,351,345周期，原配置503,021,224周期，增加2.79%；读字节1,278,406,224→1,158,799,696，减少9.36%，实际写字节均为16,837,097。1×1卷积周期增加抵消了7×7和3×3的收益，不能作为整网加速指标。完整边界、分层计数和来源见[消融报告](resnet50_readpath_ablation.md)及[实测摘要](reference/resnet50_readpath_summary.json)。这次不归因native64转换收益，也不测分类精度。

模型工具38项单测通过，包含新增补丁保护8项、运行器校验10项。关闭四项功能的隔离RTL通过 `gemm_tile_scheduler_tb`、`gemm_tile_scheduler_early_done_tb`、`conv_patch_reader_tb`、`tail_tiles_npu_tb` 四个已有定向testbench；8层残差小图两组分别49,209/30,394周期，全部输出与完整7,296字节DDR通过。日志在 `build/readpath-smoke/`，完整整网记录在 `build/resnet50-readpath-benchmark/`。本次无功能RTL修改，未运行新的综合、DFT或精度验证。

## 2026-10-25：独立层执行与真实 ResNet 性能验证

按当前选择，每层完成后写回DDR，下一层独立读取；本轮新增真实权重整数性能编译入口、独立NumPy参考及大容量整网testbench，没有增加跨层特征缓存控制，也没有修改功能RTL。性能模式明确标记未校准和未测分类精度。

ResNet8在 `9d3ccce` 与 `3b233df` 上各运行零输入和seed8非零输入，共四次完整推理，14层与完整1MiB仿真DDR逐字节通过。两版均为1,735,928周期、读3,608,696字节、实际写114,800字节，改善0%；网络没有使用融合MaxPool输出FIFO。详细逐层结果和利用率口径见[ResNet性能记录](resnet_performance.md)，原始记录在 `build/resnet8-benchmark/`。

完整ResNet50使用真实ONNX权重、224×224×3输入及1001类输出，共72条命令。`9d3ccce` 和 `3b233df` 的两次整网RTL均通过全部72层、累计16,837,097字节层输出及完整29,404,672字节DDR的逐字节检查；最终DDR与独立NumPy整数参考一致。两版均为503,021,224周期、读1,158,799,696字节、按WSTRB实际写16,837,097字节，72层周期/流量均相同，改善0%。唯一MaxPool因padding保持独立，没有经过融合池化FIFO。完整记录在 `build/resnet50-benchmark/check/`，已提交[精简实测记录](reference/resnet50_benchmark_summary.json)。

新增testbench已通过带DDR地址复用的8层残差小图：B响应额外延迟0/7时分别为30,394/30,977周期，全部8层及7,296字节最终DDR通过；读16,864字节、实际写1,649字节。故意破坏首层golden后立即失败，确认检查器会拒绝数值错误。日志在 `build/graph-harness-smoke/`。`make compiler-test` 的145项测试及已有 `make compiler-check` 的93项软件检查和残差图RTL集成也通过，日志在 `build/resnet50-benchmark/validation/`。

模型运行器的20项单测和版本比较工具的7项单测通过，覆盖不完整/重复日志、golden哈希变化、不同模型/输入/DDR时序/测试源码，以及MAC计数的补边、步长、非对称窗口和逻辑FC尾块。版本比较同时要求运行器、构建规则与报告生成器来源一致。

## 2026-10-25：池化输出 FIFO 与独立 DMA

Conv/FC 融合池化的32位结果现在先进入 `{绝对地址,数据}` FIFO，由 `pool_result_dma` 独立完成 AXI 写回。顶层 `POOL_OUTPUT_FIFO_DEPTH` 默认16，支持1和非二次幂。源 tile 的有效行全部交接后释放；整层完成继续等待窗口回放、归约、FIFO和所有写响应排空。当前仍是单拍 AXI 写请求，不做 burst 合并。

| 验证入口 | 结果 | 日志 |
|---|---|---|
| `make regression CONFIG=pool-fifo-final` | 34/34个功能testbench通过 | `build/pool-fifo/regression.log` |
| `make compiler-test` | Python3单测128/128通过 | `build/pool-fifo/compiler-tests.log` |
| `make pool-fifo-check` | 7组仿真通过，FIFO深度1/3/16、COLS4/8/12、长写响应停顿 | `build/pool-fifo/fifo-check.log` |
| `make fusion-check` | 20组仿真通过，包括通道分块、跨行、重叠窗口、容量回退及满源bank | `build/pool-fifo/fusion-check.log` |
| `make fc-pool-check FC_PYTHON=build/resnet8-compat/runtime/bin/python` | 13组仿真和19项软件检查通过，包括FC→Conv→FC及真实软件打包数据 | `build/pool-fifo/fc-pool-check.log` |
| `make tail-check FC_PYTHON=build/resnet8-compat/runtime/bin/python` | 11组仿真和26项池化策略检查通过 | `build/pool-fifo/tail-check.log` |
| `make mnist-all CONFIG=pool-fifo`、`make mnist-fused` | 两种模式均四图通过，预测7、2、1、0 | `build/pool-fifo/mnist-all.log`、`mnist-fused.log` |

独立DMA记分板按实际入队和AXI握手逐项核对地址/数据，覆盖满队列同拍入出队、指针回卷、64位非连续地址、AW/W信号稳定、SLVERR/BID错误锁存与恢复，以及复位丢弃活动写和排队数据。池化用例在第一笔B响应被阻塞时继续提交输入，直到所有输出存储占满，再解除停顿，逐字核对全部结果；期间尝试的新start和配置修改不会破坏旧任务。

整机长响应场景设置 `WRITE_RESPONSE_DELAY=2000`、FIFO深度3，观察到B等待期间184次池化输入握手、46次源tile退休，并在最终B响应等待期间保持busy，确认数据交接完成与整层完成已分开。比较提交 `9d3ccce` 的原实现和本次实现，使用相同几何、数值及内存模型配置：

| 融合任务 | 原实现周期 | FIFO深度3周期 |
|---|---:|---:|
| 普通多K，K72 | 35,110 | 34,093 |
| 多K A复用、逐通道量化/ReLU，K72 | 37,561 | 34,506 |
| 单K B驻留，K8 | 33,098 | 32,721 |

上述默认卷积输出为4×8×8，池化2×2/步长2；各任务总读拍和写入字节不变。对照日志为 `build/pool-fifo/before-delay2000.log`、`build/vcs/conv_pool_fused_npu_tb/fifo-overlap/simulation.log`，旧RTL与testbench的隔离副本在 `build/pool-fifo/before/`。

默认MNIST融合每图周期由51,339变为51,318，普通路径仍为68,542，读写流量及全部黄金输出保持一致。默认内存时序下收益很小；FIFO主要吸收有限的写响应停顿，不能提高DDR长期带宽。本次没有进行新的工艺映射或时序/功耗签核。

## 2026-10-25：流式结构核对与发布回归

本次核对已有局部融合与通用层间流水的差距，新增[流式结构路线图](streaming_roadmap.md)，修正文档中的 FC 融合标志及模块数量。路线图中的通用路由、片上 Conv 输入和跨层调度尚未实现；本次没有修改功能 RTL。

发布前重新运行当前工作区的 `make regression CONFIG=streaming-audit`，33/33 个功能 testbench 全部通过；`make compiler-test` 的 Python3 单测 128/128 通过。日志为 `build/streaming-audit/regression.log` 和 `build/streaming-audit/compiler-tests.log`。这一结果验证当前待发布实现，不能作为路线图中未来能力的验证结果。

补充运行 `make mnist-all CONFIG=streaming-publish`、`make mnist-fused` 和 `make uvm-pe CONFIG=streaming-publish UVM_VERBOSITY=UVM_HIGH RUN_ARGS="+ntb_random_seed=1"`：MNIST 两种路径均为四图全部通过，预测 7、2、1、0，普通模式每图 68,542 周期，融合模式每图 51,339 周期；UVM 检查 27 个周期，warning/error/fatal 均为零。捕获日志为同目录的 `mnist-all.log`、`mnist-fused.log` 和 `uvm-pe.log`。

## 2026-10-25：恢复原CNN、ResNet8与UVM学习基线

暂停ResNet-50后，重新运行原模型，不更换主RTL、训练权重或原CNN部署产物。

| 验证 | 结果 | 记录 |
| --- | --- | --- |
| 原SmallCNN普通模式 | 四图的Conv1/Pool1/Conv2/Pool2/FC全部通过，预测7、2、1、0，各68,542周期 | `build/legacy-compat/cnn.log` |
| 原SmallCNN融合模式 | 四图池化/分类输出全部通过，省去的Conv区域保持原值，预测相同，各51,339周期 | `build/legacy-compat/cnn-fused.log` |
| CNN部署包与完整编译器测试 | 文件/描述符/黄金结果检查通过；Python3完整单测128项通过 | `build/legacy-compat/cnn-package-check.log`、`compiler-tests.log` |
| 原ResNet8全零输入 | 原14条命令全部完成；14层及完整266,880字节DDR与独立整数参考零差异 | `build/resnet8-compat/zero-report.json` |
| 原ResNet8非零输入 | `RandomState(8)`生成的INT8输入，原权重不变；同样14层及整个DDR零差异 | `build/resnet8-compat/nonzero-report.json` |
| 用户现有PE UVM练习 | 26笔输入加启动复位，共27次检查；UVM_ERROR/FATAL均0，保留2×6与10笔随机练习 | `build/vcs/pe_uvm/lesson-review/lesson-trace.log` |

两次ResNet8均运行1,735,928周期，使用原 `compile_resnet8_tflite.py`、`optimize_dataflow.py` 和 `resnet8_npu_tb`。新只读工具 `scripts/model/check_legacy_resnet8.py` 直接解释序列化DDR与描述符后比较RTL快照，另用翻转一个DDR字节验证能准确拒绝错误结果。该结果确认NPU整数算术与执行链兼容；不声称TFLite内核逐位一致，也未评测CIFAR数据集精度。CIFAR下载未完成，已停止并删除残缺文件。

恢复的模型来自[MLCommons Tiny固定提交](https://github.com/mlcommons/tiny/blob/bceb91c5ad2e2deb295547d81505721d3a87d578/benchmark/training/image_classification/trained_models/pretrainedResnet_quant.tflite)，SHA256为 `3c002613d1b2475eb51dd78dfb85a546c8ae658dee71cf6ade43b022fe205415`，官方MD5 `2d6dd48722471313e4c4528249205ae3` 已核对。原默认模型路径 `models/resnet8/pretrainedResnet_quant.tflite` 保存同一份本地副本，不纳入Git。来源与固定版本见 `build/resnet8-compat/sources.json`。

系统Python仍保持原配置；局部环境为 `build/resnet8-compat/runtime/bin/python`，含Python3.9、NumPy1.26.4、tflite2.18.0。Miniconda安装器SHA256已与官方索引核对，未修改用户shell配置。Makefile优先使用系统python3，系统没有时使用这份已存在的局部环境。

```bash
make compiler-test
make mnist-all
make mnist-fused
make resnet8
make uvm-pe UVM_VERBOSITY=UVM_HIGH RUN_ARGS="+ntb_random_seed=1"
```

原ResNet8逐字节对照的复现方法：

```bash
make resnet8 MODEL=build/resnet8-compat/pretrainedResnet_quant.tflite \
  MODEL_DIR=build/resnet8-compat/zero RUN_DIR=build/resnet8-compat/zero-rtl \
  RUN_ARGS="+DDR_DUMP=$PWD/build/resnet8-compat/zero-rtl/ddr_dump.hex +DUMP_WORDS=262144"
python scripts/model/check_legacy_resnet8.py \
  --model-dir build/resnet8-compat/zero \
  --rtl-dump build/resnet8-compat/zero-rtl/ddr_dump.hex \
  --rtl-log build/resnet8-compat/zero-rtl/simulation.log \
  --model build/resnet8-compat/pretrainedResnet_quant.tflite \
  --report build/resnet8-compat/zero-report.json
```

UVM教程已同步当前练习：第二笔有效乘加是 `-12+2×6=0`，检查次数为27；从一笔输入的对象赋值、引脚驱动、PE计算、实际采样与比较讲起。只修正过期注释和文档，没有撤回用户练习修改。

## 2026-10-24及此前记录

2026-10-24，新增单样本全连接→显式HWC形状转换→最大池化融合，复用原池化模块，补齐物理行不进入池化。`make regression CONFIG=fc-coordinate-final`的31个功能testbench全部通过；`make fc-pool-check`通过72项坐标检查、6组系统配置和3组真实软件打包数据驱动RTL的逐字节比对。公共及逐输出量化、K260跨块、12通道重叠池化均覆盖。系统检查包含13种非法配置、调度前拒绝、错误恢复及同一硬件的FC→Conv→FC切换；额外四组配置覆盖8列阵列、单K块B驻留及非重复补齐行。修复了新程序读取描述符期间重新锁存上一次子模块错误的问题，并在融合FC准入时拒绝N/K计算块计数截断。

最终软件标准库检查为19项FC池化、4项原FC布局、23项池化策略；完整Python3/NumPy模型前端仍未运行。日志为`build/fc-pool-regression-final.log`、`build/fc-pool-check-final.log`及`build/vcs/fc_pool_fused_npu_tb/fc-final-*/simulation.log`。Design Compiler分析、展开和连接通过，记录为`build/fc-pool-elaborate-final.log`，未进行工艺映射或功耗评估。测试使用确定性整数数据，不是训练模型精度测试。支持范围、参数格式、缓冲容量与复现方法见[全连接池化融合](fc_pool_fusion.md)。

2026-10-23，卷积→池化行缓冲支持容量不足时按COLS通道块复用，软件和硬件容量检查同步。29个功能testbench、融合专项、COLS4/8/12池化单元和原四张MNIST均通过；编译器23项策略测试通过，含90组容量边界，完整Python3/NumPy模型编译仍未运行。4×8×12卷积输出、2×2/步长2、行缓冲仅4个字的测试，周期8,760→7,062、DDR写入480→96字节。但将输入缓存缩小到2个64位字后，原多K A复用场景因输入重读，周期11,513→13,978、总读拍1,394→1,794；因此不把消除中间搬运等同于总流量或功耗降低。日志为`build/pool-channel-regression.log`、`build/pool-channel-fusion-check.log`、`build/pool-channel-compiler.log`及`build/pool-channel-cache-pressure.log`，详细配置和比较口径见[融合说明](conv_pool_fusion.md)。Design Compiler语法、展开和连接通过，未运行工艺映射和功耗时序签核。

2026-10-22 新增分类层软件物理对齐与逻辑输出提取。4项Python标准库单测通过；共享后端生成的部署镜像与描述符已在 `npu_top` 上验证3种场景：逻辑1×1001、K2048的普通补行，等尺寸输入行步长0重复读取，以及逻辑3×5、K9的8位逐通道量化。前两种逐字核对4×1004个32位物理输出，后者覆盖8字节行跨度、非零输入/输出零点、多行裁剪。硬件dump重新调用真实软件提取和分类函数，均通过；真实分数全负的场景证明未裁剪时会误选无效索引1001，裁剪后正确索引为1000。入口为 `make fc-alignment-check`，日志在 `build/fc-alignment/*-driver.log`，数据与结果在对应case目录。用例使用真实层尺寸和确定性整数数据，没有使用ResNet-50训练权重，不是整网或精度测试。

TFLite全连接编译方法已接入共享工具；实际方法提取后用张量接口替身检查通过1×10/K7和1×1001/K2048、非零零点、完整输出分配与非法形状拒绝。记录为 `build/fc-alignment/tflite_fc_checks.py`。该检查不替代本机仍无法运行的Python3/NumPy/TFLite完整前端。代码逐段说明见 [分类层软件对齐](fc_alignment.md)。

2026-10-22 新增独立 MaxPool 四侧补边，描述符字10保存上/左/下/右补边，软件参考与准入同步更新。边界状态机跳过越界读取，首个有效样本初始化最大值。真实尺寸112×112×64到56×56×64的逐字节数值、446,224次有效逻辑读取及50,176次写入检查通过；8种描述符系统场景覆盖负数边缘、四侧补边、小输入、非法配置拒绝和恢复。新增系统用例已纳入完整回归，共28个功能testbench。日志：`build/pool_padding_unit.log`、`build/pool_padding_resnet.log`、`build/vcs/maxpool_padding_npu_tb/padding-system/simulation.log`、`build/pool-padding-regression.log`。

补边为零时保留原读取状态路径。原五描述符及融合三描述符的MNIST四图均通过，预测仍为7、2、1、0；每图周期分别保持68,542和51,312，总线流量也保持下表原值。日志：`build/pool-padding-mnist-all.log`、`build/pool-padding-mnist-fused.log`。可变VALID融合的中间引擎窗口/步长接线也已补齐，并通过3×3、步长2的系统对照；带补边池化仍保留独立路径，不宣称融合支持补边。

本次软件标准库检查通过34项断言，并枚举4,879个非空窗口核对几何和有效坐标，记录为`build/pool-padding/software_checks.py`及同目录日志。完整Python3/NumPy测试仍因环境缺失未运行。DC分析、顶层展开和链接通过，日志`build/pool-padding-elaborate.log`含`POOL_PADDING_ELABORATE_PASS`；未进行映射后面积、时序或功耗评估。实现细节见 [最大池化补边](maxpool_padding.md)。

2026-10-22 新增卷积—池化片上融合，并扩展为运行时可配置1～255窗口/步长。27个功能testbench完整回归通过；专项覆盖重叠窗口、非二次幂和横纵不同步长、跨计算块、反压、容量不足回退及非法配置恢复。原五描述符及融合三描述符的MNIST四图均通过，周期为68,542 → 51,312，写入字节为11,952 → 2,544。运行 `make fusion-check`、`make mnist-all`、`make mnist-fused`；详细约束、数据口径与日志见 [卷积—池化融合](conv_pool_fusion.md)。下列原有记录保留为2026-10-21的验证基线。

| 验证入口 | 实际结果 | 日志 |
|---|---|---|
| `make regression` | 23个功能testbench全部通过，含阵列、控制、bank、参数槽、后处理、调度、DMA、卷积与池化 | `build/vcs/<TEST>/default/simulation.log` |
| `make parameter-check` | 10组配置全部通过 | `build/vcs/gemm_tile_compute_tb/` 与 `build/vcs/result_write_dma_tb/` |
| `make stress` | 普通参数槽、跨K A复用、INT8输出及写背压三组全部通过 | `build/vcs/param_slot_stress_npu_tb/`、`build/vcs/gemm_output_tb/a-reuse/` |
| 顶层小配置 | 三条描述符的INT32、Bias、Requant/ReLU结果全部通过 | `build/vcs/npu_top_tb/small-config/simulation.log` |
| `make mnist-all` | 四图的Conv1/Pool1/Conv2/Pool2/FC逐层黄金数据全部通过 | `build/vcs/mnist_npu_tb/default/simulation.log` |
| `make wave` | PE数值自检通过，生成VCD与FSDB | `build/vcs/gemm_pe_wave_tb/default/` |
| `make uvm-pe` | VCS 自带 UVM 1.2，15 笔定向输入加启动复位，共核对 16 周期的全部 5 个输出；UVM_ERROR/FATAL 均为 0 | `build/vcs/pe_uvm/default/simulation.log` |
| `make uvm-pe UVM_WAVE=1` | 同样通过 16 周期自检，生成包含 PE 引脚的 VCD | `build/vcs/pe_uvm/default/pe_uvm.vcd` |
| UVM 计分板负向检查 | 仅在 build 下将 PE 副本的加法改成减法；计分板报 12 次数值错误，make 返回 2，未输出 TEST_PASS | `build/vcs/pe_uvm/checker_fault/simulation.log` |
| 12个EDA Tcl文件 | 使用Tcl解释器和EDA命令桩检查语法及脚本路径通过 | `build/refactor/eda_tcl.log` |

当时根Makefile中的`REGRESSION_TESTS`列出23个具体testbench；当前数量见本页最新记录，`make list-tests`还可查看独立学习或额外功能用例。Tcl检查未执行真实综合、扫描链插入、ATPG或MBIST流程。

UVM 第一阶段的实现与逐步学习说明见 [PE UVM 入门教程](uvm_pe_tutorial.md)。本轮新增 UVM 后，也重新运行了 `make test TEST=gemm_pe_tb`，原有 PE 用例通过。UVM 定向检查不包含随机测试、功能覆盖率或其他位宽配置。

## 参数覆盖

| 配置 | 自检范围 |
|---|---|
| ROWS2/COLS3，A2/B1 | 矩形阵列、独立bank数量 |
| ROWS3/COLS2，A1/B2 | 反向矩形与反向bank配置 |
| ROWS1/COLS1 | 单PE阵列及最小lane索引 |
| DEPTH1/ROWS4/COLS3 | K存储很小时仍保存完整四行C结果，84次数据比较 |
| DATA4/ACC24/word32 | 局部计算位宽链，176次数据比较 |
| DATA16/ACC48/word64 | 局部计算位宽链，176次数据比较 |
| 输出COLS2/3/4/5 | 各自包含INT32、INT8、WREADY背压及不足整拍的尾字节检查 |

完整顶层小配置为：

```bash
make test TEST=npu_top_tb CONFIG=small-config \
  PARAMS="K_TILE_SIZE=16 PSUM_SLOT_COUNT=2 A_REUSE_BLOCK_SIZE=2 CONV_CACHE_LINES=32 CONV_MAX_REQUEST_BEATS=8"
```

该系统用例运行13213周期，最终原始累加器为6500；操作数读请求1632次，总读请求1689次，写地址请求48次、写数据144拍。卷积读取另有缓存8行、请求上限3拍的实际Conv2D自检通过，证明缓存参数进入卷积功能通路。

参数槽压力测试核对16次参数填充/退休和全部256个输出字节。普通模式1851周期、读请求626次；A复用模式1770周期、读请求434次，并产生128次PSUM行写入。带写背压的GEMM输出用例使用K260、A复用和INT8输出。

## MNIST部署与数据完整性

| 输入 | 预测 | 总周期 | AR事务 | R拍 | AW事务 | W拍 |
|---|---:|---:|---:|---:|---:|---:|
| image_0000 | 7 | 68542 | 3994 | 16454 | 2952 | 2988 |
| image_0001 | 2 | 68542 | 3994 | 16454 | 2952 | 2988 |
| image_0002 | 1 | 68542 | 3994 | 16454 | 2952 | 2988 |
| image_0003 | 0 | 68542 | 3994 | 16454 | 2952 | 2988 |

`artifacts/npu/manifest.json`中62个文件的长度和SHA256均与实际文件一致。52个黄金张量及输入文件保持原始字节。权重按原生64位DMA所需的8字节物理行对齐；逻辑K、量化参数和黄金输出分别独立核对。

## 尚未执行的项目

截至2026-10-21，本机未提供Python3和Verilator，未执行 `make compiler-test` 或Verilator回归。Python3与完整软件回归现已于2026-10-25恢复，见本页最新记录；Verilator回归仍未运行。

截至2026-10-21，本机未提供所需的ResNet8 TFLite模型。该模型现已恢复并完成整网RTL整数对照，仍未评测数据集精度。工艺综合、DFT、ATPG、MBIST与时序签核需在对应工具/库条件下显式运行；固定32×64 SRAM宏的实际工艺实现不由行为仿真结果代替。
