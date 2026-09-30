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
静态代码审查可确定 Swift 移除了 packet 的临时 map 数组；实际分配次数现由下述Instruments有限工作量对照补充。

结果目录：`build/validation/m6/`。提交的测量记录和剩余验收见
[性能决策](../../docs/decisions/0007-framer-performance.md) 和
[验证记录](../../docs/VALIDATION.md)。

## 公共 API Profile 基线

在 `example` 中运行，设备测试串行：

```sh
PERF_RESULT_FILE=macos-performance flutter drive --profile -d macos \
  --driver=test_driver/performance_driver.dart \
  --target=integration_test/performance_test.dart
```

Android 使用同一命令替换 `-d`，按需临时开启 Flutter Android 支持并恢复原设置。
默认每项32批×384ms音频、两轮，第二轮反转顺序；全程约100秒，另有构建和预热。
`--dart-define=PERF_BATCHES=32` / `PERF_ROUNDS=2` 可以覆盖，最少4批。
测试配置保留500ms decoded容量、60/120ms启动/恢复水位和8192字节输入容量。
比较ADTS 17/8192字节切块、同源raw AAC每次1/9包；所有输入经公共API及真实原生播放路径。
这里8192是切块上限，fixture仅2882字节，实际每次写2882字节；每批9个AAC access unit。

驱动连上后关闭Timeline，再通过服务扩展允许测试预热/运行；每项之间通过门控暂停供数，
仅在边界读取VM allocation profile，不在写入热路径采样或输出日志。输入视图在计时前准备。
结果写入 `build/validation/m6/<PERF_RESULT_FILE>.json`：

- `writeCalls` 与 p50/p95/p99/max：每次公共write从调用至Future完成，包括复制、传输、
  排队和背压；不是孤立的MethodChannel传输延迟，较大批次的p99变长可能只是背压。
- `firstPlayingEventUs`：从首次写入前至Dart观察到playing状态，不是声学首声延迟。
- `processCpuUs` / CPU百分比：完整进程在create/open至dispose的CPU时间，100%表示一个核；
  包含Flutter、测试仪器和codec/output，不能归为插件独占。Android计时精度为毫秒。
- `bufferingTransitionsAfterPlaying`：首次playing后、EOF前观察到的buffering转换次数，
  不等价于声学回环测得的丢音；完成位置与最大缓冲有断言。
- `isolateHeapSnapshots`：VM报告的活跃堆统计，涵盖测试/框架及每项数据视图准备。
  本次VM的accumulated字段实际同current，驱动不将其解释为累计分配次数，明确标为不可用。
  保留reset请求以保持观察开销一致；不能用活跃堆差冒充分配次数。不强制GC。
- RSS和Android native heap为进程边界快照，不是峰值，也不是长期无泄漏证明。

macOS CPU诊断通道仅在Debug与带`PERF_HARNESS`的Profile配置编译，普通Release不包含；
Android沿用既有Debug/Profile测试宿主，未改插件生产接口。

分配口径参考：[Dart VM ClassTable::AllocationProfilePrintJSON](https://github.com/dart-lang/sdk/blob/main/runtime/vm/class_table.cc)。
上游当前实现将同一遍历结果填入current与accumulated字段；本地观测与之相符，
但未取得当前SDK revision的对应源码，因此不据此声称所有版本都相同。


结果校验与汇总：

```sh
python3 tool/m6/performance_report.py \
  before=tool/m6/results/2026-09-30/macos-performance-before.json \
  after=tool/m6/results/2026-09-30/macos-performance-after.json
```

报告按轮次显示范围，不自动把变化归因为优化。早期本地原始报告误把VM的current别名
作为accumulated；`normalized()`只移除该解释，保留实际时间/CPU/当前堆数据，并记录规范化说明。
原始JSON仍保留在build目录。旧版基线使用`git archive 85bdcdf`创建独立临时副本，
仅覆盖本轮测试/驱动与示例诊断宿主文件；分帧器保持M5源码，当前工作区不回退。

## Instruments 原生归因

`FramerAllocationCheck.swift`用同一tone.aac重复10,000次，退出前输出包数与checksum。
用`swiftc -O -g`分别编译M5源码和当前源码；可复用上面脚本导出的
`build/validation/m6/CompressedFramer-before.swift`。示例：

```sh
swiftc -O -g build/validation/m6/CompressedFramer-before.swift \
  tool/m6/FramerAllocationCheck.swift -o build/validation/m6/alloc-before
swiftc -O -g \
  packages/stream_audio_darwin/darwin/stream_audio_darwin/Sources/stream_audio_darwin/CompressedFramer.swift \
  tool/m6/FramerAllocationCheck.swift -o build/validation/m6/alloc-after
```

Instruments需要可调试签名。本轮只给上述生成的测试可执行文件添加临时ad-hoc签名，
entitlements plist仅含`com.apple.security.get-task-allow=true`；不修改系统安全设置。
在仓库根目录分别采集，目标trace路径必须不存在：

```sh
codesign --force --sign - --entitlements build/validation/m6/trace-entitlements.plist \
  build/validation/m6/alloc-after
xcrun xctrace record --template Allocations --instrument 'Time Profiler' \
  --output build/validation/m6/alloc-after.trace --time-limit 30s \
  --target-stdout "$PWD/build/validation/m6/alloc-after.stdout" --launch -- \
  "$PWD/build/validation/m6/alloc-after" "$PWD/example/assets/audio/tone.aac" 10000
xcrun xctrace export --input build/validation/m6/alloc-after.trace \
  --xpath '/trace-toc/run[@number="1"]/tracks/track[@name="Allocations"]/details/detail[@name="Statistics"]' \
  --output build/validation/m6/alloc-after-statistics.xml
```

将after换成before重复。比较All Heap Allocations与类型桶的count-total/total-bytes，
不要把聚合行再与子类别求和；默认Allocations List只导出存活对象，无法代表全部瞬态调用栈。

实际播放的本机macOS CPU采样：

```sh
cd example
PERF_NATIVE_TRACE_DIR="$PWD/../build/validation/m6/mac-cpu-large" \
PERF_RESULT_FILE=mac-cpu-large flutter drive --profile -d macos \
  --driver=test_driver/performance_driver.dart --target=integration_test/performance_test.dart \
  --dart-define=PERF_CASE=adts:8192 --dart-define=PERF_ROUNDS=1 --dart-define=PERF_BATCHES=64
```

设`PERF_NATIVE_TEMPLATE=Allocations`会同时采集Allocations和Time Profiler。
这是附加诊断，CPU/延迟必须与未instrumented数据分开；不能以采样权重直接推算进程CPU百分比。
驱动确认目标platform为macos后才attach对应VM PID，等待recording就绪，再运行case。

```sh
xcrun xctrace export --input build/validation/m6/mac-cpu-large/case-0.trace \
  --xpath '/trace-toc/run[@number="1"]/data/table[@schema="time-profile"]' \
  --output build/validation/m6/time-profile.xml
python3 tool/m6/native_profile_report.py build/validation/m6/time-profile.xml
```

统计工具按weight统计采样，同一个栈内帧去重；inclusive类别可重叠，不允许求和。
原始trace/XML留在忽略的build，紧凑结果归档results目录。iOS示例宿主Profile专用诊断通道
负责进程CPU和测试AVAudioSession准备；插件生产会话策略仍由宿主负责。

### iOS 真机接入

Profile签名构建后安装到已信任、已解锁的设备。若Flutter/Xcode自动启动回执异常，
可使用devicectl启动，然后以相同`performance_driver.dart`接入现有服务：

```sh
xcrun devicectl device install app --device "$TEST_UDID" example/build/ios/Profile-iphoneos/Runner.app
xcrun devicectl device process launch --device "$TEST_UDID" --terminate-existing --console \
  dev.streamaudio.streamAudioExample --enable-dart-profiling --start-paused \
  --vm-service-port=58123 --vm-service-host=0.0.0.0
```

在另一个终端开启USB转发（测量结束后Ctrl-C关闭）：

```sh
python3 tool/m6/usb_forward.py --udid "$TEST_UDID" --local-port 58124 --device-port 58123
dns-sd -L dev.streamaudio.streamAudioExample _dartVmService._tcp local.
```

用Bonjour返回的本次`authCode`组成`http://127.0.0.1:58124/<authCode>/`，不要关闭VM鉴权。
在example目录运行：

```sh
VM_SERVICE_URL='<本次带authCode的URL>' PERF_RESULT_FILE=ios-performance-after \
  dart run test_driver/performance_driver.dart
```

驱动会恢复start-paused isolate并关闭Timeline，再执行测试。不要同时接入两个驱动；
每次重启必须重新发现authCode，设备保持解锁且应用在前台。本轮默认localhost监听的
服务不能通过USB接入，显式IPv4监听后可用。转发工具只绑定Mac loopback，只使用已有USB配对，
不读写配对密钥。协议依据[libusbmuxd](https://github.com/libimobiledevice/libusbmuxd/blob/master/src/libusbmuxd.c)。
