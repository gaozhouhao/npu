# 手写数字分类示例

同一个线性模型走两条路径。FP16 版执行 DOT2 并写出 FP32 得分。混合精度版执行 INT8 DOT4，再用 VAE 转换、缩放和加偏置。预处理和 argmax 在主机执行。使用 [scikit-learn 内置的 digits 数据](https://scikit-learn.org/stable/modules/generated/sklearn.datasets.load_digits.html)，来源为 E. Alpaydin 和 C. Kaynak 的 [UCI 数据集](https://archive.ics.uci.edu/dataset/80/optical+recognition+of+handwritten+digits)，采用 [CC BY 4.0](https://creativecommons.org/licenses/by/4.0/) 许可。随机种子 51 将 1,797 张图片划为 1,437 张训练和 360 张验证。

在仓库根目录运行。Python 依赖使用 NumPy 1.26.4、ONNX 1.17.0、protobuf 5.29.5 和 scikit-learn 1.5.2。仿真工具见 [Queue 5 说明](../../docs/queue5-recovery.md)。已构建仿真器时可以跳过第一条命令。

```sh
make queue5-recovery-check
OPENBLAS_NUM_THREADS=1 python examples/digits/digits.py build/digits
bash examples/digits/run.sh build/queue5-recovery/sc/Vqueue5_tb build/queue5-recovery/rtl/Vqueue5_tb build/digits
python examples/digits/verify.py build/digits
```

[历史记录](../../docs/reference/digits/metrics.json)中 FP32、FP16 和混合路径均判对 348 张。程序把 360 行输入拼成批次，周期只计设备侧。见[仿真记录](../../docs/reference/digits/hardware.json)和[逐样本预测](../../docs/reference/digits/predictions.csv)。模型、镜像和日志在运行时生成。
