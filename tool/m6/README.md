# M6 分帧器性能对照

在仓库根目录串行运行，避免构建、其它 benchmark 或集成测试竞争 CPU。

```sh
sh tool/m6/run_swift.sh
```

脚本从 M5 提交 `85bdcdf` 读取旧 Swift 分帧器到忽略的 build 目录，不改工作区源码。
同一个 harness、`swiftc -O`、同一机器先后运行旧版和当前版，输出 JSONL 与比较表，
并运行真实 MP3/ADTS fixture 和小容量环绕检查。
可用 `M6_BASE_REF` 和 `M6_ROUNDS` 覆盖提交和轮数。默认每组1000轮、7次测量，
每组先预热20轮；记录中位数和最大批次耗时。不是单次调用 p99。

JVM benchmark 显式开启才执行，普通回归中跳过：

```sh
JAVA_HOME='<JDK路径>' FLUTTER_STORAGE_BASE_URL=https://storage.googleapis.com \
  M6_BENCHMARK=1 M6_ROUNDS=1000 \
  ./example/android/gradlew -p example/android \
  :stream_audio_android:testDebugUnitTest --tests '*FramerBenchmarkTest' \
  > build/validation/m6/jvm-after.log 2>&1
python3 tool/m6/compare.py build/validation/m6/jvm-before.log build/validation/m6/jvm-after.log
```

旧版在修改生产源码前运行相同测试；以后复现可在独立 M5 checkout 中复制
`FramerBenchmarkTest.kt` 后执行。前后必须同一 JDK/参数，不在当前工作区覆盖生产源码。
JVM 每组预热200轮、测量7次。当前 Mockito 5.0 的完整回归使用 Java 17；
Java 25 可以运行纯分帧 benchmark，但既有 Mockito 测试不兼容。

四个 fixture：24 kHz mono / 48 kHz stereo，MP3 / ADTS；切块1、17、511、8192字节。
读文件不计时，创建分帧器、append、next、提取 packet 长度及首尾字节校验计入耗时。
容量8192，fixture本身不足8192；计时并不覆盖持续环绕，环绕另由正确性测试覆盖。
比较器拒绝缺失、重复、工作量或校验结果不一致的样本。
该轻量 checksum 仅用于阻止消除结果及核对工作量；完整字节正确性由独立测试验证。

这是原生分帧 CPU 工作的宿主微基准；不测 MethodChannel、系统 codec、音频输出、
端到端延迟或 Android ART。不能将吞吐提升比例表述为播放器 CPU/功耗同比下降。
`Data(count:)` 的初始化成本包含在内；没有移除输入/输出的所有权复制。
静态代码审查可确定 Swift 移除了 packet 的临时 map 数组；实际分配次数仍需分配分析器。

结果目录：`build/validation/m6/`。提交的测量记录和剩余验收见
[性能决策](../../docs/decisions/0007-framer-performance.md) 和
[验证记录](../../docs/VALIDATION.md)。
