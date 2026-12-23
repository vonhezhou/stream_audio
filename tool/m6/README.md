# M6 分帧器性能对照

2026-12-21 至 2026-12-23 的采集记录中，部分错误堆栈的本机工作区路径已等长替换为 `/workspace/validation-fixture/stream_audio/`。该前缀仅用于匿名化。对比管道采集长度时，仍按解压后的原始字节数校验。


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

## 桌面解码器释放对照

在 macOS 上从仓库根目录执行，依赖与 check_desktop_macos.sh 相同。先用本地 FFmpeg、Opus 构建测试库并生成三种编码的静音样本，再单独跑带 VM 服务的 24,000 段采样。

```sh
SOAK_BATCHES=48000 sh tool/pcm_sequence/check_desktop_macos.sh
python3 -B tool/m6/desktop_sequence_profile.py > build/validation/desktop-profile.jsonl
```

脚本只读取本次子进程输出的回环地址，不保存 VM 访问凭证。每当测试报告完成 1,200、6,000、12,000、18,000 和 22,800 段，分别请求主 isolate 与 worker 的 getAllocationProfile(gc=true)。两者在同一组，统计不相加。completed 表示触发采样的进度，采样期间播放仍会推进。输出前核对所有检查点、最终 24,000 个标记与单输出。主动 GC 会干扰时序，性能和 RSS 对照使用第一条命令的独立进程。见[验收记录](../../docs/VALIDATION.md#解码器创建取消与释放背压)。

## macOS 独立解码序列长播

此项单独测量 AudioSequence 持续创建和释放解码器的成本。既有单个 AAC 流长播见下节。需要 Flutter、Xcode、Python 3 和带 libmp3lame、AAC、libopus 的 FFmpeg。从仓库根目录运行，使用新的结果目录，避免覆盖历史记录。

```sh
python3 tool/m6/build_sequence_soak.py
out=build/validation/m6/sequence-hour
caffeinate -i python3 tool/m6/macos_soak.py "$out" --footprint
cp "$out/stdout.log" "$out/playback.jsonl"
python3 tool/m6/sequence_soak_report.py "$out" > "$out/summary.json"
```

同一构建可以通过环境变量 SEQUENCE_MODE 选择 decoded（默认）、pcm 或 single。三组均为 9600 批，每批 384 ms。single 用一个 AudioSequence 请求写完全部裸 PCM，pcm 每批单独开一个请求，两者都以 24 ms 为单位写入，输入环 24 ms 加调度容量 476 ms，总量与独立解码的 500 ms 一致。报告分别检查 1、9600、9600 个边界，decoded 每批重新创建解码器。也可设为 mp3、adts 或 oggOpus，每批独立解码同一编码，沿用 decoded 的标记数和解码器计数约束。每组使用不同的输出目录。并行时可在三个终端分别运行上述采样和报告命令，记录同一时段的系统负载，比较各进程第 5 至 60 分钟的等长窗口。

构建脚本生成三个独立的 48 kHz 单声道静音文件，按完整包处理编码器追加的帧。FFmpeg 回解检查每个文件恰好是 18432 个静音采样。音频通过编译参数仅提供给单独的 Release 入口。正常示例恢复时重新构建默认入口。

默认 9600 次请求，依次轮转 MP3、ADTS、Ogg Opus，每种 3200 次。每段 384 ms，共 3686.4 秒。预检可在构建时指定 --requests 30，使用另一目录。短测不能作为小时级报告输入。测试保留至多两个请求句柄，探针仅计数，不累计逐段历史。检查每段完成时长、末尾缓冲归零、设备代次和标记数。欠载根据物理输出起播后至末段内容耗尽前的 buffering 事件计数，静音测试不判断听感或波形。

应用和外部采样器各自每 30 秒记录播放进度与进程 RSS。保持机器开盖运行，caffeinate -i 无法阻止合盖睡眠。进程启动和 Dart 入口时间不同，稳态使用外部采样的第 5 至 60 分钟，报告每 5 分钟中位数、首末差值和线性趋势。释放后等待 35 秒。连续性验收使用 ps 和 --footprint。后者用系统 clang 编译小工具，通过 proc_pid_rusage 读取同一进程的 ri_phys_footprint，并同步记录系统一分钟平均负载。去掉该选项可仅记录 ps。另开独立结果目录，给 macos_soak.py 追加 --vmmap 可在第 5、30、59 分钟和释放后保存目标进程的物理内存与 MALLOC ZONE 汇总。查看 diagnostics.txt 核对四次汇总是否齐全。vmmap 附加可能干扰实时播放，保留其失败状态并与只用 ps 的结果分开解释。出现欠载或时钟回退时额外记录 gap 或 clockReset。若完整排空但播放约束失败，报告仍输出诊断数据并以非零状态退出，缺失释放观测时 after35s 为 null。报告校验采样完整性和播放约束，内存趋势需结合堆分配、物理占用和释放行为判断。

### macOS 短片段与解码器准入

在根目录运行。每次构建覆盖同一个 Release 示例入口，上一轮进程退出后再构建。输出目录必须是新目录。并行组在同一时长下同时启动一个 PCM 进程和两个 Ogg 进程，第二个 Ogg 目录带 -peer 后缀。任一进程失败则总命令退出 1，保留每组退出码和日志。

```sh
python3 -B tool/m6/build_sequence_soak.py --requests 120 --short
python3 -B tool/m6/run_short_sequence.py build/validation/short-solo
python3 -B tool/m6/run_short_sequence.py build/validation/short-parallel --parallel
python3 -B tool/m6/build_sequence_soak.py --requests 9600 --short
python3 -B tool/m6/run_short_sequence.py build/validation/short-long --parallel --ms 12
python3 -B tool/m6/build_sequence_soak.py --requests 9600 --short --timing
python3 -B tool/m6/run_short_sequence.py build/validation/short-clock --parallel --ms 12
python3 -B tool/m6/sequence_timing.py build/validation/short-clock/oggOpus-12
# 同一诊断构建，另起并行组并记录独立观察进程
python3 -B tool/m6/run_short_sequence.py build/validation/short-monitor --parallel --ms 12 --monitor
python3 -B tool/m6/run_short_sequence.py build/validation/short-stagger --parallel --ms 12 --monitor --stagger
```

若要比较相同内容时长下的四种片段大小，可用 --duration-ms 替代 --requests，仅限 --short，需为 96 的整数倍且至少 288 ms。以下每个进程都有 21.6 秒内容，覆盖启动约 15 秒的状态保存窗口。即使某个进程欠载退出 1，也要保留日志。

```sh
python3 -B tool/m6/build_sequence_soak.py --short --timing --duration-ms 21600
python3 -B tool/m6/run_short_sequence.py build/validation/short-equal21600 --parallel --monitor --stagger
```

WINDOW_ENCODE 行记录主窗口调用父类编码的起止时刻以及随后投递到主队列的任务执行时刻。单位为 Unix 微秒。历史 window1800 只有前两个值。windowEncodeUs 和 windowDeliveryUs 分别保存同步编码和后续投递区间，windowAtEmptyUs 和 windowPendingAtEmptyUs 仅列覆盖原生耗尽时刻的区间，按左闭右开匹配，单位为相对耗尽的微秒。投递区间可能包含其他主队列工作，不能当作窗口编码耗时。不存在的解码器时钟报告为 null。运行中的原生日志及归档应保留 WINDOW_ENCODE、PCM_DELAY 和 PCM_TIMING 三类行。

短片段计时构建同时定义 SEQUENCE_TIMING 和 SHORT_SEQUENCE_TIMING。PCM 队列、主线程和 --monitor 启用的独立观察进程均按 10 ms 采样，记录至少 20 ms 的回调间隔。observer-12.json 保存该时长三进程共用的观察窗口。各进程 timing.json 的 overlapUs 给出覆盖原生耗尽时刻的窗口，单位为相对耗尽时刻的微秒，左闭右开。窗口重叠只能证明回调间隔变长，不能证明线程在整个窗口内都被阻塞。没有命中也不能排除短于门槛的停顿。历史 timing9600 和 wake9600 沿用 100 ms 门槛。普通计时构建和生产构建不启用短片段采样。

--stagger 在两个启动间隔各观测 3 秒，需要足够长的回放。launches-12.json 记录调用 Popen 前的系统微秒时钟，不代表 Dart 入口时刻。错峰期间每次启动子进程的调用本身不在独立观察窗口内。用首个有时间戳的 Dart 事件的 epochUs 减去 elapsedUs 可估计探针计时起点。若同位置连续上报 buffering 且没有恢复，分析器按 Dart 的等待状态取首次耗尽，额外次数记在 repeatedBuffering，保留原始行。

每段 12、24、48 或 96 ms。每次 Ogg 请求独立提交一个完整文件，FFmpeg 校验 48 kHz 单声道静音帧数。裸 PCM 组保持输入加调度容量共 500 ms。短测不等待释放后的 35 秒，不能交给小时长播报告。maxWaitUs 从请求 openStream 到调用解码器工厂，包含准入等待和 Dart 调度。maxOpenUs 从调用工厂到 openStream 返回，PCM 则统计整个打开调用。两个峰值未必属于同一段。waitingForDecoder 只反映 Dart 记录事件时是否还没调用工厂。

计时构建沿用 PCM_TIMING 日志，记录耗尽前一个 Dart 通知。previousDartToEmptyUs 为原生耗尽时刻减上一个 Dart 通知记录时刻，负数表示观察到通知时原生已经耗尽。只有位置和时间顺序能对应时才输出上一通知的分层耗时。计时复算可读取 stderr.log 或归档的 stderr.log.gz，出现欠载仍返回非零。见[短片段验收](../../docs/VALIDATION.md#短片段末尾与并行欠载)。

#### 窗口恢复对照

同一 macOS Release 诊断构建，观察关闭窗口快照或窗口恢复是否足以消除约 15 秒处的短片段欠载。只作用于示例主窗口，不修改全局偏好。运行前确认输出目录不存在。每轮均保留退出码，某轮失败仍需完成预定反序对照。

```sh
python3 -B tool/m6/build_sequence_soak.py --short --timing --duration-ms 21600
root=build/validation/window-restoration-21600
mkdir "$root" || exit 2
for trial in 1-default 2-noSnapshot 3-noRestore 4-noRestore 5-noSnapshot 6-default; do
  SEQUENCE_WINDOW="${trial#*-}" python3 -B tool/m6/run_short_sequence.py "$root/$trial" \
    --parallel --monitor --ms 12 --stagger || echo "$trial failed"
done
python3 -B tool/m6/window_controls.py "$root"
```

default 保留原设置，noSnapshot 只调用 disableSnapshotRestoration()，noRestore 设置 isRestorable=false。WINDOW_MODE 记录设置和读回的 isRestorable。后者不能验证窗口快照实际有没有生成。复算时可将 root 换成 tool/m6/results/2026-12-21/short-sequence/window-controls。逐进程从原始计时行、独立观察和播放事件复算，检查设置、排空、时钟、退出码及 timing.json 一致性。maxPlayingToMainUs 取所有正位置 playing 回调从原生观察到主线程处理的最大间隔，含恢复回调，不含 buffering。窗口编码和投递分别按原生耗尽时刻匹配。出现任何欠载都返回 1。

#### 短 Ogg 逐块计时

仅用于独立静音文件，单输出、每个压缩请求一次写入并封口，无重放。以下命令在 macOS 本机运行，保留所有失败进程及原始退出码。用 --duration-ms 21600 替换 --requests 9600 可跑每进程 1800 段的短对照。当前构建在两种长度下均记录请求时钟。

```sh
python3 -B tool/m6/build_sequence_soak.py --short --timing --blocks --requests 9600
SEQUENCE_WINDOW=default python3 -B tool/m6/run_short_sequence.py build/validation/short-input-9600 --parallel --monitor --ms 12 --stagger
```

短 Ogg 复用 PCM_BLOCK 的文件内偏移、长度和三个 Unix 微秒时钟。ready 是将 PCM 交给主队列前，main 是该任务开始，read 是主线程读取解码窗口。额外的 PCM_ADMIT 记录共享输出累计字节、本次字节和整块写入环形缓冲后的时间。按每段 48 kHz 单声道 s16le 的总字节数对齐，校验偏移、长度、时间顺序和每次入队的累计字节。允许后继解码先于前段读取就绪。调试输出会影响调度，不能用它估算普通构建的欠载率。

启用 inputTiming 后，Dart 在封口后写出每个短 Ogg 的 input 行。requestUs 在调用 openStream 前，allocationUs 在请求创建解码器前，submitUs 在调用 write 前。这里申请的是逻辑流，未经过 TTS 网络。按段序号配对首块，后续块不重复使用开流时刻。nextBlock 的各时刻相对原生耗尽，负数表示提前。phase 指耗尽时首个尚未观察到的阶段。beforeRequest 在发起开流之前，toAllocation 是已发起但尚未申请解码器，toSubmit 是已申请但未提交，toReady 包含写入传输和解码等待。旧归档没有 input 行时统一保留 beforeReady。toMain、toRead、toAdmit、afterAdmit 分别表示等待主队列、等待读取、等待整块入队、整块已入队。入队不代表已被设备播放。

以下命令只核对归档一致性，播放结果另看退出码和 gaps。

```sh
PYTHONPATH=tool/m6 python3 -B - <<'PY'
from pathlib import Path
import json
from sequence_timing import correlate, read_trace
from run_scheduler import scheduler
root = Path('tool/m6/results/2026-12-21/short-sequence')
for group in ('short-blocks-21600/noSnapshot', 'short-blocks-21600/default',
              'short-blocks-21600/noRestore', 'short-input-9600'):
    folder = root/group
    host = json.loads((folder/'observer-12.json').read_text())
    for name in ('pcm-12', 'oggOpus-12', 'oggOpus-12-peer'):
        path = folder/name
        events, lines = read_trace(path)
        report = correlate(events, lines)
        report['scheduler'] = scheduler(report['details'], lines, host, threshold=20000)
        assert json.loads(json.dumps(report)) == json.loads((path/'timing.json').read_text())
        assert int((path/'exit-code').read_text()) == int(report['playbackFailed'])
        assert events[0]['segmentUs'] == 12000
        assert report['batches'] == (9600 if group == 'short-input-9600' else 1800)
        assert report.get('blocks', 0) == (0 if name == 'pcm-12' else report['batches'])
        print(group, name, report['gaps'], [g.get('nextBlock', {}).get('phase') for g in report['details']])
PY
```

#### 短片段事件投递与日志写入

```sh
python3 -B tool/m6/build_sequence_soak.py --short --timing --blocks --delivery --requests 9600
SEQUENCE_WINDOW=default python3 -B tool/m6/run_short_sequence.py build/validation/short-write-9600 --parallel --monitor --ms 12 --stagger
SEQUENCE_WINDOW=default python3 -B tool/m6/run_short_sequence.py build/validation/short-pipe-9600 --parallel --monitor --ms 12 --stagger --pipes
```

两次运行独立取退出码，前一次有欠载仍保留并执行对照。短段的 --delivery 要求 --short --timing，混合文件使用[长段投递诊断](#混合文件段末投递与后继准入)。Swift 的 PCM_SEND 只跟踪共享输出，记录状态、位置、进入 Flutter 事件发送前与返回后的 Unix 微秒。Dart 压测绑定只包裹 events/ 通道的消息处理函数，排除首条 ready，不重复解码。delivery 行记录收到二进制消息、处理函数同步返回 Future、设备事件订阅入口三个时刻。按输出通道原序对齐状态与位置，不能按位置去重。前段投递与耗尽配对时还核对连续两条快照、播放游标和 gap 时钟。

previousDelivery 的 mainToSendUs 从原生主队列探针到调用事件发送，包含记录 PCM_TIMING 以及两个主队列任务之间的等待。sendToReceiveUs 从开始发送至 Dart 收到消息，handlerUs 到消息处理函数同步返回，toListenerUs 到设备订阅者执行，listenerToObservationUs 到上一版 Dart 观察点。五项之和等于 previousMainToDartUs。sinkUs 是发送调用的独立耗时，可能与 Dart 执行重叠，不加入总和。delivery.maxima 统计全部快照，含起播、恢复和结束。

当前构建对原生 PCM_TIMING、PCM_BLOCK、PCM_SEND、PCM_ADMIT 和 PCM_DELAY 的标准错误写入调用计时。耗时至少 1000 微秒时附加 PCM_SLOW 起止时刻及原始行。writesAtEmpty 采用左闭右开区间，不包括附加行自身、窗口日志或 Dart 标准输出。墙钟区间可能包含线程未获调度的时间。short-delivery-9600 是增加写入计时前的第一组，不能用它排除写入延迟。

--pipes 用六条独立读线程收集三个子进程各自的标准输出和标准错误，全部退出后再转存。每条流临时存储上限 8 MiB，超限自动落盘保留日志并判定该轮内存对照无效。capture-12.json 记录各原始流字节数，归档另压缩并筛选原生计时行。管道本身仍可能背压。复算三轮归档时，以下断言检查归档和结果一致性，不能用作播放成功的判据。

```sh
PYTHONPATH=tool/m6 python3 -B - <<'PY'
from pathlib import Path
import json
from sequence_timing import correlate, read_trace
from run_scheduler import scheduler
root = Path('tool/m6/results/2026-12-21/short-sequence')
for group in ('short-delivery-9600', 'short-write-9600', 'short-pipe-9600'):
    folder = root/group
    host = json.loads((folder/'observer-12.json').read_text())
    if group == 'short-pipe-9600':
        sizes = json.loads((folder/'capture-12.json').read_text())
        assert len(sizes) == 6 and max(sizes.values()) <= 8*1024*1024
    for name in ('pcm-12', 'oggOpus-12', 'oggOpus-12-peer'):
        path = folder/name
        events, lines = read_trace(path)
        report = correlate(events, lines)
        report['scheduler'] = scheduler(report['details'], lines, host, threshold=20000)
        assert json.loads(json.dumps(report)) == json.loads((path/'timing.json').read_text())
        assert int((path/'exit-code').read_text()) == int(report['playbackFailed'])
        assert events[0]['segmentUs'] == 12000 and report['batches'] == 9600
        assert report.get('blocks', 0) == (0 if name == 'pcm-12' else 9600)
        info = report['delivery']
        print(group, name, info['snapshots'], report['gaps'], info.get('slowWrites'),
              sum(bool(g.get('writesAtEmpty')) for g in report['details']))
PY
```

#### 短片段渲染回调与串行队列

从仓库根目录运行以下两组 macOS Release 静音对照。先等每轮全部进程退出，再重建下一轮。欠载会返回非零，分别保留输出。两轮均启用 8 MiB 每流上限的管道采集。

```sh
python3 -B tool/m6/build_sequence_soak.py --short --timing --render --delivery --blocks --requests 9600
SEQUENCE_WINDOW=default python3 -B tool/m6/run_short_sequence.py build/validation/short-render-9600 --parallel --monitor --ms 12 --stagger --pipes

python3 -B tool/m6/build_sequence_soak.py --short --timing --render --requests 9600
SEQUENCE_WINDOW=default python3 -B tool/m6/run_short_sequence.py build/validation/short-render-light-9600 --parallel --monitor --ms 12 --stagger --pipes
```

--render 要求 --short --timing。精简组不记录解码块、请求时钟、消息投递和慢写，仍记录基本状态、窗口与 PCM_RENDER。每条 PCM_RENDER 包含提交起始帧、帧数、调用 scheduleBuffer 前、dataRendered 回调入口、PCM 串行队列开始处理和 pump 返回后的四个 Unix 微秒时刻。回调入口不写日志。按提交时确定的帧范围校验回调顺序和总帧数，不包括排空用的单帧静音。回调和队列的间隔均不能直接换算为扬声器播放间隔。

render.callbacksUnder1ms 和 dequeuesUnder1ms 分别统计所有相邻块的入口和队列处理间隔小于 1000 微秒的次数。details 中的 render 对齐当前耗尽位置与上一条 playing 的位置。callbackSpacingUs 为回调入口间隔，queueSpacingUs 为进入队列执行的间隔。后者加 queueToEmptyUs、减 previousQueueToBoundaryUs 应等于 previousNativeToEmptyUs。previousDuringPump 和 duringPump 标记对应状态是否在这次回调的 pump 内观察到。scheduledBeforePreviousCallbackUs 为前一回调时刻减去当前块调用 scheduleBuffer 前的时刻，正数表示后段已开始提交。归档可这样复算，保持原播放退出码。

```sh
PYTHONPATH=tool/m6 python3 -B - <<'PY'
from pathlib import Path
import json
from sequence_timing import correlate, read_trace
from run_scheduler import scheduler
root = Path('tool/m6/results/2026-12-21/short-sequence')
for group in ('short-render-9600', 'short-render-light-9600'):
    folder = root/group
    host = json.loads((folder/'observer-12.json').read_text())
    sizes = json.loads((folder/'capture-12.json').read_text())
    assert len(sizes) == 6 and max(sizes.values()) <= 8*1024*1024
    for name in ('pcm-12', 'oggOpus-12', 'oggOpus-12-peer'):
        path = folder/name
        events, lines = read_trace(path)
        report = correlate(events, lines)
        report['scheduler'] = scheduler(report['details'], lines, host, threshold=20000)
        assert json.loads(json.dumps(report)) == json.loads((path/'timing.json').read_text())
        assert int((path/'exit-code').read_text()) == int(report['playbackFailed'])
        assert events[0]['segmentUs'] == 12000 and report['batches'] == 9600
        assert report['render']['buffers'] == 9600
        assert ('delivery' in report) == (group == 'short-render-9600')
        assert report.get('blocks', 0) == (0 if name == 'pcm-12' or 'light' in group else 9600)
        for gap in report['details']:
            s = gap['render']
            assert s['callbackSpacingUs'] + s['callbackToQueueUs'] - s['previousCallbackToQueueUs'] == s['queueSpacingUs']
            assert s['queueSpacingUs'] + s['queueToEmptyUs'] - s['previousQueueToBoundaryUs'] == gap['previousNativeToEmptyUs']
        close = [g['render'] for g in report['details'] if g['previousNativeToEmptyUs'] < 1000]
        print(group, name, report['gaps'], len(close), sum(s['callbackSpacingUs'] < 1000 for s in close))
PY
```

#### 短 Ogg 解码器打开与首写

```sh
python3 -B tool/m6/build_sequence_soak.py --short --timing --blocks --render --opening --requests 9600
SEQUENCE_WINDOW=default python3 -B tool/m6/run_short_sequence.py build/validation/short-worker-9600 --parallel --monitor --ms 12 --stagger --pipes
```

--opening 限 macOS 独立静音短文件，需要 --short --timing --blocks。此模式在示例入口额外解码打开期间的控制消息和首个 ready，通过同一二进制信使转发请求并记录响应。只对 Ogg 生成 openingTiming。每个 input 事件带请求序号、复用槽、ready 和 open 的播放器 ID。PCM_OPEN 从原生端记录同一个 ID、槽及三组调用起止。复算要求播放器 ID 严格递增、两个 ID 一致、槽位对应、时钟有序且逐段齐全。每个进程仅一个序列，两个解码名额，槽可反复使用。

opening.durationsUs 以 Unix 微秒差统计，p50 和 p99 用最近秩。total 从申请创建解码器到调用 write 前。toCreate、toListen、toOpen、toSubmit 是上一步 Dart 观察点至下一次发送前的间隔。createDispatch、listenDispatch、openDispatch 从发送前至插件方法入口。create、listen、open 到发出回执或 ready 前，createReply、readyDelivery、openReply 到 Dart 收到相应消息。订阅等待的是 ready，未等待平台 listen 的方法返回。所有分段都包含可能的调度等待，额外解析和记录也有开销。gap 的 opening.phase 按原生耗尽落入的左闭右开区间确定，落在申请前或提交后为 null。

当前构建额外记录 PCM_INIT 和 workerTiming。initialization 从 Swift 串行队列开始执行初始化至创建 Ogg 上下文和分配样本缓存完成。C 层创建工作线程后即返回，不表示已完成头解析或解码。submitToNative 从调用 write 前至压缩输出收到字节，nativeToWorker 到串行队列接手，workerToReady 到首个 PCM 块交给主队列前。remainingInitAtSubmit 和 remainingInitAtEntry 分别为这两个时刻距初始化结束的正差，可能包含尚未开始的排队时间，不能与三个首写间隔相加。短输入夹具限定单次写入，首块读取时记录时钟。第一批 short-open-9600 没有 PCM_INIT，保留原测量范围。

```sh
PYTHONPATH=tool/m6 python3 -B - <<'PY'
from pathlib import Path
import json
from sequence_timing import correlate, read_trace
from run_scheduler import scheduler
root = Path('tool/m6/results/2026-12-21/short-sequence')
for group in ('short-open-9600', 'short-worker-9600'):
    folder = root/group
    host = json.loads((folder/'observer-12.json').read_text())
    sizes = json.loads((folder/'capture-12.json').read_text())
    assert len(sizes) == 6 and max(sizes.values()) <= 8*1024*1024
    for name in ('pcm-12', 'oggOpus-12', 'oggOpus-12-peer'):
        path = folder/name
        events, lines = read_trace(path)
        report = correlate(events, lines)
        report['scheduler'] = scheduler(report['details'], lines, host, threshold=20000)
        assert json.loads(json.dumps(report)) == json.loads((path/'timing.json').read_text())
        assert int((path/'exit-code').read_text()) == int(report['playbackFailed'])
        assert events[0]['segmentUs'] == 12000 and report['batches'] == 9600
        if name != 'pcm-12':
            assert report['opening']['count'] == report['blocks'] == 9600
            if group == 'short-worker-9600':
                assert report['worker']['count'] == 9600
                initial = json.loads(json.dumps(report))
                initial.pop('worker')
                for gap in initial['details']:
                    gap.pop('worker')
                assert initial == json.loads((path/'timing.initial.json').read_text())
        print(group, name, report['gaps'], report.get('opening', {}).get('durationsUs', {}).get('total'))
PY
```

#### 短片段节点时钟与回调

仅用于 macOS 合成静音，保留默认两段准入。run_short_sequence.py 默认传入 SEQUENCE_DEFER_PAUSE=4，采用正式的 50 ms 等待策略，覆盖标记段末和未封口的裸 PCM 断供。历史仅段末等待对照指定 3。复现旧立即暂停对照时须显式指定 0。监测模式核对 PCM_RESUME 和 PCM_EXPIRED，旧归档没有策略标记时离线报告为 null。依次运行各组，发生欠载时命令会返回 1，保留该组报告后继续对照。每进程内容 115.2 秒，三进程错开启动。使用空的输出目录。

```sh
python3 -B tool/m6/build_sequence_soak.py --short --timing --render --node-clock --duration-ms 115200
SEQUENCE_WINDOW=default python3 -B tool/m6/run_short_sequence.py build/validation/short-node-9600 --parallel --monitor --ms 12 --stagger --pipes
SEQUENCE_WINDOW=default python3 -B tool/m6/run_short_sequence.py build/validation/short-node-4800 --parallel --monitor --ms 24 --stagger --pipes
```

诊断构建在主混音器静音后，给 48 kHz 单声道静音的每一帧写入递增浮点位型，在播放器节点回采。实际块长由系统决定。每行 PCM_NODE 记录起始样本、宿主时间微秒（无效为 -1）、帧数和若干组「块内偏移:内容帧号:连续帧数」。最多留存 32768 块和 65536 个区间，溢出或时间无效拒绝分析。诊断尾部用 200 ms 静音排空回采，普通构建仍为一帧。

按源帧号检查顺序和完整性，仅统计首尾内容帧之间的间断。zeroFrames 是回采到的零样本，unobservedFrames 是采样时间跳过的未观测区间。任一非零都不通过连续性检查。outsideGaps 单列未对齐应用耗尽位置的间断。boundarySpacingFrames 从前后两次内容末帧计算，不能由回调间隔估算。

复算[归档](results/2026-12-21/short-sequence/)并核对退出状态和管道内存上限。

```sh
PYTHONPATH=tool/m6 python3 -B - <<'PY'
from pathlib import Path
import json
from sequence_timing import correlate, read_trace
from run_scheduler import scheduler
root = Path('tool/m6/results/2026-12-21/short-sequence')
for ms in (12, 24):
    group = f'short-node-{115200//ms}'
    folder = root/group
    host = json.loads((folder/f'observer-{ms}.json').read_text())
    sizes = json.loads((folder/f'capture-{ms}.json').read_text())
    assert len(sizes) == 6 and max(sizes.values()) <= 8*1024*1024
    for name in (f'pcm-{ms}', f'oggOpus-{ms}', f'oggOpus-{ms}-peer'):
        path = folder/name
        events, lines = read_trace(path)
        report = correlate(events, lines)
        report['scheduler'] = scheduler(report['details'], lines, host, threshold=20000)
        assert json.loads(json.dumps(report)) == json.loads((path/'timing.json').read_text())
        assert int((path/'exit-code').read_text()) == int(report['playbackFailed'])
        assert events[0]['segmentUs'] == ms*1000 and report['batches'] == 115200//ms
        node = report['node']
        assert node['frames'] == 5529600
        assert node['changes'] == len(node['outsideGaps']) + sum(
            bool(g['node']['zeros'] or g['node']['unobserved']) for g in report['details'])
        close = [(g['positionUs'], g['render']['callbackSpacingUs'], g['node']['boundarySpacingFrames'])
                 for g in report['details'] if g['render']['callbackSpacingUs'] < 1000]
        print(name, report['gaps'], node['zeroFrames'], node['unobservedFrames'],
              len(node['outsideGaps']), report['render']['callbacksUnder1ms'], close)
        from collections import Counter
        pairs, last = Counter(), None
        for line in lines:
            if not line.startswith('PCM_RENDER '):
                continue
            first, size, _, callback, _, _ = map(int, line.split()[1:])
            if last is not None and callback-last < 1000:
                pairs[(first % (ms*48), size)] += 1
            last = callback
        assert sum(pairs.values()) == report['render']['callbacksUnder1ms']
        print(name, pairs)
PY
```

#### 短片段耗尽后的节点恢复

沿用节点回采的 12 ms PCM、独立 Ogg 和 Ogg peer，缩短至每进程 1800 段。只在 --node-clock 静音构建中读取 SEQUENCE_DEFER_PAUSE。0 在耗尽时立即暂停节点，1 延至首次需要调度但未达到恢复条件时暂停，2 先在已有输入环等待水位或封口。模式 2 如遇未完成写入，回到暂停调度以归还容量。三种模式都在耗尽时发出 buffering，用户暂停和冻结仍立即暂停。模式 1 和 2 仅在节点仍运行时省去重复 play。PCM_RESUME 记录模式及省去 play 的次数。

```sh
python3 -B tool/m6/build_sequence_soak.py --short --timing --render --node-clock --requests 1800
for item in 0-base 1-defer 1-defer-b 0-base-b 0-control 2-hold 2-hold-b 0-control-b; do
  SEQUENCE_WINDOW=default SEQUENCE_DEFER_PAUSE=${item%%-*} python3 -B tool/m6/run_short_sequence.py build/validation/short-idle-$item --parallel --monitor --ms 12 --stagger --pipes
done
```

各轮按子进程 exit-code 和 timing.json 判定，不能只看循环最终状态。第一批 base 和 defer 在增加模式 2 和 PCM_RESUME 计数前采集。下列复算逐项核对归档，输出每次耗尽至下次 scheduleBuffer 调用前的微秒数、至原生 playing 的微秒数、节点静音帧数，最后两列为未对齐耗尽的间断和回采时钟缺失帧数。

```sh
PYTHONPATH=tool/m6 python3 -B - <<'PY'
from pathlib import Path
import json
from sequence_timing import correlate,read_trace
from run_scheduler import scheduler
root = Path('tool/m6/results/2026-12-21/short-sequence')
for group in sorted(root.glob('short-idle-*')):
    mode = int(group.name.split('-')[2])
    sizes = json.loads((group/'capture-12.json').read_text())
    assert len(sizes) == 6 and max(sizes.values()) <= 8*1024*1024
    host = json.loads((group/'observer-12.json').read_text())
    for name in ('pcm-12', 'oggOpus-12', 'oggOpus-12-peer'):
        p = group/name
        events, lines = read_trace(p)
        report = correlate(events, lines)
        report['scheduler'] = scheduler(report['details'], lines, host, threshold=20000)
        assert json.loads(json.dumps(report)) == json.loads((p/'timing.json').read_text())
        assert int((p/'exit-code').read_text()) == int(report['playbackFailed'])
        start = events[0]
        assert bool(start.get('deferEmptyPause')) == (mode == 1)
        assert bool(start.get('holdUntilReady')) == (mode == 2)
        assert start['segmentUs'] == 12000 and report['node']['frames'] == 1036800
        ranges = {int(s[1]):int(s[3]) for l in lines if l.startswith('PCM_RENDER ') for s in [l.split()]}
        warm = [l for l in lines if l.startswith('PCM_RESUME ')]
        if 'control' in group.name or 'hold' in group.name:
            assert any(l.startswith('PCM_TIMING buffering 21600000 ') for l in lines)
            # 最后一次复用用于 EOF 尾帧，不对应内容中的耗尽。
            assert warm == [f"PCM_RESUME {mode} {report['gaps']+1 if mode == 2 else 0}"]
        gaps = []
        for g in report['details']:
            frame = (g['positionUs']*48+999)//1000
            gaps.append((ranges[frame]-g['epochUs'], g['emptyToPlayingUs'], g['node']['zeros']))
        print(group.name, name, warm, gaps, report['node']['outsideGaps'], report['node']['unobservedFrames'])
PY
```

#### 固定断供与节点恢复

固定每进程 630 个 12 ms 请求。每隔 30 个请求，打开后继后推迟首写，依次等 15、20、25、30 ms，循环五次。用供给计时器记录实际延迟，不阻塞 Dart 事件循环。保留欠载非零退出状态。

```sh
python3 -B tool/m6/build_sequence_soak.py --short --timing --render --node-clock --requests 630
for item in 0-control 2-hold 2-hold-b 0-control-b; do
  SEQUENCE_FIXED_SUPPLY=1 SEQUENCE_WINDOW=default SEQUENCE_DEFER_PAUSE=${item%%-*} python3 -B tool/m6/run_short_sequence.py build/validation/short-fixed-$item --parallel --monitor --ms 12 --stagger --pipes
done
```

在相同构建下加入长断供。模式 3 走 macOS 生产的边界等待逻辑，检查 50 ms 期限。short-bounded 是未限定请求边界的原型归档，short-boundary 是生产逻辑归档。另可用 sh tool/pcm_sequence/check_macos.sh --recovery 直接核对普通构建的暂停、冻结、输入环背压、等待到期、关闭和重复引擎通知。

```sh
for item in 0-control 3-bound 3-bound-b 0-control-b; do
  SEQUENCE_LONG_SUPPLY=1 SEQUENCE_FIXED_SUPPLY=1 SEQUENCE_WINDOW=default SEQUENCE_DEFER_PAUSE=${item%%-*} python3 -B tool/m6/run_short_sequence.py build/validation/short-boundary-$item --parallel --monitor --ms 12 --stagger --pipes
done
```

复算归档。每行输出模式、计划延迟毫秒、样本数，以及静音帧数、耗尽至 playing 微秒数、实际等待微秒数的最小值、中位数和最大值。

```sh
PYTHONPATH=tool/m6 python3 -B - <<'PY'
from pathlib import Path
import json
from sequence_timing import correlate,read_trace
from run_scheduler import scheduler
root = Path('tool/m6/results/2026-12-21/short-sequence')
from collections import defaultdict
from statistics import median
def replay(series):
    long = series != 'fixed'
    stats = defaultdict(list)
    for group in sorted(root.glob(f'short-{series}-*')):
        mode = int(group.name.split('-')[2])
        sizes = json.loads((group/'capture-12.json').read_text())
        assert len(sizes) == 6 and max(sizes.values()) <= 8*1024*1024
        host = json.loads((group/'observer-12.json').read_text())
        for name in ('pcm-12', 'oggOpus-12', 'oggOpus-12-peer'):
            p = group/name
            events, lines = read_trace(p)
            report = correlate(events, lines)
            report['scheduler'] = scheduler(report['details'], lines, host, threshold=20000)
            assert json.loads(json.dumps(report)) == json.loads((p/'timing.json').read_text())
            assert int((p/'exit-code').read_text()) == int(report['playbackFailed'])
            start = events[0]
            assert bool(start.get('deferEmptyPause')) == (mode == 1)
            assert bool(start.get('holdUntilReady')) == (mode == 2)
            assert bool(start.get('longSupply')) == long and bool(start.get('boundedHold')) == (mode == 3) and start['fixedSupply'] and report['node']['frames'] == 362880
            rows = [r for r in events if r['phase'] == 'supply']
            assert [r['segment'] for r in rows] == list(range(31,631,30))
            assert [r['delayMs'] for r in rows] == ([15,30,75,90] if long else [15,20,25,30])*5
            gaps = {g['positionUs']:g for g in report['details']}
            warm = [l for l in lines if l.startswith('PCM_RESUME ')]
            assert warm == [f'PCM_RESUME {mode} {11 if mode == 3 else 21 if mode == 2 else 0}']
            if mode == 3:
                assert lines.count('PCM_EXPIRED 10') == 1
            assert not report['node']['outsideGaps'] and not report['node']['unobservedFrames']
            assert len(gaps) == report['node']['changes'] == report['gaps'] == 20
            for r in rows:
                g = gaps.pop((r['segment']-1)*12000, None)
                if g:
                    stats[mode,r['delayMs']].append((g['node']['zeros'],g['emptyToPlayingUs'],r['endUs']-r['beginUs']))
            assert not gaps
    assert len(stats) == 8 and all(len(v) == 30 for v in stats.values())
    for k,values in sorted(stats.items()):
        print(k,len(values),[(min(v),median(v),max(v)) for v in zip(*values)])
for series in ('fixed', 'bounded', 'boundary'):
    print(series)
    replay(series)
PY
```

### 混合序列与调度停顿

使用上面的默认构建，在 macOS 各用独立目录和进程运行。普通组不设置停顿。以下命令只阻塞测试应用自身的 Dart 线程，原生设备继续播放。请保留退出码和失败日志，只有完整排空的记录才可生成小时报告。

```sh
out=build/validation/m6/mix-200
SEQUENCE_MODE=decoded SEQUENCE_STALL_MS=200 caffeinate -i python3 tool/m6/macos_soak.py "$out" --footprint
cp "$out/stdout.log" "$out/playback.jsonl"
python3 tool/m6/sequence_soak_report.py "$out" > "$out/summary.json"
```

可将 200 换为 650 并更换目录。第 3 个请求完成后开始，每隔 160 段、当事件报告的播放缓冲至少为 450 ms 时停顿一次，共 60 次。650 ms 超过 500 ms 的缓冲预算，仍按零欠载标准判定。报告另外统计计划唤醒时刻至其后 100 ms 内收到欠载事件的停顿次数，以及窗口外的欠载次数。事件可能延迟送达，不能用接收时间推算实际静音长度或直接认定因果。

### macOS 欠载分层计时

在 stream_audio 根目录构建专用 Release。仅 `--timing` 启用 Swift 编译条件和 Dart 心跳。用例使用静音夹具，三组并行，各自的标准输出和标准错误必须分开保留。

```sh
python3 tool/m6/build_sequence_soak.py --requests 1440 --timing
root=$(mktemp -d build/validation/m6/timing-XXXXXXXX)
app=example/build/macos/Build/Products/Release/stream_audio_example.app/Contents/MacOS/stream_audio_example
for ms in 0 200 650; do
  mkdir "$root/$ms"
  (
    SEQUENCE_MODE=decoded SEQUENCE_STALL_MS=$ms "$app" > "$root/$ms/playback.jsonl" 2> "$root/$ms/stderr.log"
    echo $? > "$root/$ms/exit-code"
  ) &
done
wait
python3 -S tool/m6/test_sequence_timing.py
for ms in 0 200 650; do
  python3 -S tool/m6/sequence_timing.py "$root/$ms" > "$root/$ms/timing.json"
done
```

按同一内容位置和顺序关联原生 buffering、主线程处理、Dart 观察和原生 playing。排除起点与内容末尾。跨线程时间使用同机 Unix 微秒，遇到时间倒退或缺失记录拒绝报告。Dart 侧 20 ms 心跳仅记录最近一次至少晚 10 ms 的回调及当前心跳年龄。lastBlockUs 与 lastAckUs 是最近一次进入和完成解码块接收回调，可能来自不同请求，不能直接相减计算单次通道往返。emptyToPlayingUs 是原生状态间隔，不能替代回采静音时长。

本诊断不放宽连续性标准。有欠载时应用和报告均返回非零。650 ms 注入超过 500 ms 设备容量，用于验证诊断能发现预期失败。普通小时长测仍按原命令独立构建和验收。

### 以播放位置触发停顿

```sh
python3 -S tool/m6/test_sequence_timing.py
python3 tool/m6/build_sequence_soak.py --requests 36 --timing
python3 -S tool/m6/run_fixed_stalls.py build/validation/m6/fixed-stalls-1
```

传入新的输出目录。依次运行 320、430、650 ms，每轮同时启动两个独立的 Release 进程。一个在第 3、8、13、18、23、28 段刚播完时停顿，另一个等待对应下一段内缓冲至少 450 ms 的 playing 事件。每种编码各覆盖两次。仅诊断构建支持 SEQUENCE_TRIGGER=boundary 或 full，默认小时测试不变。

报告核对六对 stall/wake、实际时长和目标位置。以原生耗尽时刻落入实际停顿区间为准，不要求 Dart 在停顿期间收到事件。错过目标不挪到其他段。各进程单独记录 exit-code，任一组出现欠载时整条命令返回非零。已知超过队列余量的对照仍按失败记录。

### 混合文件段末投递与后继准入

在 macOS 仓库根目录运行。各输出路径必须未使用。注入导致欠载时返回非零，保留原始退出码，各轮独立执行。

```sh
python3 -B tool/m6/build_sequence_soak.py --timing --blocks --delivery --requests 33
python3 -B tool/m6/run_fixed_stalls.py build/validation/m6/mixed-control --control
python3 -B tool/m6/run_fixed_stalls.py build/validation/m6/mixed-fixed
python3 -B tool/m6/build_sequence_soak.py --timing --blocks --delivery --requests 1440
python3 -B tool/m6/run_scheduler.py build/validation/m6/mixed-long
```

每段 384 ms，按 MP3、ADTS、Ogg Opus 轮换。沿用 PCM_SEND 与 delivery 顺序校验，input 行记录请求开始、实际申请解码器及准备首写的墙钟，逐个核对首块就绪晚于或等于首写开始。两段准入下第 n 段末释放第 n+2 段名额。按内容位置匹配首个 playing 或 buffering，排除同位置恢复和后续进度快照。最后两个段末没有新申请。delivery.boundaries 汇总各阶段最大值，sinkUs 可与 Dart 执行重叠，不计入总和。listenerToRequestUs 从诊断订阅入口算起，包含回调中的同步停顿。

slow 逐条保留原生段末至准备首写达到 20 ms 的交接。stallOverlapUs 仅使用本进程实际 stall/wake 与交接区间的交集。outsideCount 和 outsideMaxima 排除有交集的交接，同进程其他时段和其他进程的注入仍可能间接影响结果。一次停顿可能同时覆盖多个交接，不能用交接数替代停顿或欠载数。

耗尽报告的 boundaryDelivery 关联最后已消费帧所在段之前的段末，监听、申请和首写均以原生耗尽为零点。只有段末耗尽时，requestedSegment 才是 nextBlock 所在的文件。段内耗尽时另查 nextBlock 的当前文件偏移和时钟。首段没有上一段通知，末段没有待准入的后继，不补造时差。归档用 `python3 -B tool/m6/sequence_timing.py 进程目录` 复算，调度组另用 run_scheduler.scheduler 合入同轮 observer.json。进程退出码和播放连续性验收独立于日志能否配对。

### 长段文件与管道采集对照

使用上一节 1,440 段混合构建，先按原命令取得 mixed-long，再在不重建的情况下运行以下两条命令。管道与短段共用采集器，六条流各限 8 MiB，全部退出后分别保存并核对 capture.json。超过上限时仍落盘保留证据，该轮不能用于内存管道对照。应用出现欠载时调度命令仍返回非零。

```sh
python3 -B tool/m6/run_scheduler.py build/validation/m6/mixed-pipes --pipes
python3 -B tool/m6/compare_scheduler_capture.py build/validation/m6/mixed-long build/validation/m6/mixed-pipes
```

复算校验三个不同进程的共同播放窗口、命令退出码、实际注入次数、逐条时序与原始流长度。PCM_SLOW 只记录至少 1 ms 的原生诊断写入，无记录时 maxTimedWriteUs 为 null。至少 20 ms 的写入按原始行匹配，PCM_SEND 对应的 Dart 处理器返回与订阅入口分别相对写入开始和结束计时。witnessedAdmissionsUs 仅列写入期间由后续原生快照保留下来的 PCM 接收时刻，不能从空列表认定没有接收。报告复算成功与播放验收分开。

长段文件组和管道组留档时未启用窗口计时。后续混合 --delivery 构建也会记录 WINDOW_ENCODE，仅读取编码前后及后续主队列回调的时钟，不读取窗口内容。复现窗口对照使用 `python3 -B tool/m6/build_sequence_soak.py --timing --blocks --delivery --requests 90`，再运行 `python3 -B tool/m6/run_scheduler.py build/validation/m6/mixed-window --pipes`。90 段组只用于窗口比较，不送入限定 1,440 段的 compare_scheduler_capture.py。

将同一构建的请求数改成 1440 并输出到新目录，即可核对[长段窗口计时](../../docs/VALIDATION.md#三路长段与窗口计时)。以下命令从原始记录重新生成对照。每个长间隔分别列出与实际停顿、编码、编码后等待的交叠微秒数，三个分类可交叠。只把严格位于区间内的 PCM_BLOCK 最后两个时间点和 PCM_SEND 发送前后计入 activityPoints。该数值计时间点，不计任务数。

```sh
PYTHONPATH=tool/m6 python3 -B - <<'PY'
import json
from pathlib import Path
from compare_scheduler_capture import analyze
root = Path('tool/m6/results/2026-12-22/mixed-window-1440')
assert json.loads(json.dumps(analyze(root, True))) == json.loads((root/'comparison.json').read_text())
PY
```

### 中断组和跨进程定时器

使用同一混合构建和管道命令，将请求数改为 5760 并选择新目录。原始归档可直接离线复算。为保留原报告，在临时副本运行，汇总退出 1 是原播放失败的结果。比较脚本只分析独立进程的 main 和 pcm 定时器回调间隔，不把相邻间隔合并。stallModes 标记实测注入与共同区间相交的组，nextDartGapAfterUs 记录区间结束至该组下一次已观察欠载的微秒数。空值表示日志没有后续报告。

```sh
src=tool/m6/results/2026-12-22/mixed-window-5760
tmp=$(mktemp -d)
cp -R "$src" "$tmp/run"
python3 -B tool/m6/run_scheduler.py "$tmp/run" --summarize
for mode in 0 200 650; do cmp "$src/$mode/timing.json" "$tmp/run/$mode/timing.json"; done
python3 -B tool/m6/scheduler_overlap.py "$tmp/run" >"$tmp/overlap.json"
python3 -B tool/m6/scheduler_overlap.py "$tmp/run" --activity >"$tmp/activity.json"
cmp "$src/overlap.json" "$tmp/overlap.json"
```

可选参数 `--activity` 附加每个进程的 activityUs，分别记录解码、主线程、PCM 队列和 Dart 在开区间内的去重时间点。空列表仅说明选取的记录中没有该时间点。见[计时器交叠与进程活动](../../docs/VALIDATION.md#共同延迟区间内的播放活动)。

[前块回执对照](../../docs/VALIDATION.md#耗尽时前一块的回执)复用 scheduler_gaps.py 的结果。仅可归属的段内耗尽有 previousWrite。admittedUs 和 replyUs 相对于耗尽时刻，replyToReadyUs 是回执入口至下一块就绪的时差，mainDelayOverlapUs 是该时段与同进程主线程定时器长间隔的交集。

[恢复分段计时](../../docs/VALIDATION.md#耗尽后恢复播放的分段计时)复用下方命令。每条 gap 的 emptyToPlayingUs 以同一累计位置的原生 playing 为终点，resumedOutput 标明恢复代次。overlapsStall 核对整段恢复与本进程实测停顿的交集。recovery 中 firstReadUs、laterReadsUs、afterReadsUs 三项相加等于恢复间隔。sameSegmentUs 仅取 laterReadsUs 在下一请求前的部分，crossed 标明是否读到后继的已标记块。partial 表示已进入未标记尾段，末读以已标记前缀为限。toReadyUs、toMainUs、toReadUs 将前两项按每块的就绪、主线程接收和窗口读取重新划分，重叠预取只计一次。

用 `python3 -B tool/m6/scheduler_gaps.py "$src" >"$tmp/gaps.json"` 复算[三路欠载与下一块的交付阶段](../../docs/VALIDATION.md#三路欠载与下一块的交付阶段)。runs 中的 terminal 保留中断或排空，outside 只统计本路实测注入窗口外的记录。gaps 中的 epochUs 为原生耗尽时刻，nextBlock 内的时间相对该时刻。intervals 比较同一批报告，nativeAfterUs 为负说明原生耗尽早于公共区间结束。该工具只做离线诊断，成功退出不改变原验收结果。

对于固定时长混合解码中 main.collect 的超时，[段末发送](../../docs/VALIDATION.md#排空等待超时与段末发送)在中断报告的 collectBoundary 中记录。先核对物理输出各代的零点、已完成帧时长和 clockReset，再在最后一代匹配目标段末的 PCM_TIMING 与紧随的同状态、同位置 PCM_SEND。字段以 interrupted 为原点，单位微秒。代次或目标事件不完整时保留空值，不使用旧代同位置事件补齐。

#### 三路周期内存与停顿对齐

从仓库根目录复算[周期 RSS 对照](../../docs/VALIDATION.md#三路长播的周期-rss-与共同停顿)。

```sh
python3 -B tool/m6/scheduler_rss.py tool/m6/results/2026-12-22/mixed-window-5760
python3 -B tool/m6/scheduler_rss.py tool/m6/results/2026-12-22/main-cpu/parallel
(cd tool/m6 && python3 -B -m unittest test_scheduler_rss test_scheduler_gaps test_scheduler_capture test_scheduler_power)
```

firstShared 取三路共同且未相交任何实测注入窗口的首次长间隔起点，firstOutside 取本路实测注入外首次原生耗尽。用 playing 记录的 epochUs 定位，以相邻采样左闭右开区间统计起点。缺少前后采样时对应端留空，不插值。largestDrop 只取相邻采样中下降字节数最多的一对。terminal 保留中断和排空，分析成功不改变原播放验收结论。

### 逐块接纳与解码回执

当前 --handoff 构建另在 Dart 压测入口记录 blockReply。以 source 标识解码器，offset 和 length 标识段内写入。receivedUs 记录平台消息 Future 返回给 Dart 的时刻，acceptUs 记录发出 acceptDecoded 之前的时刻。分析器用 replyToDart、dartToSend 和 sendToAccept 替换旧报告的 replyToAccept。只对同一请求内的下一块计算 sendToAccept。

[收到回执前后的停顿](../../docs/VALIDATION.md#dart-收到回执前后的停顿)沿用下面的 12 段构建。保持 SEQUENCE_MODE=decoded，清除 SEQUENCE_TRIGGER 和 SEQUENCE_BUSY_STALL。steady、prior、after 的 SEQUENCE_STALL_MS 依次为 0、650、650，只有 after 设置 SEQUENCE_STALL_AFTER_REPLY=1。after 限定第 5 段截止 18,432 字节的回执，分析器要求整个实测休眠窗口落在收到回执与发出确认之间。离线用 `python3 -B tool/m6/sequence_timing.py tool/m6/results/2026-12-22/dart-handoff/after`，可替换末尾目录名，两组欠载均应返回 1。

在仓库根目录构建 `python3 -B tool/m6/build_sequence_soak.py --timing --blocks --delivery --handoff --requests 12`。沿用下节的 app 路径，分别指定 SEQUENCE_MODE=decoded 和 SEQUENCE_STALL_MS 为 0、200、650，分别保存 stdout 到 playback.jsonl、stderr 到 stderr.log，并保留进程退出码。仅用于单输出、无回放的混合文件诊断。此构建每块增加日志，不能沿用旧长测的管道容量估计。

PCM_ACK 依次记录输出累计字节、块长、输出完整接纳和主线程开始回执的时间。PCM_NEXT 仅用于同一段的非首块，记录编码、偏移、前一块的 acceptDecoded 到达主线程和工作队列恢复处理的时间。时间单位为微秒。分析器按位置和块长配对，blockHandoff 汇总五段时差，longReadIntervals 内的 handoffUs 分解同段相邻读取中原来的 toReadyUs。

使用 --handoff 时，run_scheduler.py 对 interrupted 单独记录 markedHandoff，限于已标记的连续前缀。重开时用原生完成位置、Dart 已完成段数和已回执字节核对输出代次。缺失回执或边界不一致时写入 handoffError，保留原始失败，不使用未标记的尾段推断已完成写入。

离线复核[原始记录](../../docs/VALIDATION.md#逐块接纳与解码回执)可运行 `python3 -B tool/m6/sequence_timing.py tool/m6/results/2026-12-22/block-handoff/650`。末尾换成 0 或 200 对照。650 组有欠载，分析器输出统计后应退出 1。

### 主线程 CPU 与定时器间隔

仅在 macOS 诊断构建中添加 `--main-cpu`。沿用 PCM_DELAY main 门槛和两个墙钟端点。PCM_CPU 依次记录同一对端点、单调经过时间、主线程 CPU 增量、进程 CPU 增量，单位都是微秒。主线程和进程 CPU 时钟是相邻定时器回调之间的差值，不能切出其中某一段单独计费。进程 CPU 可能包含并行执行的多个线程。PCM 串行队列可能切换工作线程，不按线程时钟求差。

启用 --main-cpu 的新构建在 start 标记 taskPaging。每次定时器回调通过 proc_pidinfo 读取本进程的 PROC_PIDTASKINFO，PCM_CPU 在原有五列后追加起点和终点各三列累计值，依次为 pti_faults、pti_pageins、pti_cow_faults。分析器对两端求差，写入 mainCpu[].taskPaging 的 faults、pageins、cowFaults。读取失败、字段缺失或计数回退会使校验失败。没有长间隔时没有增量记录。未带标记的历史日志仍只分析 CPU。各项依次读取，包含采样开销，计数覆盖全进程，不能用于计算缺页耗时。

复算[分页对照](../../docs/VALIDATION.md#主线程长间隔内的进程分页计数)可用以下命令。650 ms 组有一次欠载，分析退出码应为 1。重建时给下方 12 段构建另加 --handoff，用 run_scheduler.py 的 --pipes 运行三路，忙等组按下方 busy 参数单独启动。

```sh
root=tool/m6/results/2026-12-22/task-paging
python3 -B tool/m6/sequence_timing.py "$root/parallel/650"
(cd tool/m6 && python3 -B -m unittest test_sequence_timing test_scheduler_capture test_scheduler_gaps test_scheduler_rss)
```

先在仓库根目录对照 12 个静音请求。两次进程分别使用 200 ms 的休眠与忙等。分析器校验长间隔逐一对应，报告中 mainCpu 可按 startUs 和 endUs 对照 observedStalls。未打开此开关时不采集 CPU，也不接受忙等注入。

```sh
python3 -B tool/m6/build_sequence_soak.py --timing --blocks --delivery --main-cpu --requests 12
app=example/build/macos/Build/Products/Release/stream_audio_example.app/Contents/MacOS/stream_audio_example
out=$(mktemp -d)
unset SEQUENCE_TRIGGER
for mode in sleep busy; do
  dir="$out/$mode"
  mkdir "$dir"
  busy=0
  if [ "$mode" = busy ]; then busy=1; fi
  code=0
  SEQUENCE_MODE=decoded SEQUENCE_STALL_MS=200 SEQUENCE_BUSY_STALL=$busy "$app" >"$dir/playback.jsonl" 2>"$dir/stderr.log" || code=$?
  echo "$code" >"$dir/exit-code"
  python3 -B tool/m6/sequence_timing.py "$dir" >"$dir/timing.json" || exit 1
  test "$code" = 0 || exit "$code"
done
```

[短时对照结果](../../docs/VALIDATION.md#主线程休眠与忙等对照)保留原始流。三路长播时取消 SEQUENCE_BUSY_STALL，改用 5760 个请求和前述 run_scheduler.py 的 --pipes 模式，保留非零退出码。

[三路计时归档](../../docs/VALIDATION.md#三路长播的主线程-cpu)可在仓库根目录离线复算。原始 650 ms 组播放失败，汇总的预期退出码为 1。最后的归档单测检查对应关系，不会将原始失败改为通过。

```sh
src=tool/m6/results/2026-12-22/main-cpu/parallel
tmp=$(mktemp -d)
cp -R "$src" "$tmp/run"
python3 -B tool/m6/run_scheduler.py "$tmp/run" --summarize
python3 -B tool/m6/scheduler_gaps.py "$tmp/run" >"$tmp/gaps.json"
(cd tool/m6 && python3 -B -m unittest test_scheduler_capture.CaptureAlignmentTest.test_cpu_parallel_run_matches_measured_stalls_without_hiding_underruns)
```

### 三路长播分页复算

[三路长播结果](../../docs/VALIDATION.md#三路长播的分页与定时器交叠)使用 --timing --blocks --delivery --main-cpu --requests 5760 构建，按上节三路 --pipes 运行，不加 --handoff。复算无需重新播放。

```sh
root=tool/m6/results/2026-12-23/task-paging-long
python3 -B tool/m6/task_paging.py "$root"
python3 -B tool/m6/scheduler_overlap.py "$root/parallel"
(cd tool/m6 && python3 -B -m unittest test_sequence_timing test_scheduler_capture test_scheduler_gaps test_scheduler_rss test_task_paging)
```

归档中的 probe.swift 和 host.py 是本轮使用的采样脚本。外部采样在独立临时目录执行，先用 xcrun swiftc 将 probe.swift 编译为该目录下的 probe，再运行 `python3 -B "$root/host.py" "$tmp" "$pid0" "$pid200" "$pid650"`。只传本轮已核对的三个示例进程号。将 run_scheduler.py 输出目录命名为 "$tmp/parallel"，待进程和观察器退出后用 task_paging.py 读取 "$tmp"。输出支持原文件和 .gz 两种形式。

mainCpu 中的 taskPaging 是主线程长间隔两端的进程计数差。betweenDelays 单列上一条长间隔结束至本条开始之间的增量。首次和相邻共用端点的记录没有这项。stallOverlapUs 取与本进程实测注入的交集，gapStartsUs 按长间隔左闭右开匹配原生耗尽时刻。taskBracket 与 hostBracket 取开始前已读完和结束后才开始读取的两次外部采样。未覆盖端点时返回 null。夹取范围可能宽于实际停顿，重叠范围不可相加。进程汇总只用首个请求至排空或中断之间的完整采样。宿主汇总覆盖外部观察器的全部运行时间。

### 长播系统事件时间对照

`scheduler_power.py` 从 macOS compact 日志只提取示例进程的 App Nap 状态、计时器等级、进程编号和系统音频过载摘要时间。提取参数是压测时本地 UTC 偏移分钟数。以下为本轮采集范围。若系统日志已轮换，使用已保存的 power.json 复算，不能用新进程的状态补齐旧记录。

```sh
tmp=$(mktemp -d)
/usr/bin/log show --style compact --info --start '2026-12-22 12:03:22' --end '2026-12-22 12:41:20' --predicate '(process == "coreaudiod" AND eventMessage CONTAINS "Audio IO Overload thread:") OR (process == "runningboardd" AND eventMessage CONTAINS "stream_audio_example" AND eventMessage CONTAINS "Set AppNap state:")' | python3 -B tool/m6/scheduler_power.py --extract 480 > "$tmp/power.json"
python3 -B tool/m6/scheduler_power.py tool/m6/results/2026-12-22/mixed-window-5760
```

复算依赖三组原始播放日志，不启动播放器。App Nap 取最后明确值，缺少整个进程的状态会拒绝生成报告。系统过载记录只比较日志时间，未按设备或应用过滤。

### 逐块对齐共享输出

```sh
python3 -B -m unittest discover -s tool/m6 -p 'test_*.py'
python3 -B tool/m6/build_sequence_soak.py --requests 33 --timing --blocks
python3 -B tool/m6/run_fixed_stalls.py build/validation/block-stalls
```

仅用于 48 kHz 单声道 s16le 的 384 ms 独立静音文件，按 MP3、ADTS、Ogg Opus 顺序，无撤销回放。每次从解码窗口读取时，PCM_BLOCK 记录编码、文件内字节偏移、字节数和三个 Unix 微秒时间戳。依次为解码队列已有 PCM、主线程开始处理该块、插件按共享输出写入请求读取窗口。读取点在实际送入设备队列之前。逐块日志增加了主线程工作量，不用于计量常规构建开销。

按顺序校验每段 36,864 字节，允许后继提前解码。将累计字节换算成整帧并向下取整到微秒，匹配原生耗尽位置。nextBlock 各时间相对原生耗尽，负值表示更早。beforeReady 表示下一块还未交付到 transfer，可能在等前一块回执。toMain 和 toRead 分别表示等待主线程、主线程已处理但窗口还未读取。afterRead 只说明已经读取，不能保证已接收。缺失、重复或在块内耗尽均拒绝据此归因。普通 --timing 及正式包不写逐块日志。

按相同逐块配置将 requests 设为 1440，使用 `python3 -B tool/m6/run_scheduler.py build/validation/block-long-1440` 运行三组长段对照。报告中 maxReadIntervals 区分文件之间和单文件内相邻两次读取的最大间隔。段内另列上次读取到下一块就绪、就绪到主线程、主线程处理到窗口读取的最大间隔。各项最大值可能来自不同块，不得相加。longReadIntervals 保留至少 100 ms 的相邻读取间隔及与实际停顿的交集。段界正常预存等待也可超过该值，不能据此判为欠载。

scheduler.mainWithBlockActivity 仅在逐块日志存在时生成。统计严格落在主线程定时器间隔内的主线程转发和窗口读取时间点，同一块可能贡献两个点。出现任一点便能排除整个间隔都没有主线程任务执行的解释。未观察到这两种任务不能证明主线程被阻塞。

从仓库根目录复算逐块长段归档，保留失败进程的原始退出码。

```sh
python3 -B - <<'PY'
import gzip, json, sys
from pathlib import Path
sys.path.insert(0, 'tool/m6')
from run_scheduler import scheduler
from sequence_timing import correlate
root = Path('tool/m6/results/2026-12-21/block-long-1440')
host = json.loads((root/'observer.json').read_text())
for ms in ('0', '200', '650'):
    path = root/ms
    with gzip.open(path/'stderr.log.gz', 'rt') as f:
        lines = f.read().splitlines()
    report = correlate(list(map(json.loads, (path/'playback.jsonl').read_text().splitlines())), lines)
    report['scheduler'] = scheduler(report['details'], lines, host)
    assert report == json.loads((path/'timing.json').read_text())
    assert int((path/'exit-code').read_text()) == int(report['playbackFailed'])
    print(ms, report['blocks'], report['gaps'])
PY
```

### Android 混合序列 Release 长播

使用 ARM64 模拟器或已授权设备，在同一个 Flutter 配置环境中构建、安装。提前设置 ANDROID_SERIAL，使用独立 .soak 应用。短测可加 --requests 30。每次启动覆盖两份测试日志，重新安装前先取回。构建要让 Flutter 更新 Release 插件注册表。

```sh
python3 tool/m6/build_sequence_soak.py --platform android
pkg=dev.streamaudio.stream_audio_example.soak
adb install -r example/build/app/outputs/flutter-apk/app-release.apk
adb shell am start -W -n "$pkg/dev.streamaudio.stream_audio_example.SoakActivity"
# 等待播放及释放观测完成，约 62 分钟，保持应用在前台。
out=build/validation/m6/android-mix
mkdir -p "$out"
for name in playback.jsonl resources.jsonl; do
  adb pull "/sdcard/Android/data/$pkg/files/$name" "$out/"
done
python3 tool/m6/sequence_soak_report.py "$out" > "$out/summary.json"
```

Android 在应用内每 30 秒记录进程 RSS、CPU 时间和 Debug.getPss。报告中的 lastAfterDispose 是释放后的最后一个定时 PSS 样本，after35s 是应用等待 35 秒时的 RSS。两者采样时刻不同。PSS 和 macOS 物理占用的统计口径不同。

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

### iOS 模拟器原生轮转

需要已启动的 iOS 模拟器、FFmpeg 和 example 的 iOS 模拟器 Debug 构建产物。输出目录必须不存在。

```sh
export SIMULATOR_UDID='<模拟器 UUID>'
python3 tool/m6/ios_sequence_soak.py build/validation/m6/ios-run --requests 9600
```

脚本只生成三份静音文件，不构建 Release 应用。通过 simctl spawn 运行独立 Swift 探针，轮转 MP3、ADTS、Ogg Opus，每段 48 kHz 单声道 18,432 帧。最多两段在途，每段独立解码，复用同一 PcmOutput，禁用波形回采和参考数组积累。检查每段长度、进度单调、排空位置及播放后重新进入 buffering 的次数。宿主机每 15 秒采集模拟器子进程 RSS 与 phys_footprint。结果仅覆盖原生链路，不含 Flutter 引擎运行、Dart 调度或真机内存开销。

macOS 原生对照需要 example 的 macOS Debug 构建产物。使用相同的静音夹具、解码及输出流程，直接运行主机探针。以下第二条命令等采集结束后再执行。

```sh
python3 tool/m6/ios_sequence_soak.py build/validation/m6/mac-native-run --platform macos --requests 9600
python3 tool/m6/sequence_soak_report.py build/validation/m6/mac-native-run --macos-native
```

iOS 模拟器完整 9,600 段运行结束后执行 `python3 tool/m6/sequence_soak_report.py build/validation/m6/ios-run --ios-native`，检查排空位置、欠载数和采样连续性。报告沿用第 5 分钟后稳态统计。原生进程完成后退出，无释放后 35 秒观察值。

### macOS 主线程与 PCM 队列调度观测

在根目录构建诊断版本，运行三个独立 Release 进程。命令保留每个退出码，任一组欠载时总命令返回非零。执行前确认输出目录不存在。

```sh
python3 -S tool/m6/test_sequence_timing.py
python3 tool/m6/build_sequence_soak.py --requests 3360 --timing
python3 -S tool/m6/run_scheduler.py build/validation/m6/scheduler-wake-3360
```

对照组无停顿，另外两组每隔 160 段在至少 450 ms 缓冲时分别 sleep 200 或 650 ms。PCM 串行队列复用 10 ms 定时器，主线程使用 20 ms 定时器，独立 Python 进程按 20 ms 轮询。只记录至少 100 ms 的回调间隔，PCM_DELAY 行的两端为 Unix 微秒。报告中的 overlapUs 为覆盖耗尽观察时刻的间隔两端相对该时刻的微秒偏移。区间左闭右开。只反映回调间隔，无法区分进程被挂起、定时器合并或其他代码长时间占用线程。诊断构建记录 stall 和 wake 的实测间隔，含日志开销。duringPlannedStall 仅按计划时长计算，存在 wake 时另给出 duringObservedStall。应用和报告均保留原播放判定。

### macOS 历史欠载时钟对照

从 stream_audio 根目录离线复算，保留相邻日期的 playback.jsonl 目录结构。

```sh
root=tool/m6/results/2026-12-21/converter-clock
python3 -B -m unittest discover -s tool/m6 -p 'test_*.py'
python3 -B tool/m6/converter_clock.py "$root" | diff -u "$root/report.json" -
```

- events-us.txt.gz 三列为相对微秒、PID、事件类别。对应 2026-12-20 mac-mix-{0,200,650} 的进程 59891、59890、59887。只取 11:48:30 至 12:50:30 这三个 stream_audio_example 进程的 com.apple.coreaudio 日志。按统一日志 ndjson 的 machTimestamp 减去三进程共用的首个时间戳后整除 24（本机 24 MHz）。reference-us.txt.gz 使用次日 timing-1440 和 scheduler-wake-3360 六个进程的 Unix 微秒，其余列相同。
- Input format: 中 ACMP3Decoder、ACMP4AACBaseDecoder 对应 mp3、aac。AudioConverter 的 16384、4096 bytes of input provided 提示对应 mp3Notice、aacNotice。仅适用于这组固定文件、系统和顺序。每类应各有总请求数的三分之一。Ogg 不生成这些事件。
- calibration.json 来自 DecodedProbe --soak 18 的临时诊断构建。逐段在首次无压缩输入的 converter.convert 调用前后读时钟，记录返回帧数，与同进程同编码按次序配对。第一轮 DispatchTime.uptimeNanoseconds 与日志分别归零，仅核对完成情况。第二轮 mach_continuous_time 与日志使用同一原点，计算提示相对调用起止的偏移。正式播放器未插桩。
- SequenceProbe 在请求解码器之前递增 decoders，在 markPcm 成功后递增 marks。每条进度的时间原点下界取最近已标记 MP3/AAC 提示时刻减 elapsedUs 和容差，上界取下一未申请 MP3/AAC 创建时刻减 elapsedUs 再加容差。所有约束求交。用参考组 epochUs 事后核对。仅在两区间端点组合的最坏时差仍满足窗口时计入邻近，允许多个报告匹配同一邻居。
- phases 对无注入与 200 ms 两组按 384 ms 内容时钟匹配最后已播帧所属文件。start、notice、nextStart 是当前转换器起始日志、当前转换器提示和后继起始日志。Ogg 对应字段缺省。每个 RelativeUs 区间为日志相对 Dart 报告时间，原点区间两侧再扩展一次单条日志的容差。含零时次序不确定。marked、successorRequested 只表示报告时刻的计数。
- validation 读取同一对照目录的 timing.json，按位置配对原生耗尽与 Dart 报告。betweenEmptyAndDelivery 保留两个时间戳之间的原始日志，供检查误判风险。系统日志、原生回调和 Dart 采样的时钟误差仍可能影响先后关系。

### macOS 三路心跳对照

在仓库根目录运行 `python3 -B tool/m6/heartbeat_overlap.py tool/m6/results/2026-12-21`。按无注入、200 ms、650 ms 顺序读取四批并行记录。使用 sequence_timing.correlate 先验证播放排空与原生耗尽配对。Dart 诊断每 20 ms 采一次心跳，只保存额外延迟达到 10 ms 的最近一次记录。按 delayedAtUs 去重，以上次回调估计时刻 delayedAtUs − lastDelayUs − 20000 至本次回调为区间。按恢复时差不超过 10 ms 且区间相交筛选三元组，筛选不依赖欠载结果。仅关联落在三者交集的原生耗尽，单列已知上一段边界的主线程时刻和最后一次 Dart 块提交确认。

恢复用墙钟，延迟用 Stopwatch，估算假定区间内两种时钟等速，忽略相邻取时调用的间隔。区间表示两次计时器回调之间的时间，不能当作连续阻塞时长。缺失或被覆盖的心跳无法还原，不以空列表证明没有延迟。

### macOS 播放快照投影

从仓库根目录重算。六个参考进程先用 stderr.log 的 PCM_TIMING 重建耗尽时刻并核对 timing.json。调度观察器额外记录的 overlapUs 不参与计算。

```sh
root=tool/m6/results/2026-12-21/converter-clock
python3 -B -m unittest discover -s tool/m6 -p test_gap_projection.py
python3 -B tool/m6/gap_projection.py "$root" | cmp - "$root/projection.json"
```

只取 phase 和 state 均为 playing 且有剩余缓冲的快照。以 wallUs 减 lastEventAgeUs 得到最近一次 Dart 播放事件的接收时间，再减 positionUs 得到该点的时间偏移。以报告的 wallUs 减去报告位置和上次偏移得到 estimatedDelayUs，再从报告 elapsedUs 扣除此值。每次 gap 都使锚点失效。缺锚点或估计延迟为负时不输出 projectedUs。相邻锚点之间未收到 gap 时保留时间偏移的差值范围作为对照。

以无注入组为基准，仅保留原始报告在转换器原点区间两端均相隔不超过 200 ms 的组合，单条转换日志容差 10 ms。先配对再计算投影。差值为另一组减无注入组，负值表示另一组更早。仅用于与[原生时钟](../../docs/VALIDATION.md#播放快照与原生耗尽时差)对照，不能用来校正生产播放头、推断缺帧或复写原报告。

### macOS 三进程转换进度对照

从仓库根目录离线复算，不需要播放设备。脚本复用 converter_clock 的完整性检查与时间原点区间，读取两份压缩事件表及对应的九份 playback.jsonl。

```sh
root=tool/m6/results/2026-12-21/converter-clock
python3 -B -m unittest discover -s tool/m6 -p 'test_*.py'
python3 -B tool/m6/converter_drift.py "$root" | cmp "$root/drift.json" -
```

每轮 MP3、ADTS、Ogg 各 384 ms。按目标进程连续报告间隔不超过 5 秒分组，在报告可能区间两端各避开一轮，再留 10 ms 容差。分别取三个进程 MP3 和 AAC 的起始与提示事件，在各自序列中取最近的外侧锚点，左端跳过首次事件。缺任一锚点的组列入 `unbounded`。每项用锚点间隔减去跨过的轮数乘 1,152 ms，十二项最小值再扣两端共 20 ms 得 `allFloorUs`。这是给定容差下的进度估计。`twoCycleCheck` 将两端避开的轮数加倍。

对照每六轮从无注入组 MP3 起始事件取样，按实际最外层锚点加容差排除相互重叠、含任一进程报告或触及计划停顿区间的窗口。`plannedOverlap` 按计划时长判断，不推断实际唤醒时刻。`nearbyReports` 只统计可能时间区间完全落入目标组区间前后扩展 200 ms 内的报告。详见[结果与局限](../../docs/VALIDATION.md#历史三进程转换进度对照)。

### 三路文件转换区间对照

复用上节九份播放日志和两份转换事件表，参考组另需原生 timing.json。运行 `python3 -B tool/m6/converter_spans.py "$root" | cmp "$root/spans.json" -`。用每个起始时间加容差、首次提示减容差，按最晚起点枚举交叠组合，保留同一进程预取重叠的两个文件。selected 包含三份文件都曾欠载、超过 500 ms 或能核对参考组送达时间的组合。

allReported 仅要求同文件发生过欠载。allDeliveredInside 另要求每路至少一条报告的完整送达时间区间落在交叠内。verifiedInside 按进程和实际送达时刻去重。emptyBeforeAtLeastOneMatch 要求原生耗尽比收紧后的起点还早两倍单端容差，即早于所有允许的交叠起点。详见[结果与反例](../../docs/VALIDATION.md#三路文件转换区间与原生耗尽)。

### 三进程转换事件空窗

复用上一节的九份播放日志和两份事件表，参考组另读取各自的 timing.json。先核对唯一 drained 行的峰值、段数和时钟，再合并三路转换事件。仅比较原始记录，无需启动播放。

```sh
root=tool/m6/results/2026-12-21/converter-clock
python3 -B tool/m6/converter_quiet.py "$root" | cmp "$root/quiet.json" -
```

nearbyReports 给出相对于空窗右端的报告时间区间，报告须完全落在向两侧各扩展一轮 1,152 ms 并预留容差的范围。emptyAfterStartUs 仅记录参考组在两端预留 10 ms 后仍在窗内的原生耗尽。excessOverAlignedUs 为原始空窗减去各路最长对照的最小值，再扣除四个端点各 10 ms 容差。详见[解释和局限](../../docs/VALIDATION.md#三进程转换事件空窗)。

### macOS 相邻转换器与逐块时序

复用上节目录，不启动播放器。另需同日的 block-stalls 与 block-long-1440，保留逐块压缩日志和 timing.json。

```sh
root=tool/m6/results/2026-12-21/converter-clock
python3 -B -m unittest discover -s tool/m6 -p 'test_*.py'
python3 -B tool/m6/converter_order.py "$root" | diff -u "$root/order.json" -
```

comparisons 使用每条系统日志 1 ms 和 10 ms 两档容差。deltaUs 为当前 MP3 排空提示减去紧邻后继 ADTS 起始时刻。正差超过两倍容差才计为 aacFirst，负差绝对值超过两倍容差计为 noticeFirst。exceptions 保留首对、有 MP3 欠载的所有文件及其他无法确认提示先到的文件。coincident 仅在同批进程间比较，两端各内缩一次容差，交集必须有正长度。区间交叠不等于两个解码器同时运行，gapCounts 只表示相应 MP3 的欠载次数。

blockControls 单独读取九份逐块日志，先用 sequence_timing.correlate 校验块顺序、长度和时间，再核对所有原生耗尽游标与时间。仅针对 48 kHz 单声道、每段 18,432 帧的这组文件，MP3 末块应有 529 帧。取该块和紧邻 ADTS 首块的 ready 时刻减原生耗尽时间，负数表示提前就绪。不在不同轮次之间对齐单个事件。

### macOS 交接双停顿

在仓库根目录执行。使用新的输出目录，三个进程独立播放本机生成的静音文件。仅在 macOS --timing --blocks 构建中使用。出现欠载时总命令非零，各进程退出码独立保留。

```sh
python3 -B -m unittest discover -s tool/m6 -p 'test_*.py'
python3 -B tool/m6/build_sequence_soak.py --requests 33 --timing --blocks
python3 -B tool/m6/run_fixed_stalls.py build/validation/m6/handoff-new --handoff
```

lead 在前一 Ogg 内的高水位暂停，adts 在下一 ADTS 首块到达 Dart 时暂停，paired 在两处均暂停。每次请求 320 ms，前段和后继未命中目标时都不会转移到其他段。报告中的 mp3ReadFrames 截止到第二次触发的 stall 记录，未在该处停顿时截止到 adtsFirst。emptyMinusReadUs 为该次停顿内原生耗尽游标减对应读取游标，单位微秒。读取和就绪使用不同的 PCM_BLOCK 时钟。

复算已归档的三组记录。额外的 events-us.txt.gz 是同轮三个测试 PID 的 132 个 CoreAudio 事件，按上节类别及共同相对时间记录，2026-12-21 本地时间 17:23:06 至 17:23:24，系统日志 ndjson 使用 processID 字段。新运行的 timing.json 不含系统日志，若需同样比较，必须单独采集新进程的系统事件，不能复用旧时间戳。

```sh
root=tool/m6/results/2026-12-21/handoff-33
python3 -B tool/m6/handoff_order.py "$root" | diff -u "$root/order.json" -
```

### Ogg 封口后的合并交付

在 macOS 构建调试版后用 `sh tool/pcm_sequence/check_decoded_macos.sh --check-batches` 比较小窗口和大窗口。以下开关仅在 SEQUENCE_BLOCK_TIMING 构建生效。每次使用全新目录，分别记录退出码。650 ms 注入可导致命令退出 1。

```sh
python3 -B tool/m6/build_sequence_soak.py --timing --blocks --delivery --requests 90
SEQUENCE_OGG_BATCH=0 python3 -B tool/m6/run_scheduler.py build/validation/m6/ogg-batch-0-90 --pipes
SEQUENCE_OGG_BATCH=1 python3 -B tool/m6/run_scheduler.py build/validation/m6/ogg-batch-1-90 --pipes
python3 -B tool/m6/ogg_intervals.py build/validation/m6/ogg-batch-1-90/0 90
python3 -B tool/m6/ogg_intervals.py tool/m6/results/2026-12-22/mixed-window-5760/650 3057
```

最后一个参数是要核对到的 Ogg 段号，三段一轮。脚本仅适用于每段 384 ms、48 kHz 单声道混合压测，按完整前缀校验偏移和时钟。输出不含跨请求首块预取时间。

### Apple 封口后的 PCM 合并交付

先执行上节 33 段的 --timing --blocks 构建。只在该诊断构建下支持用 SEQUENCE_BATCH_LIMIT=1 禁用合并。正常构建按采样率和容量限制次数，最多四次。每次使用不同输出目录。单块对照若欠载会退出 1，保留失败结果，独立运行默认组。

```sh
SEQUENCE_BATCH_LIMIT=1 python3 -B tool/m6/run_fixed_stalls.py build/validation/m6/single-block --handoff
python3 -B tool/m6/run_fixed_stalls.py build/validation/m6/default-batch --handoff
sh tool/pcm_sequence/check_decoded_macos.sh --check-batches
SIMULATOR_UDID="$sim" sh tool/pcm_sequence/check_ios.sh --check-batches
python3 -B tool/m6/sequence_timing.py tool/m6/results/2026-12-21/batch-handoff/default/paired-320
```

两端 --check-batches 只解码，使用五份文件对照 40 ms 和 500 ms 解码窗口。sim 取已启动模拟器的 UDID。DECODED_PROBE 在每次推进后检查转换器 EOF 必须已封口或有在途 PCM，防止空尾依赖下次定时唤醒。普通 DecodedProbe 的节点回采在混音器静音前取样。详见[空尾封口](../../docs/VALIDATION.md#apple-转换器空尾封口)。

复算其他组时替换 default 为 1 或 4、paired 为 lead 或 adts。4 是加入低采样率保护前的实验组。合并后的 MP3 尾帧可能与前面的 PCM 同块，不能再用末块恰好为 529 帧的旧脚本判定交接。

#### 混合编码逐帧回采

使用 48 kHz 单声道静音和默认限时恢复。分开运行以下命令，每组使用新目录。单块双停顿用于验证耗尽检测，预期可能失败。无注入对照同时启动三个进程。任一路回采不连续，即使应用成功退出也判整组失败。

```sh
python3 -B tool/m6/build_sequence_soak.py --requests 33 --timing --blocks --render --node-clock
SEQUENCE_DEFER_PAUSE=3 SEQUENCE_BATCH_LIMIT=1 python3 -B tool/m6/run_fixed_stalls.py build/validation/m6/long-node-1 --handoff
SEQUENCE_DEFER_PAUSE=3 python3 -B tool/m6/run_fixed_stalls.py build/validation/m6/long-node-default --handoff
SEQUENCE_DEFER_PAUSE=3 python3 -B tool/m6/run_fixed_stalls.py build/validation/m6/long-node-control --control
python3 -B -m unittest discover -s tool/m6 -p 'test_*.py'
```

frames 表示源时间线总帧数。只有缺号区间被回采完整覆盖且零样本等长时才输出 replacements 和实际捕获的 taggedFrames。replacements 的 sample 是缺口起始采样点，hostUs 属于重现标签所在的回采块。对应静音已计入 zeroFrames，避免重复相加。倒序、无法匹配的缺号、耗尽边界所需标签缺失均拒绝推算。test_mixed_node.py 复算九路存档，并核对本次系统日志中报告编号和 IO 帧计数的对应关系。

同样的无注入输入可用 --single 只开一个进程。先使用上面的回采构建，再去掉 --node-clock 重建，保留渲染回调。无回采时不评判节点内容完整性。

```sh
SEQUENCE_DEFER_PAUSE=3 python3 -B tool/m6/run_fixed_stalls.py build/validation/m6/long-solo-tap --single
python3 -B tool/m6/build_sequence_soak.py --requests 33 --timing --blocks --render
python3 -B tool/m6/run_fixed_stalls.py build/validation/m6/long-no-tap-single --single
python3 -B tool/m6/run_fixed_stalls.py build/validation/m6/long-no-tap-control --control
```

#### 同构建回采开销对照

沿用 33 段混合编码的 --timing --blocks --render --node-clock 构建。仅在这一诊断构建中使用 SEQUENCE_TAP。off 不安装节点回采，count 安装并在同一把锁内仅计数，full 计数并读取每帧标记。三组均保留标记、静音混音器、尾部处理与 50 ms 边界等待。不指定时使用 full。旧构建缺少该模式的回执时，指定模式的运行命令会报错。

```sh
root=build/validation/m6/tap-compare
mkdir "$root" || exit 2
rc=0
for tag in 1-off 2-count 3-full 4-full 5-count 6-off; do
  date '+%F %T' >> "$root/windows"
  SEQUENCE_TAP=${tag#*-} SEQUENCE_DEFER_PAUSE=3 python3 -B tool/m6/run_fixed_stalls.py "$root/$tag" --control
  code=$?
  echo "$tag $code" >> "$root/windows"
  if [ "$code" != 0 ]; then rc=1; fi
done
date '+%F %T' >> "$root/windows"
test "$rc" = 0
```

每轮同时启动三个进程，无停顿注入。离线复算可将单进程目录传给 sequence_timing.py。tap.callbacks 是原生回采次数，只有 full 能生成 node.continuous。render.maxCallbackExcess 取相邻 dataRendered 回调间隔减去后一块内容时长后的最大值，first 为后一块的起始源帧。该指标用于定位异常区间，受渲染周期和线程调度影响，不能直接换算成丢帧数。

#### 缺帧前的提交与跨线程停顿

```sh
python3 -B tool/m6/build_sequence_soak.py --requests 33 --timing --blocks --render --node-clock --fine-timing
export SEQUENCE_TAP=full SEQUENCE_DEFER_PAUSE=3
python3 -B tool/m6/run_fixed_stalls.py build/validation/m6/fine-node/1-full --control
python3 -B tool/m6/run_fixed_stalls.py build/validation/m6/fine-node/2-full --control
python3 -B tool/m6/run_fixed_stalls.py build/validation/m6/fine-node/3-full --control
python3 -B tool/m6/run_fixed_stalls.py build/validation/m6/pause-node --process-pause
python3 -B -m unittest discover -s tool/m6 -p 'test_*.py'
```

每条命令独立保留退出码。--fine-timing 对主线程和串行 PCM 队列使用 10 ms 定时器，达到 20 ms 才记录。--process-pause 只对该命令新建的单个静音测试子进程，在启动约 6 秒后请求暂停 50 ms，随后恢复。pause.json 为调用前后墙钟时间，并非系统精确挂起时刻。该对照预期可能缺帧，发现缺帧仍返回 1。

用 `python3 -B tool/m6/sequence_timing.py tool/m6/results/2026-12-21/fine-node/1-full/control-2-0` 可复算失败样本。lossHandoff 按源帧半开区间核对解码读取入口和调度块。minLeadUs 是相对上一渲染回调的提前量下界，缺少前一回调或后一提交时留空。fineDelays 为两个队列的原始间隔，单位为微秒。

#### 同步与错峰启动的首段缺帧

使用上节 33 段 --fine-timing 构建，保留 SEQUENCE_TAP=full 和 SEQUENCE_DEFER_PAUSE=3。三组分别记录退出状态，保留失败样本。

```sh
python3 -B tool/m6/run_fixed_stalls.py build/validation/m6/launch-offset/1-stagger --stagger
python3 -B tool/m6/run_fixed_stalls.py build/validation/m6/launch-offset/2-control --control
python3 -B tool/m6/run_fixed_stalls.py build/validation/m6/launch-offset/3-stagger --stagger
python3 -B tool/m6/sequence_timing.py tool/m6/results/2026-12-21/launch-offset/2-control/control-1-0
```

--stagger 在进程启动间隔中等待两秒，--control 不等待。launches.json 记录 PID 和启动前墙钟。run_fixed_stalls.launch_overlap 使用三个节点首尾内容标签的同机主机时钟计算共同时间窗。contentSpanUs 只描述首尾范围，期间有缺号时仍须检查 continuous。missingPrefixFrames 单列首个可见标签之前的源帧缺失，不能借用起播前静音推算精确位置。最后一条复算命令应退出 1。

#### 播放期间的进程计数

沿用上文 33 段混合编码的静音细粒度构建。启用 SEQUENCE_ACTIVITY 后，脚本编译 macos_activity.c 并在播放器启动前单独自检一次，随后每个测试进程有一个外部采样器。仅在本机 macOS 测试宿主使用。不要让构建任务同时覆盖 Release 产物。

```sh
export SEQUENCE_TAP=full SEQUENCE_DEFER_PAUSE=3 SEQUENCE_ACTIVITY=1
root=build/validation/m6/process-activity
mkdir "$root" || exit 2
python3 -B tool/m6/run_fixed_stalls.py "$root/pause" --process-pause
python3 -B tool/m6/run_fixed_stalls.py "$root/three" --control
python3 -B tool/m6/run_fixed_stalls.py "$root/group-a" --control &
a=$!
python3 -B tool/m6/run_fixed_stalls.py "$root/group-b" --control &
b=$!
wait "$a"
echo "group-a $?"
wait "$b"
echo "group-b $?"
```

每条命令单独记录返回码，缺帧保持失败。六路是否同时播放须取六条 node.contentSpanUs 的交集。activity.log 依次为 PID、读取前后墙钟微秒、proc_pid_rusage 的 ri_user_time 和 ri_system_time 原值。约每 1 ms 查询一次，按启动标识防止跟随复用的 PID。只比较计数相等性。process_activity.py 要求从首个 playing 到最后一次 PCM_RENDER 回调完整覆盖。以第一条相同读数的读取结束至最后一条的读取开始计算时长，超出播放期的部分裁掉。相邻读取结束时间差超过 5 ms 则重新计时。分别记录两项均不变和仅要求用户态不变的最长区间，另列至少 20 ms 的所有区间及其与每个队列间隔的最大重叠。没有这类区间不能据此推断波形连续。

[归档](results/2026-12-22/process-activity/)保留至最后渲染回调后约 10 ms 的采样，stderr 仅留 PCM_ 行。system.json 按进程匹配 CMIO 报告和 io_frame_counter，沿用下节的时间口径。运行 `python3 -B -m unittest discover -s tool/m6 -p test_process_activity.py` 复算，含缺少开头的失败样本。

#### 六路同播时间对照

使用上节构建和环境，分别对两个并行的 --control 命令设置 SEQUENCE_PREPARATION=wait 和 SEQUENCE_PREPARATION=format，下一轮交换命令发起顺序，分别保留退出码。两轮均需启用 SEQUENCE_ACTIVITY。用下列命令复核归档中的直接启动组与两个同期对照组。

```sh
for group in six wait-first format-first; do
  python3 -B tool/m6/process_activity.py tool/m6/results/2026-12-22/process-activity/"$group"/*/control-*-0
  echo "$group $?"
done
```

比较只覆盖所给播放样本。six 有缺帧，退出 1。另两组播放区间未缺帧，退出 0。原始运行的全部采样仍按各自 status 判定。wait-first 的 wait 组退出期发生系统态计数回退，测试用 full-activity.log.gz 单独复现，不能由播放区间通过而改判。run_fixed_stalls.py 在外部采样失败时仍写入已经独立验证的节点报告和 activityError，整组返回失败。

hostSpanUs 是缺失源帧对应的节点时间，epochSpanUs 是同一进程全播放期最长用户态计数不变区间。两者不可直接相减。仅统计读取起止均在该墙钟区间内的其他进程样本，少于两条或相邻及边缘覆盖间隔超过 5 ms 均拒绝比较。工具不把前缀缺失、断供插零和回采缺块当成已定位的替换区间。

#### 逐块回调与节点标签

以下只分析本批 33 段、48 kHz、512 帧周期的混合解码记录。运行期插入静音会改变周期基准，拒绝以该方法判定。late 为迟到回调所对应的源块末帧下标，missing 为节点源帧缺失范围，null 表示未采集内容标签。前两条复算分别因缺帧和缺少标签退出 1，第三条退出 0，只覆盖节点内容，不改变外部 CPU 采样的独立验收结果。

```sh
python3 -B tool/m6/render_phase.py tool/m6/results/2026-12-22/process-activity/six/*/control-*-0
python3 -B tool/m6/render_phase.py tool/m6/results/2026-12-21/tap-compare/1-off/control-*-0
python3 -B tool/m6/render_phase.py tool/m6/results/2026-12-22/process-activity/wait-first/*/control-*-0
python3 -B -m unittest discover -s tool/m6 -p test_render_phase.py
```

#### CMIO 查询和报告时钟

在仓库根目录运行 `python3 -B tool/m6/audio_init.py` 复算 105 个进程的查询、起播和原始报告顺序。`--collect` 仅在保有这些进程原始统一日志的同一 macOS 宿主使用，读取与档案对应的时间窗，打印匹配的时间和栈标记，缺记录时不替换已有文件。时间戳解析保留原时区。按 PID 和连接地址匹配，地址复用时终止上一段匹配。仅把同一条拒绝消息中可见的调用作为阳性记录。报告只在原档案 PID 和写出时刻均匹配时关联，允许早期归档按毫秒截断。测试见 test_audio_init.py。

#### 定点短暂停顿

沿用上述 33 段混合静音、全量标记与细粒度计时构建。只对本次创建的单个子进程调用 SIGSTOP 和 SIGCONT。未指定目标帧时在启动约 6 秒后请求暂停 14 ms。指定目标时，用前 4 秒的完整渲染回调估计 512 帧周期基准，计划提前 6 ms 暂停，在最后 20 ms 重新计算休眠余量。仅提供此批夹具已有的两个块内目标。实际调度有偏差，保留 pause.json 和节点实际位置。

```sh
export SEQUENCE_ACTIVITY=1 SEQUENCE_DEFER_PAUSE=3 SEQUENCE_TAP=full
root=$(mktemp -d)
python3 -B tool/m6/run_fixed_stalls.py "$root/control" --single
python3 -B tool/m6/run_fixed_stalls.py "$root/brief" --brief-pause
for frame in 278016 280064; do
  SEQUENCE_PAUSE_FRAME=$frame python3 -B tool/m6/run_fixed_stalls.py "$root/$frame" --brief-pause
  echo "$frame $?"
done
```

[归档](results/2026-12-22/brief-pause/)保留首次定点与调整后的两组、三次未指定位置的短暂停顿及无注入对照。status 为验收返回值，exit-code 为应用返回值。注入窗口必须在播放期内，窗内用户态计数不变的最长区间距两端各不超过 2 ms。20 ms 队列告警独立记录，不作为短暂停顿是否生效的唯一依据。缺帧仍使验收失败。离线复算使用上一节 test_render_phase.py。

#### 设备超载通知对照

沿用定点短暂停顿的 33 段静音 Release 构建。仅在 macOS 同时启用 SEQUENCE_FINE_TIMING 和 SEQUENCE_NODE_CLOCK 的构建中，额外设置 SEQUENCE_OVERLOAD=1 才注册。采样不保存音频内容。每次单独保留退出码，发现节点缺号即为失败。

```sh
export SEQUENCE_ACTIVITY=1 SEQUENCE_DEFER_PAUSE=3 SEQUENCE_TAP=full SEQUENCE_OVERLOAD=1
root=$(mktemp -d)
python3 -B tool/m6/run_fixed_stalls.py "$root/baseline" --single
SEQUENCE_PAUSE_FRAME=280064 python3 -B tool/m6/run_fixed_stalls.py "$root/inside" --brief-pause
python3 -B tool/m6/run_fixed_stalls.py "$root/long" --process-pause
python3 -B tool/m6/run_fixed_stalls.py "$root/reference" --single &
peer=$!
python3 -B tool/m6/run_fixed_stalls.py "$root/paused" --process-pause
echo "paused $?"
wait "$peer"
echo "reference $?"
```

双进程短时组将上面的 paused 命令换成 inside 命令并另用全新目录。六进程组同时启动两个 --control 命令。以节点内容时间交集确认并行。PCM_OVERLOAD_START 是注册状态，PCM_OVERLOAD_END 依次为注销状态、通知次数和主机时钟微秒。记录最多 128 次，超限、截断、注册或注销失败均拒绝报告。无订阅时不输出该字段，不能按零次解读。运行 `python3 -B -m unittest discover -s tool/m6 -p test_render_phase.py` 复算[归档](results/2026-12-22/overload/)。activity.log.gz 保留至最后渲染回调后约 10 ms。pair.json 中系统帧按 reporterID 高位匹配，时间戳与节点 hostTime 分开比较。

#### 输出初始化顺序对照

沿用 33 段混合编码的 `--fine-timing` 静音构建。每组启动三个进程。direct 在 Dart 就绪后直接走正常路径，wait 等待十秒，format 在等待之前通过诊断通道新建临时 AVAudioEngine，读取 outputNode 的输出采样率。临时引擎不启动，正式播放沿用原引擎创建流程。等待只在示例压测入口生效。

```sh
export SEQUENCE_TAP=full SEQUENCE_DEFER_PAUSE=3
for trial in output-preparation output-reverse; do
  root=build/validation/m6/$trial
  mkdir "$root" || exit 2
  if [ "$trial" = output-preparation ]; then
    set -- direct wait format
  else
    set -- format wait direct
  fi
  for mode in "$@"; do
    rc=0
    SEQUENCE_PREPARATION="$mode" python3 -B tool/m6/run_fixed_stalls.py "$root/$mode" --control || rc=$?
    echo "$mode $rc" >> "$root/status"
  done
  cat "$root/status"
done
```

每组独立判定，status 中任何非零均为失败。测试进程退出 0 仍需检查节点是否连续。存档按进程匹配 CMIO 报告内部时间 reportUs、写出时间 recordUs 和 Core Audio 帧号，保留时间与数值。用 `python3 -B -m unittest discover -s tool/m6 -p test_mixed_node.py` 重算起播时间、共同播放区间、缺号和验收退出码。

仅查询组使用同一诊断构建，query 读取输出格式后直接开始，不等待。仍保留前述两个环境变量。

```sh
root=build/validation/m6/output-immediate
mkdir "$root" || exit 2
for trial in query-1 direct-1 direct-2 query-2; do
  rc=0
  SEQUENCE_PREPARATION="${trial%-*}" python3 -B tool/m6/run_fixed_stalls.py "$root/$trial" --control || rc=$?
  echo "$trial $rc" >> "$root/status"
done
cat "$root/status"
```

launch_overlap 的 launchToPlayingUs 取创建进程前的墙钟至该进程 PCM_TIMING playing 0 的墙钟差，包含应用启动。节点首个非零标签另由 PCM_NODE 核对。系统出现帧报告不等于标签缺号。

## Android 模拟器播放头复核

[复算说明](../pcm_sequence/ANDROID.md#播放头区间复算)使用 [android-timer](results/2026-12-22/android-timer/) 和 [android-alsa](results/2026-12-22/android-alsa/) 的配对记录。通过 [android-crossings.json](results/2026-12-22/android-crossings.json) 的 sharedK 和 periods 检查同一录音的整窗及单周期是否存在共同偏移。该检查不改变波形通过标准。

## Linux 序列波形回采

Linux 需安装 PulseAudio、pactl、pacat、parec、FFmpeg、NumPy、SciPy 及 example 构建依赖，提前在 example 完成 flutter pub get。以普通用户从仓库根目录运行。第二条命令单独做禁用回卷的空输出对照，不能替代默认组。

```sh
dbus-run-session -- xvfb-run -a python3 -B tool/pcm_sequence/linux_wave.py
dbus-run-session -- xvfb-run -a python3 -B tool/pcm_sequence/linux_wave.py --no-rewinds
```

脚本创建独立套接字和认证文件，只加载本地协议与 48 kHz 双声道空输出。回采 sequence.monitor 上的两次 pacat 同源直放、插件单段和分段 PCM、四组独立压缩输入。等待采集开始再播放，结束后再收至少 200 ms。原始 s16le、夹具、服务日志和报告保存在打印出的 build/validation/pcm_sequence/linux-wave-* 目录。PCM 复用 android_wave.py 的 6000 帧和 240 帧窗口，压缩组由 decoded_wave.py 与 FFmpeg 逐文件解码比对。以上通过后再核对整段，任何声道失败都返回非零。定位失败时对照 desktop_wave_test.dart 的设备提交结果。空输出不覆盖物理设备。

离线复算不需要 PulseAudio 或 Flutter。将 mode 依次设为 default 和 no-rewinds。存档中默认组整段失败，复算应返回 1。

```sh
mode=default
src=tool/m6/results/2026-12-22/pulse/$mode
out=$(mktemp -d)
cp "$src/decoded.json" "$out/"
for name in direct pcm decoded; do gzip -dc "$src/$name.s16le.gz" > "$out/$name.s16le"; done
python3 -B tool/pcm_sequence/linux_wave.py --check "$out"
```

控制测试只暂停自己启动的服务。需要 libpulse 开发头和动态库，Linux 运行以下命令。无需启动 Flutter。

```sh
out=$(mktemp -d)
cc -Wall -Wextra -Werror -shared -fPIC packages/stream_audio_linux/linux/pulse.c \
  packages/stream_audio_linux/linux/resample.c $(pkg-config --cflags --libs libpulse libswresample libavutil) -o "$out/libstream_audio_linux.so"
python3 -B tool/pcm_sequence/pulse_control.py "$out/libstream_audio_linux.so"
python3 -B tool/pcm_sequence/pulse_suspend.py "$out/libstream_audio_linux.so"
```

macOS 宿主对照仍使用 Linux 的 PulseSession 和 pulse.c，运行时平台分支与 Linux 不同。下例要求 PulseAudio 已可执行，Python 可导入 NumPy 和 SciPy，且保留 DYLD_LIBRARY_PATH。使用临时解包的依赖时还需在调用前指定各库的搜索路径以及 PULSE_DLPATH 模块目录。FLUTTER_ROOT 为当前 Flutter SDK 根目录。

```sh
sh tool/pcm_sequence/check_desktop_macos.sh
out=$(mktemp -d)
clang -Wall -Wextra -Werror -dynamiclib packages/stream_audio_linux/linux/pulse.c \
  -I"$(brew --prefix pulseaudio)/include" -L"$(brew --prefix pulseaudio)/lib" \
  packages/stream_audio_linux/linux/resample.c -I"$(brew --prefix ffmpeg)/include" -L"$(brew --prefix ffmpeg)/lib" \
  -lswresample -lavutil -lpulse -o "$out/libstream_audio_linux.so"
export DYLD_LIBRARY_PATH="$out${DYLD_LIBRARY_PATH:+:$DYLD_LIBRARY_PATH}"
python3 -B tool/pcm_sequence/pulse_control.py "$out/libstream_audio_linux.so"
python3 -B tool/pcm_sequence/pulse_suspend.py "$out/libstream_audio_linux.so"
python3 -B tool/pcm_sequence/linux_wave.py --suite
python3 -B tool/pcm_sequence/linux_wave.py
python3 -B tool/pcm_sequence/linux_wave.py --no-rewinds
```

用 `python3 -B tool/pcm_sequence/pulse_suspend.py "$out/libstream_audio_linux.so" --freeze` 验证已暂停的流在回收与取游标之间变更默认设备或移动到另一空输出。稳定对照应返回 0，两种切换都应返回 -2。见[冻结回归](../../docs/VALIDATION.md#linux-冻结前的路由复核)。

下方测试库的 `--late-eof` 先归还全部音频，再发起默认设备查询。验证[迟到封口时的三种结果](../../docs/VALIDATION.md#linux-迟到封口与在途查询)，包括首轮不处理回复和持续不处理回复。

下方测试库的 `--drain` 用[两组设备查询对照](../../docs/VALIDATION.md#linux-排空时的默认设备查询)检查服务已排空、默认设备查询尚在途时的进度归还。仅探针暂缓一轮事件处理。

pulse_suspend.py 另需 module-suspend-on-idle 和 parec。生产库运行七组。另编译仅供测试的观察器运行[恢复前和在途迁移十一组](../../docs/VALIDATION.md#pulseaudio-恢复前和在途迁移)。Linux 使用以下命令，macOS 将 -shared -fPIC 换成 -dynamiclib，并沿用上例的 libpulse 包含目录和链接参数。

```sh
cc -Wall -Wextra -Werror -shared -fPIC -Ipackages/stream_audio_linux/linux \
  tool/pcm_sequence/pulse_resume_probe.c $(pkg-config --cflags --libs libpulse) \
  -o "$out/resume_probe.so"
python3 -B tool/pcm_sequence/pulse_suspend.py "$out/resume_probe.so" --drain
python3 -B tool/pcm_sequence/pulse_suspend.py "$out/resume_probe.so" --probe
```

对照不同版本时确保动态库搜索路径中没有同名产物。

pulse_control.py 在单独的私有服务上验证首帧前同名端点替换。sinkIndices 应不同，replaced 与 beforeFirstFrame 应为 -2，unrelated 与 reopened 应为 0。旧连接尚未释放时，replacementInputs 和 staleInputs 均应为 0。该检查直接调用编译出的 C 库，后续 --suite 再检查 Dart 序列。

Linux 上的 --suite、--freeze 和 --soak 通过 flutter test -d linux 启动 example/integration_test/pulse_wave_probe.dart。需要可用的 Linux 图形会话和已解析依赖的 example。脚本单独启动私有 PulseAudio 服务，保留应用的 XDG_RUNTIME_DIR。--suite 在 Linux 上还运行 decoded_sequence_test.dart。--soak 3 从 build/validation/m6/sequence-fixtures.json 读取三种编码的短播样本。macOS 上继续使用下述私有服务和宿主动态库。

--suite 中的 suspended Ogg output 在暂停时预排两个独立文件。测试仅对私有空输出 sequence 调用 pactl suspend-sink，随后恢复播放器，不切换端点的对照组由设备进度保护触发，每组约需 10 秒。[路由组](../../docs/VALIDATION.md#pulseaudio-挂起期间切换默认端点)在确认挂起后切换默认端点，检查 routeChanged 和重开后的实际端点。单声道长文件保留输入背压，尚未封口时不申请第三个名额。双声道短文件已封口，可提前申请第三个名额。见[两种代次的判定](../../docs/VALIDATION.md#双解码器停滞与异格式后继)。

--suite 使用测试宿主与三个私有空输出。临时 daemon.conf 将默认与备选采样率均设为 44100，避免目标端点跟随 48 kHz 流改频。播放时只移动当前流，暂停时切换默认输出。两项分别切到 44.1 kHz 双声道与 48 kHz 单声道。用 pactl 复读端点格式和两次开流的实际连接，检查旧请求失败后第三个请求在当时的默认端点完成。另用同格式 Ogg 进行双向默认端点切换，同时复核实际连接格式。套件通过 parec 监听 sequence.monitor 并丢弃采样，防止 48 kHz 空输出在反向迁入时随流改频。

### Linux GTK 自动注册

沿用下面 ARM64 来宾和私有 PulseAudio 服务，另装 g++、GTK 3 开发包、Xvfb、xkeyboard-config、Mesa 软件渲染和 DejaVu 字体。使用与 flutter_tester 同一引擎的 linux-arm64-debug/linux-arm64-flutter-gtk.zip。见[实际探针](results/2026-12-22/linux-arm64/gtk/probe.dart.txt)。先用 `python3 -B tool/m6/build_sequence_soak.py --platform fixtures` 生成 sequence-fixtures.json，放在来宾应用工作目录。

使用 Flutter SDK 的 frontend_server_aot.dart.snapshot、flutter_patched_sdk 和仓库 .dart_tool/package_config.json，以 --target=flutter 编译同一入口两次。反例不带注册参数。正例中 reg 为 example/.dart_tool/flutter_build/dart_plugin_registrant.dart 的绝对 file URI，加入与本机 Flutter 编译器一致的参数。

```sh
--source "$reg" --source package:flutter/src/dart_plugin_registrant.dart "-Dflutter.dart_plugin_registrant=$reg"
```

在来宾中编译 example/linux 下的 runner 两个 cc 文件及 flutter/generated_plugin_registrant.cc。使用应用 ID dev.streamaudio.example，链接 gtk+-3.0 和 libflutter_linux_gtk.so。Alpine 使用 -Wl,--allow-shlib-undefined 延后解析引擎依赖，启动时 LD_PRELOAD=/lib/libgcompat.so.0。将 GTK 库和来宾编译的 libstream_audio_linux.so 放入应用库搜索路径，放置 data/icudtl.dat。依次将每个 dill 作为 data/flutter_assets/kernel_blob.bin，使用同一私有服务和 Xvfb，GDK_BACKEND=x11、LIBGL_ALWAYS_SOFTWARE=1。每组启动新 runner，检查退出码 42、0 及三条 PASS。两组均无需 flutter_tester 或手动注册。

### Linux ARM64 无界面验证

在项目根目录操作。先解析根包和 example 依赖，运行 example 的 Flutter 单测生成 unit_test_assets。使用同一引擎版本的 Flutter SDK 和 Linux 目标架构的 flutter_tester、icudtl.dat。可以在宿主构建内核和素材，复制到 Linux 后再编译动态库。以下以 Linux ARM64 为例。需要 FFmpeg、Python 3、NumPy、SciPy、PulseAudio 及相关开发包，运行测试使用普通用户。入口显式注册 Linux 插件，不验证 GUI 应用自动注册。

```sh
bundle=$(mktemp -d)
python3 -B tool/m6/build_sequence_soak.py --platform fixtures
cp build/validation/m6/sequence-fixtures.json "$bundle/"
python3 -B tool/pcm_sequence/decoded_wave.py "$bundle/decoded.json"
PYTHONPATH=tool/pcm_sequence python3 -B -c 'import sys, android_wave; android_wave.reference().astype("<i2").tofile(sys.argv[1])' "$bundle/source.raw"
sh tool/pcm_sequence/build_pulse_kernel.sh "$bundle" 8 600
cp -R example/build/unit_test_assets "$bundle/assets"
engine="$FLUTTER_ROOT/bin/cache/artifacts/engine/linux-arm64"
cp "$engine/flutter_tester" "$engine/icudtl.dat" "$bundle/"
(cd packages/stream_audio_linux/linux && cc -Wall -Wextra -Werror -shared -fPIC \
  pulse.c resample.c decoder.c stream_audio_ogg.c stream_audio_opus.c \
  $(pkg-config --cflags --libs libpulse libavcodec libavutil libswresample opus opusfile ogg) \
  -lpthread -o "$bundle/libstream_audio_linux.so")
tools=tool/pcm_sequence
python3 -B "$tools/linux_wave.py" --headless "$bundle" --suite
python3 -B "$tools/linux_wave.py" --headless "$bundle"
python3 -B "$tools/linux_wave.py" --headless "$bundle" --no-rewinds
python3 -B "$tools/linux_wave.py" --headless "$bundle" --freeze 8 --no-rewinds
python3 -B "$tools/linux_wave.py" --headless "$bundle" --freeze 8
# 三段分别撤销，默认回卷组保留严格判定，已观察到回采失败
python3 -B "$tools/linux_wave.py" --headless "$bundle" --freeze 8 --three --no-rewinds
python3 -B "$tools/linux_wave.py" --headless "$bundle" --freeze 8 --three
python3 -B "$tools/linux_wave.py" --headless "$bundle" --soak 600
python3 -B "$tools/linux_wave.py" --headless "$bundle" --soak 600 --pcm-control
```

轮数与长播请求数在编译时设定，调整时重新生成内核。省略第三个参数跳过长播内核。存在 decoded.json 时还会为同一批编码样本生成 WAVE 和 DECODED。长播输出目录中的 rss.json 校验请求计数、进程、输出、边界和解码器，报告每 30 个请求和末次完成时的 RSS。对照组均为静音。

若 Linux 只负责普通波形采集，使用 `--headless "$bundle" --capture-only`，对照组加 `--no-rewinds`。该模式只检查播放测试和采集是否完成。将目录带回有 SciPy 和 FFmpeg 的宿主，运行 `python3 -B tool/pcm_sequence/linux_wave.py --check "$out"` 验收接缝和整段。若使用归档，先将 decoded.json 和三份解压后的 .s16le 放在同一目录。不要在复算时重新编码样本。

默认回卷的监听检查可能退出 1，查看输出目录内的 freeze.json，分开检查设备消费和监听波形。用 C 探针独立复测和复算已归档样本如下。

```sh
out=$(mktemp -d)
lib="$bundle/libstream_audio_linux.so"
python3 -B "$tools/pulse_native_freeze.py" "$lib" "$out/control" --no-rewinds
PULSE_LOG=4 PULSE_LOG_TIME=1 python3 -B "$tools/pulse_native_freeze.py" "$lib" "$out/trace"
python3 -B "$tools/pulse_rewind.py" "$out/trace" --prefilled
src=tool/m6/results/2026-12-22/linux-arm64/native/trace
gzip -dc "$src/freeze.s16le.gz" > "$out/freeze.s16le"
cp "$src/native.log" "$src/rounds.txt" "$src/server.log" "$out/"
python3 -B "$tools/linux_wave.py" --check "$out"  # 此样本预期退出 1
cmp "$out/freeze.json" "$src/freeze.json"
python3 -B "$tools/pulse_rewind.py" "$out" --prefilled
cmp "$out/rewind.json" "$src/rewind.json"
```

### 两段短 PCM 后等待 Ogg

在带有更新后的 pulse_timeline.c 的探针构建中，为 --waiting-ogg 另加 --slot-trace，并设置 CLIENT_WAITING_CHUNK。按 G 行切分每次打开的输出，只以第一条输出的累计归还帧数判断首段何时完成。该固定样本从 48 kHz 转 44.1 kHz，240 个源帧需至少 221 个目标帧。confirmedUs 从收到前瞻事件算到首次足量的 collect 返回，eventAfterConfirmUs 量到 Dart 测试监听器，requestAfterEventUs 再量到发起创建解码器。eof 是首次调用输出 endInput 的时刻。计时起点与未加 --slot-trace 时略有不同。

使用上面的 macOS 私有空输出环境和生产版动态库。out 下放离线 client，父目录放 libdesktop_sequence.dylib。三条命令独立运行。第一组只核对前瞻位置、输出代次和整段回采。后两组以微秒记录测试侧同时取得恢复确认和前瞻通知后，申请解码器、开流完成、首块到达、提交和确认的时间。仅改变 Ogg 文件内的交付块大小。单输出检查失败时保留代次和时序，不计算连续波形。

```sh
python3 -B tool/pcm_sequence/pulse_production.py "$out" --waiting-ogg
CLIENT_WAITING_CHUNK=317 python3 -B tool/pcm_sequence/pulse_production.py "$out" --waiting-ogg
CLIENT_WAITING_CHUNK=4096 python3 -B tool/pcm_sequence/pulse_production.py "$out" --waiting-ogg
```

加 --slot-server 时使用下节的临时服务端模块，客户端 pulse_timeline.c 编译时打开 SA_REFRESH_TRACE。每档独立启动私有服务，SA_FIRST_OUTPUT_ONLY 只保存第一条输出，重开后的记录不参与归因。保持 PCM 总长和内容不变，将段界前后移动一帧。serverReads 是服务端读取的相对微秒和累计帧，samples 各列为轮询结束微秒、归还帧、缓存读取帧、样本年龄微秒、该轮发起的查询收到回复的微秒及回复读取帧。没有回复时间时忽略末列。

```sh
CLIENT_HEAD_FRAMES=240 CLIENT_WAITING_CHUNK=317 python3 -B tool/pcm_sequence/pulse_production.py "$out" --waiting-ogg --slot-trace --slot-server
CLIENT_HEAD_FRAMES=239 CLIENT_WAITING_CHUNK=317 python3 -B tool/pcm_sequence/pulse_production.py "$out" --waiting-ogg --slot-trace --slot-server
```

上述两条命令增加环境变量 CLIENT_PREPARE_OGG=1，即可在恢复前用同一输出工厂预开一个空的 Ogg 解码连接。只在测试中启用。prepare、prepared 分别为准备开始和空连接打开完成，slot 仍是序列获准申请解码器的时刻，opened 为生产者收到可写流。此对照不能提前写任何编码数据，也不覆盖取消或输出失效。

### 私有空输出的服务端收包计时

仅用于 macOS arm64 上与 Homebrew PulseAudio 17.0_1 配套的临时服务。关闭共享内存和回卷，每个服务只运行一个播放流和一个 monitor，禁止安装到系统模块目录。使用上游 17.0 发布包，SHA-256 为 `053794d6671a3e397d849e478a80b82a63cb9d8ca296bd35b73317bb5ceb87b5`。生成器额外核对 protocol-native.c 和 pstream.c 的散列，只向临时副本添加计时。以下变量 src、pulse、ltdl、work 分别指解压后的 src、临时 PulseAudio 前缀、libtool 的 include 和空临时目录，均使用绝对路径。

```sh
python3 -B tool/pcm_sequence/pulse_protocol_trace.py "$src/pulsecore/protocol-native.c" > "$work/measure.c"
python3 -B tool/pcm_sequence/pulse_protocol_trace.py "$src/pulsecore/pstream.c" > "$work/io.c"
cat > "$work/config.h" <<'EOF'
#define PACKAGE "pulseaudio"
#define PACKAGE_NAME "pulseaudio"
#define PACKAGE_VERSION "17.0"
#define HAVE_SYS_SOCKET_H 1
#define HAVE_NETINET_IN_H 1
#define HAVE_PTHREAD 1
#define HAVE_ARPA_INET_H 1
#define HAVE_SYS_UN_H 1
#define HAVE_CONFIG_H 1
#define HAVE_GCC_ATOMIC_BUILTINS 1
#define HAVE_ATOMIC_BUILTINS 1
#define HAVE_ATOMIC_BUILTINS_MEMORY_MODEL 1
#define OS_IS_DARWIN 1
#define __INCLUDED_FROM_PULSE_AUDIO 1
#define PA_ACCESS_GROUP "pulse-access"
EOF
clang -O2 -dynamiclib -DHAVE_CONFIG_H -I"$work" -I"$src" -I"$src/pulsecore" \
  -I"$ltdl" -I"$pulse/include" "$work/measure.c" "$work/io.c" -L"$pulse/lib" -L"$pulse/lib/pulseaudio" \
  -lpulse -lpulsecommon-17.0 -lpulsecore-17.0 -o "$work/libprotocol-native.dylib"
```

沿用[九段混排](../../docs/VALIDATION.md#linux-九段混排首块到达与服务采样)的客户端源帧与释放探针、私有模块目录和库路径。只在测试命令环境前置临时库。将 passive 换为 active 可在每次写入后追加服务时钟查询。

```sh
DYLD_LIBRARY_PATH="$work:$DYLD_LIBRARY_PATH" SA_RELEASE_TRACE=1 SA_SERVICE_TRACE=passive \
  python3 -B tool/pcm_sequence/pulse_production.py "$out" --codec-trace --cycles --server-trace
```

服务端每个线程最多暂存 65536 个事件，解除连接后才写临时记录。R 记录协议层交付的字节数，Q 和 D 分别记录入队后的写位置和取走后的读位置，U 记录首次进入欠载时的读位置。M 表示主线程收到回采消息，L、T 表示同步查询输出时钟的开始和返回。工具按每次写入的最后一帧匹配接收、入队、取走，时间为相对首个客户端事件的微秒。服务回调与客户端释放由不同线程执行，差值允许为负。服务端时间使用同机墙钟，跨时钟比较需参考 clockSpreadUs。输出取走不等于物理扬声器播放。

H、A、B、E 依次记录音频包头解析、内核可读字节采样、开始读负载和完整读出。P 记录含控制消息的连接字节位置，I、V 在回采消息和播放时钟查询前记录可读查询起止。只在 V 已覆盖 P 的整包末尾时计算 readyBeforeHeaderUs，值为包头解析前整包已可读的最短时间。incompleteUs 为最后一次不完整采样的查询开始时刻，不能将两次采样间隔算成排队时间。

单独编译带 `-DSA_DELAY_PAYLOAD` 的对照库，放入独立工作目录，移除运行命令中的 `--cycles`。在跨过第 22050 个目标帧的包头解析后插入一次 25 ms 等待，X 标出该包。预期严格波形检查失败，仍应检查其余接缝。见[读取阶段对照](../../docs/VALIDATION.md#linux-音频包可读位置与读取时序)。

主线程事件的第四列是该线程累计 CPU 微秒，输出线程不采此值。C、F 记录播放连接的控制回调入口和出口，K 记录排空命令。用 `-DSA_DELAY_DRAIN` 替换上例的延迟宏并去掉 `--cycles` 可在收到 22050 目标帧后的首个排空请求里暂停 25 ms，Y 标记该次注入。避免同时打开两种延迟。控制回调只统计至最后一个音频块，关闭命令可能在返回前写出文件。queries 包含后续查询，比较消息组成用 queriesBeforeLastBlock。

在 macOS 临时模块编译时额外加 `-DSA_THREAD_SAMPLE`，独立线程每次查询本进程协议主线程状态后休眠 1 ms。S 行依次为标识、查询开始微秒、Mach run_state、查询结束微秒。该行第四列不是 CPU 时间。只统计查询起止均在窗口内的样本，maxIntervalUs 包含两端至相邻查询起点的间隔。状态点不代表整个采样间隔。使用 SA_DELAY_DRAIN 校准后，移除该延迟宏并恢复 --cycles 做自然对照。离线 unittest 不设置客户端跟踪环境变量。

独立观测同一播放连接的可读位置时，重新生成 measure.c 和 io.c，编译两者时同时打开 `-DSA_THREAD_SAMPLE -DSA_SAMPLE_SOCKET`。校准组加 SA_DELAY_DRAIN 并去掉 --cycles，正常组去掉延迟宏、使用 --cycles，轮换组再加 --rotate。Z 行记录查询开始时刻、已读偏移与随后查询到的可读字节之和、查询完成时刻。只按已证实的累计位置下限匹配包末，不能用较小值断言整包尚未到达。sampledReadyUs 从查询结束到包头回调，sampleBeforeEmptyUs 为相应欠载时刻减查询结束时刻，正值表示耗尽前已证实整包可读。未采到时不填。

拆分最后一次回收、原生转换和写入的耗时，沿用以上独立线程可读位置采样模块。仅在独立的测试库中使用 SA_FLUSH_TRACE。每条 F 记录带目标帧数和四对单调时钟、线程 CPU 时钟。--flush-trace 会拒绝重复排空、缺少计时、时钟倒序和帧数不符。下例在 probe 目录链接宿主 libdesktop_sequence.dylib，ff 为 FFmpeg 前缀。两种离线准备使用另一份独立的 client.dylib，不写入私有播放设备。三组分别执行并保留各自退出状态。

```sh
probe=$(mktemp -d)
ln -s "$PWD/build/validation/pcm_sequence/libdesktop_sequence.dylib" "$probe/libdesktop_sequence.dylib"
mkdir "$probe/run"
clang -O2 -dynamiclib -Wall -Wextra -Werror -DSA_SOURCE_TRACE -DSA_RELEASE_TRACE -DSA_FLUSH_TRACE \
  -I"$pulse/include" -Ipackages/stream_audio_linux/linux -I"$ff/include" tool/pcm_sequence/pulse_timeline.c \
  -L"$pulse/lib" -L"$ff/lib" -lpulse -lswresample -lavutil -o "$probe/run/libstream_audio_linux.so"
clang -I"$ff/include" -L"$ff/lib" tool/pcm_sequence/pulse_client_tail.c -lswresample -lavutil -o "$probe/run/client"
clang -dynamiclib -DCLIENT_LIBRARY -I"$ff/include" -L"$ff/lib" tool/pcm_sequence/pulse_client_tail.c \
  -lswresample -lavutil -o "$probe/client.dylib"
export CLIENT_LIB="$probe/client.dylib" DYLD_LIBRARY_PATH="$probe/run:$work:$DYLD_LIBRARY_PATH"
export SA_RELEASE_TRACE=1 SA_SERVICE_TRACE=passive
unset SA_FLUSH_WARM
python3 -B tool/pcm_sequence/pulse_production.py "$probe/run" --codec-trace --cycles --server-trace --flush-trace > "$probe/nine.jsonl"
SA_FLUSH_WARM=submit python3 -B tool/pcm_sequence/pulse_production.py "$probe/run" --codec-trace --cycles --server-trace --flush-trace > "$probe/submit.jsonl"
SA_FLUSH_WARM=finish python3 -B tool/pcm_sequence/pulse_production.py "$probe/run" --codec-trace --cycles --server-trace --flush-trace > "$probe/finish.jsonl"
```

用已保存的服务端跟踪和回采窗口离线区分耗尽阶段。relativeToEmptyUs 以同帧的服务端首次欠载为零点，正值表示发生在耗尽之后。finalPoll 只在 EOF 至尾帧写入间能确定唯一一次回收时给出。缺失对应耗尽记录时拒绝归因。

```sh
dir=tool/m6/results/2026-12-23/mac-pulse-tail
python3 -B tool/pcm_sequence/pulse_gap_stages.py "$dir"/socket-sampler/*.jsonl "$dir"/need-order/*.jsonl
```


同时启用 SA_THREAD_SAMPLE 和 SA_DELAY_DRAIN 后，沿用上述私有服务命令，将 `--cycles` 替换为 `--reserve`，再用 `--reserve --fixed-watermark` 对照。前者使用 40、60、120 ms 容量及其同值水位，最后一档使用全部默认值。后者四档容量不变，起播和恢复水位均为 15 ms。drainReserve 统计从注入到控制回调返回，untilRefill 延续至返回后首个新接收包入队前。按输出线程 Q 和 D 的累计目标帧数计算，不含结束时间戳上的事件。缺少注入或后续入队时拒绝给出有效对照。

dispatch 从客户端释放统计到服务端解析包头，afterReady 从首次观测整包可读统计到包头。controlUs 只计控制回调和窗口重叠的时间，包括回调内等待。sampledUs 和 cpuUs 仅覆盖窗内首末样本，cover 为两侧最近样本间的实际时间范围与 CPU 增量，可能比窗口长。没有内部样本时不插值。见[控制消息与线程时间](../../docs/VALIDATION.md#linux-控制消息与线程时间)。

## PulseAudio 冻结位置回采

沿用上节的宿主环境，先运行默认组，再单独运行禁用回卷的对照组。每轮包含普通暂停和撤销后继各一遍，按轮次给暂停额外引入 0 至 9 ms 的偏移。

```sh
python3 -B tool/pcm_sequence/linux_wave.py --freeze 8
python3 -B tool/pcm_sequence/linux_wave.py --freeze 8 --no-rewinds
```

双侧记录可将下例的 freeze/$mode 改为 device-freeze/$mode，选择 default 或 no-rewinds，并在 --check 前执行 `cp "$src/rounds.txt" "$out/"`。该文件指定预期轮数，缺轮、缺少输出记录或次序不符均报错。monitorPassed 表示当前声道的波形检查，device.passed 检查完整帧、游标及排空字节数，passed 要求两者都通过。旧归档只有监听记录。

freeze.json 中 before 和 after 分别是暂停前最后与恢复后最先出现的帧序号，从 1 开始。gapFrames 为 after 减 before 再减 1，正值为跳帧，负值为重播。冻结游标仅撤销时读取。默认组异常仍返回非零。离线复算可将 mode 设为 original、prefix-only、default 或 no-rewinds，只有最后一组预期通过。

```sh
mode=no-rewinds
src=tool/m6/results/2026-12-22/pulse/freeze/$mode
out=$(mktemp -d)
cp "$src/flutter.log" "$out/"
gzip -dc "$src/freeze.s16le.gz" > "$out/freeze.s16le"
python3 -B tool/pcm_sequence/linux_wave.py --check "$out"
cmp "$out/freeze.json" "$src/freeze.json"
```

## 三段撤销回卷复算

Linux ARM64 来宾使用 4 轮 FREEZE 内核，运行 `PULSE_LOG=4 PULSE_LOG_TIME=1 python3 -B tool/pcm_sequence/linux_wave.py --headless "$bundle" --freeze 4 --three`。只保留 PULSE_THREE 标记、空输出起播与暂停请求、实现端输入回卷量和空输出回执。逐声道原始验收失败时，单独复算服务器日志预测的样本序列。three.txt 指定三段，rounds.txt 决定轮数。以下命令从 stream_audio 根目录运行。

```sh
src=tool/m6/results/2026-12-23/linux-arm64/three-rewind
out=$(mktemp -d)
cp "$src/"*.log "$src/"*.txt "$out/"
gzip -dc "$src/freeze.s16le.gz" > "$out/freeze.s16le"
python3 -B tool/pcm_sequence/pulse_freeze.py "$out"  # 预期退出 1
cmp "$out/freeze.json" "$src/freeze.json"
python3 -B tool/pcm_sequence/pulse_rewind.py "$out"
cmp "$out/rewind.json" "$src/rewind.json"
```

## PulseAudio 回卷与长播

沿用私有空输出的宿主环境。默认空输出用 `PULSE_LOG=4 PULSE_LOG_TIME=1 python3 -B tool/pcm_sequence/linux_wave.py --freeze 8` 采集。只存档服务端回卷事件与测试帧标记，不保存连接信息。离线复算时原始波形仍应失败。日志分析仅适用于单独的 48 kHz 单声道编号输入和双声道 48 kHz 空输出，缺事件、帧数矛盾或残差非零均不能通过。

```sh
src=tool/m6/results/2026-12-22/pulse/freeze/rewind
out=$(mktemp -d)
cp "$src/"*.log "$out/"
gzip -dc "$src/freeze.s16le.gz" > "$out/freeze.s16le"
python3 -B tool/pcm_sequence/linux_wave.py --check "$out"  # 预期退出 1
python3 -B tool/pcm_sequence/pulse_rewind.py "$out"
cmp "$out/freeze.json" "$src/freeze.json"
cmp "$out/rewind.json" "$src/rewind.json"
```

宿主长播复用现有桌面解码库与三份独立静音文件。每段 384 ms，最多持有两个请求，每 30 段输出一次 RSS、打开次数、边界数和解码器创建数。第二条测试命令单独启动带 VM 服务的进程，强制 GC 会影响时序。不能用静音夹具验收可听连续性。

```sh
python3 tool/m6/build_sequence_soak.py --platform fixtures
python3 -B tool/pcm_sequence/linux_wave.py --soak 600
python3 -B tool/m6/desktop_sequence_profile.py --pulse
```

macOS 宿主设置 FLUTTER_ROOT，并通过 DYLD_LIBRARY_PATH 加载包含 pulse.c 和 resample.c 的生产版 libstream_audio_linux.so 及依赖。沿用上面的独立文件夹具。加速组只替换设备回执，校验关闭时的目标字节数和零积压。实时组使用固定 44.1 kHz 私有空输出。两组都检查每次 GC 后仅存一份转换器和滤波历史。

```sh
python3 -B tool/m6/desktop_sequence_profile.py --converted
python3 -B tool/m6/desktop_sequence_profile.py --pulse --converted
```

在 macOS 上按相同请求序号读取内核物理占用。off 禁用 VM 服务，service 只启用服务，profile 再对两个 isolate 采集强制 GC 快照。每个窗口 24000 段，连续窗口共享同一进程和输出。--pcm 绕过独立解码。未传 --converted 时按原采样率直接回收。

```sh
xcrun clang -Wall -Werror tool/m6/macos_footprint.c -o build/validation/m6/macos_footprint
probe=tool/m6/desktop_sequence_profile.py
for mode in off service profile; do
  python3 -B "$probe" --converted --observe "$mode" > "build/validation/m6/observe-$mode.jsonl" || exit 1
done
python3 -B "$probe" --observe off --pcm --converted
python3 -B "$probe" --observe off
python3 -B "$probe" --observe off --pcm
python3 -B "$probe" --observe off --windows 4 --pcm
python3 -B "$probe" --observe off --windows 4 --converted
```

仅诊断内存时，在每窗第 12000 段对本次播放子进程读取一次 vmmap 页汇总。附加过程影响时序，不用于连续性判断。

```sh
python3 -B "$probe" --observe off --windows 4 --pcm --zones
python3 -B "$probe" --observe off --windows 20 --pcm --zones
```

在相同 macOS 宿主环境下用 44.1 kHz 私有空输出实时播放 9600 段。关闭 VM 服务和共享内存，避免附加诊断。每 30 段写一行，最后一段仅保留退出前的播放计数及 RSS，避免测试进程退出后读取已复用的 PID。只有 Flutter 成功退出且私有服务正常清理后才写汇总。离线校验会拒绝未完成的日志。

```sh
python3 -B tool/m6/pulse_hour.py > build/validation/m6/pulse-hour.jsonl
python3 -B tool/m6/pulse_hour.py --log build/validation/m6/pulse-hour.jsonl
```

检查带在途刷新和暂停的关闭路径，入口只接入私有空输出。偶数轮主动传入超前的估计值，确保命中刷新分支，奇数轮正常暂停并验证冻结范围。沿用前述 macOS 宿主依赖。

```sh
out=$(mktemp -d)
clang -g -fsanitize=address,undefined -fno-sanitize-recover=all -Wall -Wextra -Werror \
  -I"$(brew --prefix pulseaudio)/include" -Ipackages/stream_audio_linux/linux \
  tool/pcm_sequence/pulse_close.c -L"$(brew --prefix pulseaudio)/lib" -lpulse -o "$out/close"
python3 -B tool/pcm_sequence/linux_wave.py --close-probe "$out/close"
```

### 空输出首次写入对照

沿用控制测试的 libpulse 及动态库环境，运行 `python3 -B tool/pcm_sequence/pulse_startup.py "$out/libstream_audio_linux.so"`。每个测点使用不同私有空输出，不接 monitor。首次归还从原生写入前开始计时，总耗时含建连或 pacat 进程启动。以 `linux_wave.py --soak 6 --pcm-control` 和 `linux_wave.py --soak 6` 复核请求耗时。最多 12 段时输出逐段相对时间，大于 12 段只输出采样。等长 PCM 使用每段 18432 帧的静音，不创建解码器。

### 长播物理占用与连续波形

在上述 macOS 宿主环境中编译两个采样工具。前两组分别启动独立测试进程，各 2400 段，建议同时运行以观察同机负载。第三组只运行原生 C 输出，分别以 5 与 20 ms 为请求休眠时间，实际轮询间隔受调度影响。三个命令都输出结果目录。每组私有空输出均单独建连，不接用户设备。

```sh
bin=$(mktemp -d)
clang -Wall -Werror tool/m6/macos_footprint.c -o "$bin/fp"
clang -O2 -Wall -Wextra -Werror -Ipackages/stream_audio_linux/linux \
  -I"$(brew --prefix pulseaudio)/include" -L"$(brew --prefix pulseaudio)/lib" \
  tool/pcm_sequence/pulse_memory_macos.c -lpulse -o "$bin/native"
python3 -B tool/pcm_sequence/linux_wave.py --soak 2400 --footprint "$bin/fp"
python3 -B tool/pcm_sequence/linux_wave.py --soak 2400 --pcm-control --footprint "$bin/fp"
python3 -B tool/pcm_sequence/linux_wave.py --native-memory "$bin/native"
python3 -B tool/pcm_sequence/pulse_memory_report.py tool/m6/results/2026-12-22/pulse/paired
```

复算时分别将两组 flutter.log 与 usage.txt 放入报告根目录的 mixed、pcm 子目录。原生两份 cycle CSV 放在报告根目录。usage.txt 由 ps 的进程运行时间、累计 CPU 时间、RSS KiB 与 proc_pid_rusage 的物理占用字节数组成。取第 5 至 10、10 至 15 分钟两个窗口，不外推小时斜率。pendingPolls 是读到在途刷新操作的轮询次数，不等于在途操作个数。cpuTicks 为宿主原生计数。新入口按第一份进度里测试进程的 PID 采样，首批实测用相同两个工具独立采样。

带非静音信号的检查单独运行，依赖 FFmpeg、NumPy、SciPy。先执行 `python3 -B tool/pcm_sequence/pulse_signal.py 6`，长播用 `python3 -B tool/pcm_sequence/pulse_signal.py 9600 --footprint "$bin/fp"`。每种编码按 48 kHz 单声道产生一份独立文件，FFmpeg 单独解码为 18432 帧。按 MP3、ADTS、Ogg Opus 反复轮换，每个请求重新解码。仅该录音对照禁用空输出回卷，连续读取双声道 monitor，首次定位后禁止逐段重对齐。信号内每声道最多允许 1 个 s16 量化单位差异，前后必须静音。保留编码夹具、资源记录和偏差统计，不写整段录音。任何超差、末尾覆盖不足或测试进程失败均不能通过。

同一脚本的 `capture_timeline(out, timeline, play)` 可用于调用方已启动的私有服务。首个回采块抵达后调用一次 play，播放结束后继续采集至少 200 ms。调用方检查返回报告的 passed 并保存结果。独立入口无需安装 TtsFlow。

小时组复算运行 `python3 -B tool/pcm_sequence/pulse_memory_report.py tool/m6/results/2026-12-22/pulse/signal9600`。保留首次定位后的在线比较结果，复算不重新生成回采。采样时长兼容 ps 跨小时的 HH:MM:SS，CPU 时间允许分钟与小数秒。相邻采样间隔或末条采样距最后进度超过 15 秒都会拒绝报告。

资源复算由 `resource_samples` 校验采样时间、CPU 计数和正数内存读数，再由 `memory_windows` 统计完整时间窗。TtsFlow 的联调脚本复用这两步，单独验证请求进度，不依赖后端探针的解码器和边界计数。两组播放入口和验收范围仍分别记录。

### 进程计数与缺帧周期对照

从仓库根目录复算 macOS 的 33 段混合文件诊断记录。输入为同一轮节点标签、回调墙钟和外部进程计数，三组归档均位于 results/2026-12-22 下。late-start 原样记录为 invalid，缺少完整播放期不能计入。测试还会比对记录清单、两种窗口与内容缺失的交集和差集。

```sh
root=tool/m6/results/2026-12-22
python3 -B tool/m6/render_activity.py "$root" | cmp - "$root/render-activity.json"
python3 -B -m unittest discover -s tool/m6 -p 'test_*.py'
```

周期编号从零开始，48 kHz 下每个周期 512 帧。按每块最后一个源帧归属的周期，从 PCM_RENDER 回调入口墙钟减去该周期的标称时长偏移，取本进程中位数为原点。比较用六分之一微秒的整数，避免中位数和周期时长取整。没有直接比较节点 hostTime 与墙钟。missing 为节点标签缺失的周期，pause 为主动暂停调用前后覆盖的标称周期。

只选择用户态计数不变至少 10667 µs 的区间，原有进程观察报告仍用 20 ms。inside 从首次相同读数的读取结束至末次相同读数的读取开始，outer 扩至前一次不同读数的读取开始和下一次不同读数的读取结束。两端均含。相邻读取结束时间相差超过 5 ms 时打断区间，缺少两侧计数推进证据时拒绝外推。afterLast 单列晚于最后一个外侧窗口的缺失周期及其相对时间，使用中位相位和最早相位各算一次。结果仅用于定位，见[反例与适用范围](../../docs/VALIDATION.md#进程计数与缺帧周期对照)。

#### 短请求逐接缝核对

沿用上文短片段节点时钟构建和三进程命令。完成后逐目录分析，例如

```sh
python3 -B tool/m6/short_joins.py build/validation/short-node-9600/*/
python3 -B -m unittest discover -s tool/m6 -p test_short_joins.py
```

仅适用于 macOS 48 kHz 等长独立请求、完整节点标签及渲染计时。读取原始或 gzip 日志。脚本沿用 correlate 校验排空、回调顺序和标签，遇到缺失标签、未观测时段、段内静音或无法按请求边界切开的渲染块会拒绝给出接缝归因。分析成功只表示可对齐。连续性仍按 run_short_sequence.py 及各进程退出码判定。

- 每个接缝取前一请求末块回调入口和后继首块调度入口，不能用段内相邻块代替。relativeUs 为后者减前者。负值只代表先进入调度调用。reported 按耗尽内容位置匹配，静音数来自节点样本。
- 首个接缝之后，callbackWindowUs 是前两个请求末块回调入口的间隔。previousCallbackToSubmitUs 从较早的回调入口计至后继调度入口，包含通知、准入、生产和队列等待。
- 开启 SHORT_SEQUENCE_TIMING 和 SEQUENCE_RENDER_TIMING 时另记 PCM_SUBMIT，字段为块起始内容帧和调度返回时的墙钟微秒。returnRelativeUs 也相对前段末块回调入口，submitDurationUs 是调用耗时。旧日志整组缺少返回记录时 scheduleReturns 为 false，部分缺失或重复会报错。回调入口不代表设备渲染截止时间。

#### 接缝附近延迟首写

仅用于上述静音节点构建。每路 630 段，每隔三段延迟下一请求的首写，依次等待 7、8、9、10 ms，循环 52 次。第 4 至 625 段中共 208 次触发。和 SEQUENCE_LONG_SUPPLY 互斥。原有连续性门槛不变，观察到耗尽或静音时保留非零退出码和原日志。

```sh
python3 -B tool/m6/build_sequence_soak.py --short --timing --render --node-clock --requests 630
SEQUENCE_FIXED_SUPPLY=1 SEQUENCE_EDGE_SUPPLY=1 SEQUENCE_WINDOW=default python3 -B tool/m6/run_short_sequence.py build/validation/edge-12 --ms 12 --parallel --monitor --stagger --pipes
python3 -B tool/m6/short_joins.py build/validation/edge-12/*/
```

按段号匹配实际首写等待和前一段末帧。edge.delays 中 silent 是该档静音次数，unreported 是未匹配到应用耗尽事件的次数。returnedBefore 表示静音接缝处的调度返回早于前段末块回调入口，crossed 表示调度跨过该入口。另计未注入接缝的静音。每条 silent 记录中，callbackToQueueUs 从前段末块回调入口量至该回调在串行队列开始处理，returnRelativeToQueueUs 为后继调度返回时刻减去处理开始时刻。负值说明队列开始处理回调时后继已提交。

#### 短请求首写分段计时

在接缝附近延迟首写的构建命令上添加 --blocks --opening，仍须使用 --requests 630 和 SEQUENCE_EDGE_SUPPLY=1。供应延迟结束和实际调用 write 前各读一次墙钟，等 endInput 返回后才写出 supply 日志。旧日志仅有等待结束时刻，不能把它当作首写时间。

short_joins.py 的 supplyPath 按首个到达或晚于上一请求末块回调的观测点分类。waitEnd 是延迟结束，write 是调用首写前，native 是原生写入入口，worker 是解码队列开始处理，ready 是首块就绪，main 是主队列收到首块，read 是读取解码窗口，admit 是 PCM 接纳，schedule 是节点调度入口。beforeCallback 表示最后一个观测点仍在回调之前。PCM 只记录 waitEnd、write 和 schedule。elapsedToStageUs 统计相邻观测点之间的时长，包含线程调度和诊断开销。先按节点标签判断静音，再独立核对回调时刻。

若出现段内静音，逐接缝分析拒绝输出该路的接缝结论。查阅 timing.json 的 node.outsideGaps 和对应 PCM_RENDER 区间，按源帧号与段长取余定位段内偏移。用 SEQUENCE_DEFER_PAUSE=3 sh tool/pcm_sequence/check_macos.sh --freeze warmPair12 核对 8 ms 补写后接 12 ms 时第二段的实际提交长度及回采。

### 冻结前已读完整批 PCM

在上述私有 PulseAudio 环境使用当前 pulse.c 编译的动态库。原生探针限定在独立空输出，检查有无排空回执时的冻结前缀。序列测试沿用客户端转换器工具目录，含 client、client.dylib，动态库路径中放待测 libstream_audio_linux.so。停顿只在第一代转换器提交首段后注入，后继仅一帧，未封口。

```sh
python3 -B tool/pcm_sequence/pulse_freeze_edge.py "$out/libstream_audio_linux.so"
SA_SEQUENCE_DISABLE_SHM=1 python3 -B tool/pcm_sequence/pulse_client_sequence.py "$out" --freeze-edge
```

cursorMatchesStall 要求冻结游标落在停顿时刻已提交的目标帧末端。仍须同时核对实际提交的前后段、暂停区间为纯静音以及去除该区间后的完整参考，不允许只用 joinedExact 验收。

要控制回调先后，在同一环境使用单连接探针。它包含 pulse.c，编译时无需另加生产源文件。

```sh
clang -O2 -dynamiclib -Wall -Wextra -Werror -I"$pulse/include" -Ipackages/stream_audio_linux/linux tool/pcm_sequence/pulse_resume_probe.c -L"$pulse/lib" -lpulse -o "$out/probe.dylib"
for delay in 25 350; do
  python3 -B tool/pcm_sequence/pulse_freeze_edge.py "$out/probe.dylib" --callback-ms "$delay"
done
python3 -B tool/pcm_sequence/pulse_suspend.py "$out/probe.dylib" --freeze-wait
```

服务端对照另用 pulse_protocol_trace.py 生成的私有协议模块。分别以 -DSA_DELAY_EMPTY_DRAIN_MS=25 和 350 编译，在对应模块环境用生产库运行 pulse_freeze_edge.py，传入相同数值的 --delay-ms。该参数只校验服务端记录，不负责注入延迟。

### 两段裸 PCM 后提前解码

沿用生产库与私有空输出环境。不要同时启用预开空连接的探针。分别记录九组基线与九组提前解码，保留重开和静音导致的非零退出码。

```sh
for enabled in 0 1; do
  for head in 239 240 241; do
    CLIENT_PREFETCH_DECODER=$enabled CLIENT_HEAD_FRAMES=$head CLIENT_WAITING_CHUNK=317 python3 -B tool/pcm_sequence/pulse_production.py "$out" --waiting-ogg > "$out/decoder-$enabled-$head.jsonl" || echo "failed $enabled $head" >&2
  done
done
```
