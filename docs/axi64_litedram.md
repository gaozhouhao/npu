# AXI64 写通路和 LiteDRAM DDR3 仿真

顶层默认读写均为 64 位。GEMM、Pool 和 ADD 仍生成 32 位写请求，沿用原来的描述符、地址和 SRAM 布局。[写适配器](../rtl/dma/axi_write_width_adapter.sv) 在同一笔突发内打包相邻字，保留独立的 AW、W 握手和每笔写响应。首尾不足 8 字节时用 WSTRB 选择有效字节。接口细节见[架构说明](architecture.md)。

## 三组对照

三组均执行相同的五条描述符，依次为 Conv、残差 ADD、MaxPool、全局平均池化和全连接。输入由固定种子 8 生成，卷积 K 为 288，最后一层有 1,001 个有效输出。原版顶层取自 `exp/conv-buffer` 的 `0c144b494cfe6fceb7015ad48aa8b3786e035123`。快速模型首个读数据拍等待 20 周期，写响应额外等待 0 周期。

| 配置 | 推理周期 | AXI 写拍 | 有效写入字节 | 写通道字节利用率 | R 等待周期 | B 等待周期 |
|---|---:|---:|---:|---:|---:|---:|
| Fast R64/W32 | 113,730 | 1,171 | 4,681 | 99.94% | 57,500 | 0 |
| Fast R64/W64 | 113,730 | 975 | 4,681 | 60.01% | 57,500 | 0 |
| LiteDRAM R64/W64 | 137,546 | 975 | 4,681 | 60.01% | 83,768 | 14,205 |

三组都有 2,875 个读请求、25,405 个读拍和 804 个写请求。每层在输出地址复用前与 NumPy 整数参考逐字节核对。最终 59,072 字节镜像包含填充和未写区域，三组均与参考一致。详见[总计](reference/axi64_litedram_summary.csv)和[逐层数据](reference/axi64_litedram_layers.csv)。

- 同一快速模型下，写拍减少 196 拍（16.74%），全部来自残差 ADD 的 392 拍变成 196 拍。写回源每周期只提供一个 32 位字，单字事务也各自等待响应，因此总周期保持不变。
- 有效写入字节是每个握手拍中 WSTRB 的置位数之和。按接口宽度计算的写通道容量从 4,684 字节变为 7,800 字节，不能用写拍减少的百分比推断 DDR 流量或性能收益。
- 固定 AXI64 时，换用 LiteDRAM 后增加 23,816 周期（20.94%）。Conv 和全连接的等待开销增加，池化层反而更快。读写等待可能与计算重叠，不能直接相加来预测端到端周期。该结果仅适用于这份整数小图及当前仿真配置。

## ResNet-8 快速回归

额外在 C++ 快速模型上回放已有的 `resnet8seed-on` 输入镜像。两种写位宽均通过 14 层整数输出检查，266,880 字节的最终 DDR 快照与存档逐字节一致。两组均为 1,283,968 周期、62,231 个读拍、21,980 个写事务和 114,800 个有效写入字节。写拍从 28,700 降为 25,116，减少 12.49%。这次回放只用于快速模型兼容性检查，未在 LiteDRAM 上测量 ResNet-8。

## 存储模型和验证边界

[配置](../sim/litedram/ddr3.yml)选用 MT41K128M16、x16、256 MiB、8 个 bank，系统时钟 100 MHz，启用刷新，命令缓冲深度 8，地址映射为 ROW_BANK_COL。用户侧为 64 位 AXI 与 1 位 ID。LiteDRAM 独立生成控制器及 DFI 级 SDRAMPHYModel。无 CPU 的仿真配置等待上电复位完成后开放端口，跳过硬件训练。结果未覆盖板级 PHY、电气时序或真实芯片频率。

[仿真后端](../sim/litedram/graph_backend.svh)在启动前通过同一 AXI 端口写入完整镜像。推理期间，DUT 的读数据与响应来自 LiteDRAM。测试平台按字节使能记录写入，核对每个读拍、事务 ID、响应和末拍。推理结束后，主机再通过 AXI 读回整个镜像。预装、回读和初始化都不计入推理周期。快速模型仍可用于原有单元和系统测试。DMA 后端沿用原设计。

## 复现

在仓库根目录执行。需要 Python 3.12、Git、GNU Make 及支持 C++20 的编译器。已验证 Python 3.12.14 和 Verilator 5.038。若已有环境可跳过安装。

```bash
uv venv --python 3.12 .venv
source .venv/bin/activate
uv pip install -r sim/litedram/requirements.txt numpy==1.26.4 verilator==5.38.0
make test SIM=verilator TEST=axi_write_width_adapter_tb JOBS=3
mkdir -p build/legacy
git show 0c144b494cfe6fceb7015ad48aa8b3786e035123:rtl/npu_top.sv >build/legacy/npu_top.sv
make memory-benchmark BASELINE_TOP=build/legacy/npu_top.sv MEMORY_OUT=build/ddr-run JOBS=3
```

若使用带测量记录的 ZIP 包，包内已附带 `build/legacy/npu_top.sv`，可跳过上面的 `git show` 命令。原始仿真日志存放在 `build/ddr-verified`，记录中的路径对应生成结果时的工作区。

未提供 `BASELINE_TOP` 时，快速 W32 组使用当前顶层的 `AXI_WRITE_WIDTH=32` 旁路。每次测量指定新的 `MEMORY_OUT` 目录。可用 `MEMORY_PACKAGE` 指定已有的未融合 INT8 图部署包。输出包括 `summary.csv`、`layers.csv`、`runs.json` 和各组仿真日志、DDR 镜像。生成器在 `build/litedram/generation.json` 中记录配置、依赖与核的 SHA-256。

```bash
# 单独生成控制器，或只运行一组测试
make litedram-core
python scripts/model/benchmark_memory.py --modes litedram64 --core build/litedram/gateware/litedram_core.v --out build/ddr-only --jobs 3
```

写适配器自检覆盖 1 至 256 字、上下半拍起始、页尾、掩码、独立通道反压和响应透传。每轮 518 笔突发共输入 65,830 个字，输出 33,174 拍。默认种子及 8、50、385 均通过。
