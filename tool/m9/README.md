# M9 音频中断自动化

独立辅助 App 在真机上占用并释放系统音频会话／焦点，电脑脚本等待测试进入目标状态后
启动辅助 App，收集系统事件与测试结果。默认覆盖 playing、paused、buffering、draining。
iOS 真机结果标记为 `system-competition`、Android 为 `system-focus`；iOS 模拟器须显式传入
`--simulator`，结果为 `simulator-competition`。模拟器竞争、真机竞争、通知注入及真实来电分别归档。

## 真机自动化

在仓库根目录执行。设备须已解锁、信任电脑并允许开发安装；iOS 需有效开发签名。
先构建辅助 App，再运行测试，后续可重复使用辅助 App 产物。
`flutter`、`adb` 须位于 PATH，或用 `--flutter <path>`、`--adb <sdk>/platform-tools/adb` 指定。

```sh
# iOS：team 为本机 Apple Development 证书对应的 Team ID。
python3 tool/m9/ios/build.py --device <iphone-id> --team <team-id>
python3 tool/m9/run.py --platform ios --device <iphone-id> --team <team-id> \
  --helper-app build/m9/ios-helper/products/Debug-iphoneos/Interrupter.app

# Android：使用 example 已有的 Gradle wrapper，需 Android SDK 和 JDK。
bash tool/m9/android/build.sh
python3 tool/m9/run.py --platform android --device <android-serial> \
  --helper-app tool/m9/android/app/build/outputs/apk/debug/app-debug.apk
```

`--phase playing|paused|buffering|draining` 仅运行指定状态；默认 `all`。
`--team` 为可选的 iOS 本轮签名覆盖，与辅助 App 使用同一开发团队；未传时沿用现有配置。
脚本仅通过本轮 `signing.xcconfig` 和 Flutter 子进程环境传入，不修改工程或全局 Flutter 设置。
Android 辅助 App 需要 API 26+，默认另覆盖 `--focus transient|permanent` 两种焦点，合计八项；iOS 四项。
详细参数可用 `python3 tool/m9/run.py --help` 查看。
结果默认写入 `build/validation/m9/<timestamp>/`，可用 `--output <directory>` 指定。
每轮保留 Flutter、辅助 App、命令输出与结构化结果，汇总为 `summary.json`；
任何构建、安装、系统事件、恢复或超时失败均返回非零退出码，不用重试掩盖失败。
子进程清理错误同样记录为失败并保留该轮日志、结果，不中止失败归档。
首次运行须安装辅助 App；已安装相同产物时可以 `--skip-install` 跳过。
若真机部署被遗留的 Xcode 调试会话阻塞，先停止本项目 Runner 的调试，再继续缺失状态，
保留原失败轮次。可仅为本轮设置 `FLUTTER_LLDB_DEBUGGING=true` 使用 Flutter 的 LLDB 入口；
不关闭其他项目、不改全局设置，也不延长事件等待时间掩盖启动失败。
Android 的 `helper-events.log` 可能含一条既有日志，按本轮 `elapsedRealtimeMs` 对照；
通过判定以宿主收到的原始系统回调为准。若自定义 Flutter 镜像缺少引擎依赖，可仅在本次命令前
设置 `FLUTTER_STORAGE_BASE_URL=https://storage.googleapis.com`，无需改动全局配置。

### iOS

辅助 App 在前台激活非混音 `.playback` 会话并播放短音，脚本确认激活成功后立即切回被测 App；
辅助 App 利用自身的后台音频能力保持会话，数秒后停止输出并以
`.notifyOthersOnDeactivation` 释放。未给生产插件或示例宿主增加后台播放能力。
不能在后台重新激活非混音会话：系统可能拒绝这种抢占。

测试宿主 DEBUG channel 独立记录原始 type/options/wasSuspended、应用状态和单调时钟，
观察者覆盖整个测试而非单条流；日志上限128条，收尾撤销观察者、恢复休眠设置并停用会话。
脚本要求辅助 App 成功取得和释放会话，且系统 began 位于辅助 App 发起激活之后；
以失败前的状态序列确认中断确实发生在本轮目标状态。
注入事件或 `wasSuspended=true` 的事件不能算作本项音频竞争验收。

中断必须使旧流 `failed/audioInterrupted`，缓冲归零、等待写入解除、终态仅一次。
宿主显式重新激活会话，再由同一 player 创建新流播放300ms测试音；旧流不复活。
自动模式预先授权了此恢复决策；`shouldResume` 只是系统提示，不会驱动插件自动重播。

辅助 App 的实现与构建细节见 [ios/README.md](ios/README.md)。

### iOS 模拟器系统竞争探测

日常模拟器自动回归使用下方的通知注入模式。iPhone 17 / iOS 26.5 模拟器实测中，
辅助 App 成功取得并释放会话，但宿主没有收到系统中断通知，探测未通过；
记录见 `results/2026-10-23/ios-simulator-competition-probe.json`。需要检查其他模拟器版本能力时，
可显式运行下列诊断，缺少通知会失败，不会自动降级为注入后宣称系统竞争通过：

```sh
python3 tool/m9/ios/build.py --simulator
python3 tool/m9/run.py --platform ios --simulator --device <booted-simulator-udid> --phase playing \
  --helper-app build/m9/ios-helper/products/Debug-iphonesimulator/Interrupter.app
```

`--device` 必须是已启动模拟器的精确 UDID；默认运行模式仍只接受真机。
模拟器不使用开发签名，`--simulator` 不能与 `--team` 同用。
每轮先在独立进程执行 `flutter build ios --simulator --config-only`，使用与本轮驱动相同的
target 和 Dart 定义，刷新真机可能遗留的产物目录配置；准备日志保留为 `prepare.log`，
最多等待60秒且计入本轮总超时。准备失败或产物路径异常都会停止本轮，避免运行缓存旧包。
脚本用 `simctl` 安装、启动辅助 App，并在其取得会话后激活已有被测进程；
仍严格验证系统 began／ended、非注入和非挂起事件、单次终态及新流恢复。
汇总注明 `reality=simulated`、`coverage=simulator-system-audio-competition`，
通过只计入模拟器竞争覆盖，不代表 iOS 真机或真实来电验收。

### Android

示例 DEBUG 宿主申请焦点并记录 `AudioManager` 的真实回调；辅助 App 作为前台应用
申请临时或永久焦点，数秒后放弃并关闭自身界面。满足新系统对焦点申请前台身份的要求。
Android 使用 `external` 策略，由 Dart 测试宿主执行恢复策略，生产插件不申请或管理焦点。

临时失焦验证暂停及背压，重新获得焦点后按中断前的用户意图继续；原本暂停的流保持暂停。
永久失焦验证停止旧流、解除等待写入，并在回到前台后显式重新申请焦点、创建新流。
不能要求永久失焦后必然收到 `GAIN`，也不能套用 iOS 的 `failed/audioInterrupted` 契约。
欠载用例先预供1秒并确认播放位置前进再断供，恢复时也补足1秒，越过旧系统无法降低的
`AudioTrack` 启播阈值；不会仅凭逻辑 `playing` 状态认定已经出声。

## iOS 模拟器自动回归（通知注入）

在 example 目录运行，四状态 × ended options=0/1，共八项：

```sh
# 从真机切换后先刷新生成配置，避免 Flutter 使用缓存的旧产物目录。
flutter build ios --simulator --debug --config-only --no-codesign --no-pub \
  --target=integration_test/ios_interruption_test.dart
flutter test integration_test/ios_interruption_test.dart -d <simulator-id>
```

paused 确认有满队列等待写入；buffering 先实际播放200ms再断供；draining 先提交EOF再恢复。
注入额外重复 began，验证终态只产生一次，ended 不自动恢复旧流。
旧 `notifications_test.dart` 另覆盖 PCM/MP3/ADTS/AAC packets 双实例取消与输出失效。
历史注入归档见 `results/2026-09-30/simulator-injected.json`。

## 真实来电与 Siri 专项

音频竞争自动化验证真实系统会话／焦点链路，不能代替电话 UI、接听／拒接、通信路由和
通话导致进程挂起的验收。当前工具主要使用 PCM 共用输出层，不能宣称完整格式矩阵通过。
这些覆盖边界继续单独保留，真实事件未操作的场景不能勾选通过。
2026-10-28 iPhone 12 / iOS 27.0.1 系统竞争四状态与Siri自动恢复四状态分别通过，
原始报告及失败轮次见 `results/2026-10-28/`；真实来电尚未验收。

iOS 真实事件支持自动恢复，也保留手工点击模式。在 example 目录执行：

```sh
flutter drive --debug -d <iphone-id> \
  --driver=test_driver/transport_driver.dart \
  --target=integration_test/ios_interruption_test.dart \
  --dart-define=M9_REAL=true --dart-define=M9_AUTO_RECOVER=true \
  --dart-define=M9_PHASE=playing
```

依次改为 playing / paused / buffering / draining。屏幕显示就绪后触发来电或 Siri，
结束并返回应用。`M9_AUTO_RECOVER=true` 仅预先授权测试宿主在真实 began、ended 都已收到、
旧流终止后显式激活会话并新开流，结果记录 `automaticRecovery=true`；不注入通知，
仍标记 `mode=real`，不能与辅助 App 的 `M9_AUTOMATED` 竞争模式混用来判定通过。
省略此开关则需点击恢复按钮；该模式显式接收真机触摸并在收尾恢复测试绑定设置。
手工排空场景预供三批20秒PCM（每批960000字节，总输入容量2880000字节），
提交EOF后恢复播放，需在60秒内触发；辅助App自动竞争场景仍使用20秒。
真实接听导致进程挂起时，事件和等待写入只能在进程重新获得执行机会后检查；
不能将挂起时间记作插件死锁。系统不保证每次 began 都有 ended，无 ended 场景不能记为此项通过。

`M9_RESULT` 输出结构化记录；Flutter driver 另写 `example/build/integration_response_data.json`。
需长期保留的真机结果，检查后复制到 `tool/m9/results/<date>/`，附设备、OS和触发方式。
脚本的构建产物与完整日志留在已忽略的 build 目录。

参考：[Apple 中断处理](https://developer.apple.com/library/archive/documentation/Audio/Conceptual/AudioSessionProgrammingGuide/HandlingAudioInterruptions/HandlingAudioInterruptions.html)、
[Android 音频焦点](https://developer.android.com/media/optimize/audio-focus)。
