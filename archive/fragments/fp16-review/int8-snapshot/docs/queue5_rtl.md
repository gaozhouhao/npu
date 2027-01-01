# QUEUE 5 的 4×4 DOT4 RTL

本目标在六端口路由器分支上使用 [QUEUE 5 文件清单](../sim/filelists/queue5.f)，顶层为 `npu_top`。`PE_STAGES=1` 沿用 SC 的单拍算术。`make perf` 和 `make program-check` 仍选择原有的 64 位目标。编译器继续使用原有 QUEUE 5 编码和内存布局。

## 一次 MATRIX 的路径

1. `queue5_dispatch` 读取 32 字节指令和计算配置。七个任务队列各有两个槽，每拍发射至多一项。编译器给出事件依赖。硬件检查完成位、队列和端口占用。MATRIX 和 ADD 各有完成口。LOAD、STORE、TRANS 共用一个活动搬运上下文。
2. `queue5_fabric` 连接 DDR、L1M 和 TRANS。DDR AXI 及交换机载荷为 256 位。交换机每个交叉点深度为 4，320 位信封包含载荷、字节掩码、状态和保留位。L1M 用 256 个 4 KiB 单端口 Bank，同 Bank 读优先。TRANS 采用两个 1 KiB 槽。P1 支持整拍操作数，P2、P3 和量化结果通路保留 64 位接口，在交换机边界拆包或合并。
3. `queue5_scheduler` 执行 MATRIX 的 M、N、K 循环、尾块、驻留组和预取。A、B 各有两个 4 KiB 槽。计算时每拍各读四组 32 位数据。P1 的 DOT16 GEMV 复用两侧 SRAM，与 MATRIX 互斥。旧版 DOT8 留作模式 0。
4. `gemm_tile_compute` 在同步读回后屏蔽最后不足四个 K 元素的字节，再按行列错拍。结果按原有的四个 C/PSUM Bank 和写回路径处理。改变 PE 深度不改变 SRAM 的读地址、数据格式或行列间距。

## 流水线

| PE_STAGES | 第一级 | 第二级 | 第三级 | K=256 的核心拍数 |
|---|---|---|---|---:|
| 1 | 乘法、规约、累加 | | | 77 |
| 2 | 乘法 | 规约、累加 | | 78 |
| 3 | 乘法 | 规约 | 累加 | 79 |

每个 PE 含四个有符号 INT8 乘法器，两级加法树依次用 17 位和 18 位，最后符号扩展到 INT32 累加。四项 `(-128) × (-128)` 的总和是 65,536，17 位有符号数会溢出。当前仅处理整数。FP16、BF16 的指数、对阶、舍入和异常处理留待后续设计。

每个 PE 每拍仍向下一个 PE 转发一个向量，最长路径为 6 跳。算术流水只增加 `PE_STAGES − 1` 拍排空时间。独立小块从接收 start 到 done 含首尾共 `ceil(K/4) + 13 + PE_STAGES − 1` 拍，条件是清零并写回四行。跳过清零减一拍，跳过本地写回减四拍。核心计数不含另外的搬运、外部 PSUM 规约或 DDR 写回。

## 验证与综合入口

在项目根目录运行以下命令。`queue5-check` 用 Verilator 检查顶层和 260 个小块，覆盖 K=1 到 256、有符号边界、填充、跨 K 累加、槽切换和三种流水深度。

```bash
make queue5-check
make queue5-synth-tile
make queue5-synth-top PE_STAGES=3
```

后两条使用 sv2v 和 Yosys，保留推断存储器。计算块检查 64 个有符号 8×8 乘法器、64 个 32×64 操作数 SRAM 和 4 个 4×128 结果 SRAM。顶层脚本在构建目录将 AXI 包内的一个局部类型别名提到包作用域以兼容 sv2v，展开 iDMA 通道后消去未连接到 NPU 的反向响应。iDMA 本地封装将没有输入端口的请求 USER 字段显式接零。

`queue5-synth-tile` 还会单独运行 Yosys 的 `synth -noabc` 和 `ltp -noff`，记录单个 DOT4 PE 的最长组合路径。Yosys 0.52 下，单级为 41 层，路径从输入到累加器。两级为 26 层，从乘积寄存器到累加器。三级为 24 层，从输入到乘积寄存器。两级相对单级每个 PE 多 65 位寄存器，三级再多 19 位，包含有效位。不同逻辑门和布线的延迟不同，不能由层数比例推算频率。

有 Design Compiler 和项目对应工艺库时，可用 `make queue5-pe-dc PE_STAGES=1`、`make queue5-pe-dc PE_STAGES=2` 和 `make queue5-pe-dc PE_STAGES=3` 分目录比较单个 PE 的面积和时序。沿用 `constraints/gemm_pe.sdc`。这些命令需要在有库的机器上执行。顶层 L1M 仍需匹配带字节使能的 SRAM 宏。通用结构检查无法给出芯片频率、面积或功耗。

### 同一份程序比较 SC 与 RTL

按 [SC 说明](../sim/systemc/README.md) 生成 DDR3 x32 的 LiteDRAM 仿真核。将 `CORE_DIR` 设为生成目录，确保 SystemC、Verilator 和 Python 依赖可用。以下内存参数用于短回归。

```bash
core="$CORE_DIR/gateware/litedram_core.v"
SC_EVENTS=1 SC_PE_SIZE=4 SC_DOT_LANES=4 SC_BUS_BITS=256 LOCKSTEP=0 \
    bash sim/systemc/build.sh build/sc-q5 "$core" 655360 65536
PYTHONPATH="$PWD/compiler:$PWD/sim/systemc/tests" python3 sim/systemc/tests/mesh_dot4.py \
    build/sc-q5/Vgraph_model_npu_tb --out build/q5-input
for n in 1 2 3; do
    PE_STAGES=$n bash sim/queue5_build.sh "build/q5-rtl$n" "$core" 655360 65536
    python3 sim/queue5_compare.py "build/q5-rtl$n/Vgraph_model_npu_tb" build/q5-input \
        --out "build/q5-result$n" --stages "$n"
done
```

RTL 编译只引用 SystemVerilog 设计文件。脚本复用 SC 环境中生成的主机、LiteDRAM 和检查器。单级比较程序计算起点、搬运完成时刻、核心及访存计数、总周期和最终 DDR。多级比较每次 MATRIX 启动对应的额外核心周期、各配置结果及完整 DDR。整机检查覆盖这些可观测点，未对每一根内部信号做形式等价证明。

## 实测范围

[19 个短程序的逐项数据](reference/queue5_rtl_cycles.csv)共含 25 个配置和 671 次计算块启动。16 个用例采用改动前保存的 SC 日志，另外 3 个补测 TRANS 的同 Bank、跨 Bank、转置和补零。单级 RTL 的各项总周期与 SC 一致。两级和三级的 25 个配置及最终 DDR 也一致。相对单级，两级核心增加 671 拍，三级增加 1,342 拍。19 个程序总周期之和从 61,976 分别变为 62,251 和 62,580，增加 275 和 604 拍。双分支核心忙时间为 2,688、2,816 和 2,944 拍，三个版本的总周期均为 6,494 拍。

| 用例 | 单级总周期 | 两级总周期 | 三级总周期 |
|---|---:|---:|---:|
| A 驻留 | 12,445 | 12,548 | 12,702 |
| B 驻留 | 8,503 | 8,569 | 8,638 |
| 双分支 | 6,494 | 6,494 | 6,494 |

CSV 中的持平频率增幅按 `对应流水深度的周期 ÷ 单级周期 − 1` 计算，仅适用于对应程序和固定的各模块相对时延。以 A 驻留为例，相对单级，两级需要约 0.83% 的频率增益才能抵消额外周期，三级需要约 2.07%。综合时应同时看整条数据通路，PE 外的控制、路由和存储器路径也可能限制频率。

历史 SC 的 ResNet-50 使用合成 INT8 权重和输入，72 层，77 个配置，146 条指令。仿真耗时 1,255.46 秒，模型共 101,099,130 拍。含 GEMV 的等效 PE 利用率为 61.0208%，仅计矩阵阵列有效 MAC 为 60.9891%。历史日志累计 1,280,640 次 MATRIX 计算块启动。保持分块和执行次数时，两级和三级分别增加 1,280,640 和 2,561,280 拍核心忙时间。这些周期可以与访存重叠。没有重跑整网，短程序数据不能外推为整网加速比。
