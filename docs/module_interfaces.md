# 模块逐端口接口索引

本索引以[基础 RTL 清单](../sim/filelists/rtl.f)为准。启用 `NPU_IDMA` 时，在基础清单前依次编译[第三方 iDMA](../third_party/idma/rtl.f) 和 [NPU 适配模块](../sim/filelists/idma.f)。连接关系和时序见[架构说明](architecture.md)与 [iDMA 接口与时序](idma.md)。方括号保留参数表达式，`signed` 表示有符号数，数组维度写在单独一列。未标宽度的标量为 1 位。

时序接口采用 `clk` 上升沿。只有 `valid && ready` 或约定的请求和接受条件成立才发生传输。AXI 地址单位为字节，本地 SRAM 通常采用词或行索引，卷积缓冲的 bank 使用字节地址。

## npu_top

源码：[rtl/npu_top.sv](../rtl/npu_top.sv)

`start && !busy` 启动程序。命令握手时，`active_q` 锁存译码选出的引擎，直到整层完成后回到 `ENGINE_NONE`。卷积缓冲派发的多个子命令共用同一选择。前端只在当前引擎完成时采样其错误。

顶层按 `active_q` 直接选择 AXI32 的 AR 请求和 R 返回通路，再经 `u_axi_read_width_adapter` 转到 AXI64。只有外部读口前的 `u_axi64_arbiter` 在两路 AXI64 请求间仲裁。

| 顶层通路 | 原 DMA | 启用 `NPU_IDMA` |
|---|---|---|
| AXI32 读选择 | `ENGINE_NONE` 读描述符，GEMM 读参数，独立池化和 ADD 读各自数据及参数 | 仅描述符和 GEMM 参数，池化和 ADD 的 AXI32 请求置零 |
| `u_conv_buf` 的 AXI64 读口 | GEMM 操作数直读、卷积缓冲装载和预取 | 还接收经 `idma_read_align` 对齐的独立池化和 ADD 读请求，二者旁路缓冲阵列 |
| 外部写口 | 选中引擎的 AXI32 写经 `axi_write_width_adapter` 合并，`AXI_WRITE_WIDTH=32` 时直连 | 共用 `u_idma_write`，要求 `AXI_WRITE_WIDTH=64` |

仅定义 `NPU_PERF_ENABLE` 时提供表中的 `perf_*` 端口。

| 参数 | 类型 | 默认值/派生表达式 |
|---|---|---|
| `ADDR_WIDTH` | `int unsigned` | `64` |
| `DESC_COUNT_WIDTH` | `int unsigned` | `16` |
| `TILE_COUNT_WIDTH` | `int unsigned` | `16` |
| `ROWS` | `int unsigned` | `4` |
| `COLS` | `int unsigned` | `4` |
| `DATA_WIDTH` | `int unsigned` | `8` |
| `ACC_WIDTH` | `int unsigned` | `32` |
| `MEM_WORD_WIDTH` | `int unsigned` | `32` |
| `ID_WIDTH` | `int unsigned` | `1` |
| `K_TILE_SIZE` | `int unsigned` | `256` |
| `A_BUFFER_COUNT` | `int unsigned` | `2` |
| `B_BUFFER_COUNT` | `int unsigned` | `2` |
| `PSUM_SLOT_COUNT` | `int unsigned` | `4` |
| `A_REUSE_BLOCK_SIZE` | `int unsigned` | `4` |
| `CONV_MAX_REQUEST_BEATS` | `int unsigned` | `64` |
| `CONV_BUF_BANK_NUM` | `int unsigned` | `16` |
| `CONV_BUF_BANK_SIZE` | `int unsigned` | `4096` |
| `POOL_LINE_WORDS` | `int unsigned` | `1024` |
| `POOL_OUTPUT_FIFO_DEPTH` | `int unsigned` | `16` |
| `AXI_WRITE_WIDTH` | `int unsigned` | `64` |

| 端口 | 方向 | 数据类型/每项位宽 | 数组维度 |
|---|---|---|---|
| `clk` | 输入 | `1 位` | — |
| `reset` | 输入 | `1 位` | — |
| `start` | 输入 | `1 位` | — |
| `desc_base` | 输入 | `[63:0]` | — |
| `desc_count` | 输入 | `[DESC_COUNT_WIDTH-1:0]` | — |
| `busy` | 输出 | `1 位` | — |
| `done` | 输出 | `1 位` | — |
| `error` | 输出 | `1 位` | — |
| `acc_out` | 输出 | `signed [ACC_WIDTH-1:0]` | `[ROWS][COLS]` |
| `m_axi_arid` | 输出 | `[ID_WIDTH-1:0]` | — |
| `m_axi_araddr` | 输出 | `[ADDR_WIDTH-1:0]` | — |
| `m_axi_arlen` | 输出 | `[7:0]` | — |
| `m_axi_arsize` | 输出 | `[2:0]` | — |
| `m_axi_arburst` | 输出 | `[1:0]` | — |
| `m_axi_arvalid` | 输出 | `1 位` | — |
| `m_axi_arready` | 输入 | `1 位` | — |
| `m_axi_rid` | 输入 | `[ID_WIDTH-1:0]` | — |
| `m_axi_rdata` | 输入 | `[63:0]` | — |
| `m_axi_rresp` | 输入 | `[1:0]` | — |
| `m_axi_rlast` | 输入 | `1 位` | — |
| `m_axi_rvalid` | 输入 | `1 位` | — |
| `m_axi_rready` | 输出 | `1 位` | — |
| `m_axi_awid` | 输出 | `[ID_WIDTH-1:0]` | — |
| `m_axi_awaddr` | 输出 | `[ADDR_WIDTH-1:0]` | — |
| `m_axi_awlen` | 输出 | `[7:0]` | — |
| `m_axi_awsize` | 输出 | `[2:0]` | — |
| `m_axi_awburst` | 输出 | `[1:0]` | — |
| `m_axi_awvalid` | 输出 | `1 位` | — |
| `m_axi_awready` | 输入 | `1 位` | — |
| `m_axi_wdata` | 输出 | `[AXI_WRITE_WIDTH-1:0]` | — |
| `m_axi_wstrb` | 输出 | `[(AXI_WRITE_WIDTH/8)-1:0]` | — |
| `m_axi_wlast` | 输出 | `1 位` | — |
| `m_axi_wvalid` | 输出 | `1 位` | — |
| `m_axi_wready` | 输入 | `1 位` | — |
| `m_axi_bid` | 输入 | `[ID_WIDTH-1:0]` | — |
| `m_axi_bresp` | 输入 | `[1:0]` | — |
| `m_axi_bvalid` | 输入 | `1 位` | — |
| `m_axi_bready` | 输出 | `1 位` | — |
| `perf_total_cycles` | 输出 | `[63:0]` | — |
| `perf_executor_cycles` | 输出 | `[63:0]` | — |
| `perf_pool_cycles` | 输出 | `[63:0]` | — |
| `perf_ar_transactions` | 输出 | `[63:0]` | — |
| `perf_r_beats` | 输出 | `[63:0]` | — |
| `perf_aw_transactions` | 输出 | `[63:0]` | — |
| `perf_w_beats` | 输出 | `[63:0]` | — |
| `perf_written_bytes` | 输出 | `[63:0]` | — |
| `perf_ar_stall_cycles` | 输出 | `[63:0]` | — |
| `perf_r_wait_cycles` | 输出 | `[63:0]` | — |
| `perf_aw_stall_cycles` | 输出 | `[63:0]` | — |
| `perf_w_stall_cycles` | 输出 | `[63:0]` | — |
| `perf_b_wait_cycles` | 输出 | `[63:0]` | — |
| `perf_layer_done_pulse` | 输出 | `1 位` | — |
| `perf_completed_layer_index` | 输出 | `[31:0]` | — |
| `perf_completed_layer_opcode` | 输出 | `[7:0]` | — |
| `perf_completed_layer_cycles` | 输出 | `[63:0]` | — |
| `perf_completed_layer_executor_cycles` | 输出 | `[63:0]` | — |
| `perf_completed_layer_pool_cycles` | 输出 | `[63:0]` | — |
| `perf_completed_layer_ar` | 输出 | `[63:0]` | — |
| `perf_completed_layer_r_beats` | 输出 | `[63:0]` | — |
| `perf_completed_layer_aw` | 输出 | `[63:0]` | — |
| `perf_completed_layer_w_beats` | 输出 | `[63:0]` | — |

## gemm_tile_order

源码：[rtl/control/gemm_tile_order.sv](../rtl/control/gemm_tile_order.sv)

| 参数 | 类型 | 默认值/派生表达式 |
|---|---|---|
| `TILE_COUNT_WIDTH` | `int unsigned` | `16` |
| `ENABLE_A_REUSE` | `bit` | `1'b1` |
| `ENABLE_MULTI_K_A_REUSE` | `bit` | `1'b0` |
| `A_REUSE_BLOCK_SIZE` | `int unsigned` | `4` |

| 端口 | 方向 | 数据类型/每项位宽 | 数组维度 |
|---|---|---|---|
| `enable_multi_k_a_reuse` | 输入 | `1 位` | — |
| `enable_b_stationary` | 输入 | `1 位` | — |
| `enable_pool_channel_tiling` | 输入 | `1 位` | — |
| `m_tile_count` | 输入 | `[TILE_COUNT_WIDTH-1:0]` | — |
| `n_tile_count` | 输入 | `[TILE_COUNT_WIDTH-1:0]` | — |
| `k_tile_count` | 输入 | `[TILE_COUNT_WIDTH-1:0]` | — |
| `cursor_m` | 输入 | `[TILE_COUNT_WIDTH-1:0]` | — |
| `cursor_n` | 输入 | `[TILE_COUNT_WIDTH-1:0]` | — |
| `cursor_k` | 输入 | `[TILE_COUNT_WIDTH-1:0]` | — |
| `next_m` | 输出 | `[TILE_COUNT_WIDTH-1:0]` | — |
| `next_n` | 输出 | `[TILE_COUNT_WIDTH-1:0]` | — |
| `next_k` | 输出 | `[TILE_COUNT_WIDTH-1:0]` | — |
| `next_valid` | 输出 | `1 位` | — |
| `resident_a_valid` | 输入 | `1 位` | — |
| `resident_a_m` | 输入 | `[TILE_COUNT_WIDTH-1:0]` | — |
| `resident_a_k` | 输入 | `[TILE_COUNT_WIDTH-1:0]` | — |
| `reuse_a` | 输出 | `1 位` | — |
| `allow_new_a_load` | 输出 | `1 位` | — |
| `compute_m` | 输入 | `[TILE_COUNT_WIDTH-1:0]` | — |
| `compute_n` | 输入 | `[TILE_COUNT_WIDTH-1:0]` | — |
| `release_a` | 输出 | `1 位` | — |
| `release_b` | 输出 | `1 位` | — |
| `a_reuse_enabled` | 输出 | `1 位` | — |

## gemm_tile_scheduler

源码：[rtl/control/gemm_tile_scheduler.sv](../rtl/control/gemm_tile_scheduler.sv)

`A_BUFFER_COUNT` 与 `B_BUFFER_COUNT` 由 GEMM 引擎传入，分别对应两侧的物理 bank 数。双 bank 的 A 驻留和多 K 的 B 驻留都能在当前组最后一个消费者启动后预取下一块。当前物理 bank 在对应的 `compute_done` 与 `release_bank` 同时有效时释放。详见[操作数缓存的生命周期](architecture.md#四类缓存的生命周期)。

| 参数 | 类型 | 默认值/派生表达式 |
|---|---|---|
| `TILE_COUNT_WIDTH` | `int unsigned` | `16` |
| `K_TILE_SIZE` | `int unsigned` | `256` |
| `K_SIZE_WIDTH` | `int unsigned` | `$clog2(K_TILE_SIZE + 1)` |
| `ENABLE_MULTI_K_A_REUSE` | `bit` | `1'b0` |
| `A_REUSE_BLOCK_SIZE` | `int unsigned` | `4` |
| `A_BUFFER_COUNT` | `int unsigned` | `2` |
| `B_BUFFER_COUNT` | `int unsigned` | `2` |

| 端口 | 方向 | 数据类型/每项位宽 | 数组维度 |
|---|---|---|---|
| `clk` | 输入 | `1 位` | — |
| `reset` | 输入 | `1 位` | — |
| `start` | 输入 | `1 位` | — |
| `enable_multi_k_a_reuse` | 输入 | `1 位` | — |
| `enable_b_stationary` | 输入 | `1 位` | — |
| `enable_pool_channel_tiling` | 输入 | `1 位` | — |
| `m_tile_count` | 输入 | `[TILE_COUNT_WIDTH-1:0]` | — |
| `n_tile_count` | 输入 | `[TILE_COUNT_WIDTH-1:0]` | — |
| `k_tile_count` | 输入 | `[TILE_COUNT_WIDTH-1:0]` | — |
| `last_k_size` | 输入 | `[K_SIZE_WIDTH-1:0]` | — |
| `a_load_req` | 输出 | `1 位` | — |
| `a_load_accept` | 输入 | `1 位` | — |
| `a_load_done` | 输入 | `1 位` | — |
| `b_load_req` | 输出 | `1 位` | — |
| `b_load_accept` | 输入 | `1 位` | — |
| `b_load_done` | 输入 | `1 位` | — |
| `load_m_tile_idx` | 输出 | `[TILE_COUNT_WIDTH-1:0]` | — |
| `load_n_tile_idx` | 输出 | `[TILE_COUNT_WIDTH-1:0]` | — |
| `load_k_tile_idx` | 输出 | `[TILE_COUNT_WIDTH-1:0]` | — |
| `load_k_size` | 输出 | `[K_SIZE_WIDTH-1:0]` | — |
| `a_compute_req` | 输出 | `1 位` | — |
| `a_compute_grant` | 输入 | `1 位` | — |
| `a_compute_done` | 输出 | `1 位` | — |
| `a_release_bank` | 输出 | `1 位` | — |
| `b_compute_req` | 输出 | `1 位` | — |
| `b_compute_grant` | 输入 | `1 位` | — |
| `b_compute_done` | 输出 | `1 位` | — |
| `b_release_bank` | 输出 | `1 位` | — |
| `matrix_start` | 输出 | `1 位` | — |
| `matrix_done` | 输入 | `1 位` | — |
| `writeback_done` | 输入 | `1 位` | — |
| `clear_acc` | 输出 | `1 位` | — |
| `writeback_en` | 输出 | `1 位` | — |
| `compute_k_size` | 输出 | `[K_SIZE_WIDTH-1:0]` | — |
| `compute_m_tile_idx` | 输出 | `[TILE_COUNT_WIDTH-1:0]` | — |
| `compute_n_tile_idx` | 输出 | `[TILE_COUNT_WIDTH-1:0]` | — |
| `busy` | 输出 | `1 位` | — |
| `done` | 输出 | `1 位` | — |

## npu_command_pkg

[指令包](../rtl/control/npu_command_pkg.sv) 必须先于引用它的模块编译。`descriptor_t` 按 16 个小端 32 位字打包，字 0 位于低 32 位。外部二进制格式与 [compiler/target.py](../compiler/target.py) 的 `encode/decode` 对应。

| 字号 | 字段 | 含义 |
|---|---|---|
| 0 | `opcode`、`flags` | 低 8 位操作码，高 24 位标志 |
| 1～3 | `m/n/k` | 矩阵维度，池化 H/W/C，或 ADD 元素数及两个零 |
| 4～9 | `a_base/b_base/c_base` | 64 位字节地址，各占两个字，低字在前 |
| 10～12 | `a_stride/b_stride/c_stride` | GEMM 物理行间距，或 Conv 几何、MaxPool 补边 |
| 13～14 | `param_base` | 参数区 64 位字节地址 |
| 15 | `pool_config` | 池化窗口与步长，或带 A5 标记的 Conv 分块尺寸 |

顶层调用 `decode(cmd, ADDR_WIDTH, CONV_BUF_BANK_NUM, ROWS, COLS, K_TILE_SIZE, TILE_COUNT_WIDTH)`。返回的 `dispatch_t` 包含目标引擎、物理行间距、展开后的卷积几何和 `buffered/tile_h/oc_tile`。译码会检查保留字段、地址是否会被总线截断及卷积形状。非法命令返回 `ENGINE_NONE`，由前端在命令握手时拒绝。

- Conv 的 `flags[23:16]` 为 `0xA5` 时启用卷积缓冲。`flags[15:12]` 指定数据 bank 数，`flags[11]` 选择权重外循环，`flags[10:8]` 的 1～4 依次表示整层、切输出通道、切输出高度、两者都切。字 15 的高 16 位给出切分通道数，低 16 位给出切分高度。未切分的维度取整层大小。融合池化只允许模式 1，字 15 保留池化配置。译码在预取前检查整层分块计数、输入、权重、参数和非融合输出的地址范围，融合输出范围由 GEMM 检查。
- ADD 使用 opcode 5。`m` 指定元素数，`flags[0]` 控制 ReLU。其余标志、`n/k`、三个步长和字 15 均须为零。元素数、对齐和地址范围由 ADD 引擎检查。

## npu_command_reader

源码：[rtl/control/npu_command_reader.sv](../rtl/control/npu_command_reader.sv)

| 参数 | 类型 | 默认值/派生表达式 |
|---|---|---|
| `DESC_COUNT_WIDTH` | `int unsigned` | `16` |
| `ADDR_WIDTH` | `int unsigned` | `64` |

| 端口 | 方向 | 数据类型/每项位宽 | 数组维度 |
|---|---|---|---|
| `clk` | 输入 | `1 位` | — |
| `reset` | 输入 | `1 位` | — |
| `start` | 输入 | `1 位` | — |
| `desc_base` | 输入 | `[63:0]` | — |
| `desc_count` | 输入 | `[DESC_COUNT_WIDTH-1:0]` | — |
| `mem_read_req` | 输出 | `1 位` | — |
| `mem_read_addr` | 输出 | `[63:0]` | — |
| `mem_read_ready` | 输入 | `1 位` | — |
| `mem_read_valid` | 输入 | `1 位` | — |
| `mem_read_error` | 输入 | `1 位` | — |
| `mem_read_data` | 输入 | `[31:0]` | — |
| `cmd_valid` | 输出 | `1 位` | — |
| `cmd_ready` | 输入 | `1 位` | — |
| `cmd` | 输出 | `npu_command_pkg::descriptor_t`（512 位） | — |
| `cmd_reject` | 输入 | `1 位` | — |
| `exec_done` | 输入 | `1 位` | — |
| `exec_error` | 输入 | `1 位` | — |
| `busy` | 输出 | `1 位` | — |
| `done` | 输出 | `1 位` | — |
| `error` | 输出 | `1 位` | — |

`mem_read_error` 接描述符主机的 `done && error`，允许比数据晚一拍。该信号优先于下一次读请求和命令派发。`cmd_reject` 在命令握手时采样，`exec_error` 在 `exec_done` 时采样。任一失败都会结束本段程序。错误状态在下一次启动时更新。

启用 `NPU_FLEXCROSS` 时，前端额外输出下一条的地址 `next_addr[63:0]`、填充中的 `next_cmd` 和完整有效标志 `next_valid`。顶层只在该描述符与当前写区间无交集时给出 `prefetch_ok`。当前 `cmd` 从命令握手保持到 `exec_done`。下一条描述符即使已经读完，也要等到当前命令成功结束才能拉高 `cmd_valid`。详见[跨层预取与硬件等待](flexcross.md#跨层预取与硬件等待)。

## npu_gemm_engine

源码：[rtl/engine/npu_gemm_engine.sv](../rtl/engine/npu_gemm_engine.sv)

`u_npu_gemm_engine` 负责命令检查、调度和整层完成。`u_input_path` 管理操作数与参数，`u_gemm_tile_compute` 执行本地矩阵计算，`u_result_path` 管理结果、部分和及写回。

下表以原 DMA 为准。启用 `NPU_IDMA` 后，`operand64_arlen` 扩展到 32 位，编码为逻辑拍数减一。参数读口和顶层外部的 `m_axi_arlen` 保持 8 位。写侧用输出 `wr` 和输入 `ack` 替换 AXI 写端口，类型分别为 [`npu_idma_pkg`](../rtl/dma/npu_idma_pkg.sv) 中的 `wr_cmd_t` 和 `wr_ret_t`。

| 参数 | 类型 | 默认值/派生表达式 |
|---|---|---|
| `ADDR_WIDTH` | `int unsigned` | `64` |
| `TILE_COUNT_WIDTH` | `int unsigned` | `16` |
| `ROWS` | `int unsigned` | `4` |
| `COLS` | `int unsigned` | `4` |
| `DATA_WIDTH` | `int unsigned` | `8` |
| `ACC_WIDTH` | `int unsigned` | `32` |
| `MEM_WORD_WIDTH` | `int unsigned` | `32` |
| `OPERAND_WORD_WIDTH` | `int unsigned` | `64` |
| `ID_WIDTH` | `int unsigned` | `1` |
| `K_TILE_SIZE` | `int unsigned` | `256` |
| `A_BUFFER_COUNT` | `int unsigned` | `2` |
| `B_BUFFER_COUNT` | `int unsigned` | `2` |
| `PSUM_SLOT_COUNT` | `int unsigned` | `4` |
| `A_REUSE_BLOCK_SIZE` | `int unsigned` | `4` |
| `CONV_MAX_REQUEST_BEATS` | `int unsigned` | `64` |
| `POOL_LINE_WORDS` | `int unsigned` | `1024` |
| `POOL_OUTPUT_FIFO_DEPTH` | `int unsigned` | `16` |
| `K_SIZE_WIDTH` | `int unsigned` | `$clog2(K_TILE_SIZE + 1)` |
| `CORE_ADDR_WIDTH` | `int unsigned` | `((K_TILE_SIZE > ROWS ? K_TILE_SIZE : ROWS) <= 1) ? 1 : $clog2(K_TILE_SIZE > ROWS ? K_TILE_SIZE : ROWS)` |
| `ELEMS_PER_WORD` | `int unsigned` | `OPERAND_WORD_WIDTH / DATA_WIDTH` |
| `WORD_DEPTH` | `int unsigned` | `(K_TILE_SIZE + ELEMS_PER_WORD - 1) / ELEMS_PER_WORD` |
| `WORD_ADDR_WIDTH` | `int unsigned` | `(WORD_DEPTH <= 1) ? 1 : $clog2(WORD_DEPTH)` |
| `A_LANE_WIDTH` | `int unsigned` | `(ROWS <= 1) ? 1 : $clog2(ROWS)` |
| `B_LANE_WIDTH` | `int unsigned` | `(COLS <= 1) ? 1 : $clog2(COLS)` |

| 端口 | 方向 | 数据类型/每项位宽 | 数组维度 |
|---|---|---|---|
| `clk` | 输入 | `1 位` | — |
| `reset` | 输入 | `1 位` | — |
| `cmd_valid` | 输入 | `1 位` | — |
| `cmd_ready` | 输出 | `1 位` | — |
| `cmd_m` | 输入 | `[31:0]` | — |
| `cmd_n` | 输入 | `[31:0]` | — |
| `cmd_k` | 输入 | `[31:0]` | — |
| `cmd_a_base` | 输入 | `[ADDR_WIDTH-1:0]` | — |
| `cmd_b_base` | 输入 | `[ADDR_WIDTH-1:0]` | — |
| `cmd_c_base` | 输入 | `[ADDR_WIDTH-1:0]` | — |
| `cmd_a_stride_bytes` | 输入 | `[31:0]` | — |
| `cmd_b_stride_bytes` | 输入 | `[31:0]` | — |
| `cmd_c_stride_bytes` | 输入 | `[31:0]` | — |
| `cmd_conv_mode` | 输入 | `1 位` | — |
| `conv_buf_m_offset` | 输入 | `[31:0]` | 输出空间起点 |
| `conv_buf_n_offset` | 输入 | `[31:0]` | 输出通道起点 |
| `cmd_conv_input_h` | 输入 | `[31:0]` | — |
| `cmd_conv_input_w` | 输入 | `[31:0]` | — |
| `cmd_conv_input_c` | 输入 | `[31:0]` | — |
| `cmd_conv_kernel_h` | 输入 | `[31:0]` | — |
| `cmd_conv_kernel_w` | 输入 | `[31:0]` | — |
| `cmd_conv_stride_h` | 输入 | `[31:0]` | — |
| `cmd_conv_stride_w` | 输入 | `[31:0]` | — |
| `cmd_conv_pad_top` | 输入 | `[31:0]` | — |
| `cmd_conv_pad_left` | 输入 | `[31:0]` | — |
| `cmd_conv_output_w` | 输入 | `[31:0]` | — |
| `cmd_conv_output_positions` | 输入 | `[31:0]` | — |
| `cmd_bias_en` | 输入 | `1 位` | — |
| `cmd_requant_en` | 输入 | `1 位` | — |
| `cmd_relu_en` | 输入 | `1 位` | — |
| `cmd_per_channel_en` | 输入 | `1 位` | — |
| `cmd_multi_k_a_reuse` | 输入 | `1 位` | — |
| `cmd_b_stationary` | 输入 | `1 位` | — |
| `cmd_fuse_maxpool` | 输入 | `1 位` | — |
| `cmd_pool_config` | 输入 | `[31:0]` | — |
| `cmd_param_base` | 输入 | `[ADDR_WIDTH-1:0]` | — |
| `busy` | 输出 | `1 位` | — |
| `done` | 输出 | `1 位` | — |
| `error` | 输出 | `1 位` | — |
| `acc_out` | 输出 | `signed [ACC_WIDTH-1:0]` | `[ROWS][COLS]` |
| `operand64_arid` | 输出 | `[ID_WIDTH-1:0]` | — |
| `operand64_araddr` | 输出 | `[ADDR_WIDTH-1:0]` | — |
| `operand64_arlen` | 输出 | `[7:0]` | — |
| `operand64_arsize` | 输出 | `[2:0]` | — |
| `operand64_arburst` | 输出 | `[1:0]` | — |
| `operand64_arvalid` | 输出 | `1 位` | — |
| `operand64_arready` | 输入 | `1 位` | — |
| `operand64_rid` | 输入 | `[ID_WIDTH-1:0]` | — |
| `operand64_rdata` | 输入 | `[63:0]` | — |
| `operand64_rresp` | 输入 | `[1:0]` | — |
| `operand64_rlast` | 输入 | `1 位` | — |
| `operand64_rvalid` | 输入 | `1 位` | — |
| `operand64_rready` | 输出 | `1 位` | — |
| `m_axi_arid` | 输出 | `[ID_WIDTH-1:0]` | — |
| `m_axi_araddr` | 输出 | `[ADDR_WIDTH-1:0]` | — |
| `m_axi_arlen` | 输出 | `[7:0]` | — |
| `m_axi_arsize` | 输出 | `[2:0]` | — |
| `m_axi_arburst` | 输出 | `[1:0]` | — |
| `m_axi_arvalid` | 输出 | `1 位` | — |
| `m_axi_arready` | 输入 | `1 位` | — |
| `m_axi_rid` | 输入 | `[ID_WIDTH-1:0]` | — |
| `m_axi_rdata` | 输入 | `[MEM_WORD_WIDTH-1:0]` | — |
| `m_axi_rresp` | 输入 | `[1:0]` | — |
| `m_axi_rlast` | 输入 | `1 位` | — |
| `m_axi_rvalid` | 输入 | `1 位` | — |
| `m_axi_rready` | 输出 | `1 位` | — |
| `m_axi_awid` | 输出 | `[ID_WIDTH-1:0]` | — |
| `m_axi_awaddr` | 输出 | `[ADDR_WIDTH-1:0]` | — |
| `m_axi_awlen` | 输出 | `[7:0]` | — |
| `m_axi_awsize` | 输出 | `[2:0]` | — |
| `m_axi_awburst` | 输出 | `[1:0]` | — |
| `m_axi_awvalid` | 输出 | `1 位` | — |
| `m_axi_awready` | 输入 | `1 位` | — |
| `m_axi_wdata` | 输出 | `[MEM_WORD_WIDTH-1:0]` | — |
| `m_axi_wstrb` | 输出 | `[(MEM_WORD_WIDTH/8)-1:0]` | — |
| `m_axi_wlast` | 输出 | `1 位` | — |
| `m_axi_wvalid` | 输出 | `1 位` | — |
| `m_axi_wready` | 输入 | `1 位` | — |
| `m_axi_bid` | 输入 | `[ID_WIDTH-1:0]` | — |
| `m_axi_bresp` | 输入 | `[1:0]` | — |
| `m_axi_bvalid` | 输入 | `1 位` | — |
| `m_axi_bready` | 输出 | `1 位` | — |

## gemm_input_path

[输入搬运源码](../rtl/engine/gemm_input_path.sv) · 实例 `npu_gemm_engine.u_input_path`。与计算、结果通路使用同一组硬件参数。下表按交接对象列出信号组，具体位宽见端口声明。带 `_q` 的配置输入均来自引擎锁存的命令。

| 接口 | 输入 | 输出 |
|---|---|---|
| 参数头 | `cmd_accept`、`load_header`、`cancel_header`、`param_base_q` | `global_param_ready_q`、`fc_pool_h/w/c/batch` |
| A/B 加载 | `a_tile_addr`、`b_tile_addr`、物理步长、有效行列、卷积几何和 `scheduler_*_load_req` | `scheduler_*_load_accept/done`、`a_w*`、`b_w*` |
| bank 使用权 | `scheduler_*_compute_req/done`、`scheduler_*_release_bank` | `scheduler_*_compute_grant`、`a_compute_bank`、`b_compute_bank` |
| 列参数 | `param_records_base`、`compute_n_tile_idx`、`compute_valid_cols`、`psum_target_slot`、计算调度信号和 `result_retired` | `postprocess_ready`、每列 `pp_bias/pp_multiplier/pp_shift`、`output_zero_point` |
| 操作数读 | `operand64_arready`、`operand64_r*` 返回 | `operand64_ar*` 和 `operand64_rready` 接 `conv_buf`，数据宽 64 位 |
| 参数读 | `m_axi_arready`、`m_axi_r*` 返回 | `m_axi_ar*` 和 `m_axi_rready` 接顶层 AXI32 选择器 |
| 完成与错误 | 子模块读完成事件和参数标签匹配结果 | `read_path_busy/error`、`param_busy`、`param_load_error`、`param_slot_error` |

`cmd_accept` 同拍用新命令的 `load_header` 决定是否取参数头。若融合卷积的输出跨度在启动检查时不合法，`cancel_header` 会取消待读请求。先前命令遗留的错误电平不参与新命令的完成判断。

## gemm_result_path

[结果处理源码](../rtl/engine/gemm_result_path.sv) · 实例 `npu_gemm_engine.u_result_path`。中间的 [gemm_tile_compute](#gemm_tile_compute) 对 PSUM 和写回各提供一路同步读返回，两个客户端可同时访问不同 bank。

| 接口 | 输入 | 输出 |
|---|---|---|
| K 块 | `core_done`、`acc_out`、`scheduler_clear_acc`、`scheduler_writeback_en`、`use_psum_path` | `matrix_done_effective`，多 K 复用时等待 PSUM 更新 |
| C SRAM | `c_rdata_raw`、`psum_rd_data`、`psum_target_slot` | 写回读请求 `result_ren/result_raddr`、PSUM 读请求 `psum_rd_en/psum_rd_addr` 和写请求 `psum_wr_en/addr/data` |
| 后处理和快照 | 参数向量、零点、`postprocess_ready`、当前 tile 坐标、有效行列、输出地址和步长 | `result_retired` 同时送回调度器和输入通路 |
| 原 DMA 写回 | AXI AW/W ready 和 B 响应 | `result_write_dma` 或融合池化的 `pool_result_dma` 驱动 `m_axi_aw*`、`m_axi_w*`、`m_axi_bready` |
| iDMA 写回 | `ack` | [`idma_result_writer`](../rtl/dma/idma_result_writer.sv) 或融合池化的 `pool_result_dma` 驱动 `wr` |
| 整层状态 | 结果队列、PSUM 和写回状态 | `result_busy`、`result_error`、`writeback_drained` |

普通路径在快照完成时释放 tile。PSUM 路径在接收时锁存参数并允许下一块计算，在消费者完成时释放对应 C bank。PSUM 优先使用共享加法器，最终结果行通过 `c_rvalid` 通知原 DMA 或 iDMA 接收。整层结束同时依赖调度完成与结果排空。六个 `perf_*` 输出仅在启用 `NPU_PERF_ENABLE` 的非综合仿真中连接到 GEMM 监视器。

## gemm_perf_monitor

[命令级仿真监视器](../rtl/control/gemm_perf_monitor.sv) 只在定义 `NPU_PERF_ENABLE` 且未定义 `SYNTHESIS` 时存在。观察命令、调度、A/B 请求、计算和写回事件并打印统计，无控制输出。整机可综合计数器如下。

## npu_perf_counters

源码：[rtl/control/npu_perf_counters.sv](../rtl/control/npu_perf_counters.sv)

`npu_top` 将此模块的 `DATA_WIDTH` 设为 `AXI_WRITE_WIDTH`，默认统计外部 64 位写拍和每拍 8 位字节使能。`written_bytes` 只计入完成握手且对应 `wstrb` 置位的字节。

| 参数 | 类型 | 默认值/派生表达式 |
|---|---|---|
| `DATA_WIDTH` | `int unsigned` | `32` |

| 端口 | 方向 | 数据类型/每项位宽 | 数组维度 |
|---|---|---|---|
| `clk` | 输入 | `1 位` | — |
| `reset` | 输入 | `1 位` | — |
| `run_start` | 输入 | `1 位` | — |
| `run_done` | 输入 | `1 位` | — |
| `layer_start` | 输入 | `1 位` | — |
| `layer_done` | 输入 | `1 位` | — |
| `layer_opcode` | 输入 | `[7:0]` | — |
| `executor_busy` | 输入 | `1 位` | — |
| `pool_busy` | 输入 | `1 位` | — |
| `arvalid` | 输入 | `1 位` | — |
| `arready` | 输入 | `1 位` | — |
| `rvalid` | 输入 | `1 位` | — |
| `rready` | 输入 | `1 位` | — |
| `rlast` | 输入 | `1 位` | — |
| `awvalid` | 输入 | `1 位` | — |
| `awready` | 输入 | `1 位` | — |
| `wvalid` | 输入 | `1 位` | — |
| `wready` | 输入 | `1 位` | — |
| `wstrb` | 输入 | `[(DATA_WIDTH/8)-1:0]` | — |
| `wlast` | 输入 | `1 位` | — |
| `bvalid` | 输入 | `1 位` | — |
| `bready` | 输入 | `1 位` | — |
| `total_cycles` | 输出 | `[63:0]` | — |
| `executor_cycles` | 输出 | `[63:0]` | — |
| `pool_cycles` | 输出 | `[63:0]` | — |
| `ar_transactions` | 输出 | `[63:0]` | — |
| `r_beats` | 输出 | `[63:0]` | — |
| `aw_transactions` | 输出 | `[63:0]` | — |
| `w_beats` | 输出 | `[63:0]` | — |
| `written_bytes` | 输出 | `[63:0]` | — |
| `ar_stall_cycles` | 输出 | `[63:0]` | — |
| `r_wait_cycles` | 输出 | `[63:0]` | — |
| `aw_stall_cycles` | 输出 | `[63:0]` | — |
| `w_stall_cycles` | 输出 | `[63:0]` | — |
| `b_wait_cycles` | 输出 | `[63:0]` | — |
| `layer_done_pulse` | 输出 | `1 位` | — |
| `completed_layer_index` | 输出 | `[31:0]` | — |
| `completed_layer_opcode` | 输出 | `[7:0]` | — |
| `completed_layer_cycles` | 输出 | `[63:0]` | — |
| `completed_layer_executor_cycles` | 输出 | `[63:0]` | — |
| `completed_layer_pool_cycles` | 输出 | `[63:0]` | — |
| `completed_layer_ar` | 输出 | `[63:0]` | — |
| `completed_layer_r_beats` | 输出 | `[63:0]` | — |
| `completed_layer_aw` | 输出 | `[63:0]` | — |
| `completed_layer_w_beats` | 输出 | `[63:0]` | — |

## gemm_array

源码：[rtl/compute/gemm_array.sv](../rtl/compute/gemm_array.sv)

| 参数 | 类型 | 默认值/派生表达式 |
|---|---|---|
| `ROWS` | `int` | `4` |
| `COLS` | `int` | `4` |
| `DATA_WIDTH` | `int` | `8` |
| `ACC_WIDTH` | `int` | `32` |

| 端口 | 方向 | 数据类型/每项位宽 | 数组维度 |
|---|---|---|---|
| `clk` | 输入 | `1 位` | — |
| `reset` | 输入 | `1 位` | — |
| `clear` | 输入 | `1 位` | — |
| `a_in` | 输入 | `signed [DATA_WIDTH-1:0]` | `[ROWS]` |
| `a_valid_in` | 输入 | `1 位` | `[ROWS]` |
| `b_in` | 输入 | `signed [DATA_WIDTH-1:0]` | `[COLS]` |
| `b_valid_in` | 输入 | `1 位` | `[COLS]` |
| `acc_out` | 输出 | `signed [ACC_WIDTH-1:0]` | `[ROWS][COLS]` |

## gemm_cycle_controller

源码：[rtl/compute/gemm_cycle_controller.sv](../rtl/compute/gemm_cycle_controller.sv)

| 参数 | 类型 | 默认值/派生表达式 |
|---|---|---|
| `ROWS` | `int` | `4` |
| `COLS` | `int` | `4` |
| `DEPTH` | `int` | `256` |
| `ADDR_WIDTH` | `int` | `(DEPTH <= 1) ? 1 : $clog2(DEPTH)` |
| `K_SIZE_WIDTH` | `int` | `$clog2(DEPTH + 1)` |
| `ROW_INDEX_WIDTH` | `int` | `(ROWS <= 1) ? 1 : $clog2(ROWS)` |

| 端口 | 方向 | 数据类型/每项位宽 | 数组维度 |
|---|---|---|---|
| `clk` | 输入 | `1 位` | — |
| `reset` | 输入 | `1 位` | — |
| `start` | 输入 | `1 位` | — |
| `tile_k_size` | 输入 | `[K_SIZE_WIDTH-1:0]` | — |
| `clear_acc` | 输入 | `1 位` | — |
| `writeback_en` | 输入 | `1 位` | — |
| `clear` | 输出 | `1 位` | — |
| `read_en` | 输出 | `1 位` | — |
| `read_addr` | 输出 | `[ADDR_WIDTH-1:0]` | — |
| `feed_valid` | 输出 | `1 位` | — |
| `c_wen` | 输出 | `1 位` | — |
| `c_row` | 输出 | `[ROW_INDEX_WIDTH-1:0]` | — |
| `busy` | 输出 | `1 位` | — |
| `done` | 输出 | `1 位` | — |

## gemm_pe

源码：[rtl/compute/gemm_pe.sv](../rtl/compute/gemm_pe.sv)

| 参数 | 类型 | 默认值/派生表达式 |
|---|---|---|
| `DATA_WIDTH` | `int` | `8` |
| `ACC_WIDTH` | `int` | `32` |

| 端口 | 方向 | 数据类型/每项位宽 | 数组维度 |
|---|---|---|---|
| `clk` | 输入 | `1 位` | — |
| `reset` | 输入 | `1 位` | — |
| `clear` | 输入 | `1 位` | — |
| `a_in` | 输入 | `signed [DATA_WIDTH-1:0]` | — |
| `b_in` | 输入 | `signed [DATA_WIDTH-1:0]` | — |
| `a_valid_in` | 输入 | `1 位` | — |
| `b_valid_in` | 输入 | `1 位` | — |
| `a_out` | 输出 | `signed [DATA_WIDTH-1:0]` | — |
| `b_out` | 输出 | `signed [DATA_WIDTH-1:0]` | — |
| `a_valid_out` | 输出 | `1 位` | — |
| `b_valid_out` | 输出 | `1 位` | — |
| `acc_out` | 输出 | `signed [ACC_WIDTH-1:0]` | — |

## gemm_postprocess

源码：[rtl/compute/gemm_postprocess.sv](../rtl/compute/gemm_postprocess.sv)

| 参数 | 类型 | 默认值/派生表达式 |
|---|---|---|
| `LANES` | `int unsigned` | `4` |
| `ACC_WIDTH` | `int unsigned` | `32` |
| `OUT_WIDTH` | `int unsigned` | `8` |

| 端口 | 方向 | 数据类型/每项位宽 | 数组维度 |
|---|---|---|---|
| `bias_en` | 输入 | `1 位` | — |
| `requant_en` | 输入 | `1 位` | — |
| `relu_en` | 输入 | `1 位` | — |
| `data_in` | 输入 | `signed [ACC_WIDTH-1:0]` | `[LANES]` |
| `bias` | 输入 | `signed [ACC_WIDTH-1:0]` | `[LANES]` |
| `multiplier` | 输入 | `[31:0]` | `[LANES]` |
| `shift` | 输入 | `[5:0]` | `[LANES]` |
| `output_zero_point` | 输入 | `signed [OUT_WIDTH-1:0]` | — |
| `data_out_int32` | 输出 | `signed [ACC_WIDTH-1:0]` | `[LANES]` |
| `data_out_int8` | 输出 | `signed [OUT_WIDTH-1:0]` | `[LANES]` |

## gemm_psum_accumulator

源码：[rtl/compute/gemm_psum_accumulator.sv](../rtl/compute/gemm_psum_accumulator.sv)

| 参数 | 类型 | 默认值/派生表达式 |
|---|---|---|
| `ROWS` | `int unsigned` | `4` |
| `COLS` | `int unsigned` | `4` |
| `ACC_WIDTH` | `int unsigned` | `32` |
| `PSUM_SLOTS` | `int unsigned` | `4` |
| `SLOT_WIDTH` | `int unsigned` | `(PSUM_SLOTS <= 1) ? 1 : $clog2(PSUM_SLOTS)` |
| `ROW_WIDTH` | `int unsigned` | `(ROWS <= 1) ? 1 : $clog2(ROWS)` |
| `DATA_WIDTH` | `int unsigned` | `COLS * ACC_WIDTH` |
| `TILE_WIDTH` | `int unsigned` | `ROWS * DATA_WIDTH` |

| 端口 | 方向 | 数据类型/每项位宽 | 数组维度 |
|---|---|---|---|
| `clk` | 输入 | `1 位` | — |
| `reset` | 输入 | `1 位` | — |
| `start` | 输入 | `1 位` | — |
| `first_k` | 输入 | `1 位` | — |
| `slot` | 输入 | `[SLOT_WIDTH-1:0]` | — |
| `pe_tile` | 输入 | `[TILE_WIDTH-1:0]` | — |
| `busy` | 输出 | `1 位` | — |
| `done` | 输出 | `1 位` | — |
| `sram_rd_en` | 输出 | `1 位` | — |
| `sram_rd_slot` | 输出 | `[SLOT_WIDTH-1:0]` | — |
| `sram_rd_row` | 输出 | `[ROW_WIDTH-1:0]` | — |
| `sram_rd_valid` | 输入 | `1 位` | — |
| `sram_rd_data` | 输入 | `[DATA_WIDTH-1:0]` | — |
| `sram_wr_en` | 输出 | `1 位` | — |
| `sram_wr_slot` | 输出 | `[SLOT_WIDTH-1:0]` | — |
| `sram_wr_row` | 输出 | `[ROW_WIDTH-1:0]` | — |
| `sram_wr_data` | 输出 | `[DATA_WIDTH-1:0]` | — |
| `alu_use_psum` | 输出 | `1 位` | — |
| `alu_a` | 输出 | `[DATA_WIDTH-1:0]` | — |
| `alu_b` | 输出 | `[DATA_WIDTH-1:0]` | — |
| `alu_sum` | 输入 | `[DATA_WIDTH-1:0]` | — |

## gemm_tile_compute

源码：[rtl/compute/gemm_tile_compute.sv](../rtl/compute/gemm_tile_compute.sv)

| 参数 | 类型 | 默认值/派生表达式 |
|---|---|---|
| `ROWS` | `int` | `4` |
| `COLS` | `int` | `4` |
| `DATA_WIDTH` | `int` | `8` |
| `ACC_WIDTH` | `int` | `32` |
| `A_BUFFER_COUNT` | `int` | `1` |
| `B_BUFFER_COUNT` | `int` | `1` |
| `DEPTH` | `int` | `256` |
| `ADDR_WIDTH` | `int` | `((DEPTH > ROWS ? DEPTH : ROWS) <= 1) ? 1 : $clog2(DEPTH > ROWS ? DEPTH : ROWS)` |
| `K_SIZE_WIDTH` | `int` | `$clog2(DEPTH + 1)` |
| `MEM_WORD_WIDTH` | `int` | `32` |
| `ELEMS_PER_WORD` | `int` | `MEM_WORD_WIDTH / DATA_WIDTH` |
| `WORD_DEPTH` | `int` | `(DEPTH + ELEMS_PER_WORD - 1) / ELEMS_PER_WORD` |
| `WORD_ADDR_WIDTH` | `int` | `(WORD_DEPTH <= 1) ? 1 : $clog2(WORD_DEPTH)` |
| `A_LANE_WIDTH` | `int` | `(ROWS <= 1) ? 1 : $clog2(ROWS)` |
| `B_LANE_WIDTH` | `int` | `(COLS <= 1) ? 1 : $clog2(COLS)` |
| `PSUM_SLOTS` | `int` | `4` |
| `C_DEPTH` | `localparam int` | `ROWS * PSUM_SLOTS` |
| `C_ADDR_WIDTH` | `localparam int` | `(C_DEPTH <= 1) ? 1 : $clog2(C_DEPTH)` |
| `ROW_INDEX_WIDTH` | `int` | `(ROWS <= 1) ? 1 : $clog2(ROWS)` |

| 端口 | 方向 | 数据类型/每项位宽 | 数组维度 |
|---|---|---|---|
| `clk` | 输入 | `1 位` | — |
| `reset` | 输入 | `1 位` | — |
| `start` | 输入 | `1 位` | — |
| `tile_k_size` | 输入 | `[K_SIZE_WIDTH-1:0]` | — |
| `clear_acc` | 输入 | `1 位` | — |
| `writeback_en` | 输入 | `1 位` | — |
| `busy` | 输出 | `1 位` | — |
| `done` | 输出 | `1 位` | — |
| `c_base_addr` | 输入 | `[C_ADDR_WIDTH-1:0]` | — |
| `a_wen` | 输入 | `1 位` | — |
| `a_wlane` | 输入 | `[A_LANE_WIDTH-1:0]` | — |
| `a_waddr` | 输入 | `[WORD_ADDR_WIDTH-1:0]` | — |
| `a_wdata` | 输入 | `[MEM_WORD_WIDTH-1:0]` | — |
| `a_wbank` | 输入 | `1 位` | — |
| `a_rbank` | 输入 | `1 位` | — |
| `b_wen` | 输入 | `1 位` | — |
| `b_wlane` | 输入 | `[B_LANE_WIDTH-1:0]` | — |
| `b_waddr` | 输入 | `[WORD_ADDR_WIDTH-1:0]` | — |
| `b_wdata` | 输入 | `[MEM_WORD_WIDTH-1:0]` | — |
| `b_wbank` | 输入 | `1 位` | — |
| `b_rbank` | 输入 | `1 位` | — |
| `psum_ren` | 输入 | `1 位` | — |
| `psum_raddr` | 输入 | `[C_ADDR_WIDTH-1:0]` | — |
| `psum_rdata` | 输出 | `[COLS*ACC_WIDTH-1:0]` | — |
| `psum_wr_en` | 输入 | `1 位` | — |
| `psum_wr_addr` | 输入 | `[C_ADDR_WIDTH-1:0]` | — |
| `psum_wr_data` | 输入 | `[COLS*ACC_WIDTH-1:0]` | — |
| `c_ren` | 输入 | `1 位` | — |
| `c_raddr` | 输入 | `[C_ADDR_WIDTH-1:0]` | — |
| `c_rdata` | 输出 | `[COLS*ACC_WIDTH-1:0]` | — |
| `acc_out` | 输出 | `signed [ACC_WIDTH-1:0]` | `[ROWS][COLS]` |

## npu_add_engine

源码：[rtl/engine/npu_add_engine.sv](../rtl/engine/npu_add_engine.sv)

原 DMA 的 `u_residual_add` 每块最多处理 64 个 INT8 元素，参数和数据均在 4 KiB 页边界拆分。写侧复用 `axi_write_master`，允许写 C 时预读下一块 A。启用 `NPU_IDMA` 时，同一实例改用 [`idma_add_engine`](../rtl/compute/idma_add_engine.sv)，每块最多 128 个元素。两者共用下表的命令和状态口。参数读取或校验失败时停止读取操作数，A 或 B 读取失败时禁止写出该块。完成指示和故障恢复见 [ADD 分块读写](add_burst.md)。

| 参数 | 类型 | 默认值/派生表达式 |
|---|---|---|
| `ADDR_WIDTH` | `int unsigned` | `64` |
| `ID_WIDTH` | `int unsigned` | `1` |

| 端口 | 方向 | 数据类型/每项位宽 | 数组维度 |
|---|---|---|---|
| `clk` | 输入 | `1 位` | — |
| `reset` | 输入 | `1 位` | — |
| `cmd_valid` | 输入 | `1 位` | — |
| `cmd_ready` | 输出 | `1 位` | — |
| `cmd_a_base` | 输入 | `[ADDR_WIDTH-1:0]` | — |
| `cmd_b_base` | 输入 | `[ADDR_WIDTH-1:0]` | — |
| `cmd_c_base` | 输入 | `[ADDR_WIDTH-1:0]` | — |
| `cmd_param_base` | 输入 | `[ADDR_WIDTH-1:0]` | — |
| `cmd_elements` | 输入 | `[31:0]` | — |
| `cmd_relu` | 输入 | `1 位` | — |
| `busy` | 输出 | `1 位` | — |
| `done` | 输出 | `1 位` | — |
| `error` | 输出 | `1 位` | — |
| `m_axi_arid` | 输出 | `[ID_WIDTH-1:0]` | — |
| `m_axi_araddr` | 输出 | `[ADDR_WIDTH-1:0]` | — |
| `m_axi_arlen` | 输出 | `[7:0]` | — |
| `m_axi_arsize` | 输出 | `[2:0]` | — |
| `m_axi_arburst` | 输出 | `[1:0]` | — |
| `m_axi_arvalid` | 输出 | `1 位` | — |
| `m_axi_arready` | 输入 | `1 位` | — |
| `m_axi_rid` | 输入 | `[ID_WIDTH-1:0]` | — |
| `m_axi_rdata` | 输入 | `[31:0]` | — |
| `m_axi_rresp` | 输入 | `[1:0]` | — |
| `m_axi_rlast` | 输入 | `1 位` | — |
| `m_axi_rvalid` | 输入 | `1 位` | — |
| `m_axi_rready` | 输出 | `1 位` | — |
| `m_axi_awid` | 输出 | `[ID_WIDTH-1:0]` | — |
| `m_axi_awaddr` | 输出 | `[ADDR_WIDTH-1:0]` | — |
| `m_axi_awlen` | 输出 | `[7:0]` | — |
| `m_axi_awsize` | 输出 | `[2:0]` | — |
| `m_axi_awburst` | 输出 | `[1:0]` | — |
| `m_axi_awvalid` | 输出 | `1 位` | — |
| `m_axi_awready` | 输入 | `1 位` | — |
| `m_axi_wdata` | 输出 | `[31:0]` | — |
| `m_axi_wstrb` | 输出 | `[3:0]` | — |
| `m_axi_wlast` | 输出 | `1 位` | — |
| `m_axi_wvalid` | 输出 | `1 位` | — |
| `m_axi_wready` | 输入 | `1 位` | — |
| `m_axi_bid` | 输入 | `[ID_WIDTH-1:0]` | — |
| `m_axi_bresp` | 输入 | `[1:0]` | — |
| `m_axi_bvalid` | 输入 | `1 位` | — |
| `m_axi_bready` | 输出 | `1 位` | — |

## npu_pool_engine

源码：[rtl/engine/npu_pool_engine.sv](../rtl/engine/npu_pool_engine.sv)

`u_pool` 使用下表的原 DMA 接口。启用 `NPU_IDMA` 时改用 [`idma_pool_engine`](../rtl/compute/idma_pool_engine.sv)，保留相同的命令和状态口。

独立最大池化支持四侧补边，`cmd_pool_padding={right,bottom,left,top}`，每侧8位且小于对应窗口；越界位置不发起读取，也不参与有符号最大值比较。补边全零兼容原路径。全局平均池化要求该字段为0。

| 参数 | 类型 | 默认值/派生表达式 |
|---|---|---|
| `ADDR_WIDTH` | `int unsigned` | `64` |
| `ID_WIDTH` | `int unsigned` | `1` |

| 端口 | 方向 | 数据类型/每项位宽 | 数组维度 |
|---|---|---|---|
| `clk` | 输入 | `1 位` | — |
| `reset` | 输入 | `1 位` | — |
| `cmd_valid` | 输入 | `1 位` | — |
| `cmd_ready` | 输出 | `1 位` | — |
| `cmd_global_avg` | 输入 | `1 位` | — |
| `cmd_input_base` | 输入 | `[ADDR_WIDTH-1:0]` | — |
| `cmd_output_base` | 输入 | `[ADDR_WIDTH-1:0]` | — |
| `cmd_input_h` | 输入 | `[31:0]` | — |
| `cmd_input_w` | 输入 | `[31:0]` | — |
| `cmd_channels` | 输入 | `[31:0]` | — |
| `cmd_pool_config` | 输入 | `[31:0]` | — |
| `cmd_pool_padding` | 输入 | `[31:0]` | — |
| `busy` | 输出 | `1 位` | — |
| `done` | 输出 | `1 位` | — |
| `error` | 输出 | `1 位` | — |
| `m_axi_arid` | 输出 | `[ID_WIDTH-1:0]` | — |
| `m_axi_araddr` | 输出 | `[ADDR_WIDTH-1:0]` | — |
| `m_axi_arlen` | 输出 | `[7:0]` | — |
| `m_axi_arsize` | 输出 | `[2:0]` | — |
| `m_axi_arburst` | 输出 | `[1:0]` | — |
| `m_axi_arvalid` | 输出 | `1 位` | — |
| `m_axi_arready` | 输入 | `1 位` | — |
| `m_axi_rid` | 输入 | `[ID_WIDTH-1:0]` | — |
| `m_axi_rdata` | 输入 | `[31:0]` | — |
| `m_axi_rresp` | 输入 | `[1:0]` | — |
| `m_axi_rlast` | 输入 | `1 位` | — |
| `m_axi_rvalid` | 输入 | `1 位` | — |
| `m_axi_rready` | 输出 | `1 位` | — |
| `m_axi_awid` | 输出 | `[ID_WIDTH-1:0]` | — |
| `m_axi_awaddr` | 输出 | `[ADDR_WIDTH-1:0]` | — |
| `m_axi_awlen` | 输出 | `[7:0]` | — |
| `m_axi_awsize` | 输出 | `[2:0]` | — |
| `m_axi_awburst` | 输出 | `[1:0]` | — |
| `m_axi_awvalid` | 输出 | `1 位` | — |
| `m_axi_awready` | 输入 | `1 位` | — |
| `m_axi_wdata` | 输出 | `[31:0]` | — |
| `m_axi_wstrb` | 输出 | `[3:0]` | — |
| `m_axi_wlast` | 输出 | `1 位` | — |
| `m_axi_wvalid` | 输出 | `1 位` | — |
| `m_axi_wready` | 输入 | `1 位` | — |
| `m_axi_bid` | 输入 | `[ID_WIDTH-1:0]` | — |
| `m_axi_bresp` | 输入 | `[1:0]` | — |
| `m_axi_bvalid` | 输入 | `1 位` | — |
| `m_axi_bready` | 输出 | `1 位` | — |

## iDMA 流接口

`idma_pool_engine` 和 `idma_add_engine` 只保留 `ADDR_WIDTH` 参数，使用下列端口替换各自的 AXI 接口。顶层把这些端口连接到 [`npu_idma_pkg`](../rtl/dma/npu_idma_pkg.sv) 中的 `rd_cmd_t/rd_ret_t` 和 `wr_cmd_t/wr_ret_t`。GEMM 结果通路直接使用同一组写结构体。

| 握手 | 引擎输出 | 引擎输入 |
|---|---|---|
| 读请求 | `rd_req_valid`、`rd_req_addr`、`rd_req_bytes` | `rd_req_ready` |
| 读数据 | `rd_tready` | `rd_tvalid`、`rd_tdata`、`rd_tlast`、`rd_error` |
| 写请求 | `wr_req_valid`、`wr_req_addr`、`wr_req_bytes` | `wr_req_ready` |
| 写数据 | `wr_tvalid`、`wr_tdata`、`wr_tkeep`、`wr_tlast` | `wr_tready` |
| 写响应 | `wr_rsp_ready` | `wr_rsp_valid`、`wr_rsp_error` |

请求使用 `ADDR_WIDTH` 位字节地址和 32 位字节数。64 位数据流从低字节开始，`wr_tkeep` 用 8 位标记有效字节。`rd_error` 在 `rd_tlast` 握手时有效。写请求需要数据和响应都完成。[读对齐单元](../rtl/dma/idma_read_align.sv)处理半拍偏移，[读后端](../rtl/dma/npu_idma_read.sv)和[写后端](../rtl/dma/npu_idma_write.sv)分别通过 [iDMA 通道](../rtl/dma/npu_idma_channel.sv)发出物理突发。

## axi_read_master

源码：[rtl/dma/axi_read_master.sv](../rtl/dma/axi_read_master.sv)

| 参数 | 类型 | 默认值/派生表达式 |
|---|---|---|
| `ADDR_WIDTH` | `int unsigned` | `64` |
| `DATA_WIDTH` | `int unsigned` | `32` |
| `ID_WIDTH` | `int unsigned` | `1` |

| 端口 | 方向 | 数据类型/每项位宽 | 数组维度 |
|---|---|---|---|
| `clk` | 输入 | `1 位` | — |
| `reset` | 输入 | `1 位` | — |
| `req_valid` | 输入 | `1 位` | — |
| `req_ready` | 输出 | `1 位` | — |
| `req_addr` | 输入 | `[ADDR_WIDTH-1:0]` | — |
| `req_beats` | 输入 | `[31:0]` | — |
| `data_valid` | 输出 | `1 位` | — |
| `data_ready` | 输入 | `1 位` | — |
| `data` | 输出 | `[DATA_WIDTH-1:0]` | — |
| `data_last` | 输出 | `1 位` | — |
| `busy` | 输出 | `1 位` | — |
| `done` | 输出 | `1 位` | — |
| `error` | 输出 | `1 位` | — |
| `m_axi_arid` | 输出 | `[ID_WIDTH-1:0]` | — |
| `m_axi_araddr` | 输出 | `[ADDR_WIDTH-1:0]` | — |
| `m_axi_arlen` | 输出 | `[7:0]` | — |
| `m_axi_arsize` | 输出 | `[2:0]` | — |
| `m_axi_arburst` | 输出 | `[1:0]` | — |
| `m_axi_arvalid` | 输出 | `1 位` | — |
| `m_axi_arready` | 输入 | `1 位` | — |
| `m_axi_rid` | 输入 | `[ID_WIDTH-1:0]` | — |
| `m_axi_rdata` | 输入 | `[DATA_WIDTH-1:0]` | — |
| `m_axi_rresp` | 输入 | `[1:0]` | — |
| `m_axi_rlast` | 输入 | `1 位` | — |
| `m_axi_rvalid` | 输入 | `1 位` | — |
| `m_axi_rready` | 输出 | `1 位` | — |

## axi_read_mux

源码：[rtl/dma/axi_read_mux.sv](../rtl/dma/axi_read_mux.sv)

顶层只有一个 64 位实例 `u_axi64_arbiter`。`desc_*` 接 AXI32 读宽度适配器的 64 位输出，`gemm_*` 接 `conv_buf` 的外部读口。两者覆盖的请求见 [npu_top](#npu_top)。空闲时 `desc_*` 优先。AR 有效后即锁定来源，包括等待 ARREADY 的周期，直到 `RVALID && RREADY && RLAST` 才释放。

| 参数 | 类型 | 默认值/派生表达式 |
|---|---|---|
| `ADDR_WIDTH` | `int unsigned` | `64` |
| `DATA_WIDTH` | `int unsigned` | `32` |
| `ID_WIDTH` | `int unsigned` | `1` |

| 端口 | 方向 | 数据类型/每项位宽 | 数组维度 |
|---|---|---|---|
| `clk` | 输入 | `1 位` | — |
| `reset` | 输入 | `1 位` | — |
| `desc_arid` | 输入 | `[ID_WIDTH-1:0]` | — |
| `desc_araddr` | 输入 | `[ADDR_WIDTH-1:0]` | — |
| `desc_arlen` | 输入 | `[7:0]` | — |
| `desc_arsize` | 输入 | `[2:0]` | — |
| `desc_arburst` | 输入 | `[1:0]` | — |
| `desc_arvalid` | 输入 | `1 位` | — |
| `desc_arready` | 输出 | `1 位` | — |
| `desc_rid` | 输出 | `[ID_WIDTH-1:0]` | — |
| `desc_rdata` | 输出 | `[DATA_WIDTH-1:0]` | — |
| `desc_rresp` | 输出 | `[1:0]` | — |
| `desc_rlast` | 输出 | `1 位` | — |
| `desc_rvalid` | 输出 | `1 位` | — |
| `desc_rready` | 输入 | `1 位` | — |
| `gemm_arid` | 输入 | `[ID_WIDTH-1:0]` | — |
| `gemm_araddr` | 输入 | `[ADDR_WIDTH-1:0]` | — |
| `gemm_arlen` | 输入 | `[7:0]` | — |
| `gemm_arsize` | 输入 | `[2:0]` | — |
| `gemm_arburst` | 输入 | `[1:0]` | — |
| `gemm_arvalid` | 输入 | `1 位` | — |
| `gemm_arready` | 输出 | `1 位` | — |
| `gemm_rid` | 输出 | `[ID_WIDTH-1:0]` | — |
| `gemm_rdata` | 输出 | `[DATA_WIDTH-1:0]` | — |
| `gemm_rresp` | 输出 | `[1:0]` | — |
| `gemm_rlast` | 输出 | `1 位` | — |
| `gemm_rvalid` | 输出 | `1 位` | — |
| `gemm_rready` | 输入 | `1 位` | — |
| `m_axi_arid` | 输出 | `[ID_WIDTH-1:0]` | — |
| `m_axi_araddr` | 输出 | `[ADDR_WIDTH-1:0]` | — |
| `m_axi_arlen` | 输出 | `[7:0]` | — |
| `m_axi_arsize` | 输出 | `[2:0]` | — |
| `m_axi_arburst` | 输出 | `[1:0]` | — |
| `m_axi_arvalid` | 输出 | `1 位` | — |
| `m_axi_arready` | 输入 | `1 位` | — |
| `m_axi_rid` | 输入 | `[ID_WIDTH-1:0]` | — |
| `m_axi_rdata` | 输入 | `[DATA_WIDTH-1:0]` | — |
| `m_axi_rresp` | 输入 | `[1:0]` | — |
| `m_axi_rlast` | 输入 | `1 位` | — |
| `m_axi_rvalid` | 输入 | `1 位` | — |
| `m_axi_rready` | 输出 | `1 位` | — |

## axi_read_width_adapter

源码：[rtl/dma/axi_read_width_adapter.sv](../rtl/dma/axi_read_width_adapter.sv)

仅接受 4 字节对齐的 AXI32 INCR 请求。非法请求在本地按原字数返回 DECERR。外部 RLAST 提前时，适配器对当前和剩余字返回 SLVERR。RLAST 迟到时，先接收至 RLAST，再对剩余字返回 SLVERR。外部设备必须最终返回 RLAST。

| 参数 | 类型 | 默认值/派生表达式 |
|---|---|---|
| `ADDR_WIDTH` | `int unsigned` | `64` |
| `ID_WIDTH` | `int unsigned` | `1` |

| 端口 | 方向 | 数据类型/每项位宽 | 数组维度 |
|---|---|---|---|
| `clk` | 输入 | `1 位` | — |
| `reset` | 输入 | `1 位` | — |
| `s_arid` | 输入 | `[ID_WIDTH-1:0]` | — |
| `s_araddr` | 输入 | `[ADDR_WIDTH-1:0]` | — |
| `s_arlen` | 输入 | `[7:0]` | — |
| `s_arsize` | 输入 | `[2:0]` | — |
| `s_arburst` | 输入 | `[1:0]` | — |
| `s_arvalid` | 输入 | `1 位` | — |
| `s_arready` | 输出 | `1 位` | — |
| `s_rid` | 输出 | `[ID_WIDTH-1:0]` | — |
| `s_rdata` | 输出 | `[31:0]` | — |
| `s_rresp` | 输出 | `[1:0]` | — |
| `s_rlast` | 输出 | `1 位` | — |
| `s_rvalid` | 输出 | `1 位` | — |
| `s_rready` | 输入 | `1 位` | — |
| `m_arid` | 输出 | `[ID_WIDTH-1:0]` | — |
| `m_araddr` | 输出 | `[ADDR_WIDTH-1:0]` | — |
| `m_arlen` | 输出 | `[7:0]` | — |
| `m_arsize` | 输出 | `[2:0]` | — |
| `m_arburst` | 输出 | `[1:0]` | — |
| `m_arvalid` | 输出 | `1 位` | — |
| `m_arready` | 输入 | `1 位` | — |
| `m_rid` | 输入 | `[ID_WIDTH-1:0]` | — |
| `m_rdata` | 输入 | `[63:0]` | — |
| `m_rresp` | 输入 | `[1:0]` | — |
| `m_rlast` | 输入 | `1 位` | — |
| `m_rvalid` | 输入 | `1 位` | — |
| `m_rready` | 输出 | `1 位` | — |

## axi_write_width_adapter

源码：[rtl/dma/axi_write_width_adapter.sv](../rtl/dma/axi_write_width_adapter.sv)

内部 `s_*` 端接收 4 字节对齐、单页内的 AXI32 INCR 写请求，外部 `m_*` 端发出 8 字节对齐的 AXI64 写请求。每笔请求保留原 ID 和 B 响应，最多一笔写事务在途。该模块仅用于原 DMA 的 `AXI_WRITE_WIDTH=64` 配置。

| 参数 | 类型 | 默认值/派生表达式 |
|---|---|---|
| `ADDR_WIDTH` | `int unsigned` | `64` |
| `ID_WIDTH` | `int unsigned` | `1` |

| 端口 | 方向 | 数据类型/每项位宽 | 数组维度 |
|---|---|---|---|
| `clk` | 输入 | `1 位` | — |
| `reset` | 输入 | `1 位` | — |
| `s_awid` | 输入 | `[ID_WIDTH-1:0]` | — |
| `s_awaddr` | 输入 | `[ADDR_WIDTH-1:0]` | — |
| `s_awlen` | 输入 | `[7:0]` | — |
| `s_awsize` | 输入 | `[2:0]` | — |
| `s_awburst` | 输入 | `[1:0]` | — |
| `s_awvalid` | 输入 | `1 位` | — |
| `s_awready` | 输出 | `1 位` | — |
| `s_wdata` | 输入 | `[31:0]` | — |
| `s_wstrb` | 输入 | `[3:0]` | — |
| `s_wlast` | 输入 | `1 位` | — |
| `s_wvalid` | 输入 | `1 位` | — |
| `s_wready` | 输出 | `1 位` | — |
| `s_bid` | 输出 | `[ID_WIDTH-1:0]` | — |
| `s_bresp` | 输出 | `[1:0]` | — |
| `s_bvalid` | 输出 | `1 位` | — |
| `s_bready` | 输入 | `1 位` | — |
| `m_awid` | 输出 | `[ID_WIDTH-1:0]` | — |
| `m_awaddr` | 输出 | `[ADDR_WIDTH-1:0]` | — |
| `m_awlen` | 输出 | `[7:0]` | — |
| `m_awsize` | 输出 | `[2:0]` | — |
| `m_awburst` | 输出 | `[1:0]` | — |
| `m_awvalid` | 输出 | `1 位` | — |
| `m_awready` | 输入 | `1 位` | — |
| `m_wdata` | 输出 | `[63:0]` | — |
| `m_wstrb` | 输出 | `[7:0]` | — |
| `m_wlast` | 输出 | `1 位` | — |
| `m_wvalid` | 输出 | `1 位` | — |
| `m_wready` | 输入 | `1 位` | — |
| `m_bid` | 输入 | `[ID_WIDTH-1:0]` | — |
| `m_bresp` | 输入 | `[1:0]` | — |
| `m_bvalid` | 输入 | `1 位` | — |
| `m_bready` | 输出 | `1 位` | — |

## axi_write_master

源码：[rtl/dma/axi_write_master.sv](../rtl/dma/axi_write_master.sv)

AW 和 W 可按任意先后顺序握手。主机等待两者都完成后才接收 B。每个突发受页边界和 256 拍限制，BID 非零或 BRESP 非 OKAY 均报告错误。

| 参数 | 类型 | 默认值/派生表达式 |
|---|---|---|
| `ADDR_WIDTH` | `int unsigned` | `64` |
| `DATA_WIDTH` | `int unsigned` | `32` |
| `ID_WIDTH` | `int unsigned` | `1` |
| `REGISTER_RESPONSE` | `bit` | `1`，置零时允许最后一次 B 握手同拍完成 |
| `DRAIN_ON_ERROR` | `bit` | `0`，置一时出错后仍消费本条请求余下的数据 |

| 端口 | 方向 | 数据类型/每项位宽 | 数组维度 |
|---|---|---|---|
| `clk` | 输入 | `1 位` | — |
| `reset` | 输入 | `1 位` | — |
| `req_valid` | 输入 | `1 位` | — |
| `req_ready` | 输出 | `1 位` | — |
| `req_addr` | 输入 | `[ADDR_WIDTH-1:0]` | — |
| `req_beats` | 输入 | `[31:0]` | — |
| `data_valid` | 输入 | `1 位` | — |
| `data_ready` | 输出 | `1 位` | — |
| `data` | 输入 | `[DATA_WIDTH-1:0]` | — |
| `busy` | 输出 | `1 位` | — |
| `done` | 输出 | `1 位` | — |
| `error` | 输出 | `1 位` | — |
| `m_axi_awid` | 输出 | `[ID_WIDTH-1:0]` | — |
| `m_axi_awaddr` | 输出 | `[ADDR_WIDTH-1:0]` | — |
| `m_axi_awlen` | 输出 | `[7:0]` | — |
| `m_axi_awsize` | 输出 | `[2:0]` | — |
| `m_axi_awburst` | 输出 | `[1:0]` | — |
| `m_axi_awvalid` | 输出 | `1 位` | — |
| `m_axi_awready` | 输入 | `1 位` | — |
| `m_axi_wdata` | 输出 | `[DATA_WIDTH-1:0]` | — |
| `m_axi_wstrb` | 输出 | `[(DATA_WIDTH/8)-1:0]` | — |
| `m_axi_wlast` | 输出 | `1 位` | — |
| `m_axi_wvalid` | 输出 | `1 位` | — |
| `m_axi_wready` | 输入 | `1 位` | — |
| `m_axi_bid` | 输入 | `[ID_WIDTH-1:0]` | — |
| `m_axi_bresp` | 输入 | `[1:0]` | — |
| `m_axi_bvalid` | 输入 | `1 位` | — |
| `m_axi_bready` | 输出 | `1 位` | — |

## conv_patch_reader

源码：[rtl/dma/conv_patch_reader.sv](../rtl/dma/conv_patch_reader.sv)

卷积窗口越界时，读取器复用 64 位拼接通路，每次填入 1 至 8 个 `pad_zero_point`，不发起外存读取。补零在当前 K 块或核行末尾截断。左边界还要截断到首个有效像素，整条无效 M lane 可以直接补到 K 块末尾。只有拼接器接受数据时才推进 `index_q`。未使用的 SRAM 尾字节仍写入字面值 0。

| 参数 | 类型 | 默认值/派生表达式 |
|---|---|---|
| `ADDR_WIDTH` | `int unsigned` | `64` |
| `ROWS` | `int unsigned` | `4` |
| `K_DEPTH` | `int unsigned` | `256` |
| `MEM_WORD_WIDTH` | `int unsigned` | `64` |
| `BUFFER_COUNT` | `int unsigned` | `2` |
| `MAX_REQUEST_BEATS` | `int unsigned` | `64` |
| `K_SIZE_WIDTH` | `int unsigned` | `$clog2(K_DEPTH + 1)` |
| `WORD_DEPTH` | `int unsigned` | `(K_DEPTH + MEM_WORD_WIDTH/8 - 1) / (MEM_WORD_WIDTH/8)` |
| `WORD_ADDR_WIDTH` | `int unsigned` | `(WORD_DEPTH <= 1) ? 1 : $clog2(WORD_DEPTH)` |
| `LANE_WIDTH` | `int unsigned` | `(ROWS <= 1) ? 1 : $clog2(ROWS)` |
| `BANK_WIDTH` | `int unsigned` | `(BUFFER_COUNT <= 1) ? 1 : $clog2(BUFFER_COUNT)` |

| 端口 | 方向 | 数据类型/每项位宽 | 数组维度 |
|---|---|---|---|
| `clk` | 输入 | `1 位` | — |
| `reset` | 输入 | `1 位` | — |
| `load_req` | 输入 | `1 位` | — |
| `load_accept` | 输出 | `1 位` | — |
| `input_base` | 输入 | `[ADDR_WIDTH-1:0]` | — |
| `input_h` | 输入 | `[31:0]` | — |
| `input_w` | 输入 | `[31:0]` | — |
| `input_c` | 输入 | `[31:0]` | — |
| `kernel_h` | 输入 | `[31:0]` | — |
| `kernel_w` | 输入 | `[31:0]` | — |
| `stride_h` | 输入 | `[31:0]` | — |
| `stride_w` | 输入 | `[31:0]` | — |
| `pad_top` | 输入 | `[31:0]` | — |
| `pad_left` | 输入 | `[31:0]` | — |
| `pad_zero_point` | 输入 | `signed [7:0]` | — |
| `output_w` | 输入 | `[31:0]` | — |
| `output_positions` | 输入 | `[31:0]` | — |
| `m_start` | 输入 | `[31:0]` | — |
| `k_start` | 输入 | `[31:0]` | — |
| `load_size` | 输入 | `[K_SIZE_WIDTH-1:0]` | — |
| `load_done` | 输出 | `1 位` | — |
| `busy` | 输出 | `1 位` | — |
| `error` | 输出 | `1 位` | — |
| `bank_load_req` | 输出 | `1 位` | — |
| `bank_load_grant` | 输入 | `1 位` | — |
| `bank_load_bank` | 输入 | `[BANK_WIDTH-1:0]` | — |
| `bank_load_done` | 输出 | `1 位` | — |
| `rd_req_valid` | 输出 | `1 位` | — |
| `rd_req_ready` | 输入 | `1 位` | — |
| `rd_req_addr` | 输出 | `[ADDR_WIDTH-1:0]` | — |
| `rd_req_beats` | 输出 | `[31:0]` | — |
| `rd_data_valid` | 输入 | `1 位` | — |
| `rd_data_ready` | 输出 | `1 位` | — |
| `rd_data` | 输入 | `[MEM_WORD_WIDTH-1:0]` | — |
| `rd_data_last` | 输入 | `1 位` | — |
| `rd_done` | 输入 | `1 位` | — |
| `rd_error` | 输入 | `1 位` | — |
| `buffer_wen` | 输出 | `1 位` | — |
| `buffer_wbank` | 输出 | `[BANK_WIDTH-1:0]` | — |
| `buffer_wlane` | 输出 | `[LANE_WIDTH-1:0]` | — |
| `buffer_waddr` | 输出 | `[WORD_ADDR_WIDTH-1:0]` | — |
| `buffer_wdata` | 输出 | `[MEM_WORD_WIDTH-1:0]` | — |

## matrix_operand_reader

源码：[rtl/dma/matrix_operand_reader.sv](../rtl/dma/matrix_operand_reader.sv)

当 `strided_axi_reader` 因读错误提前结束时，`matrix_operand_reader` 向 `operand_packer` 补零至物理 tile 装载完成，使 bank 能够结束装载，同时上报本次读错误。

| 参数 | 类型 | 默认值/派生表达式 |
|---|---|---|
| `ADDR_WIDTH` | `int unsigned` | `64` |
| `ELEM_WIDTH` | `int unsigned` | `8` |
| `LANE_COUNT` | `int unsigned` | `4` |
| `MEM_WORD_WIDTH` | `int unsigned` | `32` |
| `K_DEPTH` | `int unsigned` | `256` |
| `BUFFER_COUNT` | `int unsigned` | `2` |
| `K_SIZE_WIDTH` | `int unsigned` | `$clog2(K_DEPTH + 1)` |
| `ELEMS_PER_WORD` | `int unsigned` | `MEM_WORD_WIDTH / ELEM_WIDTH` |
| `WORD_DEPTH` | `int unsigned` | `(K_DEPTH + ELEMS_PER_WORD - 1) / ELEMS_PER_WORD` |
| `WORD_ADDR_WIDTH` | `int unsigned` | `(WORD_DEPTH <= 1) ? 1 : $clog2(WORD_DEPTH)` |
| `LANE_WIDTH` | `int unsigned` | `(LANE_COUNT <= 1) ? 1 : $clog2(LANE_COUNT)` |
| `BANK_WIDTH` | `int unsigned` | `(BUFFER_COUNT <= 1) ? 1 : $clog2(BUFFER_COUNT)` |

| 端口 | 方向 | 数据类型/每项位宽 | 数组维度 |
|---|---|---|---|
| `clk` | 输入 | `1 位` | — |
| `reset` | 输入 | `1 位` | — |
| `load_req` | 输入 | `1 位` | — |
| `load_accept` | 输出 | `1 位` | — |
| `base_addr` | 输入 | `[ADDR_WIDTH-1:0]` | — |
| `stride_bytes` | 输入 | `[31:0]` | — |
| `load_size` | 输入 | `[K_SIZE_WIDTH-1:0]` | — |
| `valid_lanes` | 输入 | `[31:0]` | — |
| `load_done` | 输出 | `1 位` | — |
| `busy` | 输出 | `1 位` | — |
| `error` | 输出 | `1 位` | — |
| `bank_load_req` | 输出 | `1 位` | — |
| `bank_load_grant` | 输入 | `1 位` | — |
| `bank_load_bank` | 输入 | `[BANK_WIDTH-1:0]` | — |
| `bank_load_done` | 输出 | `1 位` | — |
| `rd_req_valid` | 输出 | `1 位` | — |
| `rd_req_ready` | 输入 | `1 位` | — |
| `rd_req_addr` | 输出 | `[ADDR_WIDTH-1:0]` | — |
| `rd_req_beats` | 输出 | `[31:0]` | — |
| `rd_data_valid` | 输入 | `1 位` | — |
| `rd_data_ready` | 输出 | `1 位` | — |
| `rd_data` | 输入 | `[MEM_WORD_WIDTH-1:0]` | — |
| `rd_data_last` | 输入 | `1 位` | — |
| `rd_done` | 输入 | `1 位` | — |
| `rd_error` | 输入 | `1 位` | — |
| `buffer_wen` | 输出 | `1 位` | — |
| `buffer_wbank` | 输出 | `[BANK_WIDTH-1:0]` | — |
| `buffer_wlane` | 输出 | `[LANE_WIDTH-1:0]` | — |
| `buffer_waddr` | 输出 | `[WORD_ADDR_WIDTH-1:0]` | — |
| `buffer_wdata` | 输出 | `[MEM_WORD_WIDTH-1:0]` | — |

## pool_coordinate_mapper

源码：[rtl/compute/pool_coordinate_mapper.sv](../rtl/compute/pool_coordinate_mapper.sv)

卷积坐标透传；全连接第0个物理行使用 `pixel_q`、`channel_q` 输出坐标，其他补齐行不输出。复位、接受新命令时清零；`start` 锁存已校验配置的末通道起点并从零开始。仅 `fc_fire` 时按 COLS 推进通道，到末通道组后回绕并推进像素。模块不缓冲数据，反压期间坐标保持稳定。引擎在启动前检查形状，并用仿真断言检查源输出编号与累计接收数量一致。

| 参数 | 类型 | 默认值 |
|---|---|---|
| `COLS` | `int unsigned` | `4` |

| 端口 | 方向 | 位宽 | 含义 |
|---|---|---|---|
| `clk` | 输入 | 1 | 时钟 |
| `reset` | 输入 | 1 | 高有效同步复位 |
| `clear` | 输入 | 1 | 接受新命令时清零并取消配置 |
| `start` | 输入 | 1 | `fc_pool_start`，初始化计数器并锁存配置 |
| `fc_fire` | 输入 | 1 | 真实 FC 结果被池化成功接收；一次接收完整 COLS 通道 |
| `fc_mode` | 输入 | 1 | 全连接坐标模式 |
| `source_spatial_index` | 输入 | 32 | 原结果的物理行号/卷积空间索引 |
| `source_channel_base` | 输入 | 32 | 原结果的输出神经元/通道起点 |
| `fc_channels` | 输入 | 32 | 软件声明的重排通道数，`start` 时采样，整层保持稳定 |
| `mapped_valid` | 输出 | 1 | 当前数据是否应送池化 |
| `mapped_spatial_index` | 输出 | 32 | 池化输入的空间索引 |
| `mapped_channel_base` | 输出 | 32 | 池化输入的通道起点 |
| `mapping_error` | 输出 | 1 | 真实 FC 行尚未配置或逻辑通道数非法 |

## operand_fetch

源码：[rtl/dma/operand_fetch.sv](../rtl/dma/operand_fetch.sv)

下表的 `m_axi_arlen` 在原 DMA 中为 8 位突发长度，启用 `NPU_IDMA` 时扩展为 32 位逻辑长度。两者均按 64 位拍数减一编码。子模块完成时才采样对应错误。

| 参数 | 类型 | 默认值/派生表达式 |
|---|---|---|
| `ADDR_WIDTH` | `int unsigned` | `64` |
| `ELEM_WIDTH` | `int unsigned` | `8` |
| `MEM_WORD_WIDTH` | `int unsigned` | `64` |
| `ID_WIDTH` | `int unsigned` | `1` |
| `A_LANE_COUNT` | `int unsigned` | `4` |
| `B_LANE_COUNT` | `int unsigned` | `4` |
| `K_DEPTH` | `int unsigned` | `256` |
| `A_BUFFER_COUNT` | `int unsigned` | `2` |
| `B_BUFFER_COUNT` | `int unsigned` | `2` |
| `CONV_MAX_REQUEST_BEATS` | `int unsigned` | `64` |
| `K_SIZE_WIDTH` | `int unsigned` | `$clog2(K_DEPTH + 1)` |
| `ELEMS_PER_WORD` | `int unsigned` | `MEM_WORD_WIDTH / ELEM_WIDTH` |
| `WORD_DEPTH` | `int unsigned` | `(K_DEPTH + ELEMS_PER_WORD - 1) / ELEMS_PER_WORD` |
| `WORD_ADDR_WIDTH` | `int unsigned` | `(WORD_DEPTH <= 1) ? 1 : $clog2(WORD_DEPTH)` |
| `A_LANE_WIDTH` | `int unsigned` | `(A_LANE_COUNT <= 1) ? 1 : $clog2(A_LANE_COUNT)` |
| `B_LANE_WIDTH` | `int unsigned` | `(B_LANE_COUNT <= 1) ? 1 : $clog2(B_LANE_COUNT)` |
| `A_BANK_WIDTH` | `int unsigned` | `(A_BUFFER_COUNT <= 1) ? 1 : $clog2(A_BUFFER_COUNT)` |
| `B_BANK_WIDTH` | `int unsigned` | `(B_BUFFER_COUNT <= 1) ? 1 : $clog2(B_BUFFER_COUNT)` |

| 端口 | 方向 | 数据类型/每项位宽 | 数组维度 |
|---|---|---|---|
| `clk` | 输入 | `1 位` | — |
| `reset` | 输入 | `1 位` | — |
| `conv_mode` | 输入 | `1 位` | — |
| `conv_input_base` | 输入 | `[ADDR_WIDTH-1:0]` | — |
| `conv_input_h` | 输入 | `[31:0]` | — |
| `conv_input_w` | 输入 | `[31:0]` | — |
| `conv_input_c` | 输入 | `[31:0]` | — |
| `conv_kernel_h` | 输入 | `[31:0]` | — |
| `conv_kernel_w` | 输入 | `[31:0]` | — |
| `conv_stride_h` | 输入 | `[31:0]` | — |
| `conv_stride_w` | 输入 | `[31:0]` | — |
| `conv_pad_top` | 输入 | `[31:0]` | — |
| `conv_pad_left` | 输入 | `[31:0]` | — |
| `conv_pad_zero_point` | 输入 | `signed [7:0]` | — |
| `conv_output_w` | 输入 | `[31:0]` | — |
| `conv_output_positions` | 输入 | `[31:0]` | — |
| `conv_m_start` | 输入 | `[31:0]` | — |
| `conv_k_start` | 输入 | `[31:0]` | — |
| `a_load_req` | 输入 | `1 位` | — |
| `a_load_accept` | 输出 | `1 位` | — |
| `a_base_addr` | 输入 | `[ADDR_WIDTH-1:0]` | — |
| `a_stride_bytes` | 输入 | `[31:0]` | — |
| `a_load_size` | 输入 | `[K_SIZE_WIDTH-1:0]` | — |
| `a_valid_lanes` | 输入 | `[31:0]` | — |
| `a_load_done` | 输出 | `1 位` | — |
| `a_load_error` | 输出 | `1 位` | — |
| `b_load_req` | 输入 | `1 位` | — |
| `b_load_accept` | 输出 | `1 位` | — |
| `b_base_addr` | 输入 | `[ADDR_WIDTH-1:0]` | — |
| `b_stride_bytes` | 输入 | `[31:0]` | — |
| `b_load_size` | 输入 | `[K_SIZE_WIDTH-1:0]` | — |
| `b_valid_lanes` | 输入 | `[31:0]` | — |
| `b_load_done` | 输出 | `1 位` | — |
| `b_load_error` | 输出 | `1 位` | — |
| `a_bank_load_req` | 输出 | `1 位` | — |
| `a_bank_load_grant` | 输入 | `1 位` | — |
| `a_bank_load_bank` | 输入 | `[A_BANK_WIDTH-1:0]` | — |
| `a_bank_load_done` | 输出 | `1 位` | — |
| `b_bank_load_req` | 输出 | `1 位` | — |
| `b_bank_load_grant` | 输入 | `1 位` | — |
| `b_bank_load_bank` | 输入 | `[B_BANK_WIDTH-1:0]` | — |
| `b_bank_load_done` | 输出 | `1 位` | — |
| `a_wen` | 输出 | `1 位` | — |
| `a_wbank` | 输出 | `[A_BANK_WIDTH-1:0]` | — |
| `a_wlane` | 输出 | `[A_LANE_WIDTH-1:0]` | — |
| `a_waddr` | 输出 | `[WORD_ADDR_WIDTH-1:0]` | — |
| `a_wdata` | 输出 | `[MEM_WORD_WIDTH-1:0]` | — |
| `b_wen` | 输出 | `1 位` | — |
| `b_wbank` | 输出 | `[B_BANK_WIDTH-1:0]` | — |
| `b_wlane` | 输出 | `[B_LANE_WIDTH-1:0]` | — |
| `b_waddr` | 输出 | `[WORD_ADDR_WIDTH-1:0]` | — |
| `b_wdata` | 输出 | `[MEM_WORD_WIDTH-1:0]` | — |
| `busy` | 输出 | `1 位` | — |
| `error` | 输出 | `1 位` | — |
| `m_axi_arid` | 输出 | `[ID_WIDTH-1:0]` | — |
| `m_axi_araddr` | 输出 | `[ADDR_WIDTH-1:0]` | — |
| `m_axi_arlen` | 输出 | `[7:0]` | — |
| `m_axi_arsize` | 输出 | `[2:0]` | — |
| `m_axi_arburst` | 输出 | `[1:0]` | — |
| `m_axi_arvalid` | 输出 | `1 位` | — |
| `m_axi_arready` | 输入 | `1 位` | — |
| `m_axi_rid` | 输入 | `[ID_WIDTH-1:0]` | — |
| `m_axi_rdata` | 输入 | `[MEM_WORD_WIDTH-1:0]` | — |
| `m_axi_rresp` | 输入 | `[1:0]` | — |
| `m_axi_rlast` | 输入 | `1 位` | — |
| `m_axi_rvalid` | 输入 | `1 位` | — |
| `m_axi_rready` | 输出 | `1 位` | — |

## operand_request_arbiter

源码：[rtl/dma/operand_request_arbiter.sv](../rtl/dma/operand_request_arbiter.sv)

| 参数 | 类型 | 默认值/派生表达式 |
|---|---|---|
| `ADDR_WIDTH` | `int unsigned` | `64` |
| `DATA_WIDTH` | `int unsigned` | `32` |

| 端口 | 方向 | 数据类型/每项位宽 | 数组维度 |
|---|---|---|---|
| `clk` | 输入 | `1 位` | — |
| `reset` | 输入 | `1 位` | — |
| `m0_req_valid` | 输入 | `1 位` | — |
| `m0_req_ready` | 输出 | `1 位` | — |
| `m0_req_addr` | 输入 | `[ADDR_WIDTH-1:0]` | — |
| `m0_req_beats` | 输入 | `[31:0]` | — |
| `m0_data_valid` | 输出 | `1 位` | — |
| `m0_data_ready` | 输入 | `1 位` | — |
| `m0_data` | 输出 | `[DATA_WIDTH-1:0]` | — |
| `m0_data_last` | 输出 | `1 位` | — |
| `m0_done` | 输出 | `1 位` | — |
| `m0_error` | 输出 | `1 位` | — |
| `m1_req_valid` | 输入 | `1 位` | — |
| `m1_req_ready` | 输出 | `1 位` | — |
| `m1_req_addr` | 输入 | `[ADDR_WIDTH-1:0]` | — |
| `m1_req_beats` | 输入 | `[31:0]` | — |
| `m1_data_valid` | 输出 | `1 位` | — |
| `m1_data_ready` | 输入 | `1 位` | — |
| `m1_data` | 输出 | `[DATA_WIDTH-1:0]` | — |
| `m1_data_last` | 输出 | `1 位` | — |
| `m1_done` | 输出 | `1 位` | — |
| `m1_error` | 输出 | `1 位` | — |
| `s_req_valid` | 输出 | `1 位` | — |
| `s_req_ready` | 输入 | `1 位` | — |
| `s_req_addr` | 输出 | `[ADDR_WIDTH-1:0]` | — |
| `s_req_beats` | 输出 | `[31:0]` | — |
| `s_data_valid` | 输入 | `1 位` | — |
| `s_data_ready` | 输出 | `1 位` | — |
| `s_data` | 输入 | `[DATA_WIDTH-1:0]` | — |
| `s_data_last` | 输入 | `1 位` | — |
| `s_done` | 输入 | `1 位` | — |
| `s_error` | 输入 | `1 位` | — |

## quant_param_loader

源码：[rtl/dma/quant_param_loader.sv](../rtl/dma/quant_param_loader.sv)

| 参数 | 类型 | 默认值/派生表达式 |
|---|---|---|
| `ADDR_WIDTH` | `int unsigned` | `64` |
| `COLS` | `int unsigned` | `4` |
| `DATA_WIDTH` | `int unsigned` | `32` |
| `BIAS_WIDTH` | `int unsigned` | `32` |

| 端口 | 方向 | 数据类型/每项位宽 | 数组维度 |
|---|---|---|---|
| `clk` | 输入 | `1 位` | — |
| `reset` | 输入 | `1 位` | — |
| `global_load_req` | 输入 | `1 位` | — |
| `global_load_accept` | 输出 | `1 位` | — |
| `global_param_addr` | 输入 | `[ADDR_WIDTH-1:0]` | — |
| `fc_pool_en` | 输入 | `1 位` | — |
| `global_load_done` | 输出 | `1 位` | — |
| `bias_load_req` | 输入 | `1 位` | — |
| `bias_load_accept` | 输出 | `1 位` | — |
| `bias_addr` | 输入 | `[ADDR_WIDTH-1:0]` | — |
| `per_channel_en` | 输入 | `1 位` | — |
| `bias_valid_cols` | 输入 | `[31:0]` | — |
| `bias_load_done` | 输出 | `1 位` | — |
| `multiplier_out` | 输出 | `[31:0]` | — |
| `shift_out` | 输出 | `[5:0]` | — |
| `input_zero_point_out` | 输出 | `signed [7:0]` | — |
| `output_zero_point_out` | 输出 | `signed [7:0]` | — |
| `fc_pool_h_out` | 输出 | `[31:0]` | — |
| `fc_pool_w_out` | 输出 | `[31:0]` | — |
| `fc_pool_c_out` | 输出 | `[31:0]` | — |
| `fc_pool_batch_out` | 输出 | `[31:0]` | — |
| `bias_out` | 输出 | `signed [BIAS_WIDTH-1:0]` | `[COLS]` |
| `multiplier_lane_out` | 输出 | `[31:0]` | `[COLS]` |
| `shift_lane_out` | 输出 | `[5:0]` | `[COLS]` |
| `busy` | 输出 | `1 位` | — |
| `error` | 输出 | `1 位` | — |
| `read_req_valid` | 输出 | `1 位` | — |
| `read_req_ready` | 输入 | `1 位` | — |
| `read_req_addr` | 输出 | `[ADDR_WIDTH-1:0]` | — |
| `read_req_beats` | 输出 | `[31:0]` | — |
| `read_data_valid` | 输入 | `1 位` | — |
| `read_data_ready` | 输出 | `1 位` | — |
| `read_data` | 输入 | `[DATA_WIDTH-1:0]` | — |
| `read_data_last` | 输入 | `1 位` | — |

## result_write_dma

源码：[rtl/dma/result_write_dma.sv](../rtl/dma/result_write_dma.sv)

| 参数 | 类型 | 默认值/派生表达式 |
|---|---|---|
| `ADDR_WIDTH` | `int unsigned` | `64` |
| `ROWS` | `int unsigned` | `4` |
| `COLS` | `int unsigned` | `4` |
| `ACC_WIDTH` | `int unsigned` | `32` |
| `AXI_DATA_WIDTH` | `int unsigned` | `32` |
| `ID_WIDTH` | `int unsigned` | `1` |
| `C_ADDR_WIDTH` | `int unsigned` | `8` |

| 端口 | 方向 | 数据类型/每项位宽 | 数组维度 |
|---|---|---|---|
| `clk` | 输入 | `1 位` | — |
| `reset` | 输入 | `1 位` | — |
| `tile_valid` | 输入 | `1 位` | — |
| `tile_accept` | 输出 | `1 位` | — |
| `tile_addr` | 输入 | `[ADDR_WIDTH-1:0]` | — |
| `tile_stride_bytes` | 输入 | `[31:0]` | — |
| `tile_valid_rows` | 输入 | `[31:0]` | — |
| `tile_valid_cols` | 输入 | `[31:0]` | — |
| `int8_mode` | 输入 | `1 位` | — |
| `c_ren` | 输出 | `1 位` | — |
| `c_raddr` | 输出 | `[C_ADDR_WIDTH-1:0]` | — |
| `c_rvalid` | 输入 | `1 位` | — |
| `c_rdata` | 输入 | `[COLS*ACC_WIDTH-1:0]` | — |
| `busy` | 输出 | `1 位` | — |
| `done` | 输出 | `1 位` | — |
| `error` | 输出 | `1 位` | — |
| `m_axi_awid` | 输出 | `[ID_WIDTH-1:0]` | — |
| `m_axi_awaddr` | 输出 | `[ADDR_WIDTH-1:0]` | — |
| `m_axi_awlen` | 输出 | `[7:0]` | — |
| `m_axi_awsize` | 输出 | `[2:0]` | — |
| `m_axi_awburst` | 输出 | `[1:0]` | — |
| `m_axi_awvalid` | 输出 | `1 位` | — |
| `m_axi_awready` | 输入 | `1 位` | — |
| `m_axi_wdata` | 输出 | `[AXI_DATA_WIDTH-1:0]` | — |
| `m_axi_wstrb` | 输出 | `[(AXI_DATA_WIDTH/8)-1:0]` | — |
| `m_axi_wlast` | 输出 | `1 位` | — |
| `m_axi_wvalid` | 输出 | `1 位` | — |
| `m_axi_wready` | 输入 | `1 位` | — |
| `m_axi_bid` | 输入 | `[ID_WIDTH-1:0]` | — |
| `m_axi_bresp` | 输入 | `[1:0]` | — |
| `m_axi_bvalid` | 输入 | `1 位` | — |
| `m_axi_bready` | 输出 | `1 位` | — |

## strided_axi_reader

源码：[rtl/dma/strided_axi_reader.sv](../rtl/dma/strided_axi_reader.sv)

| 参数 | 类型 | 默认值/派生表达式 |
|---|---|---|
| `ADDR_WIDTH` | `int unsigned` | `64` |
| `DATA_WIDTH` | `int unsigned` | `32` |

| 端口 | 方向 | 数据类型/每项位宽 | 数组维度 |
|---|---|---|---|
| `clk` | 输入 | `1 位` | — |
| `reset` | 输入 | `1 位` | — |
| `start` | 输入 | `1 位` | — |
| `base_addr` | 输入 | `[ADDR_WIDTH-1:0]` | — |
| `row_count` | 输入 | `[31:0]` | — |
| `bytes_per_row` | 输入 | `[31:0]` | — |
| `stride_bytes` | 输入 | `[31:0]` | — |
| `rd_req_valid` | 输出 | `1 位` | — |
| `rd_req_ready` | 输入 | `1 位` | — |
| `rd_req_addr` | 输出 | `[ADDR_WIDTH-1:0]` | — |
| `rd_req_beats` | 输出 | `[31:0]` | — |
| `rd_data_valid` | 输入 | `1 位` | — |
| `rd_data_ready` | 输出 | `1 位` | — |
| `rd_data` | 输入 | `[DATA_WIDTH-1:0]` | — |
| `rd_data_last` | 输入 | `1 位` | — |
| `rd_done` | 输入 | `1 位` | — |
| `rd_error` | 输入 | `1 位` | — |
| `out_valid` | 输出 | `1 位` | — |
| `out_ready` | 输入 | `1 位` | — |
| `out_data` | 输出 | `[DATA_WIDTH-1:0]` | — |
| `busy` | 输出 | `1 位` | — |
| `done` | 输出 | `1 位` | — |
| `error` | 输出 | `1 位` | — |

## operand_bank_controller

源码：[rtl/memory/operand_bank_controller.sv](../rtl/memory/operand_bank_controller.sv)

| 参数 | 类型 | 默认值/派生表达式 |
|---|---|---|
| `BUFFER_COUNT` | `int` | `1` |

| 端口 | 方向 | 数据类型/每项位宽 | 数组维度 |
|---|---|---|---|
| `clk` | 输入 | `1 位` | — |
| `reset` | 输入 | `1 位` | — |
| `load_req` | 输入 | `1 位` | — |
| `load_grant` | 输出 | `1 位` | — |
| `load_bank` | 输出 | `1 位` | — |
| `load_done` | 输入 | `1 位` | — |
| `compute_req` | 输入 | `1 位` | — |
| `compute_grant` | 输出 | `1 位` | — |
| `compute_bank` | 输出 | `1 位` | — |
| `compute_done` | 输入 | `1 位` | — |
| `release_bank` | 输入 | `1 位` | — |

## operand_banks

源码：[rtl/memory/operand_banks.sv](../rtl/memory/operand_banks.sv)

| 参数 | 类型 | 默认值/派生表达式 |
|---|---|---|
| `ELEM_WIDTH` | `int unsigned` | `8` |
| `LANE_COUNT` | `int unsigned` | `4` |
| `MEM_WORD_WIDTH` | `int unsigned` | `32` |
| `K_DEPTH` | `int unsigned` | `256` |
| `BUFFER_COUNT` | `int unsigned` | `2` |
| `K_ADDR_WIDTH` | `int unsigned` | `(K_DEPTH <= 1) ? 1 : $clog2(K_DEPTH)` |
| `ELEMS_PER_WORD` | `int unsigned` | `MEM_WORD_WIDTH / ELEM_WIDTH` |
| `WORD_DEPTH` | `int unsigned` | `(K_DEPTH + ELEMS_PER_WORD - 1) / ELEMS_PER_WORD` |
| `WORD_ADDR_WIDTH` | `int unsigned` | `(WORD_DEPTH <= 1) ? 1 : $clog2(WORD_DEPTH)` |
| `LANE_SEL_WIDTH` | `int unsigned` | `(LANE_COUNT <= 1) ? 1 : $clog2(LANE_COUNT)` |
| `BANK_SEL_WIDTH` | `int unsigned` | `(BUFFER_COUNT <= 1) ? 1 : $clog2(BUFFER_COUNT)` |
| `ELEM_SEL_WIDTH` | `int unsigned` | `(ELEMS_PER_WORD <= 1) ? 1 : $clog2(ELEMS_PER_WORD)` |

| 端口 | 方向 | 数据类型/每项位宽 | 数组维度 |
|---|---|---|---|
| `clk` | 输入 | `1 位` | — |
| `wen` | 输入 | `1 位` | — |
| `wbank` | 输入 | `[BANK_SEL_WIDTH-1:0]` | — |
| `wlane` | 输入 | `[LANE_SEL_WIDTH-1:0]` | — |
| `waddr` | 输入 | `[WORD_ADDR_WIDTH-1:0]` | — |
| `wdata` | 输入 | `[MEM_WORD_WIDTH-1:0]` | — |
| `ren` | 输入 | `1 位` | — |
| `rbank` | 输入 | `[BANK_SEL_WIDTH-1:0]` | — |
| `r_k_index` | 输入 | `[K_ADDR_WIDTH-1:0]` | — |
| `rdata` | 输出 | `[LANE_COUNT*ELEM_WIDTH-1:0]` | — |

## operand_packer

源码：[rtl/memory/operand_packer.sv](../rtl/memory/operand_packer.sv)

| 参数 | 类型 | 默认值/派生表达式 |
|---|---|---|
| `ELEM_WIDTH` | `int unsigned` | `8` |
| `LANE_COUNT` | `int unsigned` | `4` |
| `MEM_WORD_WIDTH` | `int unsigned` | `32` |
| `K_DEPTH` | `int unsigned` | `256` |
| `BUFFER_COUNT` | `int unsigned` | `2` |
| `K_SIZE_WIDTH` | `int unsigned` | `$clog2(K_DEPTH + 1)` |
| `ELEMS_PER_WORD` | `int unsigned` | `MEM_WORD_WIDTH / ELEM_WIDTH` |
| `WORD_DEPTH` | `int unsigned` | `(K_DEPTH + ELEMS_PER_WORD - 1) / ELEMS_PER_WORD` |
| `WORD_ADDR_WIDTH` | `int unsigned` | `(WORD_DEPTH <= 1) ? 1 : $clog2(WORD_DEPTH)` |
| `LANE_WIDTH` | `int unsigned` | `(LANE_COUNT <= 1) ? 1 : $clog2(LANE_COUNT)` |
| `BANK_WIDTH` | `int unsigned` | `(BUFFER_COUNT <= 1) ? 1 : $clog2(BUFFER_COUNT)` |

| 端口 | 方向 | 数据类型/每项位宽 | 数组维度 |
|---|---|---|---|
| `clk` | 输入 | `1 位` | — |
| `reset` | 输入 | `1 位` | — |
| `load_req` | 输入 | `1 位` | — |
| `load_accept` | 输出 | `1 位` | — |
| `load_size` | 输入 | `[K_SIZE_WIDTH-1:0]` | — |
| `load_done` | 输出 | `1 位` | — |
| `busy` | 输出 | `1 位` | — |
| `bank_load_req` | 输出 | `1 位` | — |
| `bank_load_grant` | 输入 | `1 位` | — |
| `bank_load_bank` | 输入 | `[BANK_WIDTH-1:0]` | — |
| `bank_load_done` | 输出 | `1 位` | — |
| `data_valid` | 输入 | `1 位` | — |
| `data_ready` | 输出 | `1 位` | — |
| `data` | 输入 | `[MEM_WORD_WIDTH-1:0]` | — |
| `buffer_wen` | 输出 | `1 位` | — |
| `buffer_wbank` | 输出 | `[BANK_WIDTH-1:0]` | — |
| `buffer_wlane` | 输出 | `[LANE_WIDTH-1:0]` | — |
| `buffer_waddr` | 输出 | `[WORD_ADDR_WIDTH-1:0]` | — |
| `buffer_wdata` | 输出 | `[MEM_WORD_WIDTH-1:0]` | — |

## operand_sram

源码：[rtl/memory/operand_sram.sv](../rtl/memory/operand_sram.sv)

| 参数 | 类型 | 默认值/派生表达式 |
|---|---|---|
| `DATA_WIDTH` | `int` | `64` |
| `DEPTH` | `int` | `32` |
| `ADDR_WIDTH` | `int` | `(DEPTH <= 1) ? 1 : $clog2(DEPTH)` |

| 端口 | 方向 | 数据类型/每项位宽 | 数组维度 |
|---|---|---|---|
| `clk` | 输入 | `1 位` | — |
| `ren` | 输入 | `1 位` | — |
| `raddr` | 输入 | `[ADDR_WIDTH-1:0]` | — |
| `rdata` | 输出 | `[DATA_WIDTH-1:0]` | — |
| `wen` | 输入 | `1 位` | — |
| `waddr` | 输入 | `[ADDR_WIDTH-1:0]` | — |
| `wdata` | 输入 | `[DATA_WIDTH-1:0]` | — |

## result_param_buffer

源码：[rtl/memory/result_param_buffer.sv](../rtl/memory/result_param_buffer.sv)

| 参数 | 类型 | 默认值/派生表达式 |
|---|---|---|
| `SLOTS` | `int unsigned` | `4` |
| `COLS` | `int unsigned` | `4` |
| `TAG_WIDTH` | `int unsigned` | `16` |
| `SLOT_WIDTH` | `int unsigned` | `(SLOTS <= 1) ? 1 : $clog2(SLOTS)` |

| 端口 | 方向 | 数据类型/每项位宽 | 数组维度 |
|---|---|---|---|
| `clk` | 输入 | `1 位` | — |
| `reset` | 输入 | `1 位` | — |
| `clear` | 输入 | `1 位` | — |
| `fill_valid` | 输入 | `1 位` | — |
| `fill_ready` | 输出 | `1 位` | — |
| `fill_slot` | 输入 | `[SLOT_WIDTH-1:0]` | — |
| `fill_n_tile` | 输入 | `[TAG_WIDTH-1:0]` | — |
| `fill_bias` | 输入 | `signed [31:0]` | `[0:COLS-1]` |
| `fill_multiplier` | 输入 | `[31:0]` | `[0:COLS-1]` |
| `fill_shift` | 输入 | `[5:0]` | `[0:COLS-1]` |
| `read_valid` | 输入 | `1 位` | — |
| `read_slot` | 输入 | `[SLOT_WIDTH-1:0]` | — |
| `read_n_tile` | 输入 | `[TAG_WIDTH-1:0]` | — |
| `read_hit` | 输出 | `1 位` | — |
| `read_bias` | 输出 | `signed [31:0]` | `[0:COLS-1]` |
| `read_multiplier` | 输出 | `[31:0]` | `[0:COLS-1]` |
| `read_shift` | 输出 | `[5:0]` | `[0:COLS-1]` |
| `retire_valid` | 输入 | `1 位` | — |
| `retire_slot` | 输入 | `[SLOT_WIDTH-1:0]` | — |
| `retire_n_tile` | 输入 | `[TAG_WIDTH-1:0]` | — |
| `retire_hit` | 输出 | `1 位` | — |

## result_tile_buffer

源码：[rtl/memory/result_tile_buffer.sv](../rtl/memory/result_tile_buffer.sv)

| 参数 | 类型 | 默认值/派生表达式 |
|---|---|---|
| `ROWS` | `int unsigned` | `4` |
| `COLS` | `int unsigned` | `4` |
| `ACC_WIDTH` | `int unsigned` | `32` |
| `ADDR_WIDTH` | `int unsigned` | `64` |
| `C_ADDR_WIDTH` | `int unsigned` | `8` |
| `ROW_WIDTH` | `int unsigned` | `(ROWS <= 1) ? 1 : $clog2(ROWS)` |

| 端口 | 方向 | 数据类型/每项位宽 | 数组维度 |
|---|---|---|---|
| `clk` | 输入 | `1 位` | — |
| `reset` | 输入 | `1 位` | — |
| `clear` | 输入 | `1 位` | — |
| `capture_start` | 输入 | `1 位` | — |
| `capture_ready` | 输出 | `1 位` | — |
| `capture_addr` | 输入 | `[ADDR_WIDTH-1:0]` | — |
| `capture_stride_bytes` | 输入 | `[31:0]` | — |
| `capture_spatial_base` | 输入 | `[31:0]` | — |
| `capture_channel_base` | 输入 | `[31:0]` | — |
| `capture_int8_mode` | 输入 | `1 位` | — |
| `capture_valid_rows` | 输入 | `[31:0]` | — |
| `capture_valid_cols` | 输入 | `[31:0]` | — |
| `capture_row_valid` | 输入 | `1 位` | — |
| `capture_row_ready` | 输出 | `1 位` | — |
| `capture_row_index` | 输入 | `[ROW_WIDTH-1:0]` | — |
| `capture_row_data` | 输入 | `[COLS*ACC_WIDTH-1:0]` | — |
| `capture_done` | 输出 | `1 位` | — |
| `result_valid` | 输出 | `1 位` | — |
| `result_accept` | 输入 | `1 位` | — |
| `result_done` | 输入 | `1 位` | — |
| `result_addr` | 输出 | `[ADDR_WIDTH-1:0]` | — |
| `result_stride_bytes` | 输出 | `[31:0]` | — |
| `result_spatial_base` | 输出 | `[31:0]` | — |
| `result_channel_base` | 输出 | `[31:0]` | — |
| `result_int8_mode` | 输出 | `1 位` | — |
| `result_valid_rows` | 输出 | `[31:0]` | — |
| `result_valid_cols` | 输出 | `[31:0]` | — |
| `dma_ren` | 输入 | `1 位` | — |
| `dma_raddr` | 输入 | `[C_ADDR_WIDTH-1:0]` | — |
| `dma_rdata` | 输出 | `[COLS*ACC_WIDTH-1:0]` | — |
| `busy` | 输出 | `1 位` | — |

## pool_window_buffer 与 pool_max_reducer

源码：[pool_window_buffer.sv](../rtl/compute/pool_window_buffer.sv)、[pool_max_reducer.sv](../rtl/compute/pool_max_reducer.sv)。

`pool_window_buffer` 保存最近 KH 行未经池化的 INT8 数据，并以 `sample_valid/ready`、`sample_data`、`sample_first/last`、输出空间及通道坐标逐样本提供完整窗口。它不执行最大值或其它归约，窗口读取反压时数据与元数据保持稳定。`pool_max_reducer` 是当前使用的独立运算消费者，通过 `result_valid/ready` 向写回端输出每个4通道窗口的最大值；未来其它运算可以复用原始窗口接口。详细端口语义和容量规则见[原始池化输入缓存](pooling_input_buffer.md)。

## stream_maxpool2x2

源码：[rtl/compute/stream_maxpool2x2.sv](../rtl/compute/stream_maxpool2x2.sv)

逐空间位置接收 COLS 路 INT8，先保存原始池化输入，再按窗口读取并完成可配置窗口/步长的 VALID MaxPool。结果通过 `pool_result_dma` 的地址/数据 FIFO 写入外存。历史模块名保留。`cfg_pool_config={stride_w,stride_h,kernel_w,kernel_h}`，每项8位且非零；全零兼容 2×2/步长2。`start` 仅在排空后接受；`busy` 覆盖窗口回放、归约结果、FIFO及未完成的写响应。本地窗口可接收时 `in_ready` 为高，DMA忙不直接关闭输入，FIFO满后逐级反压。每个通道块的空间坐标必须按光栅顺序到达，全通道缓存模式下不同通道块可交错。全通道原始行容量需求为 `kernel_h*input_w*(channels/4)` 个32位字；卷积可按通道块执行，将活跃容量降至 `kernel_h*input_w*(COLS/4)`。最小通道块仍超限时报错且禁止输入/写出。FC 只采用全通道缓存。缓冲保存后处理后的 INT8 原始样本，最大值归约放在读取端，未来可以复用读取端扩展其他池化算子。

| 参数 | 类型 | 默认值 |
|---|---|---|
| `ADDR_WIDTH` | `int unsigned` | `64` |
| `ID_WIDTH` | `int unsigned` | `1` |
| `COLS` | `int unsigned` | `4` |
| `LINE_WORDS` | `int unsigned` | `1024` |
| `OUTPUT_FIFO_DEPTH` | `int unsigned` | `16` |

| 端口 | 方向 | 数据类型/每项位宽 | 数组维度 |
|---|---|---|---|
| `clk` | 输入 | `1 位` | — |
| `reset` | 输入 | `1 位` | — |
| `start` | 输入 | `1 位` | — |
| `cfg_input_h` | 输入 | `[31:0]` | — |
| `cfg_input_w` | 输入 | `[31:0]` | — |
| `cfg_channels` | 输入 | `[31:0]` | — |
| `cfg_pool_config` | 输入 | `[31:0]` | — |
| `cfg_output_base` | 输入 | `[ADDR_WIDTH-1:0]` | — |
| `in_valid` | 输入 | `1 位` | — |
| `in_ready` | 输出 | `1 位` | — |
| `in_data` | 输入 | `[COLS*8-1:0]` | — |
| `in_spatial_index` | 输入 | `[31:0]` | — |
| `in_channel_base` | 输入 | `[31:0]` | — |
| `busy` | 输出 | `1 位` | — |
| `error` | 输出 | `1 位` | — |
| `m_axi_awid` | 输出 | `[ID_WIDTH-1:0]` | — |
| `m_axi_awaddr` | 输出 | `[ADDR_WIDTH-1:0]` | — |
| `m_axi_awlen` | 输出 | `[7:0]` | — |
| `m_axi_awsize` | 输出 | `[2:0]` | — |
| `m_axi_awburst` | 输出 | `[1:0]` | — |
| `m_axi_awvalid` | 输出 | `1 位` | — |
| `m_axi_awready` | 输入 | `1 位` | — |
| `m_axi_wdata` | 输出 | `[31:0]` | — |
| `m_axi_wstrb` | 输出 | `[3:0]` | — |
| `m_axi_wlast` | 输出 | `1 位` | — |
| `m_axi_wvalid` | 输出 | `1 位` | — |
| `m_axi_wready` | 输入 | `1 位` | — |
| `m_axi_bid` | 输入 | `[ID_WIDTH-1:0]` | — |
| `m_axi_bresp` | 输入 | `[1:0]` | — |
| `m_axi_bvalid` | 输入 | `1 位` | — |
| `m_axi_bready` | 输出 | `1 位` | — |

## pool_result_dma

源码：[rtl/dma/pool_result_dma.sv](../rtl/dma/pool_result_dma.sv)

在 `in_valid && in_ready` 时将绝对字节地址和32位数据入队。写回状态机独立取队头，复制到活动寄存器后释放队列位置，再由原 DMA 的 `axi_write_master` 完成单拍 AW/W/B。启用 `NPU_IDMA` 时，`stream_maxpool2x2` 与 `pool_result_dma` 的写侧改用 `wr` 和 `ack`，每项提交一个 4 字节请求，在数据和响应都完成后才退休。地址必须四字节对齐；不连续的地址按入队顺序分别写入。满队列可在同拍出队时接收新项，支持深度1及非二次幂。`clear` 只用于空闲时开始新任务；`error` 锁存请求、BRESP或BID错误，直到 `clear/reset`。`busy` 覆盖队列、活动写和写响应完成事件。

| 参数 | 类型 | 默认值 |
|---|---|---|
| `ADDR_WIDTH` | `int unsigned` | `64` |
| `ID_WIDTH` | `int unsigned` | `1` |
| `FIFO_DEPTH` | `int unsigned` | `16`，正整数 |

| 端口 | 方向 | 位宽 | 含义 |
|---|---|---|---|
| `clk` | 输入 | 1 | 时钟 |
| `reset` | 输入 | 1 | 高有效同步复位 |
| `clear` | 输入 | 1 | 仅空闲时清队列状态和错误 |
| `in_valid` | 输入 | 1 | 入队有效 |
| `in_ready` | 输出 | 1 | 入队可接收 |
| `in_addr` | 输入 | ADDR_WIDTH | 绝对字节地址 |
| `in_data` | 输入 | 32 | 四个INT8池化结果 |
| `busy` | 输出 | 1 | 有排队结果或在途写事务 |
| `error` | 输出 | 1 | 粘性错误 |
| `m_axi_awid` | 输出 | ID_WIDTH | 固定为零的写ID |
| `m_axi_awaddr` | 输出 | ADDR_WIDTH | 写地址 |
| `m_axi_awlen` | 输出 | 8 | 固定为零，单拍写 |
| `m_axi_awsize` | 输出 | 3 | 固定为2，四字节 |
| `m_axi_awburst` | 输出 | 2 | INCR |
| `m_axi_awvalid` | 输出 | 1 | 地址有效 |
| `m_axi_awready` | 输入 | 1 | 地址接收 |
| `m_axi_wdata` | 输出 | 32 | 写数据 |
| `m_axi_wstrb` | 输出 | 4 | 全字节有效 |
| `m_axi_wlast` | 输出 | 1 | 单拍末尾 |
| `m_axi_wvalid` | 输出 | 1 | 写数据有效 |
| `m_axi_wready` | 输入 | 1 | 写数据接收 |
| `m_axi_bid` | 输入 | ID_WIDTH | 写响应ID |
| `m_axi_bresp` | 输入 | 2 | 写响应状态 |
| `m_axi_bvalid` | 输入 | 1 | 写响应有效 |
| `m_axi_bready` | 输出 | 1 | 写响应接收 |

## sync_sram

源码：[rtl/memory/sync_sram.sv](../rtl/memory/sync_sram.sv)

| 参数 | 类型 | 默认值/派生表达式 |
|---|---|---|
| `DATA_WIDTH` | `int` | `32` |
| `DEPTH` | `int` | `256` |
| `ADDR_WIDTH` | `int` | `$clog2(DEPTH)` |

| 端口 | 方向 | 数据类型/每项位宽 | 数组维度 |
|---|---|---|---|
| `clk` | 输入 | `1 位` | — |
| `ren` | 输入 | `1 位` | — |
| `raddr` | 输入 | `[ADDR_WIDTH-1:0]` | — |
| `rdata` | 输出 | `[DATA_WIDTH-1:0]` | — |
| `wen` | 输入 | `1 位` | — |
| `waddr` | 输入 | `[ADDR_WIDTH-1:0]` | — |
| `wdata` | 输入 | `[DATA_WIDTH-1:0]` | — |


## conv_buf

[调度与端口协议](conv_buf.md) · [控制器端口](../rtl/control/conv_buf.sv)

`start/ready` 接收解码后保持稳定的层配置，`launch/engine_ready` 发出子命令，`engine_done/engine_error` 回收子命令。输出 `m_offset/n_offset/m_count/n_count` 均为 32 位。最后以 `done/failed` 向命令前端报告。内部 `s_*` 传递操作数读请求与响应，启用 `NPU_IDMA` 后也传递独立池化和 ADD 的旁路读取。`s_len` 在 iDMA 模式下为 32 位逻辑长度，在原 DMA 模式下为 8 位突发长度，均编码为拍数减一。外部 `ar*/r*` 接共享 AXI64 仲裁器，ID 宽度继承顶层。性能采样输入为 `pe_active/mac_fires/report_done/logical_k`。

## conv_buf_bank

[Bank 端口](../rtl/memory/conv_buf_bank.sv)采用字节地址 `raddr/waddr`、独立使能 `ren/wen` 和默认 64 位 `wdata/rdata`。同 Bank 写优先，`conflict` 表示读未被接受，读端需要重试。上层通过分阶段装载和预取分区保证冲突不可达。
