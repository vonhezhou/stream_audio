# M5 Android 内存对照

在 `example` 目录运行（先临时开启 Flutter Android 支持，结束后恢复原设置）：

```sh
flutter drive --profile -d <device-id> \
  --driver=test_driver/memory_driver.dart \
  --target=integration_test/memory_test.dart
```

默认两轮各2400批AAC，每轮约15分22秒，另有三段一分钟空闲观察。
第一轮验证EOF精确位置，第二轮验证主动stop；两轮均断言dispose后音频worker回到基线。
`MEMORY_BATCHES`、`MEMORY_IDLE_SECONDS` 可通过 `--dart-define` 调整。
原生堆是整个示例进程的分配量，并非插件独占内存；Java GC也不等于Dart/native全面回收。

驱动连接后默认关闭VM Timeline并清空已有记录，记录操作时间和前后flags。
本地Dart 3.13.4的Timeline异步轨道元数据增长会污染内存基线，详见
[验收记录](../../docs/VALIDATION.md)。需要复现诊断记录开启时的增长，可以使用：

```sh
MEMORY_KEEP_TIMELINE=1 MEMORY_RESULT_FILE=m5-memory-timeline-on \
  flutter drive --profile -d <device-id> \
  --driver=test_driver/memory_driver.dart \
  --target=integration_test/memory_test.dart
```

`MEMORY_KEEP_TIMELINE=1` 保留当前VM配置，不主动打开已关闭的流。
结果默认写入仓库 `build/validation/m5-memory-driver-response.json`；
`MEMORY_RESULT_FILE` 可覆盖文件名，避免不同轮次覆盖。
驱动连接前已经产生的元数据不保证完全清除；比较稳态窗口和dispose前后差值，
不要简单把进程启动至结束的总PSS差当作插件泄漏。

资源采样脚本只读取示例进程：

```sh
python3 tool/m5/sample_android_resources.py \
  --adb <adb-path> --device <device-id> --samples 110 --interval 20 \
  > build/validation/m5-memory-resources.jsonl
```

这条采样命令在仓库根目录运行；测试结束后停止本次采样进程。
物理耳机支持/验证按用户安排放到最后，不作为本轮前置条件。
