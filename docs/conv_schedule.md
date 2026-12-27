# 卷积分块与驻留策略联合调度

编译器为每个 Conv 描述符选一次方案。运行时仍由原有 64 字节描述符驱动，复用 [CBUF](conv_buf.md) 和阵列内的 A/B 双缓冲。未开启 `--conv-buf` 或 `CONV_BUF=1` 时保留原有直读路径。

## 如何选择策略

| `--conv-buf-policy` | 选择规则 | 适用场景 |
|---|---|---|
| `cycles` | 同时评估直读和 CBUF。预估周期相近时优先选外部读取量较小的方案 | 开启 CBUF 后的默认策略，优先降低延迟 |
| `balanced` | 在可行的 CBUF 候选中，先最小化 A+B 搬运字节，再最小化预估周期 | 带宽受限，或 DDR 与其他主设备共享 |
| `traffic` | 沿用整层驻留方式及原有 CBUF 字节数排序和并列处理规则 | 复现历史编译结果 |

三种策略在没有合法 CBUF 分块时都沿用原始直读描述符。表中的字节数只计输入和权重，整网读拍统计还包括描述符和量化参数。启用 `balanced` 仍可能因引擎调用次数变化而多读一些参数。

```bash
make resnet8-model MODEL=build/unify/model.tflite CONV_BUF=1 CONV_BUF_POLICY=cycles
make resnet50-model CONV_BUF=1 CONV_BUF_POLICY=balanced
```

ONNX 的 `compiler/compile_onnx.py` 和 TFLite 的 `scripts/model/optimize_dataflow.py` 都接受 `--conv-buf --conv-buf-policy cycles`。用 `--dataflow a` 或 `--dataflow b` 指定可复用的操作数。V21 对非融合的多 K 块也开放 B 驻留，分组在每条 CBUF 子命令内重新开始。融合池化只允许整图、全部权重驻留或直读，保留原池化参数和驻留标志。

ONNX 生成的 `manifest.json` 将调度结果放在 `conv_schedule.layers` 下，以描述符序号为键。TFLite 包把结果保存在对应层的 `conv_buf` 中。模式 0 表示直读。周期模型给出的 `estimated_cycles`、`estimated_read_bytes` 只供编译和分析使用。没有合法分块而直接回退时不提供这些估计值。

## 成本如何计算

[候选生成器和成本模型](../compiler/conv_buf.py) 枚举现有硬件支持的 Bank 划分、输出行数、输出通道组、循环顺序和权重预取。单 K 块会对每个候选分别评估合法的阵列驻留方式。多 K 块的自动策略先确定分块，再用相同分块比较 A 和 B。外层权重组循环 `weight_outer` 控制 DDR 到 CBUF 的复用，内层 B 驻留控制 CBUF 到计算阵列的复用，两者可分别选择。

1. 按每个高度块的实际空间位置数，分别向上取整得到 M tile 数。每个通道组重新计算 N tile 和 A 复用次数。末块按剩余尺寸计算。例如，输出宽为 14 时，4 行 PE 处理一行需要 4 个 tile，连续处理两行只需 7 个 tile。
2. 按卷积核、步幅和边界计算有效输入。读取器按连续地址段传输，在本地[并行补零](module_interfaces.md#conv_patch_reader)，每次最多补 8 字节。初选分块时仍按每个补零字节一拍保守估计，以保持历史分块可比。实际节省受连续长度、K 分块、核行边界和权重读取重叠影响。
3. 估算阵列运行、波前排空、PSUM 和写回开销。驻留操作数的物理 bank 在最后一个消费者完成后才释放。模型将另一侧的搬运与计算取较大值，再加上驻留侧的装载时间。初选分块的 `estimated_cycles` 保留原有保守估计，可能高估双 bank 驻留的耗时。
4. 加上引擎重启和外部装载。CBUF 装载按对齐后的 64 位拍数和实际 Burst 数计算，考虑 4 KiB 分界及环形窗口重叠。双槽预取仍要支付第一组权重的装载成本。

模型针对当前 4×4 INT8 阵列和同步存储读口估算，不逐拍模拟仲裁。ONNX 配置文件可用 `conv_ddr_read_latency` 设置读首拍等待周期，默认 20。默认 `conv_buf_cycle_slack_pct=7` 让 `cycles` 在最快估算值上浮 7% 的范围内优先减少读取。这是调度偏好，不能保证实测误差。设为 0 可严格按预估周期排序。直读的非对齐访问、页边界拆分、流水竞争和末组预取开销均为近似值。

## V21 多 K 块的驻留选择

在一条非融合子命令内，记 M、N、K 的块数为 `Mt`、`Nt`、`Kt`，每组最多容纳 `G` 个输出 tile。下表统计从 DDR 或 CBUF 装入操作数 bank 的次数。CBUF 已驻留的数据即使重复装入 bank，也不必重新从 DDR 读。

| 策略 | A 装载次数 | B 装载次数 |
|---|---:|---:|
| A 驻留 | `Mt × ceil(Nt/G) × Kt` | `Mt × Nt × Kt` |
| B 驻留 | `Mt × Nt × Kt` | `Nt × ceil(Mt/G) × Kt` |

`graph_compiler.select_dataflow` 对普通矩阵按上表比较总装载次数，平局保留原策略。卷积还需要考虑窗口采样、末块、计算重叠和写回。使用 `cycles` 或 `balanced` 自动选择时，编译器在选定的高度块和输出通道组上分别估算两种驻留的周期。第二轮估算考虑每拍最多 8 字节补零，以及双 bank 在当前组最后一次计算期间[预取下一块](architecture.md#四类缓存的生命周期)的时间。

`grouped_a_cycles` 和 `grouped_b_cycles` 记录第二轮的两项估算。B 预计节省超过 4% 才切换，给仲裁、部分和更新和写回等待留出余量。这个阈值是调度偏好，和分块初选的 7% 容差分别使用。若子命令只有一个 N tile，原 A 策略直接在 PE 中累加，切换到 B 虽能减少权重装载，但需要在多个 M tile 间保存部分和。

## 复现整网比较

在仓库根目录使用 Python 3、NumPy 和 Verilator。以下流程在新的输出目录生成合成权重回放包，执行原策略和两种新策略，逐层对照整数参考并检查 DDR 全量快照。使用已有回放包时跳过生成步骤。

```bash
export CONV_BUF_OUT=build/conv-schedule-replay
make conv-buf-build VERILATOR=verilator-cli CONV_BUF_OUT="$CONV_BUF_OUT"
python scripts/model/prepare_resnet50_replay.py "$CONV_BUF_OUT/r50-model"
python scripts/model/benchmark_conv_buf.py resnet50:traffic:balanced:cycles
python scripts/analysis/report_conv_buf.py "$CONV_BUF_OUT" resnet50:balanced:cycles --baseline traffic
```

## RTL 实测结果

三组测试使用同一个 Verilator 5.38 C++ 仿真程序、4×4 PE、64 KiB CBUF 和已支持 Burst 的 ADD 引擎。DDR 读首拍延迟为 20 周期，写响应无额外延迟。AXI 读拍宽 64 位，写拍宽 32 位。基线沿用此前同版 RTL 的回放记录，已复核 `traffic` 重新生成的输入镜像与原记录逐字节相同。

### ResNet-50

按存档的拓扑和地址布局重建 72 条命令。基础描述符的 SHA-256 与存档一致，合成 INT8 权重和输入的随机种子均为 8。测试用于比较周期和访存，不能评价预训练模型的分类精度。三组均通过 72 层整数参考校验和性能计数器检查。除描述符区以外，三组输入镜像和最终 DDR 快照分别逐字节一致。

| 策略 | 整网周期 | 同频加速比 | 有效 PE 利用率 | AXI 读拍 | AXI 写拍 |
|---|---:|---:|---:|---:|---:|
| `traffic` | 386,143,376 | 1.0000× | 63.91% | 13,905,214 | 4,209,275 |
| `balanced` | 375,372,169 | 1.0287× | 65.74% | 13,907,006 | 4,209,275 |
| `cycles` | 360,964,211 | 1.0698× | 68.36% | 29,707,384 | 4,209,275 |

有效 PE 利用率按 3,948,253,952 个有效 Conv 和 FC 乘加除以 16 和整网周期数计算。分子剔除补零，分母包含残差、池化、调度和写回。相对 `traffic`，两种新策略分别减少 2.79% 和 6.52% 的整网周期。非卷积层周期均未变化。

- `balanced` 让 15 层卷积加快，38 层持平。各层 A+B 读取字节数均保持不变。第 37、41、45、49、53、57 层改用更小的输出通道组，增加的参数读取合计 1,792 拍。第 0 层保持 37 行分块，阵列由 B 驻留改为 A 驻留，单层节省 2,301,623 周期。
- `cycles` 让 21 层卷积加快，32 层持平。与 `balanced` 的选择只相差 6 层。第 33、35 层改变分块，减少空间尾块引入的无效计算。第 58、60、63、67 层的输出空间只有 7×7，直接读 DDR 可减少 CBUF 分组和重复启动开销。这 4 层合计节省 11,787,779 周期，多读 15,509,166 拍，占全部新增读拍的 98% 以上。在多个主设备争用 DDR 或读延迟更高的系统上，应重新测量两种策略。

[53 层卷积明细](reference/conv_schedule_resnet50.csv) 的 `index` 为从 0 开始的整网描述符序号。`cycle_policy` 对应 `cycles`，`prediction` 为该方案的周期估计，`saved` 为相对 `traffic` 实测节省的周期。`flow` 记录描述符驻留标志，当子命令只包含一个 N tile 时，硬件会关闭多 K 块 PSUM 复用。直读的 `mode` 和两个 CBUF 分块尺寸均记为 0。两种新策略所选方案在这 53 层上的平均绝对百分比误差均小于 0.7%，最大误差低于 3.96%。该误差仅描述本次回放。

### ResNet-8

两组输入分别通过所有 14 层校验。两种新策略均从 1,283,968 周期降至 1,225,987 周期，同频加速 1.0473×。按 11,574,592 个有效乘加计算，整网 PE 利用率由 56.34% 提高至 59.01%。三组策略的 AXI 读写拍数均为 62,231 和 28,700。
