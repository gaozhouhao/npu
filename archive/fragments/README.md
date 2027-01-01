# Queue 5 历史片段与核对依据

历史 Git 基点为 `d2f78035d58b7c495c086f0ab002cc66a12d2a98`。本包是恢复时找到的多个时期的源码副本、修改记录、测试和版本说明。其中部分按留存的工具输出转录，存在同名文件。未找回原始完整压缩包，不能用这些文件直接覆盖工作树。早期的 bus256.py 会重复执行后续已经移至 RTL 的修改。verification/ 内的 reader.sv 是独立检查用的端口桩，正式回归使用 PULP iDMA。

可复现的功能恢复版在另一个源码包中，恢复版 Git 树为 `b52d01f54430935a5ab1315f5af2aa3eab436b09`。SHA256SUMS 仅对本次打包内容负责。原始版本缺失的主要部分和重新实现的连接见 queue5-recovery.md。

| 合并前副本 | 当时记录的 Git blob 前缀 |
|---|---|
| previous-compiler/compiler/target.py | aa243fd |
| previous-compiler/compiler/onnx_frontend.py | 069cd2e |
| previous-compiler/compiler/reference_int8.py | e0d1710 |
| fp16-review/int8-snapshot/compiler/conv_buf.py | 0a04244 |
