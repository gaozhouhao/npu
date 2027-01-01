# NPU 交接摘要

在 `gaozhouhao/npu` 的 `main` 继续开发。先核对 `git status -sb` 和 `git log -1 --oneline`。默认 `make perf` 运行 V22 直连基准，当前研究路径是 [Queue 5](queue5-recovery.md)。两者独立保留。

- **硬件**　4×4 PE，INT8 DOT4、FP16 DOT2，FP32 累加。256 bit 六端口，P0 DDR/iDMA、P1 MATRIX/GEMV、P2 池化、P3 VAE、P4 1 MiB L1M、P5 TRANS。编译器安排事件依赖。VAE 有 4 个 Slice，支持归约、广播、指数、倒数和 6 条指令的 Softmax。
- **验证**　`make queue5-recovery-check` 检查 SC 与 RTL。长仿真用流接口 DDR，短程序用 iDMA 和 LiteDRAM。V22 用 `make sc-check` 和 `make sc-cycle-check`。
- **性能**　[合成权重连续整网](reference/queue5-vae-reduction/mixed-summary.json)使用 INT8 主干和 FP16 Softmax，103,308,615 拍，PE 61.8162%。[预训练 ResNet-50](queue5-vae-reduction.md) 的 71 个独立程序共 202,006,310 拍，已下放部分 PE 63.2589%。主机仍衔接 im2col、转换、激活和池化，尚无连续 FP16 整网周期。
- **后续设计**　先考虑 TAE 在最后一个 K 块后可选转 FP16、VAE 支持 FP16 ReLU、AAE 支持 FP16 池化、TRANS 生成窗口与填充，再编译连续程序。可编程 VPU 仍处于讨论阶段，拟研究单 Warp 和 4 个物理 Lane。S600 只作架构参考。
- **历史定位**　`eafc790` 为 V22 SystemC，`d2f7803` 为六端口 AXI64，`20bdec3` 为[旧版 VAE 适配](reference/vae256-axi64/README.md)，`51c1058` 为 Queue 5 恢复版，`bd8ff70` 为归约与 Softmax 版。`1f3d154` 的 `archive/` 仅保留旧源码片段和已退出回归的独立测试，按需用 `git show 1f3d154:archive/README.md` 查阅。
