# ResNet-50 与原生 64 位 LiteDRAM

顶层默认读写均为 64 位。默认性能仿真启用 [PULP iDMA](idma.md)，保留描述符、地址和 SRAM 布局。矩阵、独立池化和残差 ADD 共用 64 位读写 iDMA，融合池化的结果 FIFO 也通过写 iDMA 返回 DDR。仅描述符和矩阵量化参数使用 32 位读支路。切换到 `DMA=legacy` 时，[写适配器](../rtl/dma/axi_write_width_adapter.sv) 在同一笔突发内打包相邻字，保留独立的 AW、W 握手和每笔写响应。首尾不足 8 字节时用 WSTRB 选择有效字节。接口细节见[架构说明](architecture.md)。

## 默认性能仿真

在工程根目录执行 `make perf`。别名 `make memory-benchmark`、`make resnet50-benchmark`、`make conv-buf-benchmark` 和直接运行 `python scripts/model/benchmark_memory.py` 采用同一默认配置。每次只跑一组完整 ResNet-50，使用当前工作树的 RTL。

- [回放生成器](../scripts/model/prepare_resnet50_replay.py) 从归档重建 224×224×3 输入、53 个卷积、16 个残差加法、最大池化、全局平均池化和全连接，共 72 条命令，输出 1,001 个整数。它检查原始描述符摘要和内存布局，再启用 64 KiB 卷积缓冲和 `cycles` 调度。
- 输入和合成 INT8 权重使用固定种子 8。该基准衡量时序与整数一致性，无需外部 ONNX，不提供 ImageNet 分类精度。单独运行旧版真实权重 VCS 实验可用 `make resnet50-onnx-benchmark`。
- [默认配置](../sim/litedram/ddr3.yml) 使用 MT41K256M8、x8、256 MiB、8 个 Bank、四相 DFI 和 100 MHz 系统时钟。AXI64 与控制器内部数据位宽一致。生成器还会检查控制器读写位宽、字节使能和位宽转换器，避免只凭 AXI 端口识别配置。
- 逐条命令对照 NumPy 整数参考，在复用输出地址之前检查对应的有效字节。统计范围从推理启动到完成，排除主机预装、复位和最终回读。

### V22 C SRAM 分 bank 与 PSUM 优先仲裁

`d9b082d` 运行完整 ResNet-50 用时 **311,942,546 周期**，整网有效 PE 利用率为 **79.11%**。与 V21 使用相同的描述符和 DDR 输入镜像。四个 C bank 让多 K 分组计算与已完成结果的写回重叠，整网节省 4,693,859 周期（1.48%）。AXI 读写仍为 29,471,728 和 3,494,011 拍。见[分组收益和验证记录](validation.md#v22-c-sram-分-bank-与-psum-优先仲裁)。

### V21 多 K 块 B 驻留

`808d6e2` 运行完整 ResNet-50 用时 **316,636,405 周期**，整网有效 PE 利用率为 77.93%。与 V20 相比，只有 3 条 3×3 卷积命令切换驻留方向，合计少加载 70,080 次 B。CBUF 分块不变，外部读写仍为 29,471,728 和 3,494,011 拍。详见[版本核验及逐层结果](validation.md#v21-多-k-块-b-驻留修复)。

### V20 A 跨组预取与并行补零

在同一共享 iDMA 配置下，完整主线 `8ec9301` 消耗 317,899,335 周期。与 V19 相比节省 27,281,561 周期（7.90%）。[逐版本复测](validation.md#resnet-50-整网复测)分别给出只启用预取、重构和恢复并行补零的结果。

### V19 共享 iDMA 基线

独立池化、ADD 与矩阵引擎共用 iDMA 后，完整 ResNet-50 运行 **345,180,896 周期**，较上一版减少 14,030,034 周期（3.91%）。72 条命令全部通过整数结果校验，29,404,672 字节的 DDR 回读与上一版完全一致。整网有效 PE 利用率从 68.70% 升至 71.49%。本次回放采用独立池化，另有定向测试验证 Conv 与 FC 的融合池化。

[测试条件与解读](idma.md#pool-与-add-的整网对照) · [整网计数](reference/resnet50_idma_aux_summary.csv) · [分算子对照](reference/resnet50_idma_aux_ops.csv) · [逐层记录](reference/resnet50_idma_aux_layers.csv)

### 前一版 iDMA 连续读取

在 `39121a9` 上运行 `make perf`，完整 ResNet-50 使用 **359,210,930 周期**。统一由 iDMA 切分物理读突发后，相对上一版 4 行 iDMA 减少 4,847,636 周期（1.33%），相对原 DMA 减少 5,539,802 周期（1.52%）。有效 PE 利用率为 68.70%。72 条命令逐层通过，29,404,672 字节最终 DDR 镜像与参考完全一致。

读数据仍为 29,707,384 拍，外部 AR 从 2,073,091 笔降至 2,008,677 笔。写回上限保持 4 行，顶层 AXI64 未变。详见[读请求拆分对照](idma.md#连续读请求的整网对照)、[整网计数](reference/resnet50_idma_read_summary.csv)和[逐层记录](reference/resnet50_idma_read_layers.csv)。

### 旧版 iDMA 写回深度对照

在统一读请求拆分之前，原生 64 位 LiteDRAM 搭配 iDMA 的 4 行写回配置，完整 ResNet-50 使用 **364,058,566 周期**。与同配置原 DMA 相比减少 692,166 周期（0.19%）。逐层检查和完整 DDR 回读均通过。[1、2、4 行对照与计数说明](idma.md#写回并发深度的历史对照)

### 原 DMA 的 DDR 对照记录

用 `make perf DMA=legacy` 选择原 DMA。以下为工程 `d94d02b` 的同一 ResNet-50 回放在 Verilator 5.038 下的测量。三组均逐层通过，29,404,672 字节的最终镜像与参考一致。三组的外部 AXI 均为读写 64 位。

| 配置 | 整网周期 | 读等待周期 | 写响应等待周期 | 有效 PE 利用率 |
|---|---:|---:|---:|---:|
| **DDR3 x8，内部 64 位** | **364,750,732** | 44,606,547 | 35,045,950 | 67.65% |
| DDR3 x16，内部 128 位 | 391,618,824 | 80,673,368 | 31,245,607 | 63.01% |
| 快速模型，固定延迟 20/0 | 360,964,211 | 40,834,560 | 0 | 68.36% |

原生 64 位配置相对 x16 减少 6.86% 的整网周期。两者的位宽转换、物理峰值带宽、每行容量和 Bank 地址分配均有区别。详见[整网计数](reference/resnet50_litedram_summary.csv)和[逐层记录](reference/resnet50_litedram_layers.csv)。

## 运行与对照

新环境可在仓库根目录安装依赖。性能目标会自动查找本地 `.venv/bin`。

```bash
uv venv --python 3.12 .venv
source .venv/bin/activate
uv pip install -r sim/litedram/requirements.txt numpy==1.26.4 verilator==5.38.0
make perf
```

每次运行在 `build/memory-perf/` 下创建独立目录，首行输出运行路径。也可指定尚不存在的 `MEMORY_OUT` 目录。查看 `litedram64/simulation.log` 可跟踪逐层检查。成功后查看 `summary.csv`、`layers.csv`、`runs.json` 和 `core/generation.json`。其中 `litedram64` 指 AXI64，`native_width` 记录实际控制器内部位宽。

```bash
# 只生成 ResNet-50 部署包、整数参考、核及命令，不执行 RTL
make perf-prepare

# 保持原生 64 位控制器和整网不变，切换 DMA 或限制在途行数
make perf DMA=legacy
make perf IDMA_OUTSTANDING=2

# 仍使用完整 ResNet-50，显式切换到 x16 或额外测量快速模型
make perf LITEDRAM_CONFIG=sim/litedram/ddr3_x16.yml
make perf MEMORY_MODES="fast64 litedram64"

# 显式功能检查
make memory-smoke
make conv-buf-microbenchmark

# 使用本地 ONNX 权重生成部署包，随后用原生 64 位控制器仿真
make resnet50-model CONV_BUF=1
make perf MEMORY_PACKAGE=build/resnet50-benchmark/model
```

`make litedram-core` 可独立生成默认核，输出至 `build/litedram/`。完整性能入口在各自的运行目录生成新核。Python 命令行还支持 `--core PATH` 显式复用已生成的核，`--config PATH` 选择生成配置，`--package PATH` 使用已有未融合 INT8 包。

## 历史五层功能对照

三组均执行相同的五条描述符，依次为 Conv、残差 ADD、MaxPool、全局平均池化和全连接。输入由固定种子 8 生成，卷积 K 为 288，最后一层有 1,001 个有效输出。原版顶层取自 `exp/conv-buffer` 的 `0c144b494cfe6fceb7015ad48aa8b3786e035123`。快速模型首个读数据拍等待 20 周期，写响应额外等待 0 周期。

| 配置 | 推理周期 | AXI 写拍 | 有效写入字节 | 写通道字节利用率 | R 等待周期 | B 等待周期 |
|---|---:|---:|---:|---:|---:|---:|
| Fast R64/W32 | 113,730 | 1,171 | 4,681 | 99.94% | 57,500 | 0 |
| Fast R64/W64 | 113,730 | 975 | 4,681 | 60.01% | 57,500 | 0 |
| LiteDRAM x16 R64/W64 | 137,546 | 975 | 4,681 | 60.01% | 83,768 | 14,205 |

三组都有 2,875 个读请求、25,405 个读拍和 804 个写请求。每层在输出地址复用前与 NumPy 整数参考逐字节核对。最终 59,072 字节镜像包含填充和未写区域，三组均与参考一致。详见[总计](reference/axi64_litedram_summary.csv)和[逐层数据](reference/axi64_litedram_layers.csv)。

- 同一快速模型下，写拍减少 196 拍（16.74%），全部来自残差 ADD 的 392 拍变成 196 拍。写回源每周期只提供一个 32 位字，单字事务也各自等待响应，因此总周期保持不变。
- 有效写入字节是每个握手拍中 WSTRB 的置位数之和。按接口宽度计算的写通道容量从 4,684 字节变为 7,800 字节，不能用写拍减少的百分比推断 DDR 流量或性能收益。
- 固定 AXI64 时，换用历史 x16 配置后增加 23,816 周期（20.94%）。Conv 和全连接的等待开销增加，池化层反而更快。读写等待可能与计算重叠，不能直接相加来预测端到端周期。该结果仅适用于这份五层小图和历史 x16 配置。

## ResNet-8 快速回归

额外在 C++ 快速模型上回放已有的 `resnet8seed-on` 输入镜像。两种写位宽均通过 14 层整数输出检查，266,880 字节的最终 DDR 快照与存档逐字节一致。两组均为 1,283,968 周期、62,231 个读拍、21,980 个写事务和 114,800 个有效写入字节。写拍从 28,700 降为 25,116，减少 12.49%。这次回放只用于快速模型兼容性检查，未在 LiteDRAM 上测量 ResNet-8。

## 存储模型和验证边界

五层历史对照的 [x16 配置](../sim/litedram/ddr3_x16.yml)选用 MT41K128M16、x16、256 MiB、8 个 bank，系统时钟 100 MHz，启用刷新，命令缓冲深度 8，地址映射为 ROW_BANK_COL。用户侧为 64 位 AXI 与 1 位 ID。LiteDRAM 独立生成控制器及 DFI 级 SDRAMPHYModel。无 CPU 的仿真配置等待上电复位完成后开放端口，跳过硬件训练。结果未覆盖板级 PHY、电气时序或真实芯片频率。

[仿真后端](../sim/litedram/graph_backend.svh)在启动前通过同一 AXI 端口写入完整镜像。推理期间，DUT 的读数据与响应来自 LiteDRAM。测试平台按字节使能记录写入，核对每个读拍、事务 ID、响应和末拍。推理结束后，主机再通过 AXI 读回整个镜像。预装、回读和初始化都不计入推理周期。快速模型仍可用于原有单元和系统测试。若对照组包含 `fast32`，整组默认使用原 DMA，避免在比较写位宽时同时改变 DMA。

## 复现历史五层对照

```bash
make test SIM=verilator TEST=axi_write_width_adapter_tb JOBS=3
mkdir -p build/legacy
git show 0c144b494cfe6fceb7015ad48aa8b3786e035123:rtl/npu_top.sv >build/legacy/npu_top.sv
make memory-smoke MEMORY_MODES="fast32 fast64 litedram64" BASELINE_TOP=build/legacy/npu_top.sv LITEDRAM_CONFIG=sim/litedram/ddr3_x16.yml
```

未提供 `BASELINE_TOP` 时，快速 W32 组使用当前顶层的 `AXI_WRITE_WIDTH=32` 旁路。Python 入口用 `--workload smoke` 选择五层图。

写适配器自检覆盖 1 至 256 字、上下半拍起始、页尾、掩码、独立通道反压和响应透传。每轮 518 笔突发共输入 65,830 个字，输出 33,174 拍。默认种子及 8、50、385 均通过。
