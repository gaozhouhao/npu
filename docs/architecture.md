# NPU 项目阅读说明

本项目是一套由 DDR 描述符驱动的整数 NPU。默认计算阵列为 4×4，输入为有符号 INT8，乘加结果为 INT32。一次启动可以顺序执行 GEMM、Conv2D、可配置 MaxPool、Global Average Pool 和残差 ADD；全连接层通过 GEMM 执行。Bias、逐张量或逐通道重定量以及 ReLU 位于矩阵乘加之后。

从 [npu_top](../rtl/npu_top.sv) 看层的归属，从 [npu_command_pkg](../rtl/control/npu_command_pkg.sv) 查指令格式，再到 [engine](../rtl/engine/) 看对应层的执行。需要追到乘加时，从 [gemm_tile_compute](../rtl/compute/gemm_tile_compute.sv) 进入阵列。各模块的端口表见[模块接口索引](module_interfaces.md)。

## 层级与修改入口

| 层级 | 负责的决定 | 修改时先检查 |
|---|---|---|
| 系统 `npu_top` | 接受启动，记录正在执行的引擎，按归属路由 AXI 与完成信号 | 同一时间只执行一层，只有被选中的引擎能收到返回握手 |
| 指令 `control/npu_command_*` | reader 负责从 DDR 取齐 16 个字、推进或终止程序。pkg 定义格式、操作码、保留位和卷积几何 | 修改指令格式要同步 `compiler/target.py` 及字节兼容测试 |
| 执行 `engine/npu_*_engine` | 每个引擎接收整层命令，检查资源与物理布局，驱动本层任务，收齐完成和错误 | 单个引擎的 `done` 要覆盖该层仍在途的事务。Conv、FC 共用 GEMM |
| 计算与调度 `compute/`、`control/gemm_tile_*` | 选择 tile 次序与 bank，执行局部乘加、累加、量化和池化 | 保持数值语义、有效行列和握手。局部融合由 GEMM 选择消费者 |
| 传输与存储 `dma/`、`memory/` | 组织行和窗口、分割突发、执行 AXI 握手、管理 SRAM 与缓冲所有权 | 协议规则集中在主机、仲裁器和适配器。算子只提供请求、数据与字节掩码 |

新增功能优先落在已有职责内。新算子若复用现有计算和写回路径，可增加译码与执行模式。需要独立命令握手、缓存所有权或可单测的数据通路时，再划出模块。性能观测不能反向驱动功能控制。

## 目录与命名

```text
rtl/
  npu_top.sv          整机接口、执行单元选择、外部总线路由
  control/           指令格式与程序控制、tile 顺序与调度、性能观测
  engine/            GEMM 整层控制、输入搬运、结果处理，以及原 DMA 的 Pool 和 ADD 引擎
  compute/           PE 阵列、单 tile 计算、PSUM 累加、后处理、流式池化、iDMA 的 Pool 和 ADD 引擎
  dma/               AXI主机、读请求仲裁、矩阵/卷积读取、参数读取、结果写回
  memory/            操作数bank、bank所有权、数据装载、PSUM与结果缓存
sim/
  filelists/rtl.f    基础 RTL 源文件清单
  filelists/idma.f   共享 iDMA 客户端、后端封装及接口包
  tb/unit/           独立功能单元自检，目录与RTL功能分组对应
  tb/integration/    操作数、计算、调度、DMA之间的联合自检
  tb/system/         完整NPU、卷积池化、参数复用与模型测试
  tb/support/        AXI内存模型和验证监视器
  mbist/             DesignWare MBIST学习用例
compiler/            描述符 ABI、目标约束、图编译、部署与整数参考
scripts/model/       TFLite模型编译、量化核对、数据流选择
scripts/analysis/    性能日志分析
scripts/synth/       综合与SRAM库的Tcl配置
scripts/dft/         扫描链配置
scripts/atpg/        ATPG配置
scripts/mbist/       MBIST配置
constraints/         时钟与时序约束
artifacts/npu/       已提供的部署镜像、描述符、权重和golden张量
build/               编译产物、运行日志、波形、生成模型与EDA报告
```

模块名以其处理对象和职责命名。`npu_*` 面向整层或整机，`gemm_*` 面向矩阵计算，`operand_*` 表示输入操作数，`result_*` 表示输出结果，`quant_*` 表示量化参数，`axi_*` 表示总线协议。`reader` 产生读取请求，`packer` 将返回的数据流写入指定 lane/bank，`banks` 保存数据，`bank_controller` 管理使用权。

信号中的 `a` 是输入矩阵或卷积展开后的输入，`b` 是权重矩阵，`c` 是输出；`m/n/k` 分别是输出行、输出列、归约维度。`*_q` 是时钟寄存器，`*_addr` 是字节地址或明确注明的本地 SRAM 地址，`*_stride_bytes` 是物理行间距，`*_size` 是逻辑元素数，`*_beats` 是总线拍数。看到 `load_*`、`compute_*`、`capture_*`、`dma_*` 时，可以直接判断信号所在阶段。

## 数据怎样经过整机

图 01 对应 [`make perf` 默认配置](axi64_litedram.md)。沿实线看数据从哪里读入、由谁处理、如何写回。虚线箭头标出主要控制信号，虚线框表示可选的融合池化。图中的模块按功能分组，RTL 层次见[实际实例关系](#实际实例关系)。两张图可在 [draw.io 源文件](figures/npu-architecture.drawio) 中分别编辑。

[![图 01　INT8 NPU 整机架构。一个 AXI4 主接口连接 LiteDRAM，矩阵、池化与 ADD 共享 iDMA，AXI32 支路读取描述符与矩阵参数。](figures/npu-architecture.svg)](figures/npu-architecture.svg)

### 从主机启动到层完成

主机给出 `desc_base`、`desc_count` 和 `start`。[命令前端](../rtl/control/npu_command_reader.sv)通过 32 位读主机取得每条 64 字节描述符。[顶层](../rtl/npu_top.sv)按操作码选择矩阵引擎、独立池化或残差 ADD。前端收到 `exec_done` 才推进到下一条描述符。外部可观察 `busy`、`done` 和 `error`。

命令握手时，`active_q` 记录执行引擎，直至该层完成。空闲时它选中描述符读取器。32 位读请求及响应按该寄存器路由，转换成 64 位后再与操作数请求仲裁。AR 阻塞时 `u_axi64_arbiter` 保持选择，直到 RLAST 握手才释放响应通路。

图底部的读、写连线共用一个 AXI4 主接口。读数据从左下进入 NPU，写数据从右下返回存储系统。外部读口一次允许一个物理突发在途，读写可以重叠。仿真时，[测试平台](../sim/litedram/graph_backend.svh)在推理前后复用该端口预装和回读，推理期间由 NPU 使用。[LiteDRAM 配置](../sim/litedram/ddr3.yml)中，64 位是 AXI 和控制器原生数据宽度，x8 是 DDR3 器件的数据引脚宽度。

### 两条读路径与共享写通道

| 数据 | 按数据传输方向追踪 |
|---|---|
| 输入 A 与权重 B | AXI64 读仲裁 → 读 iDMA → CBUF 或旁路 → `operand_fetch` → A/B 双缓冲 |
| 独立池化输入、ADD 参数及 A/B | AXI64 读仲裁 → 读 iDMA → `idma_read_align` → 64 位紧凑数据流 |
| 描述符与矩阵量化参数 | AXI64 读仲裁 → 64→32 位适配 → 按当前命令分发 → 对应读取端 |
| 非融合 Conv、GEMM、FC 结果 | `idma_result_writer` 按行打包 → 共享写 iDMA → AXI64 |
| 融合池化结果 | 片上行缓冲与归约 → 结果 FIFO → 共享写 iDMA → AXI64 |
| 独立池化与 ADD 结果 | 64 位流及尾拍掩码 → 共享写 iDMA → AXI64 |

[卷积缓存控制器](../rtl/control/conv_buf.sv)内部有一个读 iDMA 实例。启用 [CBUF](conv_buf.md) 时，控制器按高度和输出通道分组，装入输入和权重，条件允许时预取下一组权重。命中片上 SRAM 的读取无需访问 DDR。旁路 CBUF 时，同一个读 iDMA 将数据流返回操作数读取器，或按当前命令送往独立池化与 ADD。NPU 给出连续地址区间，[iDMA](idma.md) 负责拆成合法的 AXI 突发。

[顶层](../rtl/npu_top.sv)按当前命令选择矩阵引擎、独立池化或 ADD。矩阵引擎内部再选择常规结果或融合池化结果。所有写请求、数据和响应都经过同一组接口，当前命令排空后才切换。共享写 iDMA 默认允许 4 个逻辑请求在途。矩阵结果每个有效行一笔，独立池化与 ADD 每个块一笔，融合池化每个 FIFO 字一笔。后三者各自等待当前写响应后才发下一笔写请求。读侧的单笔在途限制独立于写侧。

`make perf DMA=legacy` 切换到原 DMA。此时操作数读取使用原 AXI 读主机，独立池化和 ADD 使用原 AXI32 客户端。所有写回均经过内部 AXI32 写支路。两种配置共用描述符格式和顶层 AXI64 接口。

### 矩阵引擎内部

[![图 02　矩阵引擎。A/B 双缓冲向阵列供数，普通路径在后处理后采集快照，多 K 分组复用 A 或 B 时从共享 C SRAM 取最终结果并绕过快照。](figures/npu-matrix-engine.svg)](figures/npu-matrix-engine.svg)

图 02 展开 [`npu_gemm_engine`](../rtl/engine/npu_gemm_engine.sv)。沿上排从左向右读到共享 C SRAM，再沿下排向左看后处理与结果写回。层内可以重叠操作数预取、当前块计算和此前结果的写回。

- **普通 K 分块**在 PE 内累加，最终块写入共享 C SRAM 的槽 0。后处理完成的结果进入双缓冲快照，采集完成后即可复用槽 0。
- **多 K 分组复用**时，驻留 A 按输出通道块分配部分和槽，驻留 B 按输出行块分配。最终行仍经过同一后处理单元，随后沿橙色通路绕过快照。详见[缓存生命周期](#四类缓存的生命周期)。
- **结果交接**时，两种累加路径都可以将结果交给普通写回模块，或在满足融合条件时交给片上 MaxPool。有效行列和写掩码处理[尾块](tail_tiles.md)，避免将补齐元素写回 DDR。

### 独立池化和融合池化

默认 ResNet-50 的 72 条命令包含 53 个卷积、16 个 ADD、1 个独立 MaxPool、1 个全局平均池化和 1 个全连接。该次[逐层回放](reference/resnet50_idma_aux_layers.csv)中，49 个卷积启用 CBUF，4 个卷积走旁路。图中的融合路径在本次回放中未启用。

例如，索引 1 的 MaxPool 使用 3×3 窗口、步长 2，右侧和底部各补 1。[`idma_pool_engine`](../rtl/compute/idma_pool_engine.sv) 先裁剪窗口，每次最多处理 64 个通道。窗口内部每行的 3 个完整像素可合成一笔 192 字节读取。边缘只读取有效像素。全局平均池化复用相同的通道分块和累加器。[残差 ADD](add_burst.md) 一次读取 24 字节量化参数，每块最多 128 个 INT8 元素，当前块写回可与下一块的 A 读取重叠。两个引擎都支持地址偏移 4 字节，流接口每拍最多处理 8 个元素。

符合条件的 Conv 或 FC 可以在一条命令中启用无补边 MaxPool。量化结果直接送往片上行缓冲，窗口就绪后求最大值，只写回池化结果。融合卷积可以旁路 CBUF，也可以使用全驻留模式。行缓冲容纳不了全部通道时，卷积可以按通道分块复用缓冲。详见[卷积池化融合](conv_pool_fusion.md)、[补边规则](maxpool_padding.md)和[全连接池化融合](fc_pool_fusion.md)。跨层特征驻留和更多融合方案见[路线图](streaming_roadmap.md)。

### 原 DMA 的 AXI32 写适配和性能计数

仅在 `DMA=legacy` 且外部写宽为 64 位时，活动单元提交的每个 INCR burst 由 [axi_write_width_adapter](module_interfaces.md#axi_write_width_adapter) 转为一个 AXI64 burst，并保留对应的 B 响应。适配器只合并同一 burst 内落在同一 8 字节范围的两个相邻字。若从地址 `0x1004` 连写两个完整的 32 位字，外部地址从 `0x1000` 开始，两拍的 `WSTRB` 分别为 `0xf0` 和 `0x0f`。若从 `0x1000` 开始写这两个字，则只需一拍，`WSTRB=0xff`。

在 AXI32 写通路上，内部 DMA 先按 4 KiB 页边界拆分请求。适配器将首地址向下对齐到 8 字节，设置 `AWSIZE=3` 和 `AWLEN=(内部 AWLEN + 内部 AWADDR[2]) >> 1`。首尾向外对齐仍在同页内。AW 和 W 可以独立握手，地址遇到反压时由适配器暂存，收到 B 响应并完成握手后再接收下一笔请求。

性能计数器在外部端口采样。`perf_w_beats` 统计完成握手的 W 拍数，`perf_written_bytes` 累加这些拍中置位的 `WSTRB` 位数。对同一程序切换写位宽时，应分别比较有效字节数、写拍数和总周期。AXI32 写通路每周期最多提供一个 32 位字，减少外部写拍不一定能缩短整网运行时间。

## GEMM 引擎的三条数据通路

[`npu_gemm_engine`](../rtl/engine/npu_gemm_engine.sv) 处理整层命令。它校验访问范围、锁存配置，使用同一个 `gemm_tile_scheduler` 产生加载和计算坐标，并统一计算 A/B/C 地址、有效行列和槽号。三条通路共享这些决定，不各自维护一套 tile 计数。

带 A5 标记的 Conv 先由 `npu_command_pkg::decode` 检查整层几何、分块、数据流和地址范围。通过后，`u_conv_buf` 执行填充并按高度和输出通道发起 GEMM 子命令。`conv_buf_m_offset` 和 `conv_buf_n_offset` 保留全局位置，输出使用整层行间距，逐通道参数按全局通道索引读取。子命令完成后控制权回到 CBUF，顶层等到 `buf_done` 才结束该层。

| 通路 | 负责的状态和资源 | 交接条件 |
|---|---|---|
| [输入搬运](../rtl/engine/gemm_input_path.sv) · `u_input_path` | 原生 64 位 A/B 读、卷积窗口、bank 所有权、32 位参数读、逐通道参数标签 | bank 授权后计算核可以读对应 bank。结果通路通过 `postprocess_ready` 得知参数已就绪 |
| [矩阵计算](../rtl/compute/gemm_tile_compute.sv) · `u_gemm_tile_compute` | 本地 A/B SRAM、阵列时序、PE 和共享 C SRAM 的物理存储 | `core_done` 表示本次局部计算结束。普通路径写回槽 0，多 K 复用路径将 PE 累加值交给结果通路 |
| [结果处理](../rtl/engine/gemm_result_path.sv) · `u_result_path` | PSUM 读改写、共享加法器、Bias、重定量、ReLU、结果双缓冲、融合池化与 AXI 写回 | `matrix_done_effective` 结束本次 K 块，`result_retired` 推进计算调度并释放参数槽，`writeback_drained` 表示结果通路已排空 |

**重叠执行**　输入在空闲 bank 预取下一块时，阵列可计算当前块，先前的快照可同时写回。普通调度在首个 K 块预取列参数，多 K 复用在最后一个 K 块预取。标签同时检查槽号和 N 块号。

**C 存储分 Bank**　每个部分和槽对应一个独立的单端口 bank。计算核分别保持部分和与写回两路同步读结果。两路可以在同一拍读取不同 bank。若同时请求后处理加法器，PSUM 优先，写回端保留已读行，等到 `bias_grant` 再消费。

**资源释放**　普通路径在 `snapshot_done` 后即可复用计算槽，快照 bank 继续保存数据与坐标。多 K 复用路径在 `c_write_tile_accept` 后可以启动下一块计算，正在写回的槽保持锁定直到 `c_write_done`。融合池化接收完该 tile 的全部有效行即可释放源数据，池化 FIFO 此时仍可能有待写数据。引擎记住 `scheduler_done`，并等到 `writeback_drained` 才结束整层。

## 实际实例关系

融合 FC 与 MaxPool 时，仍按 GEMM 取数和计算。`pool_coordinate_mapper` 只转换坐标。真实样本的第 `j` 个输出对应空间索引 `j / fc_channels` 和通道号 `j % fc_channels`，补齐行不送入池化。卷积坐标直接透传。融合 FC 的高、宽、通道数来自 32 字节参数头。该模式要求单样本、完整通道块、VALID 池化，且全部窗口状态能驻留片上。详见[全连接池化融合](fc_pool_fusion.md)。

融合池化结果通过 `pool_result_dma` 的 FIFO 交给共享写 iDMA。每个结果字占低 4 字节，`TKEEP=0x0f`，后端根据地址选择外部写入位置。原 DMA 路径使用 `axi_write_master`。FIFO 默认 16 项，每项保存绝对地址与 32 位数据，支持通道分块产生的非连续地址。窗口缓冲和后续各级通过 ready 信号逐级反压。源 tile 的有效行全部交接后即可释放，整层完成仍要等待窗口、归约、FIFO 和在途写响应排空。

下图按 RTL 实例展开。`[]` 表示生成循环。基础源码清单为 [rtl.f](../sim/filelists/rtl.f)。`make perf` 还会编译 [PULP iDMA](../third_party/idma/rtl.f) 和[本地 iDMA 模块及接口定义](../sim/filelists/idma.f)，并启用 `NPU_IDMA` 与 `NPU_PERF_ENABLE`。

```text
npu_top
|-- u_frontend : npu_command_reader
|-- u_desc_reader : axi_read_master                    [32-bit client]
|-- u_conv_buf : conv_buf
|   |-- i_read_dma : npu_idma_read                      [NPU_IDMA]
|   |   `-- i_rx : npu_idma_channel
|   |       `-- i_backend : idma_backend_synth_rw_axi_rw_axis
|   `-- storage : conv_buf_bank
|       `-- banks[].ram : sync_sram
|-- u_npu_gemm_engine : npu_gemm_engine
|   |-- u_gemm_tile_scheduler : gemm_tile_scheduler
|   |   `-- u_gemm_tile_order : gemm_tile_order
|   |-- u_input_path : gemm_input_path
|   |   |-- u_a_buffer_manager / u_b_buffer_manager : operand_bank_controller
|   |   |-- u_read_path : operand_fetch
|   |   |   |-- u_a_read_dma / u_b_read_dma : matrix_operand_reader
|   |   |   |   |-- u_strided_reader : strided_axi_reader
|   |   |   |   `-- u_operand_packer : operand_packer
|   |   |   |-- u_conv_patch_reader : conv_patch_reader
|   |   |   |   `-- u_operand_packer : operand_packer
|   |   |   |-- u_read_arbiter : operand_request_arbiter
|   |   |   `-- u_axi_read_master : axi_read_master          [legacy only]
|   |   |-- u_quant_param_loader : quant_param_loader
|   |   |-- u_param_axi : axi_read_master                   [32-bit client]
|   |   `-- u_result_param_buffer : result_param_buffer
|   |-- u_gemm_tile_compute : gemm_tile_compute
|   |   |-- u_controller : gemm_cycle_controller
|   |   |-- u_a_buffer / u_b_buffer : operand_banks
|   |   |   `-- gen_bank[].gen_lane[].u_lane_sram : operand_sram
|   |   |-- u_gemm_array : gemm_array
|   |   |   `-- gen_row[].gen_col[].u_gemm_pe : gemm_pe
|   |   `-- gen_result_bank[].mem  [one 1RW bank per slot]
|   |-- u_result_path : gemm_result_path
|   |   |-- u_psum_engine : gemm_psum_accumulator
|   |   |-- u_postprocess : gemm_postprocess
|   |   |-- u_result_tile_buffer : result_tile_buffer
|   |   |-- u_result_write_dma : idma_result_writer       [NPU_IDMA]
|   |   |-- u_result_write_dma : result_write_dma         [legacy only]
|   |   |   `-- u_writer : axi_write_master
|   |   |-- u_pool_coordinate_mapper : pool_coordinate_mapper
|   |   `-- gen_fused_pool.u_pool : stream_maxpool2x2     [optional result consumer]
|   |       |-- u_input_buffer : pool_window_buffer
|   |       |-- u_max : pool_max_reducer
|   |       `-- u_result_dma : pool_result_dma             [result FIFO + DMA]
|   |           `-- u_writer : axi_write_master            [legacy only]
|   `-- u_gemm_perf_monitor : gemm_perf_monitor         [simulation, optional]
|-- u_read_align : idma_read_align                     [NPU_IDMA]
|-- u_pool : idma_pool_engine                          [NPU_IDMA]
|-- u_residual_add : idma_add_engine                   [NPU_IDMA]
|-- u_idma_write : npu_idma_write                      [NPU_IDMA]
|   `-- i_tx : npu_idma_channel
|       `-- i_backend : idma_backend_synth_rw_axi_rw_axis
|-- u_pool : npu_pool_engine                           [legacy only]
|   |-- u_rd : axi_read_master
|   `-- u_wr : axi_write_master
|-- u_residual_add : npu_add_engine                    [legacy only]
|   `-- u_writer : axi_write_master
|-- u_axi_read_width_adapter : axi_read_width_adapter
|-- u_axi64_arbiter : axi_read_mux                      [64-bit external]
|-- g_write64.u_axi_write_width_adapter : axi_write_width_adapter [legacy, AXI_WRITE_WIDTH=64]
`-- u_perf_monitor : npu_perf_counters                  [optional]
```

同名的 `u_result_write_dma`、`u_pool` 和 `u_residual_add` 各有两种编译选项，每次只保留一种。iDMA 的读、写通道各有一个后端实例。原 DMA 的 ADD、矩阵写回、独立池化和融合池化均使用 `axi_write_master`，各实例独立推进 AW 与 W，并等待 B 响应。`operand_sram` 在行为仿真中直接保存数据，定义 `NPU_TSMC28` 后连接 SRAM 宏。

## 模块职责和输入输出

本地 RTL 采用 `clk` 上升沿和高电平同步复位 `reset`。`npu_idma_channel` 将 `!reset` 接到上游 iDMA 的低有效 `rst_ni`。`gemm_postprocess` 和 `gemm_tile_order` 为组合逻辑，普通 SRAM 内容不做整体复位。

下表采用位宽缩写 `R=ROWS`、`C=COLS`、`D=DATA_WIDTH`、`A=ACC_WIDTH`、`X=ADDR_WIDTH`、`I=ID_WIDTH`、`T=TILE_COUNT_WIDTH`、`K=clog2(K_TILE_SIZE+1)`。索引位宽至少为 1。默认 `R=C=4`、`D=8`、`A=32`、`X=64`、`I=1`、`T=16`、`K=9`。本地结果一行是 `C×A` 位，默认 128 位。

### 顶层与任务控制

| 模块 | 职责 | 输入信号组及宽度含义 | 输出信号组及宽度含义 |
|---|---|---|---|
| `npu_top` | 启动整段描述符，选择执行单元，汇合总线与运行状态 | `start`；`desc_base[63:0]`；`desc_count[DESC_COUNT_WIDTH-1:0]`；AXI `AR/AW/W ready`、`R data[63:0]`、`B response` | `busy/done/error`；`acc_out[R][C]` 每项 A 位；读地址 X 位、读握手；写地址 X 位、默认 `wdata[63:0]`、`wstrb[7:0]`；可选 64 位性能计数 |
| `npu_command_pkg` | 定义软件可见的 64 字节描述符及译码函数 | `descriptor_t`、物理地址宽度、阵列和缓冲配置 | `dispatch_t`，含引擎号、stride、卷积几何及分块配置 |
| `npu_command_reader` | 获取指令、握手、等待完成，遇错终止 | 启动地址和数量、32 位读数据及握手、`mem_read_error`、`cmd_ready/cmd_reject`、`exec_done/exec_error` | `mem_read_addr`、`mem_read_req`、`cmd`（512 位）、`cmd_valid/busy/done/error` |
| `npu_gemm_engine` | 组织 GEMM、Conv 或 FC 的分块、搬运、计算、量化和写回 | `cmd_valid`、M/N/K、stride、卷积几何、A/B/C/参数地址、后处理与复用模式、64 位操作数读流、AXI32 参数读返回及写响应 | `cmd_ready/busy/done/error`、`acc_out[R][C]`、操作数读请求、AXI32 参数读请求。常规结果和融合池化共享 iDMA 写流，原 DMA 配置输出 AXI32 写请求 |
| `gemm_tile_scheduler` | 协调 load/compute 两条状态机；申请 bank、触发矩阵、等待写回 | `start`；T 位 M/N/K tile 数；K 位最后一块 K 长度；复用模式；A/B `load_accept/load_done`、`compute_grant`；`matrix_done/writeback_done` | A/B 加载与计算请求、释放许可；T 位加载/计算 tile 索引；K 位加载/计算长度；`matrix_start/clear_acc/writeback_en/busy/done` |
| `gemm_tile_order` | 计算下一个 tile 坐标、A 复用条件和 A/B 释放时机 | T 位 tile 数、当前 `cursor_m/n/k`、计算 M/N 索引、驻留 A 的 M/K 标签；运行时复用模式 | T 位 `next_m/n/k`；`next_valid`；`reuse_a/allow_new_a_load/release_a/release_b/a_reuse_enabled` |
| `npu_perf_counters` | 观察整机和每层的周期、事务、拍数及停顿 | 运行/层开始结束脉冲；8 位 opcode；执行单元忙信号；AXI 握手、last 与写字节使能 | 各项 64 位累计计数；每层完成脉冲；32 位完成层号、8 位层 opcode 及该层的 64 位统计 |

### 运算数据通路

| 模块 | 职责 | 输入信号组及宽度含义 | 输出信号组及宽度含义 |
|---|---|---|---|
| `gemm_input_path` | 协调操作数和参数搬运，管理 bank 与参数槽 | 加载和计算握手、tile 地址与有效尺寸、两组读响应、`result_retired` | A/B 写口及选中的计算 bank、每列量化参数、头部几何、就绪与错误信号 |
| `gemm_result_path` | 管理 PSUM、量化、快照和两种输出消费者 | PE 输出、C SRAM 数据、tile 坐标、参数向量、池化配置、写响应 | 写回读端口、部分和读写端口、iDMA 或 AXI 写请求、K 块完成、tile 释放、排空与错误信号 |
| `gemm_tile_compute` | 读取本地 A/B bank，执行一个 K tile，管理共享 C SRAM 端口 | `start`、K 位 `tile_k_size`、`clear_acc/writeback_en`、A/B 写接口、C 读地址及使能、PSUM 读写接口 | `busy/done`、`acc_out[R][C]` 每项 A 位、`c_rdata` 与 `psum_rdata` 各一行 C×A 位 |
| `gemm_cycle_controller` | 发出连续 K 索引、等待同步 SRAM 返回、排空阵列、逐行写结果 | `start`、K 位 K 长度、是否清累加器/是否写回 | `clear`；K 索引 `read_addr` 和 `read_en`；延迟一拍的 `feed_valid`；结果 `c_wen` 和行号；`busy/done` |
| `gemm_array` | 对 A/B lane 做行列错拍，连接 R×C 个 PE | `clear`；R 路 D 位有符号 A、C 路 D 位有符号 B；每 lane 的 valid | R×C 个 A 位有符号 `acc_out` |
| `gemm_pe` | 一个有符号乘加单元，逐拍向相邻 PE 传递操作数 | D 位 `a_in/b_in`、各自 valid、`clear` | D 位 `a_out/b_out` 及 valid；A 位有符号累加器 `acc_out` |
| `gemm_psum_accumulator` | 把 PE tile 按行写入指定 PSUM 槽，后续 K 块与旧值相加 | `start/first_k`、槽号；R×C×A 位 `pe_tile`；C×A 位 SRAM 返回行与 `alu_sum` | SRAM 读写槽号、行号、读写使能、C×A 位写数据；借用后处理加法器的 `alu_use_psum/alu_a/alu_b`；`busy/done` |
| `gemm_postprocess` | 每 lane 加 Bias，整数乘法/移位舍入，加输出零点，执行 ReLU 和输出饱和 | 每 lane 的 A 位有符号数据/Bias、32 位 multiplier、6 位 shift；输出零点默认 8 位；Bias/Requant/ReLU 使能 | 每 lane 的 A 位 `data_out_int32`；`OUT_WIDTH` 位 `data_out_int8`，整机取 8 位 |
| `idma_pool_engine` | 独立 MaxPool 与全局平均池化，每块最多 64 通道 | 同原池化命令、64 位读流、写许可与响应 | 命令状态、按字节计长的读写请求、64 位写流与 8 位掩码 |
| `idma_add_engine` | 双输入量化 ADD，每块最多 128 个元素 | 同原 ADD 命令、64 位读流、写许可与响应 | 命令状态、参数与 A/B 的读请求、C 的写请求与 64 位数据流 |
| `npu_pool_engine`（原 DMA） | 在 HWC 特征图上执行可配置四侧补边 MaxPool 或全空间平均池化；越界样本不读取、不比较 | 层命令、GAP 模式；32位窗口/步长及32位四侧补边配置；X 位输入/输出地址；32 位 H/W/channel 数；内部 AXI32 读返回与写响应 | `cmd_ready/busy/done/error`；AXI32 读请求与写数据，输出按四个 INT8 channel 打包 |
| `stream_maxpool2x2` | 接收后处理结果行，复用原始输入行缓冲和窗口读取执行可配置 VALID MaxPool | `start`；32 位高/宽/通道数及窗口/步长配置；输出基址；带 valid/ready 的 COLS×8 位数据和32位空间/通道坐标；AXI写响应 | 输入 ready、busy/error；共享写 iDMA 的请求与结果流，原 DMA 配置输出 AXI32 写事务。无外存读取接口 |
| `npu_add_engine`（原 DMA） | 两个量化 INT8 张量逐元素相加，使用各自零点和乘数映射到输出量化域 | 层命令；X 位 A/B/C/参数地址；32 位元素数；ReLU；内部 AXI32 返回与写响应 | `cmd_ready/busy/done/error`；AXI32 的参数/A/B 读取及打包 C 写回 |

### DMA、读取和写回

表内读流包含 `valid/ready/data/last`。池化、ADD 和共享写通道以字节计长，矩阵侧连续读请求按拍计数。启用 `NPU_IDMA` 时，`operand_fetch.m_axi_arlen`、`conv_buf.s_len` 和 `npu_idma_read.req_len` 都是 32 位逻辑长度，编码为 64 位拍数减一。外部 AXI 的 LEN 仍为 8 位，SIZE 为 3 位，BURST 和 RESP 各为 2 位，ID 为 I 位。

| 模块 | 职责 | 输入信号组及宽度含义 | 输出信号组及宽度含义 |
|---|---|---|---|
| `operand_fetch` | 汇合矩阵 A、卷积 A 和权重 B 的加载请求，向 `conv_buf` 请求数据 | A/B 加载命令、X 位基址、32 位 stride、K 位长度、卷积几何、padding 零点、bank 授权、64 位读流 | 加载握手与状态、bank 写地址及 64 位数据。iDMA 模式输出连续区间请求，原 DMA 输出 AXI64 读突发 |
| `matrix_operand_reader` | 将一个矩阵 tile 的逐行读取和操作数装载配合起来 | `load_req`、X 位基址、32 位 stride、K 位 load_size；bank 授权；共享读流、done/error | 加载接受/完成；bank 请求/完成；读请求；对应 SRAM 的 bank/lane/word 写地址与打包词；`busy/error` |
| `strided_axi_reader` | 按 base、行数、有效行字节数及 stride 生成二维读请求 | `start`、X 位 `base_addr`；32 位 `row_count/bytes_per_row/stride_bytes`；共享读流和完成状态；`out_ready` | 各行的读请求；保持行优先顺序的 `out_valid/out_data`；`busy/done/error`；数据宽度取实例 `DATA_WIDTH`，整机操作数为 64 位 |
| `conv_patch_reader` | 从 HWC 输入按卷积坐标采样、补 padding、拼出本地 A tile | 加载请求；32 位图像/卷积几何、M/K 起始位置；8 位 padding 零点；K 位长度；bank 授权；64 位读流 | 64 位读请求与接收握手；64 位缓存写数据和 bank/lane/word 地址；加载/bank 完成；`busy/error` |
| `operand_request_arbiter` | 在 A 与 B 请求之间选择一个，并把完整请求的数据和完成路由回原申请者 | `m0_req_*`、`m1_req_*`；两端读流接收许可；共享 `s_data_* / s_done / s_error` | 共享 `s_req_*`；两端各自的 `m0/m1_data_* / done / error`；读数据按实例宽度，整机为 64 位 |
| `quant_param_loader` | 读取逐张量量化头、逐 tile Bias 与可选逐通道乘数/移位 | `global_load_req`、X 位参数头地址；`bias_load_req`、X 位 Bias 地址、逐通道使能；32 位参数读流 | 全局/通道加载接受与完成；全局 32 位 multiplier、6 位 shift、8 位输入/输出零点；C 路 32 位 Bias/乘数和 6 位 shift；读请求及 `busy/error` |
| `axi_read_master` | 将一条内部连续读请求拆成合法 AXI INCR burst，并组合返回流 | X 位 `req_addr`、32 位 `req_beats`；`data_ready`；AXI R 返回和 AR 接收许可 | `req_ready`；AXI AR；内部读流和请求级 `data_last`；`busy/done/error`。数据宽度按实例取 32 或 64 位 |
| `axi_read_mux` | 选择读主机，AR 反压期间保持原选择，直到 RLAST 握手才释放响应通路 | `desc_*`、`gemm_*` 两组 AR、各端 R ready、共享 AXI R | 共享 AR 和 R ready，获选端接收 R 和 AR ready。顶层在外部 64 位读通路上实例化一次 |
| `axi_read_width_adapter` | 将内部 32 位读请求映射到对齐的外部 64 位读，并逐半词返回 | 内部 `s_ar*` 和 `s_rready`；外侧 64 位 `m_rdata`、响应及 `m_arready` | 外侧 64 位读请求及 R ready；内部 32 位 `s_rdata`、response/last/valid 和 AR ready |
| `axi_write_width_adapter` | 将一个 AXI32 INCR burst 打包成一个 AXI64 burst | 内部 AW、32 位 W 数据和 4 位字节使能，外部 AW/W ready 及 B 响应 | 外部 8 字节对齐的 AW、64 位 W 数据和 8 位字节使能，内部 AW/W ready 及 B 响应 |
| `axi_write_master` | 将内部连续写请求拆成 AXI burst，并等待写响应 | X 位 `req_addr`、32 位 `req_beats`；实例数据宽度的写流；AXI AW/W ready 和 B response | 请求/数据 ready；AXI AW/W/B ready；`busy/done/error`。原 DMA 的 Pool 实例使用 32 位数据、4 位字节使能 |
| `npu_idma_channel` | 实例化一个方向的 PULP iDMA 后端 | 字节地址、长度、流或存储器返回数据 | 请求就绪、传输响应、64 位流或 AXI4 事务 |
| `idma_read_align` | 将 4 字节对齐的 Pool 和 ADD 读取映射到 8 字节对齐区间 | 逻辑地址、字节数、原始读流 | 对齐地址与拍数减一、低字节起的紧凑流和末拍错误 |
| `npu_idma_read` | 将共享数据读请求转换到 iDMA | 对齐地址、拍数减一、请求 ID、R 通道 | AXI64 AR、合并后的 64 位数据流、末拍状态 |
| `npu_idma_write` | 管理多笔在途写回及分段错误 | 目的地址、字节数、连续有效的 64 位流、B 通道 | AXI64 AW/W、按请求返回的完成与错误 |
| `idma_result_writer` | 按有效行列数读取后处理结果，每行提交一条写请求 | 结果快照或 PSUM 最终行的后处理数据及 `c_rvalid`、目的地址、stride、有效行列、INT8 模式、写响应 | 本地行读请求、共享 iDMA 写请求与流、结果块完成与错误 |
| `result_write_dma` | 原 DMA 逐行读取最终 C tile，选择 INT32 或打包 INT8 格式后写 DDR | `tile_valid`、X 位输出地址、32 位行 stride、`int8_mode`；C×A 位 C 行返回和 `c_rvalid`；AXI写接收/响应 | `tile_accept`；本地 `c_ren/c_raddr`；AXI32 AW/W/B ready；最后不足四字节时的 `wstrb`；`busy/done/error` |
| `pool_result_dma` | 缓存融合池化结果并逐字提交 | `clear`、带 valid/ready 的 X 位地址与 32 位数据、写许可和响应 | 输入 ready、4 字节写请求及流或原 DMA 的 AXI32 写口、覆盖队列及在途响应的 busy、粘性 error |

### 缓存与存储

| 模块 | 职责 | 输入信号组及宽度含义 | 输出信号组及宽度含义 |
|---|---|---|---|
| `operand_bank_controller` | 管理一个操作数的单/双 bank 所有权和复用 | `load_req/load_done`、`compute_req/compute_done`、`release_bank` | `load_grant/compute_grant`；稳定的 1 位 `load_bank/compute_bank` |
| `operand_packer` | 申请目标 bank，按 lane 优先顺序把打包数据流写入 SRAM | `load_req`、K 位逻辑长度；bank grant/编号；实例 `MEM_WORD_WIDTH` 位数据流，整机为 64 位 | `load_accept/load_done/busy`；bank request/done；`buffer_wen`、bank/lane/word 地址及原宽度 `buffer_wdata` |
| `operand_banks` | 每个 bank、每个 lane 一块 SRAM；按逻辑 K 索引取出各 lane 的元素 | bank/lane/word 写地址、打包写数据；`ren/rbank/r_k_index` | `rdata` 为 `LANE_COUNT×ELEM_WIDTH` 位。A 实例输出 R 个 D 位元素，B 实例输出 C 个 D 位元素 |
| `operand_sram` | 操作数的同步 SRAM 与工艺宏边界 | `ren/raddr`、`wen/waddr/wdata`；宽深由实例参数给出，整机默认 32×64 | 下一拍有效的 `rdata`，默认 64 位 |
| `conv_buf` | 将 Conv 描述符按高度和输出通道分组，管理填充、驻留与权重预取。旁路时转发操作数请求 | 卷积几何、分块配置、操作数读请求、外存返回、引擎状态 | 子任务范围、64 位操作数读流、外部 AXI64 读请求及完成状态 |
| `conv_buf_bank` | 以多个 `sync_sram` 保存驻留的输入和权重 | 读写使能、片上字节地址、64 位写数据 | 64 位同步读数据和同 bank 读写冲突标志 |
| `sync_sram` | 通用同步 SRAM，用于 CBUF 各 bank | `ren/raddr`、`wen/waddr/wdata` | 下一拍返回一整行 |
| `result_param_buffer` | 以槽号和 N tile 标签保存逐通道 Bias/乘数/shift | `fill_valid/slot/n_tile` 与 C 路 32 位 Bias、32 位乘数、6 位 shift；读取与退休的槽号/T 位标签；clear | `fill_ready`；命中时的 `read_hit` 与 C 路参数；`retire_hit` |
| `result_tile_buffer` | 两个输出 bank，保存后处理 tile 及其空间/通道起点，隔开采集和结果消费 | `capture_start/addr/stride/spatial_base/channel_base/int8_mode`；按行输入 `capture_row_valid/index/data`，行数据 C×A 位；消费者接受/完成及本地读地址 | `capture_ready/capture_row_ready/capture_done`；`result_valid/addr/stride/spatial_base/channel_base/int8_mode`；下一拍的 C×A 位 `dma_rdata`；`busy` |

## 一次启动与接口时序

1. DDR 先放好描述符、输入、权重和量化参数；每条描述符为 16 个小端 32 位字，共 64 字节。opcode `1/2/3/4/5` 分别对应 GEMM、Conv、MaxPool、GAP、ADD。
2. 在 `start && !busy` 的上升沿锁存地址和数量，允许在 `done` 同拍启动下一段程序。忙时的启动不会排队。空程序直接完成。非空程序要求基址按 4 字节对齐，整个描述符区间不得回绕。
3. 命令读取器保持 `cmd_valid`，直到目标引擎给出 `cmd_ready`。GEMM/Conv 的 flags 位 0～6 依次表示 Bias、Requant、ReLU、逐通道参数、SAME、多 K 的 A 复用、B 驻留。位 7 启用 Conv 或 FC 与 MaxPool 的片上融合。位 5 和 6 互斥。多 K 的 B 驻留适用于非融合 GEMM 和 Conv，融合池化保留原有遍历顺序。
4. 取指读响应错误会阻止派发，包括第 16 个字出错。译码拒绝或执行失败时，本段程序终止，后续层不会启动。成功完成当前层和所有写回后才推进到下一条。
5. 主机在 `done` 时检查 `error`。错误状态保留至复位或下一次接受启动。运行期总线报错时，已经调度的传输可能完成并改写部分内存，硬件不做回滚。软件应丢弃失败结果，必要时恢复输入，再重新提交。以上约定要求从设备最终按协议返回响应。

独立 MaxPool 和融合 Conv/FC 用 word 15 配置池化窗口与步长。融合 FC 的形状来自扩展参数头。启用 [CBUF](conv_buf.md) 的非融合 Conv 可用 word 15 的低 16 位指定输出块高度，高 16 位指定输出通道组大小。全驻留的维度直接沿用原几何。融合 Conv 若启用 CBUF，只能选择模式 1，word 15 仍用于池化。其余描述符的 word 15 为零。

数据仅在 `valid && ready` 时传输。若 valid 已拉高而 ready 为低，上游保持数据和控制信息。SRAM 在 `ren` 有效时接收读地址，下一拍返回数据。`axi_read_master.data_last` 和 `npu_idma_read.tlast` 分别标记各自逻辑请求的最后一拍。外部 `RLAST` 标记单个物理突发的末拍，一次逻辑读取可能对应多个 `RLAST`。

阵列每个有效 K 周期接收 R 个 A 元素和 C 个 B 元素。第 r 行 A 延迟 r 拍，第 c 列 B 延迟 c 拍，相同 k 的操作数在对应 PE 相遇。控制器清零或保留累加器，按当前 K 块的有效长度发起读取，再等待阵列排空。`acc_out` 显示 PE 的原始累加值，不含后处理或 PSUM 槽中已有的部分和。

## 数据布局与数值格式

DDR 中采用小端字节顺序。INT8 数据占一个字节，INT32 占四个字节，64 位操作数 SRAM 词按低字节到高字节保存连续的 8 个 K 元素。

| 对象 | 逻辑布局 | 物理访问含义 |
|---|---|---|
| GEMM A | `A[M][K]`，行优先 | `A_base + m*A_stride_bytes + k`，每条 A lane 是一个输出行 |
| GEMM B | 外部保存 `BT[N][K] = B[K][N]` | `B_base + n*B_stride_bytes + k`，每条 B lane 是一个输出列的权重 |
| Conv 输入 | `input[H][W][C]`，HWC | `base + (h*W+w)*C+c`，channel 连续；patch reader 按 kernel_h/kernel_w/channel 展平为 K |
| Conv 权重 | 每个输出 channel 的完整 kernel 连续，等价于 BT | 输出 channel 为 N，`kernel_h*kernel_w*input_c` 为 K |
| GEMM/Conv 输出 | `C[M][N]` 行优先；Conv 的 M 为输出空间位置 | INT32 时每列四字节，重定量后每列一字节；C stride 为物理行字节数 |
| Pool/ADD | INT8，Pool 使用 HWC | iDMA 路径每拍最多处理 8 个相邻通道或元素，尾拍可为 4 个。融合池化仍逐个 32 位字写回 |

矩阵 A/BT 的物理基址及行 stride 使用 8 字节对齐，以适配原生 AXI64 读。最后不足 8 个元素的行由部署数据提供完整物理读词，计算长度仍取逻辑 K；最后一个 K tile 不会把补齐字节计入乘加。内部 AXI32 写地址按 4 字节对齐，默认外部 AXI64 写地址按 8 字节对齐。`wstrb` 指定实际写入的字节。模型部署负责分配完整物理范围，并对阵列边缘所需的数据做 padding；改变阵列形状后需要重新生成相匹配的模型镜像。

物理地址验证用半开区间 `[base, end)`，允许 `end == 2^64`。矩阵验证最后一行的末端，A/B 的 K 长度按 8 字节向上取整，C 只计有效字节。卷积输入按 H×W×C 检查，融合输出按池化后的实际形状计算。融合 FC 的形状来自参数头，硬件读取并校验后才放行计算。参数范围包含实际读取的头部和逐列记录。合法的 64 位地址仍可能超出板上 DDR，部署软件负责检查实际内存容量。

后处理先计算 `acc + bias`，INT32 分支保留累加器宽度。重定量分支计算乘数乘法，按 shift 右移并采用“四舍五入、恰好一半时远离零”的整数舍入，然后加输出零点。ReLU 的下界为输出零点，最终饱和到 INT8 的 `[-128,127]`。逐通道模式为每个输出 channel 使用独立的 Bias、multiplier 和 shift；乘数按正的 31 位有效数使用，shift 字段为 6 位。

## 四类缓存的生命周期

操作数 bank 的状态为 `EMPTY → LOADING → READY → COMPUTING`。加载者取得 EMPTY bank 后写入，完成后转 READY；计算者取得 READY bank 后读出。`compute_done` 时，`release_bank=1` 将其释放为 EMPTY，`release_bank=0` 则保留为 READY，供另一个 tile 复用。A 与 B 各有独立的 bank 控制器。

**操作数复用与预取**　`gemm_tile_order` 按下表从左到右依次展开各层循环。表中的 M、N、K 都是 tile 索引。多 K 复用的组长由原参数 `A_REUSE_BLOCK_SIZE` 指定，默认 4，最后一组只访问有效 tile。

| 驻留方式 | 遍历次序 | 当前操作数的复用范围 | 部分和位置 |
|---|---|---|---|
| 单 K，A 驻留 | M → N | A(M,0) 跨所有 N | PE |
| 单 K，B 驻留 | N → M | B(0,N) 跨所有 M | PE |
| 多 K，A 驻留 | M → N 组 → K → 组内 N | A(M,K) 跨组内 N | C SRAM，按 N 取槽 |
| 多 K，B 驻留 | N → M 组 → K → 组内 M | B(K,N) 跨组内 M | C SRAM，按 M 取槽 |

**双 bank**　A 驻留和多 K 的 B 驻留都支持跨组预取。每个 K 切片的最后一个消费者在 `matrix_start` 时已经取得计算 bank。调度器此时清除装载侧旧标签，允许下一块写入另一个空闲 bank。当前物理 bank 到 `matrix_done` 才释放，此时保留下一块的新标签。单 bank 和单 K 的 B 驻留在计算完成后才允许替换标签。下次启动要等 A、B 都装载完成并获得计算授权。

计算核将行地址 `slot × ROWS + row` 解码到 `gen_result_bank[slot].mem[row]`。默认 4 个独立 bank，每个 4 行，每行 128 位，共 256 字节。每个 bank 每拍只执行一次读或写。仿真断言会拦截同 bank 不同行的同时访问。RTL 通过小型存储阵列实现，工艺映射需要匹配的存储宏或寄存器实现。

普通 K 分块在首块清零 PE，后续块保留 PE 累加值，只在最后一块把结果写入槽 0。引擎按行读取槽 0，经 `gemm_postprocess` 后存入 `result_tile_buffer` 的两个交替使用的 bank 之一。快照完成信号 `snapshot_done` 释放槽 0，调度器可让下一块计算与上一块的结果消费重叠。多 K 的 B 驻留若仅有一个 M tile 或组长为 1，也可直接在 PE 内完成累加。

多 K 分组复用时，每个 K 块都清零 PE。`gemm_psum_accumulator` 按组内位置保存部分和。A 驻留使用 `n_tile % A_REUSE_BLOCK_SIZE`，B 驻留使用 `m_tile % A_REUSE_BLOCK_SIZE`。首个 K 块直接逐行覆盖。后续 K 块每行用两拍，第一拍读旧值，第二拍借用四路 Bias 加法器与 PE 本次结果相加并写回。默认四行共 8 拍行处理，另有启动与完成握手。

最后一轮 K 的每个 tile 累加完成后直接交给写回端或融合池化。接收时锁存 bank 编号、对应的后处理参数及输出几何。此时允许调度下一块，最多有一个 bank 正在搬运。若下一块已算完但目标 bank 还在搬运，PE 保留输出，等该 bank 释放再启动 PSUM。若下一块写回请求到达时消费者仍忙，请求保持到接收。PSUM 与 Bias 争用时，`c_rvalid` 推迟到该行真正完成后处理，iDMA、原 DMA 和融合池化都不重复发起读取。

快照 bank 按 `EMPTY → CAPTURE → READY → WRITING → EMPTY` 流转，随数据保存目的地址、stride、有效行列、坐标和格式。`c_write_done` 释放正在消费的 bank。非融合时，该信号表示 DMA 已发完数据并收到全部写响应。融合时，该信号表示有效行已交给池化通路或按坐标规则跳过，最终池化写回仍可继续。整层结束前所有写响应都必须排空。

逐通道参数由 `result_param_buffer` 按槽号和 N tile 标签匹配。普通路径在 `snapshot_done` 时释放对应参数，PSUM 路径在 `c_write_tile_accept` 锁存参数后释放参数标签。复位或新命令开始时清除有效标签。可运行 `make unified-c-check` 验证不同 bank 并发访问、PSUM 固定优先级、尾组和长时间写回阻塞下的槽复用。

## 顶层参数与传播关系

硬件配置入口是 [rtl/npu_top.sv](../rtl/npu_top.sv)。下层索引宽度、每个 SRAM 的词深、lane 数与 tile 计数由上层参数推导。下表中的数据格式参数体现整机模型 ABI；局部计算模块具有独立位宽能力，完整模型路径按 INT8/INT32 格式执行。

Python 模型工具通过 `compiler/target.py` 的 `hardware_defaults()` 读取该顶层的默认值，软件配置文件只保存内存与布局选项。编译不受旧 RTL 源码 SHA256 快照限制。修改顶层参数后，重新编译硬件并生成匹配的部署镜像即可；描述符格式、物理对齐和模型尺寸的实际条件仍然适用。当前 SmallCNN 编译工具自身面向正方形阵列和相同 A/B bank 数量，完整条件见 [部署工具说明](../compiler/README.md)。

| 顶层参数 | 默认值 | 传播路径与作用 | 支持边界 |
|---|---:|---|---|
| `ADDR_WIDTH` | 64 | 顶层路由 → GEMM/Pool/ADD、各读写 DMA、AXI适配器和仲裁器 | 完整 NPU 和 ADD 引擎要求 64 位地址。AXI 主机使用低 12 位计算 4 KiB 页边界 |
| `DESC_COUNT_WIDTH` | 16 | `npu_top → npu_command_reader` | 描述符数量必须能由该宽度表示，默认最多 65535 条 |
| `TILE_COUNT_WIDTH` | 16 | `npu_gemm_engine → gemm_tile_scheduler → gemm_tile_order`，以及参数标签 | M/N/K 各维的 tile 数、索引和标签都必须能由此宽度表示 |
| `ROWS` | 4 | GEMM引擎 → tile计算/周期控制/阵列、A lane、卷积patch、结果行数、PSUM | 正整数；局部计算已验证 1、2、3、4 行。部署镜像的 M 方向须与硬件和padding一致 |
| `COLS` | 4 | GEMM引擎 → tile计算/阵列、B lane、参数lane、后处理、结果写回 | 正整数；局部计算已验证矩形阵列，结果写回覆盖 2/3/4/5 列。部署镜像的 N/channel 布局须匹配 |
| `DATA_WIDTH` | 8 | GEMM引擎 → 操作数读取/缓存 → tile计算 → 阵列 → PE | 完整描述符/Conv/Pool/ADD路径采用 8 位；局部 GEMM 另有 4/16 位验证 |
| `ACC_WIDTH` | 32 | GEMM引擎 → tile计算/PE、PSUM、后处理、结果缓存与写回 | 完整模型的Bias、参数与输出格式采用 32 位；局部 GEMM 另有 24/48 位验证 |
| `MEM_WORD_WIDTH` | 32 | 描述符、矩阵参数及原 DMA 的内部读写通路 | 整机 ABI 固定为 32。矩阵、独立池化与 ADD 的 iDMA 数据流均为 64 位 |
| `AXI_WRITE_WIDTH` | 64 | 外部 WDATA/WSTRB、性能计数及原 DMA 写适配器 | `NPU_IDMA` 要求 64 位。原 DMA 还可设为 32 位并旁路写适配器。外部读端口始终为 64 位 |
| `ID_WIDTH` | 1 | 所有AXI主机、仲裁器和宽度适配器 | 至少 1 位；总线返回的 ID 要对应当前请求。增加位数不会增加设计的并发事务能力 |
| `K_TILE_SIZE` | 256 | GEMM引擎 → 调度器、操作数reader/packer/banks、周期控制器 | 完整 GEMM 分块使用正的 8 倍数以保持64位DMA对齐；局部计算的深度可为1。最后一块的有效K可小于此值 |
| `A_BUFFER_COUNT` | 2 | GEMM 引擎 → 调度器、A bank 控制器、读取/装载器、A 存储 bank | 1 或 2，可与 B 独立配置。2 允许跨组预取 A |
| `B_BUFFER_COUNT` | 2 | GEMM 引擎 → 调度器、B bank 控制器、读取/装载器、B 存储 bank | 1 或 2，可与 A 独立配置。2 允许多 K 跨组预取 B |
| `PSUM_SLOT_COUNT` | 4 | GEMM引擎 → `gemm_psum_accumulator/gemm_tile_compute/result_param_buffer` | 至少覆盖 `A_REUSE_BLOCK_SIZE` 个槽 |
| `A_REUSE_BLOCK_SIZE` | 4 | GEMM 引擎 → scheduler/order，同时用于 PSUM 与参数槽号计算 | A/B 共享的分组上限，取值 1 至 PSUM 槽数。A 沿 N 分组，B 沿 M 分组 |
| `CONV_MAX_REQUEST_BEATS` | 64 | `conv_patch_reader` 与 `conv_buf` 的原 DMA 请求上限 | 1～256 个 64 位拍。iDMA 模式按连续区间提交，由后端拆分物理突发 |
| `CONV_BUF_BANK_NUM` | 16 | `conv_buf → conv_buf_bank` 的 SRAM bank 数 | 描述符给输入分配一部分 bank，剩余 bank 存放权重 |
| `CONV_BUF_BANK_SIZE` | 4096 | 每个 CBUF bank 的字节数 | 默认 CBUF 总容量为 64 KiB |
| `POOL_LINE_WORDS` | 1024 | GEMM引擎 → 融合池化原始输入行缓冲 | 以32位字计，容量按窗口高、输入宽和活跃通道数计算 |
| `POOL_OUTPUT_FIFO_DEPTH` | 16 | GEMM引擎 → `stream_maxpool2x2.OUTPUT_FIFO_DEPTH → pool_result_dma.FIFO_DEPTH` | 正整数，支持1及非二次幂；每项保存ADDR_WIDTH位地址和32位结果，活动写另存一项 |

下面列出常用派生关系。`CORE_ADDR_WIDTH` 用于计算核的本地索引，共享 C SRAM 的物理行地址单独按 `C_DEPTH` 计算。

```text
K_SIZE_WIDTH       = clog2(K_TILE_SIZE + 1)
ELEMS_PER_WORD     = 64 / DATA_WIDTH               # 整机操作数词为64位
OPERAND_WORD_DEPTH = ceil(K_TILE_SIZE / ELEMS_PER_WORD)
CORE_ADDR_WIDTH    = max(1, clog2(max(K_TILE_SIZE, ROWS)))
C_DEPTH            = ROWS * PSUM_SLOT_COUNT
C_ADDR_WIDTH       = max(1, clog2(C_DEPTH))
ROW/LANE/SLOT位宽  = max(1, clog2(对应数量))
```

`NPU_TSMC28` 分支连接固定的 32×64 SRAM 宏。默认 `K_TILE_SIZE=256、DATA_WIDTH=8` 对应每 lane 32 个64位词。选择不同的缓存形状时，行为仿真按参数工作，工艺实现需要匹配的宏与库配置。硬件参数变化还应与编译器生成的内存布局和模型数据一起核对。

## Makefile 使用方式

在仓库根目录运行 `make` 查看帮助。`make perf` 用 Verilator 运行整机性能仿真。`make test` 默认使用 VCS，可通过 `SIM=verilator` 切换。单项测试通过 `PARAMS` 覆盖 testbench 公开的参数，用 `CONFIG` 区分输出目录。

```bash
make list-tests
make test TEST=gemm_tile_compute_tb
make test TEST=gemm_tile_compute_tb CONFIG=rect PARAMS="ROWS=2 COLS=3 A_BUFFER_COUNT=2 B_BUFFER_COUNT=1"
make test TEST=npu_top_tb CONFIG=small PARAMS="K_TILE_SIZE=16 PSUM_SLOT_COUNT=2 A_REUSE_BLOCK_SIZE=2 CONV_MAX_REQUEST_BEATS=8"
make regression
make parameter-check
make stress
make wave
```

| 入口 | 用途与主要输出 |
|---|---|
| `make perf` | 用 PULP iDMA 和原生 64 位 LiteDRAM 回放完整 ResNet-50 的 72 条描述符。使用合成 INT8 数据，结果见 `build/memory-perf/` 下本次运行的 `summary.csv` 和 `layers.csv` |
| `make perf DMA=legacy` | 在相同模型与内存配置下切换到原 DMA |
| `make idma-check` | 使用 Verilator 检查读写通道、仲裁、长请求、预取、结果写回、独立池化与 ADD，详见 [iDMA](idma.md) |
| `make idma-system-check` | 检查共享后端的跨页与写掩码、ADD 与 GAP 串接、池化补边、Conv/FC 融合和尾块 |
| `make compile TEST=...` | 编译所选testbench；输出 `build/vcs/<TEST>/<CONFIG>/compile.log` 和可执行文件 |
| `make test TEST=...` | 编译并运行；同目录保存 `simulation.log` 和波形 |
| `make lint-rtl` | 对顶层运行严格 Verilator lint，支持 `DEFINES=SYNTHESIS` 或 `DEFINES=NPU_PERF_ENABLE` |
| `make unit-check` | 运算、控制、DMA、引擎和存储单元自检 |
| `make integration-check` | 操作数通路、分块计算、DMA 搬运与写回的联合自检 |
| `make system-check` | 顶层 GEMM、卷积与池化、尾块、反压与故障恢复 |
| `make regression` | 顺序运行上述三组功能测试，默认使用原 DMA |
| `make unified-c-check` | C SRAM 分 bank 访问、多 K 部分和优先级、预取与写回停顿 |
| `make parameter-check` | 整引擎 1×1 与 3×5、矩形计算阵列、独立 A/B bank、小 K 深度、不同局部位宽和输出列数 |
| `make stress` | 参数槽、多 K 的 A/B 复用和写回停顿组合 |
| `make wave` | PE自检及VCD/FSDB波形，VCS使用Verdi PLI |
| `make mnist` / `make mnist-all` | 使用仓库部署数据运行一个/全部MNIST图像，并启用性能接口 |
| `make compiler-test` | 编译器与数据流单测，需要 Python 3 和 NumPy |
| `make python-check` | 编译器、模型工具、旧版适配和图性能比较的全部常规 Python 测试 |
| `make resnet8 MODEL=...` | 编译指定TFLite模型、选择数据流并运行整网 |
| `make resnet8-perf MODEL=...` | 整网执行及性能报告；可设置 `DDR_RD_LATENCY` |
| `make synth DESIGN=npu` / `DESIGN=gemm_pe` | 用本地工艺库综合；`synth-hold`为时序修复流程 |
| `make sram-generate` / `make sram-lib` | 生成操作数宏、建立供综合使用的库 |
| `make dft-precheck` / `make dft` | DFT预检查和扫描链插入 |
| `make atpg` / `make atpg-resume` / `make atpg-smoke` | 生成/继续ATPG，并对模式进行仿真 |
| `make mbist` / `make mbist-sim` | SRAM MBIST学习流程与故障注入仿真 |
| `make clean` | 清理build内的对象/依赖文件，保留日志、报告、可执行文件和波形 |

`SIM=verilator` 选择Verilator入口，`DEFINES="NPU_PERF_ENABLE"` 添加宏，`COMPILE_ARGS` 增加编译选项，`RUN_ARGS` 传递仿真plusargs，例如 `RUN_ARGS="+K=260 +INT8=1 +WRITE_GAP=3"`。EDA目标依赖本机的Synopsys工具、PDK、标准单元和SRAM库路径。

## 验证入口

改动任务控制或错误语义后，先运行 `make test TEST=npu_fault_recovery_tb`。测试从外部接口提交描述符并注入总线错误，检查错误后的访问、完成、重启和写回。读仲裁与宽度转换分别由 `axi_read_mux_tb` 和 `axi_read_width_adapter_tb` 覆盖。

改动计算或数据布局后，继续检查 `make regression`、`make unified-c-check`、普通与融合 MNIST，并逐层比对 ResNet-8。历史结果、当前使用的仿真器和未覆盖项见[验证记录](validation.md)。

## 历史验证记录

以下记录对应当时的 VCS 验证环境。当前 `make perf` 配置和实测范围见 [iDMA 整网验证](idma.md)。

当时的 VCS 自检覆盖 23 个功能 testbench、10 组参数配置和 3 组 stress 配置。PE 波形入口生成 VCD/FSDB。参数配置包括 2×3、3×2 和 1×1 阵列、独立 A/B bank、4×3 阵列且本地 K 深度为 1、INT4/ACC24/word32、INT16/ACC48/word64，以及结果 DMA 的 2/3/4/5 列。两组非默认位宽各比较 176 项计算和结果数据，深度 1 配置比较 84 项。

当时的完整顶层用 `K_TILE_SIZE=16、PSUM_SLOT_COUNT=2、A_REUSE_BLOCK_SIZE=2、CONV_MAX_REQUEST_BEATS=8` 运行纯 GEMM、Bias INT32、Bias+Requant+ReLU INT8 三条描述符。2026-10-26 的改动移除了旧版卷积读缓存及其参数，卷积 patch 请求进入共享读取通路。计算 bank 统一经 `CP_ACQUIRE` 获取，下一卷积片段经 `ST_PREP` 规划。详见[控制逻辑精简](npu_control_cleanup.md)。

MNIST 四张图的五层输出均与仓库黄金张量逐字节一致，预测分别为 7、2、1、0，每图 68542 周期。四图使用相同描述符及权重，没有重新训练或修改黄金张量。部署 manifest 的 62 个文件均通过长度与 SHA256 核对。

当时的环境可运行 VCS，未找到 Python 3 和 Verilator，也缺少 ResNet-8 TFLite 模型。该轮未执行 Python 编译器测试、Verilator 回归、ResNet 整网精度与性能验证或工艺综合、DFT、ATPG、MBIST 签核。12 个 EDA Tcl 配置已检查语法与路径。命令、结果和日志位置见[验证记录](validation.md)。
