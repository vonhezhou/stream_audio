# M10 输出路由验证

当前状态（2026-12-21）：Android、iOS、macOS 原生 PCM 四状态注入已通过。Windows 和 Linux 默认输出接入已验证，macOS 默认输出注册间隙修复后待复验，其他独立通知通道的真实接入仍待验收。

## 日常回归与接入验证

路由测试分为两部分：事件到达后的处理持续自动回归；真实物理切换只用于系统通知通道的接入验收。
每个独立通道选择一种代表性真实切换即可，不要求穷举设备或重复完整硬件矩阵。
已验收且接入实现未变时，仅在相关bug出现后针对性复测；新增通道或改变接入实现按新的接入验收处理。
物理切换不纳入常规测试、PR或发布流程，日常运行下方注入／契约／API边界回归。
不安装虚拟音频驱动，也不要求 GitHub 托管 runner 有多个输出。

仓库根目录执行：

```sh
# 任意 Flutter 测试环境：Dart 四状态的路由失败、等待写入解除、终态去重与代际隔离。
flutter test packages/stream_audio/test/route_contract_test.dart

# macOS + Xcode 命令行工具：CoreAudio 监听契约，无需 Flutter 或可用音频设备。
python3 tool/m10/check_default_output.py
```

原生检查直接编译生产 `DefaultOutputObserver`，仅替换 CoreAudio API 边界。
要求注册系统对象的 `kAudioHardwarePropertyDefaultOutputDevice`，在没有引擎配置通知、
没有采样率变化信号时，仅改变设备 ID 就必须触发一次失效；同 ID 且格式未变时不失效。
独立注入同一设备的标称采样率变化与输出流声道数变化，检查重复通知、重开、注册期间变化、格式读取失败及部分订阅不可用。另在拒绝订阅时注入注册期间的采样率变化，以及其他通知到达时输出声道从 [2] 变为 [1, 1] 的情况。后者总声道数不变，需逐流比较。
macOS 的 --engine 预排两段各 25 ms 的静音，在播放开始后模拟无通知的采样率变化。出现变化时首个正进度只能出现在 routeChanged 终态，稳定对照则应依次报告两段位置并完成。见[段末复核](../../docs/VALIDATION.md#macos-共享段末的格式复核)。

macOS 的 --engine 还会在 50 ms 静音排空期间模拟驱动拒绝订阅采样率。检查变化后只发一次 routeChanged，重开后格式稳定时正常完成，变化组复读采样率后立即失败，稳定组还要复读声道布局。见[短流排空记录](../../docs/VALIDATION.md#macos-短流排空时的格式复核)。

在 macOS 运行 `sh tool/pcm_sequence/check_macos.sh --engine` 和 `sh tool/pcm_sequence/check_macos.sh --recovery`，分别检查未收到属性通知时，节点启动前和段末等待中调度后继前的格式变化。两个探针用真实引擎，只有 CoreAudio 属性访问由 FakeProperties 替换。完整订阅不触发周期补查。显式恢复命令在重排缓冲前复核设备和格式，覆盖拒绝订阅和订阅成功但通知尚未到达两种情况。见[恢复命令与格式通知的顺序](../../docs/VALIDATION.md#macos-恢复命令先于格式通知)。--recovery 的 queuedRate 与 expiredRate 在完整订阅后暂扣通知，分别核对等待期间与到期后自动续播。stableRate 用相同的两段输入验证设备未变时只查一次采样率和声道布局。见[自动续播回归](../../docs/VALIDATION.md#macos-自动续播先于格式通知)。引擎探针另在 24 kHz 单声道持续播放时注入设备标称采样率变化，等待唯一一次 routeChanged、在途写入取消和资源释放。check_default_output.py 用可控时钟检查 1000 ms 周期、积压不追补、未订阅属性暂时不可读与恢复后重新计时。

首次读取暂时失败的格式会在后续检查时重新获取，首次读到有效值后补订阅并复读。可控时钟检查覆盖补订阅成功后停止轮询、补订阅失败后识别静默变化，以及补订阅期间声道布局变化。初始明确返回未知属性时不轮询。引擎探针第二轮让采样率在恢复前才可读，检查随后持续播放时的失效与积压写入解除。

运行 `OFFLINE_REFILL=0 OFFLINE_END_ROUTE=1 sh tool/pcm_sequence/check_macos.sh --offline` 验证[完整订阅下的段末与排空](../../docs/VALIDATION.md#macos-段末确认先于设备通知)。排空用例由探针注入最后的播放确认。

运行 `OFFLINE_REFILL=0 OFFLINE_FIRST_PLAY=1 sh tool/pcm_sequence/check_macos.sh --offline`，在手动渲染模式下推迟设备通知，核对[首次播放前的路由复核](../../docs/VALIDATION.md#macos-首播先于设备通知)。

使用 `python3 tool/m10/check_default_output.py --system` 可追加本机默认输出契约检查。该模式要求可读且支持两类属性订阅的设备，核对读取、注册、撤销和未知设备查询错误，不写系统属性，不模拟硬件切换。
另检查初始化、注册及注册后复读失败，首次读取至注册之间静默换设备时拒绝开流，撤销监听、重开后旧回调隔离和对象释放。
这能防止将默认输出监听退化为只依赖引擎通知；不验证操作系统实际发出回调。
Dart 四状态测试验证跨平台公共层，不能据此宣称三平台原生缓冲清理均已验证。
路由契约独立于通用 `player_test.dart`；两者只共享 `test/support/player_test_support.dart` 的平台替身与辅助函数。
原生 PCM 四状态回归在 example 目录执行，使用 Debug 宿主和可用音频输出，无需物理切换。
将设备 ID 替换为本机 `flutter devices` 列出的模拟器 ID。

```sh
cd example
flutter test --no-pub -d macos integration_test/route_contract_test.dart -r expanded
flutter test --no-pub -d "$IOS_SIMULATOR_ID" integration_test/route_contract_test.dart -r expanded
flutter test --no-pub -d "$ANDROID_EMULATOR_ID" integration_test/route_contract_test.dart -r expanded
```

在 example/android 下执行 `./gradlew :stream_audio_android:testDebugUnitTest --tests '*OutputRouteTest'`，验证设备迟到、设备丢失、未选路时的空通知、暂停后重启补查、恢复瞬间同值通知后首次推进的设备变化、稳定设备停止查询和跨 32 位回绕的查询上限。播放头使用扩展后的累计帧数。单测输入模拟设备读数，不要求模拟器碰巧延迟选路。

Android 在四个注入场景之外还验证首次路由通知缺失、共享段末和直接排空时的设备不一致。Debug 宿主仅移除该测试轨道的监听，并清空测试基线。真实 AudioTrack 起播后核对读到的设备与生产代码保存的 ID 一致，暂停后替换基线再恢复，验证无需另发通知也会处理设备变化。此用例要求模拟器能报告播放中的设备 ID，不会调整系统默认设备。

在 example 下用 `flutter test --no-pub -d "$ANDROID_EMULATOR_ID" integration_test/route_contract_test.dart --plain-name 'Android frozen reply'` 验证[冻结取样后的路由失效](../../docs/VALIDATION.md#android-冻结取样后的路由失效)。仅调试宿主在主线程等待输出线程完成对照或注入，生产路径不等待这个同步点。

在 example 下用 `flutter test --no-pub -d "$ANDROID_EMULATOR_ID" integration_test/decoded_sequence_test.dart --plain-name 'Android route loss'` 对照撤销前无通知变化与冻结期间通知。macOS 在仓库根目录用 `sh tool/pcm_sequence/check_macos.sh --recovery` 检查冻结前的默认设备、采样率和读取失败。freezeRateRead 验证已有采样率基线、订阅被拒且冻结时暂不可读，必须同时拒绝游标和清空旧缓冲。见[撤销前复核输出路由](../../docs/VALIDATION.md#撤销前复核输出路由)。

段末与排空测试使用 `probeRouteBaseline` 的 `stalePlaying` 操作。等待真实播放头推进，校验读取的设备 ID 等于已记录的基线，再移除该测试轨的监听并把基线改为 -1。共享输出预排 750 ms 和 250 ms 两段，两段都应失败。直接播放 750 ms，在输入封口后应收到 routeChanged。见[模拟器记录](../../docs/VALIDATION.md#android-共享段末和排空时的路由复核)。

iOS 使用原有通知入口，另保留 `notifications_test.dart` 的多流覆盖。Android 和 macOS 示例通过反射定位唯一活动 PCM 输出，
同一会话还可能有独立解码连接，因此仅按持有 AudioTrack 或 AVAudioEngine 的输出计数。私有字段重命名时需同步更新测试宿主。
共享输出的路由注入可在 example 运行 flutter test --no-pub -d "$DEVICE" integration_test/decoded_sequence_test.dart --name "route loss"。iOS 去掉 --name 过滤可同时覆盖 interruptionBegan、servicesLost 和 servicesReset。通知发出前已有两个请求共享输出，第三个请求正等待名额。不要将注入结果计入物理切换报告。见[验证记录](../../docs/VALIDATION.md#m10-原生路由注入)。
仓库当前没有 GitHub Actions 工作流，上述为可接入 PR 检查的命令，未声称已配置 CI。

### Apple 引擎隔离

下方两条 --freeze-notification 命令还会检查[播放回调与失效通知](../../docs/VALIDATION.md#apple-播放回调与失效通知)。探针在 20 ms 静音内容后排入额外一帧静音，用其播放回调确定注入顺序。只有探针会等待这一帧。

用 `sh tool/pcm_sequence/check_macos.sh --freeze-notification` 和 `SIMULATOR_UDID=<模拟器 UUID> sh tool/pcm_sequence/check_ios.sh --freeze-notification` 检查[冻结回复前的通知](../../docs/VALIDATION.md#apple-冻结回复前的通知)。探针在暂停预排并阻塞写入时控制通知与取样的先后，主线程在两组中都尚未交付游标。测试不改变系统默认设备或音频会话策略。

在仓库根目录执行 `sh tool/pcm_sequence/check_macos.sh --engine` 和 `SIMULATOR_UDID=<模拟器 UUID> sh tool/pcm_sequence/check_ios.sh --engine`。探针仅在测试构建中拼接到 PcmOutput。两个并存的 24 kHz 单声道输出中，向有阻塞写入的引擎连续投递两次配置变化。旧输出清理后新建 48 kHz 双声道输出，再次向旧引擎投递迟到通知。验证阻塞取消、唯一失败、原生释放及其他两个输出的正常排空。合成通知不能证明硬件切换触发了通知。

两个脚本均执行两遍引擎探针，第一次在 engine.start 返回后投递启动事件，第二次通过 `--connected` 在 engine.connect 返回后、启动前投递。第 4 个输出应在控制队列处理通知后释放引擎和观察者。iOS 还检查第 5 至 9 个输出的会话通知及恢复。任一轮失败均返回非零状态。

第 10 个输出在相应时点投递引擎变化，iOS 还投递媒体服务重置，随后在 open 的 do 块内抛出探针异常。等控制队列处理此前的通知，再检查主队列上仅返回一次 nativeFailure，未发出快照，监听和引擎引用均已清理。第 11 个输出按 48 kHz 双声道播完 50 ms。该探针不要求系统实际拒绝启动。

在 example 目录补测 macOS 的 Flutter 插件时，每个文件独立启动宿主，避免同一命令切换文件时第二个宿主无法建立调试连接。

```sh
flutter test --no-pub -d macos integration_test/route_contract_test.dart -r expanded
flutter test --no-pub -d macos integration_test/decoded_sequence_test.dart -r expanded
```

## Linux

使用独立的 [PipeWire 测试服务](../m6/README.md#linux-pipewire-与性能采样) 或 [PulseAudio](../../docs/VALIDATION.md#linux)。
在 example 目录运行 `xvfb-run -a flutter test -d linux integration_test/windows_route_test.dart -r expanded`。
看到 `LINUX_SWITCH_READY` 后在同一服务运行 `pactl set-default-sink sa2`，测试结束后恢复 sa1。

## Windows

在 macOS 仓库根目录执行 `sh tool/m10/check_windows_freeze.sh`。脚本在临时目录编译两个 DLL 名称对应的设备桩，运行独立 Dart 可执行文件，检查播放中和暂停预排时的三类待处理错误、稳定游标和旧代隔离。需要 clang、Dart 和已解析的工作区依赖。另含 27 组[命令、开流与背压对照](../../docs/VALIDATION.md#windows-命令前的待处理失效)。同一脚本另用八组[驱动归还对照](../../docs/VALIDATION.md#windows-归还缓冲时的待处理失效)核对共享段末与直接排空。见[实测范围](../../docs/VALIDATION.md#windows-冻结时的待处理失效)。Windows 原生构建须同时更新 stream_audio_route.dll，确认导出 sa_route_reason。

单测用输出替身覆盖四种播放状态、阻塞写入、终态和代际。原生测试直接调用生产 COM 回调，
覆盖角色及端点过滤、重复事件和六种会话断开原因。在 VS x64 Native Tools 命令行从仓库根目录运行：

```bat
flutter test packages/stream_audio_windows/test
cl /nologo /std:c++17 /utf-8 /W4 /EHsc packages\stream_audio_windows\test\route_test.cpp ole32.lib /Fe:build\route_test.exe /Fo:build\route_test.obj
build\route_test.exe
```

接入专项需要两个可用的播放端点。先记录当前默认输出，在 example 目录执行
`flutter test integration_test/windows_route_test.dart -d windows -r expanded`，
出现 `WINDOWS_SWITCH_READY` 后在 Windows 中切换默认播放设备，结束后恢复原设置。
测试检查暂停中阻塞的写入与旧流均收到 routeChanged、缓冲清空以及同一 player 重开。
该测试不自行改动系统设置。实测范围见 [Windows 记录](../../docs/VALIDATION.md#windows-parity)。

### Windows 连续解码路由切换

在 example 目录运行以下专项。需要两个可用的 Windows 播放端点，可以使用两个独立虚拟端点。记录原默认播放端点，启动后等待输出 `WINDOWS_DECODED_SWITCH_READY`，再于 30 秒内切换默认播放端点（eRender / eConsole），结束后恢复原设置。仅切换通信角色不会触发此用例。测试入口不修改系统设置。

```powershell
flutter test --no-pub -d windows --dart-define=WINDOWS_DECODED_SWITCH=true integration_test/decoded_sequence_test.dart --plain-name "route loss reaches an unsealed Ogg successor" -r expanded
```

第一个独立 Ogg 已封口，第二个 Ogg 按 997 字节送入，使用 8192 字节输入容量。等待第二路 PCM 提交和写入受阻后再提示切换。检查旧输出的两个请求及受阻写入均报告 routeChanged，终态缓冲清零。随后同一序列重开第三个 Ogg，要求播放 300 ms、输出代次为 1 和 2、解码器总数为 3。记录切换前后的端点、提示时接收字节数和最终测试结果。未设置编译开关时，Windows 常规套件不等待切换。

## 真实回调接入专项

当前入口覆盖 macOS 的 playing / paused / buffering / draining，
用于真实默认输出设备切换，例如 Mac mini 内置扬声器 ↔ 显示器音频输出。
显示器切换不能替代有线耳机或蓝牙连接／断开，移动平台仍待单独验收。

在 `example` 目录运行，每轮指定状态和真实切换方向：

```sh
M10_RESULT_FILE=macos-playing-mini-to-display flutter drive -d macos \
  --driver=test_driver/route_driver.dart \
  --target=integration_test/macos_route_test.dart \
  --dart-define=M10_PHASE=playing \
  --dart-define='M10_TRANSITION=Mac mini speaker to Xiaomi display speaker'
```

`M10_PHASE` 支持 playing、paused、buffering、draining，每次运行一项。
在启动前选择切换起点，看到 `M10_READY` 或应用提示后再切换默认输出。
排空场景有界预供60秒PCM，必须在旧流自然完成前切换；其他状态最多等待90秒。
每轮可交换方向；四状态×双向保留为可选扩展诊断，不是接入验收或常规回归的必跑矩阵。
`M10_TRANSITION` 只记录操作者描述，不作为实际切换的证据。

DEBUG 宿主独立监听 CoreAudio 默认输出设备，保留前后 deviceId、采样率、读取状态和单调时钟；
只接受 READY 之后非注入且设备ID确实改变的事件。观察者覆盖旧流终止与新流恢复，收尾撤销。
测试要求失败前状态符合本轮目标、旧流单次 failed/routeChanged、缓冲归零、暂停等待写入解除，
随后同一 player 新建输出并精确播放300ms，旧流位置不再前进、终态不重复。
不自动重放旧缓冲，生产会话策略保持 external。

原始日志保留 `M10_READY`、`M10_RESULT`；driver 在通过和失败时均写入
`build/validation/m10/<M10_RESULT_FILE>.json`。每次使用独立文件名，保留失败轮次。
启动或构建阶段失败时可能没有JSON，需保留命令日志。
硬件验证后将结果归档至 `tool/m10/results/<date>/` 并更新 VALIDATION。
没有真实设备事件、仅构建通过或注入通知均不计作物理路由验收。

原有 `integration_test/route_test.dart` 单状态耳机断开入口保留，作为可选硬件专项。
未验证的设备兼容性单独记录，不阻止不依赖该硬件的处理逻辑回归。


## 2026-10-28 结果

macOS27.0.1、Mac mini扬声器 ↔ Mi Monitor，两端均48kHz，四状态双向8/8通过。
首轮暴露仅监听引擎配置通知无法检测此次默认设备变化，已补生产CoreAudio监听。
[原始报告](results/2026-10-28/macos-output-switch.json)包含修复前超时失败及修复后全部通过轮次。
通过范围不包括耳机、蓝牙、移动平台、采样率／声道变化和声学质量。
若当前SDK镜像缺少引擎产物，仅为本轮设置 `FLUTTER_STORAGE_BASE_URL=https://storage.googleapis.com`；
本轮最终复用已缓存完整的同版本Flutter3.47.8，未修改全局SDK配置。

### macOS 段末路由计时

在仓库根目录执行以下命令。编译一次后复用二进制，避免并发覆盖构建副本。输出在主混音器静音，采集播放器节点，仅需本机 CoreAudio 支持两个格式监听。省略 --long 时每路 300 段，加入 --fake 使用属性桩。见[测量口径与对照结果](../../docs/VALIDATION.md#macos-段末路由复核与短段补写)。

```sh
set -e
out=build/validation/pcm_sequence/route-timing
mkdir -p "$out"
sh tool/pcm_sequence/check_macos.sh --route-timing --fake > "$out/control.log"
"$out/probe" --long > "$out/a.log" & a=$!
"$out/probe" --long > "$out/b.log" & b=$!
"$out/probe" --long > "$out/c.log" & c=$!
failed=0
for pid in "$a" "$b" "$c"; do wait "$pid" || failed=1; done
python3 -B tool/pcm_sequence/route_timing.py "$out/control.log" "$out/a.log" "$out/b.log" "$out/c.log"
test "$failed" = 0
```

系统属性组的 [分项时钟](../../docs/VALIDATION.md#macos-段末四项属性调用计时) 在原始记录中以纳秒为单位。deviceNs、rateNs、sizeNs、layoutNs 均包含在 checkNs 内，不能再次加到总耗时中。分析脚本同时兼容旧版四列与五列记录。atPeakNs 对应复核开始至后继提交返回总耗时最大的那一行，checksAbove2msByLongestPart 只按复核耗时筛选。运行 `cd tool/pcm_sequence && python3 -B -m unittest test_route_timing.py` 检查计时一致性与缺失波形记录的判定。
