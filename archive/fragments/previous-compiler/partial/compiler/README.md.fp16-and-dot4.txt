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
