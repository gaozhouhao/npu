# Queue 5 的 FP16 与 VAE 功能恢复版

## 版本与边界

基点为 `explore/flexcross-program` 的 `d2f78035d58b7c495c086f0ab002cc66a12d2a98`。此提交本身使用较早的存储通路。旧版 Queue 5 和 FP16 还包含未提交改动。此次从早期工具输出、差分和文件副本中找回可核对的部分，重建部分连接，再将 VAE 接入恢复版。缺少历史完整压缩包和最终源码树的校验值，无法断言与当时的源码或时序完全相同。

| 部分 | 恢复情况 |
|---|---|
| PE 与计算阵列 | 找回 INT8 DOT4 / FP16 DOT2 的 PE、FP32 打包和加法、SystemC 独立参考运算。依据 INT8 阵列恢复 FP16 引脚和排空控制 |
| 数据通路 | 找回 iDMA、共享 SRAM、L1M、TRANS 和部分 fabric。接入原有六端口 FlexCross IP，重建原生读写接口。 P3 使用完整 256 位 |
| 调度 | 找回 Queue 5 分发器、MATRIX 调度器和驻留控制。重新接入取指、执行和回写。当前顶层串行占用共享通路，保留单个 MATRIX 内的预取 |
| 编译器 | 旧快照中 target、onnx_frontend、reference_int8、conv_buf 可匹配历史 Git 对象前缀。另有完整的 FP16 程序生成器及事件编码。部分图编译、驻留代价估计和校验由片段重建 |
| VAE | 沿用本次 VAE 的运算与缓冲控制，修改编译输出和描述符校验。地址最高位标记 L1M。按实际字节数访问，尾拍支持四字节粒度 |
| 尚缺 | 原始 npu_top 连接、queue5_ports、queue5_switch、完整 SC 前端和构建链。卷积、池化、GEMV 未接入恢复顶层，拒绝这些程序。历史并行性能应使用原始版本另行验证 |

独立入口为 `rtl/queue5_recovery_top.sv`，RTL 文件清单为 `sim/filelists/queue5.f`。默认 `npu_top` 仍是旧版入口。请勿将本目录的仿真周期计入旧版性能序列。

## 数据通路

| 接口 | 实际含义 |
|---|---|
| P0 | PULP iDMA，AXI 256 位，32 位写掩码。仿真使用 LiteDRAM DDR3 x32，控制器内部 256 位 |
| P1 | 4×4 阵列，每个 PE 每拍 4 个 INT8 乘积或 2 个 FP16 乘积。A、B SRAM 各读 128 位 |
| P2 | 恢复顶层用于程序取指、配置和空闲时的测试主机读写 |
| P3 | VAE 每拍可传输 32 字节。4 个 64 位 Slice，峰值每拍 16 路 INT8 或 8 路 FP16 |
| P4 | 1 MiB L1M，共 256 个 4 KiB 单端口 Bank，每个字 256 位，支持跨行拼接 |
| P5 | TRANS，两个 1 KiB 暂存槽 |

交换机每个端口的载荷为 256 位。320 位内部总线还包含 32 位字节掩码和状态、预留字段，路由、握手、包尾独立。VAE 每个二元 Slice 消耗 A、B 各 32 位，两个输入就绪后发射。等宽运算每拍生成 128 位结果，合并两次后写出。缓冲区中的装载、运算、写回可重叠。单次发射的峰值不能代表持续端到端吞吐。

MATRIX 的 FP16 标志为 flags[8]。K 和行距按字节编码，每个 K 块最多 256 字节。单个 PE 用 88 位定点格式精确累加每块内的有限乘积，最后按行转为 FP32。跨 K 块使用 FP32 相加。SC 的数学模型独立计算块内精确结果，L1M 使用 SystemC 存储，VAE 使用独立的 C++ 运算模型。两条仿真共用调度、交换机、iDMA 和 LiteDRAM。SC 与 RTL 对拍不属于两份独立的整机实现。

## VAE 指令

`compiler/vae.py` 支持 Python 图接口 `compile_vae(inputs, tasks)` 和命令行 `python compiler/vae.py graph.json --out build/vector`。文件开头有 JSON 样例。输入是小端的 INT8 或 IEEE binary16 原始数据。编译器生成程序、DDR 镜像及包含分配地址和依赖掩码的 JSON 清单。原残差 ADD 的 flags=0 或 1 继续有效。使用新描述符时，目标配置为 `vae256=True`。

程序指令为 I_ADD，配置描述符为 OP_ADD=5。m 为元素数，须大于零且是 4 的倍数。地址按 4 字节对齐。无用的 B 和参数地址填零。输入输出范围和事件依赖按各自数据类型的字节数计算。最高地址位表示 L1M。参数在 DDR，主接口自动分配 DDR 张量。可以用 `descriptor()` 显式指定 L1M 张量。

| flags[5:1] | 运算 | 规则 |
|---|---|---|
| 0、1 | add、sub | (A−za)×ma ± (B−zb)×mb |
| 2 | mul | (A−za)×(B−zb)×ma |
| 3、4 | max、min | 原始有符号 INT8 比较，输入须同尺度 |
| 5、6、7 | relu、clamp、abs | 以零为下界、限制至 [za,zb]、饱和绝对值 |
| 8 | requant | (A−za)×ma |
| 9、10、11 | fadd、fsub、fmul | FP16 加、减、乘，输出 FP16 |
| 12、13 | to_i8、to_f16 | FP16 向零截断并饱和，或 INT8 精确转半精度 |
| 14 | quant | 对 A×ma×2^(−shift) 就近舍入，平局取偶，加 zc 并饱和 |
| 15 | dequant | 将 (A−za)×ma×2^(−shift) 舍入为 FP16 |

参数块为六个小端 32 位字，依次为 za、zb、zc、ma、mb、shift。零点为有符号 INT8，倍率为非负 31 位整数，shift 范围为 0 到 62。0、1、2、8 的表中结果统一右移 shift 位，平局远离零，随后加 zc。仅这四种允许 flags[0] 开启以 zc 为下界的 ReLU，最终饱和至 INT8。浮点结果采用就近舍入、平局取偶，支持次正规数、无穷和带符号零，NaN 规范化为 0x7e00。NaN 转整数时输出 0，量化时输出 zc。

## 复现

在仓库根目录，准备好 Verilator、SystemC、Python 3.11 和 NumPy。生成仿真 DDR 还需 `sim/litedram/requirements.txt` 中锁定的依赖。支持通过环境变量指定 `PYTHON`、`DDR_PYTHON`、`VERILATOR`、`SYSTEMC_INCLUDE` 和 `SYSTEMC_LIBDIR`。已有 256 位 LiteDRAM 仿真核时可设置 `QUEUE5_CORE`。

```sh
make queue5-recovery-check
```

此目标只运行编译器单测、VAE 接口测试和短程序。默认目录为 `build/queue5-recovery`。短程序使用同一批 DDR 镜像，按字节核对全部写回区域和未修改的地址，并比较周期及端口拍数。每个程序开始前复位 NPU 并重新加载镜像。回归中的 `vae_matrix` 通过 LOAD 把输入和权重从 DDR 送入 L1M，P3 转 FP16，P1 读取后执行 DOT2，写回 DDR 的值应为 −2.0。`vae_high` 覆盖 L1M 的最后两个 Bank 和 DDR 4 KiB 边界。`mixed_header` 在标量重量化头之后写入非零字节，用于发现多读和错误零点。

本轮没有运行整网，也没有做综合或时序签核。构建使用 Verilator 的非致命警告选项。第三方 iDMA、LiteDRAM 和恢复后的握手路径存在警告，包括 UNOPTFLAT。功能测试通过不能替代对组合路径的时序检查。
