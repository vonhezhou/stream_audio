# 验证策略

## 当前阶段

M0 只检查依赖、格式、静态分析和工程结构，不写镜像实现的占位测试。
原生构建能验证注册与打包，不能证明播放正确。后续真实功能必须有对应测试。

M1 技术评估记录（2026-09-29，基于 `9297339`）：

- `bash tool/m1_interop/run.sh` 完整复跑通过：Swift 字节调用、Kotlin 2.4 JNI
  字节/空值调用、Pigeon FFI 生成及 Swift 编译。固定版本与环境见
  [0001 决策记录](decisions/0001-native-foundations.md)。
- 发布包 audio_stream_player 1.1.0 的 12 项 Dart mock 通道测试通过。
- 仓库 `flutter analyze` 与 `git diff --check` 通过。
- 均不包含真实播放、Android ART、iOS 运行或三平台 release 验证。

## M1 公共契约与宿主验证（2026-09-29）

本轮基于初始化提交 `9297339` 的工作区变更。Flutter 3.47.5、Dart 3.13.4、
Xcode 27.0 (27A266a)、Swift 6.4；Android AGP 9.1.0 / Kotlin 2.4.0 / Gradle 9.3.1。
测试代码与命令可复跑；完整本机日志在根目录 `build/validation/`（不入 Git）。

| 检查 | 结果 | 日志 |
| --- | --- | --- |
| Dart 公共契约 + 通道 | 30 项通过 | dart-tests.log |
| macOS release | 通过 | macos-release-final.log |
| iOS release --no-codesign | 通过，未签名产物不是设备验证 | ios-release-final.log |
| Android release APK | 通过，使用模板 debug key 签名，不是发布配置 | android-release-final.log |
| macOS 本机集成 | 2 项通过，macOS 27 arm64 | macos-integration.log |
| iOS 模拟器集成 | 2 项通过，iPhone 17e / iOS 27 | ios-integration.log |
| macOS XCTest | 1 项通过，engine 释放连带清理插件 | macos-native-tests.log |
| iOS XCTest | 1 项通过，detach 后 ID 失效且不能再创建 | ios-native-tests-final.log |
| Android JVM 原生测试 | 2 项通过，mock messenger 验证真实插件清理 | android-unit.log |
| Android 真机集成 | 2 项通过，debug；型号 23117RK66C / Android 16 API 36 | android-device-integration-final.log |
| Android 隔离模拟器 | 未启动成功；Emulator 37.1.11 + API 36.1 arm64，offline | android-emulator-hvf.log |

Dart 场景包括：输入复制、ASC/packet 边界、超大/并发写入拒绝、暂停满队列停止、
销毁取消、停止确认后再开流、旧代次回调、互斥终态、EOF 与 done 区分、
开流中销毁、恢复播放的事件/应答竞争、事件 ready/超时清理与协议错误。
Dart 测试使用平台替身，不声称已经验证 native 音频缓冲或实际出声。

宿主集成每次创建两个独立实例，验证 unsupportedFormat 路径、销毁隔离，
再做 30 轮 create/dispose；另验证协议版本和 disposed ID。原生 XCTest/JVM
验证通道资源清理，尚不涉及 AudioEngine/AudioTrack/decoder。

### 复跑命令

根目录：

```sh
flutter analyze
flutter test packages/stream_audio/test packages/stream_audio_platform_interface/test
```

example 目录中逐个执行（不要并发运行各平台 Flutter 构建/测试）：

```sh
flutter build macos --release
flutter build ios --release --no-codesign
flutter build apk --release
flutter test integration_test/lifecycle_test.dart -d macos
flutter test integration_test/lifecycle_test.dart -d <ios-simulator-id>
flutter test integration_test/lifecycle_test.dart -d <android-device-id>
./android/gradlew -p android :stream_audio_android:testDebugUnitTest
xcodebuild test -workspace macos/Runner.xcworkspace -scheme Runner \
  -destination 'platform=macOS,arch=arm64' -only-testing:RunnerTests FLUTTER_TARGET=lib/main.dart
xcodebuild test -workspace ios/Runner.xcworkspace -scheme Runner \
  -destination 'platform=iOS Simulator,id=<simulator-id>' \
  -parallel-testing-enabled NO -only-testing:RunnerTests FLUTTER_TARGET=lib/main.dart
```

Android CLI 原为禁用，本轮命令临时启用并在退出恢复。若使用的镜像缺少该引擎版本，
对 Flutter **和 Gradle** 命令设置 `FLUTTER_STORAGE_BASE_URL=https://storage.googleapis.com`；
不能只对 APK 构建设置而让 JVM 测试继续访问缺失的镜像 Maven 产物。

集成测试会留下已删除的临时 Dart 入口，XCTest 显式指定 lib/main.dart。iOS XCTest
使用默认模拟器签名并禁止并行克隆；测试引擎必须先 run 再注册插件。
这些是本次复跑修复后的方式，失败尝试不计为通过。

Android 真机首次安装返回 INSTALL_FAILED_USER_RESTRICTED（android-integration.log）。
用户随后授权使用真机，重新安装成功，2 项生命周期集成测试通过；未修改设备安全策略。
隔离 AVD 的 -accel-check 报 Hypervisor 可用，但实际启动仍报告 hvf 未启用和
mprotect Permission denied，显式加速/宿主 GPU 重试也未能上线。
模拟器失败保留为历史记录；Android 真机验证已补齐最后一项，M1 完成验收。

部署目标选择 iOS 15 / macOS 12 / Android 24；最低 OS 实机没有验证。
Apple 本轮只验证 SPM；CocoaPods、iOS 真机、所有音频播放、
性能及音频系统资源压力测试仍未验证。

## M2 PCM 验证（2026-09-29，基于 a05b7d8）

本轮在 M1 提交上增加真实 PCM 输出；日志仍位于本机 build/validation/。

| 检查 | 当前结果 | 日志 |
| --- | --- | --- |
| Dart 契约 | 30 项通过 | m2-dart-final.log |
| 静态分析 | 通过 | m2-analyze-final.log |
| macOS 本机 | 9 项集成通过 | m2-macos-final.log |
| iOS 27 模拟器 | 9 项集成通过 | m2-ios-final.log |
| Android 16 真机初测 | 4 项通过、1 项失败，发现容量换算错误 | m2-android-pcm-retry.log |
| Android 修复版 | 9 项全部通过，23117RK66C / Android 16 API 36，debug | m2-android-device-verified.log |
| macOS release | 通过，39.0 MB | m2-macos-release.log |
| iOS release | 通过，未签名，14.5 MB | m2-ios-release.log |
| Android release | 通过，模板 debug key，44.7 MB | m2-android-release.log |
| Android JVM | 3 项通过，含容量换算回归 | m2-android-unit.log |

9 项集成 = 2 项原生句柄生命周期 + 7 项 PCM 场景。测试使用原创 440 Hz fixture：
24 kHz，mono/stereo，s16le interleaved，最大振幅 2000，首尾 120 帧淡入淡出；
生成源 example/lib/fixtures/pcm_tone.dart。随机切块种子 42；含 1 字节和容量大小块。
可从根目录运行 `dart run example/tool/generate_pcm_fixture.dart` 导出 6000 帧 raw PCM：

- mono（12000 字节）SHA256：`b77a302a435c6ffafad820908815766b84b8b709656e529df2844198364a6965`
- stereo（24000 字节）SHA256：`3af8c3caf65b1d09b8cd10a59560a60c05c4df02a3208633d5de97f5dd680442`

精确断言内容帧数和终态，暂停 200 ms 验证 EOF 不抢先完成，650 ms 断供后恢复；
暂停满队列要求 position=0、buffered=200 ms、第三个写入等待且可被 stop/dispose 取消。
另做 10 轮快速停止/再开流，验证旧 handle 不影响新流。

Android 初测容量单位错误已修复；JVM 回归明确断言 24 kHz × 100 ms = 2400 帧。
修复版本已在 Android 16 真机安装并完整重跑，9 项全部通过，补齐 M2 当前验收。
此前安装被拒绝的尝试仍保存在 m2-android-final.log，不计为运行结果。

复跑：在 example 串行执行 `flutter test integration_test/all_test.dart -d <device-id>`。
此统一入口只需每平台安装一次；不要同时再扫描目录运行其被导入的独立测试文件。
release 与 JVM 命令沿用上节；最终构建日志分别为 m2-macos-release.log、
m2-ios-release.log、m2-android-release.log，JVM 日志为 m2-android-unit.log。

系统输出判定与容量边界见 [0003](decisions/0003-pcm-output.md)。
测试不包含声学回环、逐样本录音对比、最低版本设备或长时间内存测量。

## 必测矩阵

每个格式在 iOS / macOS / Android 分别记录：

| 场景 | 预期 |
| --- | --- |
| 1 字节、随机切块、普通块、多帧同块 | 顺序正确，无重复丢帧 |
| 半头部、半 PCM frame、跨 chunk packet | 保留残余；结束时残缺数据报错 |
| 供数快于播放 | 队列与等待输入内存有界 |
| 短/长断供后恢复 | buffering 非终态；解码状态保留 |
| pause 时队列满，再 stop/dispose | 等待者结束，无死锁 |
| endInput 尾部/空流/暂停状态 | 语义明确；不抢先 completed |
| cancel/error/completed 交错 | 恰好一个终态，无旧回调污染 |
| 多实例/重复开流/快速销毁 | 互不覆盖，无泄漏或越界 |
| 平台中断/路由变化 | 与配置策略一致，可恢复或明确失败 |

## Fixture 与断言

提交可再生成、可再分发且无隐私数据的短 fixture；记录生成脚本、工具版本、
格式、采样率、声道、ASC、packet 长度、样本数和 SHA256。
AAC/ADTS 与 raw packets 从同一编码流导出，不把任意 chunk 当 packet。
MP3 明确 encoder delay/padding，不能用原始 PCM 长度简单断言解码长度。

分层测试：Dart 契约、native parser/decoder、native 输出生命周期、设备集成。
离线 decode 对比同源不同切块的 PCM 和样本数，说明容差。
真实播放检查 drain 和欠载恢复，不仅依赖听感。

## 性能（M6）

分别计量 Dart→native、解析重组、decoder 输入输出、PCM→系统的复制/分配。
测试单路 TTS、较高采样率立体声和多实例；记录缓冲配置。
首包到调度、首包到可验证出声分开记录；无法测实际出声就写未测。
指标包括 CPU、峰值/稳态内存、调用次数、首音延迟、停止延迟、欠载数。

## 记录格式

日期 / commit / 工具链 / 平台设备与 OS / debug 或 release /
fixture / 输入切块与到达时间 / 配置 / 结果 / 日志 / 未验证项。

## 命令入口

当前：根目录 `flutter pub get`、`flutter analyze`、格式检查。
有测试后在各包使用 `flutter test`；集成测试放 example/integration_test。
release 构建命令：在 example 运行 `flutter build macos --release`、
`flutter build ios --release --no-codesign`、`flutter build apk --release`。
未签名 iOS 构建不是设备运行验证。开发调试权限不代表播放器要求网络权限。
