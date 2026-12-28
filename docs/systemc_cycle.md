# SystemC NPU 与 iDMA、LiteDRAM 逐周期联仿

`make sc-cycle` 运行独立的 NPU 性能模型。[混合可执行程序](../sim/systemc/cycle/driver.cpp)只链接两种第三方 RTL 的 Verilator 模型。运行一次推理时，两个 PULP iDMA 实例分别处理读和写，一个 LiteDRAM 实例提供带刷新、行缓冲和时序约束的 DDR3。NPU 自有的 RTL 顶层、适配器、PE 和 SRAM 都不进入该程序。

| 模型边界 | 实现 | 保留的行为 |
| --- | --- | --- |
| NPU 控制与 DMA 适配 | [SystemC 时钟驱动](../sim/systemc/cycle/driver.cpp)、[C++ 控制器](../sim/systemc/cycle/device.hpp) | 描述符逐字读取、量化参数读、32/64 位转换、读仲裁、流缓冲、写响应与背压 |
| 矩阵与片上存储 | [输入路径](../sim/systemc/cycle/operands.hpp)、[矩阵路径](../sim/systemc/cycle/matrix.hpp) | 分块、驻留复用、CBUF 填充和预取、阵列排空、PSUM 读改写、快照与写回 |
| 独立算子 | [辅助路径](../sim/systemc/cycle/aux.hpp) | ADD、MaxPool、GlobalAveragePool 访存和重叠 |
| iDMA | [PULP 原始文件列表](../third_party/idma/rtl.f) | 请求到 AXI、突发拆分、非对齐写、WSTRB、返回时序 |
| DDR3 | [锁定版本的 LiteDRAM](../sim/litedram/requirements.txt) 和 [默认配置](../sim/litedram/ddr3.yml) | AXI64、原生 64 位、256 MiB、100 MHz、模拟 PHY |

建议先用 [`make sc-dse`](systemc_perf.md) 扫描大量硬件参数，再用混合模型复核 V22 支持的候选调度。混合模型保留了每一拍的 DDR 和 iDMA 仿真成本。

## 准备和运行

需要 C++17、Make、SystemC、Python 3.11 或 3.12、NumPy、Verilator 和 LiteDRAM 生成工具。SystemC 可用系统的 `libsystemc-dev` 和 `pkg-config`，也可指定 `SYSTEMC_HOME`。以下示例把生成工具装入独立环境。主脚本使用 `make` 的 `PYTHON`，需能导入 NumPy。

```bash
python3 -m venv build/sc-cycle/venv
build/sc-cycle/venv/bin/python -m pip install verilator==5.38.0 -r sim/litedram/requirements.txt
make sc-cycle
```

已有工具时可直接指定 `SC_VERILATOR` 和 `SC_PYTHON`。已有生成好的原生 64 位仿真核时，传 `SC_CORE=/path/to/litedram_core.v` 即可跳过生成。更换工具链或核时建议同时指定新的 `BUILD_DIR`。

```bash
# 默认五层非零输入图，保留已编译调度
make sc-cycle

# 离线验证会另行构建并运行含 npu_top 的独立对照程序
make sc-diff

# 复用已保存的 RTL 轨迹。运行的设计仍只有混合程序
make sc-cycle SC_ARGS="--golden build/sc-cycle/diff/reference.trace"

# 定向回归、原始系统测试台计数、首个差异定位
make sc-cycle-check

# 同一图比较两套调度
make sc-cycle SC_ARGS="--policy direct --flow a --out build/sc-cycle/direct"
make sc-cycle SC_ARGS="--policy cycles --flow auto --out build/sc-cycle/cached"

# 用仓库的合成 INT8 数据生成 ResNet-50 包，单独核对第 21 号描述符
python3 scripts/model/prepare_resnet50_replay.py build/sc-cycle/resnet50 --package
make sc-diff SC_ARGS="--package build/sc-cycle/resnet50 --layer 21 --out build/sc-cycle/r50-21"
```

`--package` 接收含 `manifest.json`、`ddr.bin` 和 `descriptors.bin` 的图包。默认核对描述符表和镜像逐字节相同。模型使用从这些描述符解码的运行计划，在每个实际取指响应上重新核对 DDR 返回字。运行计划只含几何、地址、分块和窗口，不使用 RTL 轨迹或测量周期。重规划通过 `--policy keep|direct|cycles|balanced|traffic` 和 `--flow keep|auto|a|b` 控制，只修改输出目录中的镜像副本。

`--layer N` 从 0 开始选择一个描述符，独立运行时重新初始化 DDR，层内序号从 0 开始。此时刷新相位、行命中和轮询历史可能与整网不同。省略该参数会从图的第一个描述符连续执行。默认超时为 5 亿周期，可传 `--limit` 调整。

## 一致性判据

每个周期先稳定组合反馈，再采样上升沿前的输入、输出和控制事件，最后推进寄存器。两边各自初始化内存并以相同的 128 字节 host 突发预装镜像。预装不计入推理周期。启动拍为 0，完成拍编号为总周期，因此轨迹比总周期多一行采样。

- `make sc-cycle` 默认写入 `build/sc-cycle/run/hybrid.csv`，逐层统计执行周期和物理读写拍数。控制台还报告含取指的全图周期、tile 数、读写事务、写入有效字节和五项 AXI 停顿计数。
- `make sc-diff` 用[独立探针](../sim/systemc/cycle/reference.sv)生成 `build/sc-cycle/diff/reference.trace`，再单独运行混合模型并生成 `hybrid.trace`。[比较器](../sim/systemc/cycle/run_cycle.py)逐行核对，任何字段或轨迹长度不一致都会返回失败，并报告首个不同周期及信号的 RTL/SystemC 值。
- 每拍比较 AXI 五通道的 valid/ready、有效地址与突发长度、RLAST、WLAST 和 WSTRB，以及 iDMA 逻辑请求地址、长度、请求接受、流传输与响应。还比较层发射和完成、CBUF 发射、调度器启停、A/B 装载接受及完成、矩阵启动和 M/N/K 索引、核心完成、PSUM 读写使能、结果退休、busy 与 done。无效载荷字段置零再比较。
- 单独运行可用 `--trace` 保存逐拍文本。每百万拍每个程序约产生 35–45 MB，建议全网探索关闭轨迹，逐拍核对时优先选层。复用轨迹需保持图包、调度、时钟与内存配置相同。

## 验证范围

回归在默认 V22 上运行，阵列为 4×4，K 分块 256，A/B 各两个 bank，复用组 4，CBUF 为 16×4096 B，写请求在途上限 4。五层图还通过原有 `scripts/model/benchmark_memory.py --workload smoke --dma idma --modes litedram64` 独立校验了逐层周期、AXI 读写量和停顿计数。

| 工作负载 | 周期 | 物理读拍 | 物理写拍 | 逐拍对照 |
| --- | ---: | ---: | ---: | --- |
| 五层 K288，保留调度 | 82,414 | 24,941 | 907 | 通过 |
| ResNet-8，14 层直读 | 1,548,641 | 520,789 | 25,108 | 通过 |
| 同一 ResNet-8，cycles + auto | 1,081,332 | 61,719 | 25,108 | 通过 |
| ResNet-50，单独运行第 21 号描述符 | 8,176,604 | 87,184 | 25,088 | 通过 |

完整 ResNet-50 回放使用同一组 72 条描述符，关闭轨迹输出。混合模型含 DDR 预装耗时 1,103.644 秒，共 311,942,546 周期。各层周期、全网总周期和 AXI 传输统计均与 V22 归档相符。这次整网运行未逐拍比较信号。快速模型运行五次的仿真耗时中位数为 90.356 毫秒，估算周期偏差为 −0.234%。详见[实测摘要](reference/resnet50_systemc_summary.json)和[逐层对照](reference/resnet50_systemc_layers.csv)。

在本工作区用相同的 ResNet-8 缓存调度和 DDR 镜像测量两个已编译程序。关闭逐拍文本，包含程序启动和 DDR 预装，各运行三次。SystemC 混合程序的中位耗时为 4.40 秒，完整 NPU RTL 对照程序为 7.77 秒，约加速 1.77 倍。此结果只适用于这组输入、机器和工具版本，不代表整网 ResNet-50 的加速比。

[定向回归](../sim/systemc/cycle/test_cycle.py)另覆盖跨层轮询、矩阵尾块、多 K 的 A/B 驻留、四种 CBUF 模式、双槽预取、跨页、非对齐与独立算子。上述结果只证明被测配置和输入在列出的观察点一致。

模型面向合法、静态调度、执行时序与激活数据值无关的命令。它跳过整数 MAC 和后处理数值运算，写入占位数据，保留地址、时序和字节使能。它不验证激活值、最终 DDR 内容、非法参数或故障路径，不支持融合池化、动态改写命令或任意硬件参数。数值和完整内存验证继续使用原 RTL 测试台。
