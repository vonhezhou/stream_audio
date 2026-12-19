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

当前 `FramerAllocationCheck.swift` 按扩展名选择生产 AppleStreamParser 的 MP3 / ADTS 分支。
容量为 8192 字节，使用能一次写入的 tone.aac、tone.mp3、tone_mpeg25.mp3。复现
[解析对照](../../docs/VALIDATION.md#apple-解析分配对照)时各运行 1000 轮，分别保存到新 trace。

```sh
src=packages/stream_audio_darwin/darwin/stream_audio_darwin/Sources/stream_audio_darwin
mkdir -p build/validation/m6
swiftc -O -g "$src/EncodedPacket.swift" "$src/AppleStreamParser.swift" \
  tool/m6/FramerAllocationCheck.swift -o build/validation/m6/alloc-after
```

历史 M5/M6 对照使用对应提交的 CompressedFramer.swift 替换以上两个生产源文件，
编译时增加 `-D LEGACY_FRAMER`，沿用当时的 tone.aac 和 10000 轮。

Instruments需要可调试签名。本轮只给上述生成的测试可执行文件添加临时ad-hoc签名，
entitlements plist仅含`com.apple.security.get-task-allow=true`；不修改系统安全设置。
在仓库根目录分别采集，目标trace路径必须不存在：

```sh
echo '<plist version="1.0"><dict><key>com.apple.security.get-task-allow</key><true/></dict></plist>' > build/validation/m6/trace-entitlements.plist
codesign --force --sign - --entitlements build/validation/m6/trace-entitlements.plist \
  build/validation/m6/alloc-after
xcrun xctrace record --template Allocations \
  --output build/validation/m6/alloc-after.trace --time-limit 30s \
  --target-stdout "$PWD/build/validation/m6/alloc-after.stdout" --launch -- \
  "$PWD/build/validation/m6/alloc-after" "$PWD/example/assets/audio/tone.aac" 1000
xcrun xctrace export --input build/validation/m6/alloc-after.trace \
  --xpath '/trace-toc/run[@number="1"]/tracks/track[@name="Allocations"]/details/detail[@name="Statistics"]' \
  --output build/validation/m6/alloc-after-statistics.xml
```

历史对照将 after 换成 before 重复。比较All Heap Allocations与类型桶的count-total/total-bytes，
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

## Linux PipeWire 与性能采样

使用 Ubuntu 24.04 x64 的隔离普通用户会话，安装[桌面依赖](../../README.md#支持范围)及
`pipewire-pulse wireplumber dbus-daemon pulseaudio-utils xvfb xauth libgl1-mesa-dri`。
插件使用 libpulse 协议。用单独的运行目录，避免连接或修改已有桌面服务。
以下命令在仓库根目录执行，整个测试期间保持同一个 shell 和服务。

```sh
export XDG_RUNTIME_DIR=$(mktemp -d)
dbus-run-session -- bash -c 'pipewire & wireplumber & exec pipewire-pulse' >"$XDG_RUNTIME_DIR/service.log" 2>&1 &
# 待服务启动后核对 Server Name 中含 PipeWire，若没有则停止排查。
pactl info
pactl load-module module-null-sink sink_name=sa1 rate=48000 channels=2
pactl load-module module-null-sink sink_name=sa2 rate=44100 channels=2
pactl set-default-sink sa1
pactl list short sinks
flutter pub get
(cd example && xvfb-run -a flutter test -d linux integration_test/linux_monitor_test.dart -r expanded)
(cd example && xvfb-run -a flutter test -d linux integration_test/all_test.dart -r expanded)
```

[路由专项](../../docs/VALIDATION.md#linux)单独运行。恢复 sa1 后串行运行以下两项，
避免其他构建、回录或测试共享测量窗口。每次使用新结果目录和文件名。

```sh
(cd example && flutter build linux --release --target=tool/windows_soak.dart)
xvfb-run -a python3 tool/m6/linux_soak.py build/validation/m6/linux-soak
python3 tool/m6/windows_soak_report.py build/validation/m6/linux-soak
(cd example && PERF_RESULT_FILE=linux-performance xvfb-run -a flutter drive --profile -d linux \
  --driver=test_driver/performance_driver.dart --target=integration_test/performance_test.dart)
python3 tool/m6/performance_report.py Linux=build/validation/m6/linux-performance.json
```

长播使用与 macOS 相同的 99 字节静音 ADTS 和预送限制，9600 批共 3686.4 秒。
外部 Python 采样器每 30 秒读取子进程的 `/proc/<pid>/stat`、`smaps_rollup`、`smaps` 和 `fd`，
需要同用户访问权限。稳态统计使用第 5 至 60 分钟，释放后保留进程 35 秒。
Linux 长播同时记录进程匿名内存和匿名大页，以及 `[heap]` 映射的总大小、驻留量和匿名大页。
这些值单位均为字节。主堆不覆盖所有匿名映射，驻留量不等于运行时仍在使用的对象字节数。
若 RSS 阶跃增长，先对照同一时段的 `anonHugePagesBytes` 和 `heapRssBytes`。
Profile 使用有声样本，应用预热时读取 `getconf CLK_TCK`，测量前后读取
`/proc/self/stat` 的用户态和内核态时间。单核 CPU 统计包含 Flutter 宿主和工作线程，
不含独立的 PipeWire、WirePlumber、Xvfb 和采样器进程。写入耗时含背压等待。

### Linux 轮询与调频对照

分别保存修改前后的 Release bundle，串行运行下列命令。每次传入新的输出目录。
先核对拓扑和允许使用的 CPU，示例中的逻辑核 5 仅适用于本次 NUC。仅在专用测试环境
添加 `--load-core 5`，它会将播放器排除在该物理核及其 SMT 同胞之外，第 180–210 秒
在核 5 上运行忙循环以观察调频，不修改系统电源策略。省略该选项则不绑核、不加负载。

```sh
lscpu -e=CPU,CORE,SOCKET,ONLINE
xvfb-run -a python3 tool/m6/linux_polling.py ~/tuning/old/stream_audio_example ~/tuning/before --load-core 5
xvfb-run -a python3 tool/m6/linux_polling.py ~/tuning/opt/stream_audio_example ~/tuning/after --load-core 5
```

短测每 5 秒采样，第 270 秒终止播放器，不能用来验证排空。正式长播独立运行。
两者的 `medianKHz` 是采样时各逻辑核 `scaling_cur_freq` 的中位数（缺少 cpufreq 时长播省略）。
`workerSwitches` 和 `ioSwitches` 记录相邻采样都存在的 DartWorker 和 Dart I/O 线程
主动上下文切换增量。区间统计用结束与起始点的 CPU 时间差除以墙钟差，切换次数从起点
下一行累加至终点再除以秒数。线程重建可能低估切换，切换次数也不能直接等同于定时器触发次数。

### Linux 小块写入归因

沿用上面的独立 PipeWire 环境。从根目录执行，使用新的输出目录。两个测试串行运行。

```sh
(cd example && flutter build linux --profile --target=tool/linux_admission.dart)
app="$PWD/example/build/linux/x64/profile/bundle/stream_audio_example"
out=build/validation/m6/linux-admission
mkdir -p "$out" && (cd "$out" && xvfb-run -a "$app")
(cd example && PERF_RESULT_FILE=linux-ready xvfb-run -a flutter drive --profile -d linux \
  --dart-define=PERF_CASE=adts:groups --driver=test_driver/performance_driver.dart \
  --target=integration_test/performance_test.dart)
```

第一组输出 `admission.jsonl`，按正反顺序各两次，每次 5440 个片段。
frame 只分帧，echo 只传长度并确认，transfer 传实际载荷并确认，connection 和 public
分别经平台连接、公共 API 写入已暂停且容量足够的流。统计调用期间进程 CPU 毫秒和墙钟微秒。
不对这些独立实验做逐项相减。注意 /proc 的计时粒度，短任务读数可能为零。

第二组使用真实有声播放，每个 2882 字节 ADTS 批次切为 17 字节片段，
同批已备齐的片段再按 1、8、16 片合并。合并时间计入写入延迟，单片沿用原路径。
查看 `linux-ready.json` 的 `cases`，按 `group` 分组，每组 3 轮。
这一专项不属于 `performance_report.py` 的四种标准输入矩阵。

## Windows 长播和性能对照

使用 Windows x64，确认默认播放端点是预期的虚拟声卡。以下命令从 `example`
目录在 PowerShell 中依次执行。长播和 Profile 应分别启动，避免测试进程之间争用资源。

```powershell
flutter build windows --release --target=tool/windows_soak.dart
& ..\tool\m6\windows_soak.ps1

$env:PERF_RESULT_FILE = "windows-performance"
flutter drive --profile -d windows --driver=test_driver/performance_driver.dart --target=integration_test/performance_test.dart
```

长播脚本复制单独的 Release 程序到新目录，默认输出为
`build/validation/m6/windows-soak`。已有结果时用 `-ResultDirectory` 指定新目录。
播放端每 30 秒落盘进度，按 24 kHz、每批 9 × 1024 帧核对 9600 批的最终位置。
写入超时 5 秒，EOF 等待 15 秒，释放后保持进程 35 秒。外部采样器按进程 ID
每 30 秒记录工作集、私有字节、线程数、句柄数与累计 CPU。应用和采样器分别计时。
`windows_soak_report.py` 检查完整性、缓冲和位置，在采样器第 5 至 60 分钟内统计，
前、中、后各取 10 个样本的中位数。结束后的样本不计入稳态窗口。

Windows Profile 沿用上面的预热、顺序、时间和堆快照设置。测试端使用
[GetProcessTimes](https://learn.microsoft.com/en-us/windows/win32/api/processthreadsapi/nf-processthreadsapi-getprocesstimes)
读取进程用户态与内核态时间，100% 表示占用一个逻辑核。比较历史数据时保持相同的负载和轮次，
同时区分设备、实现版本以及系统音频服务在进程外的开销。

从仓库根目录复算本次归档：

```sh
python3 tool/m6/windows_soak_report.py tool/m6/results/2026-12-18
python3 tool/m6/performance_report.py \
  Windows=tool/m6/results/2026-12-18/windows-performance.json \
  Android=tool/m6/results/2026-09-30/android-performance-after.json \
  iOS=tool/m6/results/2026-09-30/ios-performance-after.json \
  macOS=tool/m6/results/2026-09-30/macos-performance-after.json
```

长播入口会替换示例 Release 的启动程序。如需再次运行普通示例，
在 `example` 目录执行 `flutter build windows --release --target=lib/main.dart`。

## Windows 三格式连续播放与开关流

在根目录准备两个 20 分钟的连续文件。样本只存入本地 build，不要拼接独立 Ogg 文件。
裸包用既有的 300 ms 单声道 fixture 重复 4000 次。

```powershell
New-Item -ItemType Directory -Force build/validation/m6/streams
ffmpeg -f lavfi -i sine=frequency=440:sample_rate=24000:duration=1200 -c:a libmp3lame -b:a 64k -write_xing 0 -id3v2_version 0 build/validation/m6/streams/long.mp3
ffmpeg -f lavfi -i sine=frequency=440:sample_rate=48000:duration=1200 -c:a libopus -b:a 48k -page_duration 200000 build/validation/m6/streams/long.ogg
Set-Location example
flutter build windows --release --target=tool/windows_matrix.dart
& ..\tool\m6\windows_soak.ps1 -ResultDirectory ..\build\validation\m6\win-matrix
Set-Location ..
python3 -B tool/m6/stream_matrix_report.py build/validation/m6/win-matrix
```

MP3 样本应有 50002 个 MPEG-2 帧。检查播放位置时容许 MFT 起始裁剪一个帧以内。
脚本第一阶段先创建 300 个播放器，依次轮换 MP3、ADTS、Ogg，暂停写入后交替 stop 与 dispose。
报告的每段前后各去掉 60 秒。资源数组依次为前 10 点中位数、后 10 点中位数、最小值、最大值。
归档路径为 `tool/m6/results/2026-12-18/win-matrix`。

### Linux 多格式长播与服务中断

复用上面的两个连续文件及 Linux PipeWire 虚拟输出。保持虚拟声卡运行，从根目录执行。
不要在同一台测试机上并行启动其他性能测试来比较单次 CPU 数值。

```sh
(cd example && flutter build linux --release --target=tool/windows_matrix.dart)
xvfb-run -a python3 tool/m6/linux_soak.py build/validation/m6/linux-matrix
python3 -B tool/m6/stream_matrix_report.py build/validation/m6/linux-matrix
```

Linux 每 50 次释放后在应用内读取一次文件描述符和线程数，包括列目录时临时打开的描述符。
外部采样器单独读取 RSS、PSS、线程和文件描述符。核对各流的 `gaps`，正常应为零。

服务中断是单独的测试，需要同时安装 PulseAudio 和 PipeWire。下面的子 shell 隔离服务套接字
和会话总线。测试只终止自己启动的 pulseaudio 和 pipewire-pulse，后者复用测试的 PipeWire
核心进程。验证播放和暂停满队列两种状态、停服时探测与开流、重启后原播放器重新开流。

```sh
(
  cd example || exit 1
  runtime=$(mktemp -d) || exit 1
  export XDG_RUNTIME_DIR="$runtime" PULSE_SERVER="unix:$runtime/pulse/native"
  dbus-run-session -- xvfb-run -a flutter test -d linux integration_test/linux_service_test.dart -r expanded
)
```

## WinMM 事件实验

生产代码保留原策略。仅在独立实验副本应用
[事件版补丁](results/2026-12-18/win-event.patch)，其中包含事件通知及先回收后解码的改动和 AOT 探针。
初版不含 `compressed.dart` 与 `playback.dart` 中的回收顺序调整。win-poll / win-event 是原版与初版的
Profile 报告，win-output / win-refill 是初版与调整版的交错 AOT 报告。

从已应用补丁的实验副本根目录运行，AOT 探针与实验版 DLL 必须放在同一目录。
每次先用前述 flutter drive 命令构建对应的 Profile，退出后再运行探针。

```powershell
$dir = "example/build/windows/x64/runner/Profile"
dart compile exe example/tool/windows_output_benchmark.dart -o "$dir/output_check.exe"
& "$dir/output_check.exe"
```

## macOS 长播与回调诊断

从根目录运行。复用桌面 Release 入口，macOS 自动改用 24 kHz 单声道 AAC-LC 静音，
每批 9 帧共 99 字节，避免长时间外放。按播放位置限制预送，写入一批后最多领先约 1.884 秒。
以新建目录记录 stdout、stderr 和 ps 采样，保留真实失败输出。

```sh
(cd example && flutter build macos --release --target=tool/windows_soak.dart)
python3 tool/m6/macos_soak.py build/validation/m6/mac-paced
cp build/validation/m6/mac-paced/stdout.log build/validation/m6/mac-paced/playback.jsonl
python3 tool/m6/windows_soak_report.py build/validation/m6/mac-paced
swiftc -O tool/m6/PlaybackCallbackProbe.swift -o build/validation/m6/callback_probe
build/validation/m6/callback_probe played
build/validation/m6/callback_probe rendered
```

两种回调应分进程依次执行。每轮静音调度 4200 个 344 帧缓冲，停止后保留进程 8 秒。
用 `vmmap -summary <pid>` 采集第 5、54、64 秒的 MALLOC ZONE 合计；
第 54 秒另用 `heap -sortBySize <pid>` 观察 dispatch_source_t 数量。
heap 可能暂停进程，诊断运行不用于比较首音或性能。常规长播不在播放中运行 heap。

## Android 与 iOS 真机 Release 长播

仅在机主授权的指定设备上运行。配对历史、网络可达和签名列表不能证明设备获准用于测试。
两台设备分别安装带 `.soak` 后缀的独立应用。使用同一份桌面长播入口，手机沿用 macOS
静音 AAC 和按播放位置限流的设置。保持测试应用在前台，深色画面是正常状态。每次启动覆盖
本应用上次的两份日志，先取回再重开。进程自然结束约需 62 分钟，含释放后 35 秒采样。
使用普通 Release 构建时去掉 Android 的 audioSoak 属性和 iOS 的 PERF_HARNESS 编译条件。

从仓库根目录执行，导出 ANDROID_SERIAL 和 TEST_UDID 指向已确认、已解锁的测试机。Android 构建
保留 Flutter 自动生成插件注册表的步骤，避免沿用集成测试的注册表。

```sh
(cd example && ORG_GRADLE_PROJECT_audioSoak=true flutter build apk --release \
  --target-platform android-arm64 -t tool/windows_soak.dart)
pkg=dev.streamaudio.stream_audio_example.soak
adb install example/build/app/outputs/flutter-apk/app-release.apk
adb shell am start -W -n "$pkg/dev.streamaudio.stream_audio_example.SoakActivity"
```

iOS 使用已包含设备的开发签名，设置 TEAM 为本机开发团队标识。PERF_HARNESS 仅在此测试构建
启用示例宿主已有的音频会话、前台常亮和进程 CPU 采样通道。无需连接 VM Service。

```sh
derived="$PWD/build/validation/m6/ios-dd"
bundle=dev.streamaudio.streamAudioExample.soak
(cd example && flutter build ios --release --config-only --no-codesign -t tool/windows_soak.dart &&
  cd ios && xcodebuild -workspace Runner.xcworkspace -scheme Runner -configuration Release \
    -destination 'generic/platform=iOS' -derivedDataPath "$derived" DEVELOPMENT_TEAM="$TEAM" \
    PRODUCT_BUNDLE_IDENTIFIER="$bundle" 'SWIFT_ACTIVE_COMPILATION_CONDITIONS=$(inherited) PERF_HARNESS')
xcrun devicectl device install app --device "$TEST_UDID" "$derived/Build/Products/Release-iphoneos/Runner.app"
xcrun devicectl device process launch --device "$TEST_UDID" "$bundle"
```

取回数据并独立复算。采样在应用内每 30 秒执行，RSS 来自 Dart ProcessInfo.currentRss，
Android 另记录 Debug.getPss。CPU 是进程累计 CPU 时间差除以同一稳态窗口的单调时钟差，
100% 对应一个逻辑核。运行中可取回中间日志，报告要求有 finished 及释放后采样。

```sh
out=build/validation/m6
mkdir -p "$out/android-soak" "$out/ios-soak"
for name in playback.jsonl resources.jsonl; do
  adb pull "/sdcard/Android/data/$pkg/files/$name" "$out/android-soak/"
  xcrun devicectl device copy from --device "$TEST_UDID" --domain-type appDataContainer \
    --domain-identifier "$bundle" --source "tmp/$name" --destination "$out/ios-soak/$name"
done
python3 tool/m6/windows_soak_report.py "$out/android-soak"
python3 tool/m6/windows_soak_report.py "$out/ios-soak"
```

普通示例可用 `flutter build apk --release -t lib/main.dart` 和
`flutter build ios --config-only --release --no-codesign -t lib/main.dart` 恢复构建入口。

## Redmi 线程 CPU 对照

沿用 Android 真机 Release 长播的独立包、启动和拉取方式，每个版本使用相同的编译参数。
确认仅连接获授权的测试设备，先用 `adb shell getconf CLK_TCK` 确认该机每秒 100 tick。
每次运行前先取回上一轮的两个 jsonl，避免覆盖。每个版本用新进程，播放 184.32 秒，
释放后还需等待 35 秒，直到日志出现 finished。

```sh
(cd example && ORG_GRADLE_PROJECT_audioSoak=true flutter build apk --release \
  --target-platform android-arm64 -t tool/windows_soak.dart \
  --dart-define=SOAK_THREADS=true --dart-define=SOAK_BATCHES=480)
python3 tool/m6/android_cpu_report.py tool/m6/results/2026-12-18/android-cpu/*
```

只在上述测试入口启用 SOAK_THREADS 时读取本进程 /proc/self/task 下的 stat，
累加每个线程名对应的用户态和内核态 tick。用第 30 至 180 秒的差值计算单核占用。
线程名在该设备上截断，stream-audio-co 为解码线程，MediaCodec_loop 为系统编解码线程，
stream-audio-pa 为解析器，stream-audio-1 为 PCM 输出，io_example.soak 为主线程。
进程总量独立取自 Process.getElapsedCpuTime，包含未逐项列出的线程。短测和小时级结果分开比较。

## 换机后的 Android 回归

先在根目录运行 `flutter pub get`，确认 Flutter 能识别已授权的 USB 设备。
将 ANDROID_SERIAL 设为该设备在 `adb devices -l` 中的序列号。Gradle 单测使用 JDK 17，
可通过 JAVA_HOME 指定。若 Flutter 配置禁用了 Android，先检查 `flutter config --list`。
集成测试会播放短音频，请让手机保持解锁并允许安装示例包。

```sh
flutter analyze --no-pub
cd example
./android/gradlew -p android :stream_audio_android:testDebugUnitTest
flutter test integration_test/all_test.dart -d "${ANDROID_SERIAL:?请先指定授权设备}" -r expanded \
  --name 'decoder output is invariant|reports parser EOF|resumes after 200ms|compressed empty|raw AAC|sequential AAC|paused full queue|rapid stop|underflow recovers|short paused tail|two players sustain|Opus empty EOF|Ogg speech resumes'
```

重点检查 8 KiB 裸 AAC 输入背压、分块解码、断供恢复、取消、反复排空及双播放器。
功能回归通过后，按[真机长播](#android-与-ios-真机-release-长播)运行普通 9600 批采样，
不要带短测的 SOAK_THREADS 或 SOAK_BATCHES 参数。保存到新目录，与优化前 android-soak 对照。

## Android 内存明细

复测 Redmi PSS 阶跃时，在上面的独立 Release 构建命令加 `--dart-define=SOAK_MEMORY=true`。
保留 9600 批及 30 秒采样，固定 Flutter 版本并记录后台负载。对照组也启用同一采样选项。
`resources.jsonl` 的 `smapsBytes` 记录本进程 /proc/self/smaps_rollup 中可用的字段，单位为字节。
对比阶跃前后的 Private_Clean、Private_Dirty、Shared_Clean、Shared_Dirty、Pss_Anon、
Pss_File、Pss_Shmem 和 SwapPss。读取失败时为 null，缺失字段不能按零计算。
内核汇总与原有 RSS / PSS 依次读取，时间及口径可能不同。普通长播默认不增加这次读取。
