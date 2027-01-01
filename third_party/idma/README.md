# PULP iDMA 后端

这里收录 PULP iDMA v0.7.4 中 AXI4 与 AXI-Stream 双向传输所需的 SystemVerilog 源码。顶层为 `idma_backend_synth_rw_axi_rw_axis`。NPU 对接逻辑在 [rtl/dma](../../rtl/dma/)。

## 来源与许可证

依赖版本取自上游 [Bender.lock](https://github.com/pulp-platform/iDMA/blob/835353f842355fbfb6a4b47ba2a438a5ffbdb995/Bender.lock)。

| 上游仓库 | Git 提交 |
| --- | --- |
| [iDMA v0.7.4](https://github.com/pulp-platform/iDMA) | `835353f842355fbfb6a4b47ba2a438a5ffbdb995` |
| [axi](https://github.com/pulp-platform/axi) | `0ccc838fe06aeeb857eb83c6be9a915c4bf99566` |
| [axi_stream](https://github.com/pulp-platform/axi_stream) | `ce1547861f99ab3d8834d04aa36d2d4184a28df7` |
| [common_cells 2.0.0-beta.3](https://github.com/pulp-platform/common_cells) | `63b7c50d43e462b59506f69d341ff1e40202866d` |

源码保留上游版权及许可声明。硬件采用 [Solderpad Hardware License 0.51](LICENSE)，其中 `common_cells/include/common_cells/assertions.svh` 采用 [Apache License 2.0](LICENSE.Apache-2.0)。

## 本地整理

- `rtl/cc_*.sv` 和 `rtl/axi_pkg.sv` 分别来自 common_cells 和 axi 的 `src/`。
- `rtl/idma_pkg.sv` 来自 iDMA 的 `src/idma_pkg.sv`，在原引用位置展开了 `target/rtl/include/idma/compute.svh`。
- 四个 `rtl/idma_*_rw_axi_rw_axis.sv` 来自 iDMA 仓库已生成的 `target/rtl/`，其余 `rtl/idma_*.sv` 来自 `src/backend/`。
- 按 [pulp_defines.sv](rtl/pulp_defines.sv) 内的 `Source` 注释顺序汇集六个宏头文件，移除各模块中相应的 include 以及未用的 OBI、TileLink 和旧版寄存器宏引用。移植时去掉了行尾空格，保留上游数据通路和控制逻辑。
- 本地封装 `idma_backend_synth_rw_axi_rw_axis` 没有请求 USER 输入，显式将 `idma_req.user` 接零，避免写请求 AWUSER 悬空。NPU 不使用该旁带信号。

## 编译与接口约束

从工程根目录按 [rtl.f](rtl.f) 顺序在同一编译单元中读取各文件，无需 Bender、代码生成器或额外头文件搜索路径。以下命令在 Verilator 5.038 检查 64 位配置。上游代码包含位宽与 `UNOPTFLAT` 警告，命令保留警告并允许继续检查。

```sh
verilator --lint-only --assert -Wno-fatal \
  --top-module idma_backend_synth_rw_axi_rw_axis \
  -GDataWidth=64 -GAddrWidth=64 -GAxiIdWidth=1 \
  -GNumAxInFlight=2 -GBufferDepth=3 -f third_party/idma/rtl.f
```

- 后端要求 `NumAxInFlight` 和 `BufferDepth` 都至少为 2。本目录只包含 `EnableCompute=0`、`RAWCouplingAvail=0` 的配置所需模块。
- 上游内建错误处理只适用于 AXI 到 AXI。此处保持 `ErrorHandling=0`，由 NPU 读写通道检查 AXI 返回的 ID 和响应码。
- 写入内存时，`idma_axis_read` 按描述符长度和偏移决定有效字节。输入流每行从低字节连续排列，末拍有效字节数须与描述符一致。不能依赖输入的 TKEEP 或 TLAST 改变传输长度。
- 读取内存时，后端完成信号可先于流接口末拍握手。调用方需分别确认二者。
