# VAE 归约、广播与 ResNet-50 验证

当前架构为 Queue 5、4×4 PE、INT8 DOT4 / FP16 DOT2、256 位 DDR 接口、六端口 Crossbar 和 1 MiB L1M。编译器把一行稳定 Softmax 展开为 6 条 VAE 指令。具体的标量布局、舍入规则和指令编码见[数据通路说明](queue5-recovery.md)。

| 实验 | 模型与精度 | 可以验证的内容 |
|---|---|---|
| 预训练模型逐层执行 | 1000 类 ImageNet，FP16 输入和权重，块间 FP32 累加 | 真实图片上的分类分数、概率和指令数值。主机衔接部分算子 |
| 预训练模型逐层 SC 重放 | 使用前一步记录的输入，54 个 MATRIX、16 个 VAE 残差、1 个 Softmax 程序 | 逐个核对写回并统计独立程序的周期，主机部分不计时 |
| 真实 Softmax | 预训练模型给出的 1000 个 FP16 分类分数 | 同一输入下 SC、RTL 与两份指令参考的输出，包含 iDMA 和 LiteDRAM 时序 |
| 连续整网 | 1001 类、种子 8 合成权重，INT8 主干和 FP16 Softmax | 一次启动至完成的 SC 周期、逐任务写回、整网 DDR 比对。采用流接口 DDR |

## 真实模型的数值结果

模型使用 [torchvision ResNet50_Weights.IMAGENET1K_V2](https://pytorch.org/vision/stable/models/generated/torchvision.models.resnet50.html)，输入是 [PyTorch Hub 的 dog.jpg](https://github.com/pytorch/hub/blob/master/images/dog.jpg)，沿用官方预处理并裁成 224×224。输入及权重校验值见[数值报告](reference/queue5-vae-reduction/imagenet.json)。

- 53 个卷积和 1 个全连接均编译为 FP16 MATRIX，16 个残差相加编译为 VAE FADD，共 4,089,184,256 个逻辑矩阵 MAC。各层指令和输入输出摘要见[逐层记录](reference/queue5-vae-reduction/imagenet-layers.csv)。
- 主机负责预处理、折叠 BN、卷积展开成矩阵、将矩阵的 FP32 输出转回 FP16、ReLU、MaxPool 和全局平均池化。每层单独生成镜像并执行描述符，最后接上 6 条 VAE 指令。此结果无单一的全网 FP16 周期数。
- 每个 K 块至多包含 128 项乘积。功能模型在可以证明所有部分和均落在有符号 64 位范围内时，使用 NumPy 整数运算。其余情况沿用任意精度整数和特殊值处理。每块末尾舍入到 FP32，再按 K 块顺序累加。偏置通过多一项乘积计入，逻辑 MAC 统计排除该项。
- [任意精度交叉校验](reference/queue5-vae-reduction/dot2-crosscheck.csv)使用原始的整数内核重算 54 个矩阵任务，主机以 FP16 计算残差。54 份指令、输入镜像和 11,114,984 个 FP32 输出的摘要全部一致，最终 1000 个 FP16 分类分数也逐字节一致。另在每个残差节点直接核对了 VAE FADD 与 PyTorch 同精度加法，共 5,519,360 个元素。
- 1000 个原始分类分数相对 PyTorch FP32 的平均绝对误差为 0.00095782，最大绝对误差为 0.01614738。VAE 概率和为 1.00013196。固定相同的 FP16 输入与 FP64 Softmax 比较，最大绝对误差为 0.00004873。与包含前面所有层差异的 FP32 模型概率相比，最大绝对误差为 0.00059394。

前五名的类别和顺序均一致，见[全部 1000 类概率](reference/queue5-vae-reduction/probabilities.csv)。单张图片只能验证此样例的一致性。

| 类别 | 类别编号 | FP32 模型概率 | VAE FP16 概率 |
|---|---:|---:|---:|
| Samoyed | 258 | 43.6629% | 43.6035% |
| white wolf | 270 | 2.1087% | 2.0920% |
| Pomeranian | 259 | 1.3244% | 1.3481% |
| Great Pyrenees | 257 | 0.7955% | 0.7927% |
| Eskimo dog | 248 | 0.5942% | 0.5936% |

## 预训练模型的逐程序 SC 周期

以功能运行中每个算子的真实输入作为其 DDR 初值，重放 71 个独立程序，共 76 个计算任务。逐任务核对原始输出，再逐程序比对最终 DDR，累计核对 172,871,232 字节。所有程序均单独取指、启动和退出。指标按 4×4 DOT2 的峰值 32 MAC/拍计算，分子为不含偏置与填充的有效 MATRIX MAC。

| 运算 | 程序数 | 周期合计 | 周期占比 | 有效 PE 利用率 |
|---|---:|---:|---:|---:|
| 7×7 卷积 | 1 | 6,824,075 | 3.378% | 54.0430% |
| 1×1 卷积 | 36 | 111,159,071 | 55.028% | 59.5834% |
| 3×3 卷积 | 16 | 82,541,349 | 40.861% | 70.0288% |
| 全连接 | 1 | 356,042 | 0.176% | 17.9754% |
| VAE 残差 | 16 | 1,122,256 | 0.556% | — |
| Softmax | 1 | 3,517 | 0.002% | — |
| 已下放的部分合计 | 71 | 202,006,310 | 100.000% | 63.2589% |

以上合计不含主机算子和程序间数据转换，不能用作端到端 FP16 延迟，也不能据此与下面的 INT8 连续程序计算加速比。详见[逐程序周期](reference/queue5-vae-reduction/imagenet-cycles.csv)、[按算子汇总](reference/queue5-vae-reduction/imagenet-groups.json)和[Softmax 内部任务](reference/queue5-vae-reduction/imagenet-softmax.csv)。

## 两种内存模型的周期口径

真实全连接层在 SC 下以独立程序运行，输入 [1, 2048]，权重 [1000, 2048]。单行输入最多利用 4×4 阵列的一行，有效峰值上限为 25%。共 356,042 拍，包含 256,250 拍阵列输入。按 2,048,000 ÷ (32 × 356,042) 计算，有效 PE 利用率为 17.9754%。[仿真记录](reference/queue5-vae-reduction/fc.log)保留了校验信息，所有 4000 字节的 FP32 输出均一致。

[29 组短程序](reference/queue5-vae-reduction/short.csv)在 SC 和 RTL 的每条记录中，DDR 镜像均逐字节匹配两份参考，周期和端口计数也一致。下面是三个 Softmax 程序。包含访存的整段周期会随批次前面程序的 DDR 状态改变。

| 程序 | 元素 | VAE 指令 | 周期 |
|---|---:|---:|---:|
| vae_softmax | 132 | 6 | 1085 |
| vae_imagenet_softmax | 1000 | 6 | 4553 |
| vae_resnet50_softmax | 1001，补至 1004 | 8 | 4947 |

前两个程序通过通用编译器分配 DDR 中间张量。第三个程序以原合成模型的分类结果为输入，额外执行反量化和尾部掩码。L1M 内的两个 2016 字节工作区和两个 8 字节标量槽共使用 4048 字节。INT8 分类槽内的尾部 3 字节不保证为零。统一按示例尺度 1/16 反量化后，在末 3 个位置加负无穷，最终 3 个无效概率均为零。有效概率和 0.99943960，相对相同输入的 FP64 概率最大绝对误差为 0.00005341。

## 连续整网的增量

这组沿用种子 8、1001 个分类、合成权重的基准，均以流接口 DDR 运行。主干使用 INT8 DOT4 和 GEMV。有效 PE 利用率按 4,087,136,256 个 MATRIX MAC 除以 64 和整网周期计算，GEMV 与 VAE 的运算不计入分子。两组的前 77 个任务逐条对比，启动、结束、写回字节数和逻辑 MAC 完全相同，分类输出的 SHA-256 也相同。

| 程序 | 指令 | 计算任务 | 整网周期 | 有效 PE 利用率 |
|---|---:|---:|---:|---:|
| [原始程序](reference/queue5-resnet50-vae/summary.json) | 143 | 77 | 103,304,689 | 61.8186% |
| [加 FP16 Softmax](reference/queue5-vae-reduction/mixed-summary.json) | 152 | 85 | 103,308,615 | 61.8162% |

尾部增加 3,926 拍，整网周期增加 0.00380%，有效 PE 利用率下降 0.00235 个百分点。新增 DDR 读 3,836 字节、写 2,008 字节。一次启动验证 85 个任务和最终 DDR 全部 29,451,488 字节。详见[逐任务记录](reference/queue5-vae-reduction/mixed-tasks.csv)和[逐层记录](reference/queue5-vae-reduction/mixed-layers.csv)。

| 尾部操作 | 周期 |
|---|---:|
| dequant | 160 |
| fadd | 232 |
| reduce_max | 1,018 |
| fsub_scalar | 171 |
| exp | 1,100 |
| reduce_sum | 1,018 |
| recip | 20 |
| fmul_scalar | 147 |
| 指令间隔和其余开销 | 60 |

## 回归范围

编译器回归共 214 项，通过 213 项，另有 1 项未准备可选的 NVIDIA 测试模型。SC 和 RTL 的 VAE 流接口分别通过 523 条命令，其中 37 条为异常输入。测试包括超过 64 个元素的跨 Bank 归约、65,504 元素大数相消、±0、非有限数、标量广播、反压和异常后连续执行。原 Slice 的 16 种操作各验证 65,536 组向量。当前验证覆盖数值和周期，尚未做本次改动的面积、时序或功耗综合。

## 复现

真实模型的功能验证使用 NumPy 1.26.4、PyTorch 2.7.1 CPU、torchvision 0.22.1 CPU 和 Pillow。需自行准备上游的[权重](https://download.pytorch.org/models/resnet50-11ad3fa6.pth)及图片，源码包不包含二者。以下命令在仓库根目录执行。

```sh
python scripts/model/resnet50_fp16_reference.py resnet50-11ad3fa6.pth dog.jpg \
    --out build/imagenet --export-sc build/imagenet-images
make queue5-resnet50-softmax-sc
python sim/recovery/replay_fp16.py build/imagenet-images \
    build/queue5-resnet50-softmax/model/Vqueue5_graph build/imagenet-sc --jobs 3
```

第二条命令生成并运行独立的合成 INT8 整网加 FP16 尾部。第三条命令使用相同的流接口模型验证 71 个预训练模型程序，输出逐程序的 `cycles.csv`。并发仅用于缩短主机仿真时间，周期统计仍对各程序求和。SC 的矩阵、VAE 数值由 C++ 计算。调度、事件、端口仲裁和缓冲控制与 RTL 共用。长仿真不模拟 AXI 和 DDR 刷新时序。

使用 LiteDRAM 重放全部短程序时，新建一个空的用例目录，避免残留旧镜像影响批次。

```sh
make queue5-recovery-check
python sim/recovery/vectors.py build/reduce-cases --logits-fp16 build/imagenet/logits.fp16.bin
python scripts/model/prepare_queue5_softmax.py build/queue5-resnet50-softmax/image/queue5 \
    build/reduce-replay --vectors build/reduce-cases
python sim/recovery/run.py build/reduce-cases build/queue5-recovery/sc/Vqueue5_tb \
    build/queue5-recovery/rtl/Vqueue5_tb --csv build/short.csv
```
