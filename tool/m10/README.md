# M10 输出路由验证

当前状态（2026-12-19）：Android、iOS、macOS 原生 PCM 四状态注入已通过。macOS、Windows 和 Linux 默认输出接入已验证，其他独立通知通道的真实接入仍待验收。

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
没有采样率变化信号时，仅改变设备 ID 就必须触发一次失效；同 ID 通知不失效。
另检查初始化／注册／读取失败、撤销监听、晚到回调和对象释放。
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

iOS 使用原有通知入口，另保留 `notifications_test.dart` 的多流覆盖。Android 和 macOS 示例通过反射定位唯一活动 PCM 输出，
私有字段重命名时需同步更新测试宿主。不要将注入结果计入物理切换报告。见[验证记录](../../docs/VALIDATION.md#m10-原生路由注入)。
仓库当前没有 GitHub Actions 工作流，上述为可接入 PR 检查的命令，未声称已配置 CI。

## Linux

使用独立的 [PipeWire 测试服务](../m6/README.md#linux-pipewire-与性能采样) 或 [PulseAudio](../../docs/VALIDATION.md#linux)。
在 example 目录运行 `xvfb-run -a flutter test -d linux integration_test/windows_route_test.dart -r expanded`。
看到 `LINUX_SWITCH_READY` 后在同一服务运行 `pactl set-default-sink sa2`，测试结束后恢复 sa1。

## Windows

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
