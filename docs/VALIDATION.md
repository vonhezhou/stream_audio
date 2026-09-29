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

## M3 压缩流验证（2026-09-29，基于 91dfad2）

| 检查 | 结果 | 日志（build/validation） |
| --- | --- | --- |
| Dart 契约 | 30 项通过 | m3-dart-final.log |
| 静态分析 | 通过 | m3-analyze-final.log |
| Swift 分帧 | 7 种切块同 packets、截断拒绝、跨容量 ID3 通过 | m3-swift-framer.log |
| Android JVM | 7 项通过，含格式变化拒绝 | m3-android-unit-final.log |
| macOS / iOS 模拟器 | 最终各 18 项集成通过 | m3-macos-final.log / m3-ios-final.log |
| Android 16 真机初测 | 5 项 mono 压缩格式通过 | m3-android-retry.log |
| Android 最终扩展测试 | 18 项全部通过，23117RK66C / Android 16 API 36，debug；含双声道及输入槽预算 | m3-android-device-verified.log |
| macOS release | 通过，40.2 MB | m3-macos-release.log |
| iOS release | 通过，未签名，15.1 MB | m3-ios-release.log |
| Android release | 通过，模板 debug key，46.1 MB | m3-android-release.log |

Android 最终测试版已成功安装并通过全部测试，补齐 M3 当前验收。此前安装被拒绝的
日志 m3-android-all.log 保留为历史记录，不计为运行结果。

18 项为 9 项既有回归 + 9 项压缩流测试。四种 fixture 各比较整块、单字节与固定
种子 42 的随机切块；同一平台原生 PCM hash/帧数/position 完全相等，容差为零。
另测截断最后一字节、非法同步字、暂停空 EOF、满队列取消及 decoded 内容上限。
未将 PCM bytes 回传 Dart；测试读取 native 的帧数、FNV-1a hash 与 peak 诊断。

| fixture | 解码帧数 | Apple hash | Android 最终 hash |
| --- | ---: | ---: | ---: |
| mono MP3（24 kHz） | 8640 | 3001680924 | 3525751261 |
| mono ADTS（24 kHz） | 9216 | 1198566256 | 3290405245 |
| stereo MP3（48 kHz） | 16128 | 1782426381 | 4104743597 |
| stereo ADTS（48 kHz） | 16384 | 3731515442 | 3758369825 |

跨平台系统 codec 不同，hash 不相等不作为错误；本轮不做跨 codec 波形误差认证。
源信号时长 0.3 s，mono 为 440 Hz，stereo 左 440 Hz/右 660 Hz；解码帧数包含
encoder priming/padding，未解析 gapless 元数据或裁尾，不能直接等同源的 7200/14400 帧。

生成：`sh tool/m3/generate_fixtures.sh`（FFmpeg 9.0.2；libmp3lame、AAC-LC 编码器）。
脚本与原始压缩 fixture 均入库，无第三方录音；FFmpeg 不随插件分发。

| 文件（example/assets/audio） | SHA256 |
| --- | --- |
| tone.mp3 | d4ae463914ae2d0d315a388250226cb4007d9416613efab1e37b695a0dbbea32 |
| tone.aac | 5083ea10cac98278ca79cdc0285948f8aa93d574c9e4722761a45883f661ed92 |
| tone_stereo.mp3 | 453ab5b5f5c12db2427ac798bdbf3f49c037a70e4c6fc2694683a6ae7aca8504 |
| tone_stereo.aac | 7c07e35c5e870a00e406df8bac19226e54ba5cab7eb8e5e9c214743142be3bf9 |

复跑统一入口仍为 example 中 `flutter test integration_test/all_test.dart -d <device-id>`。
独立 Swift 分帧：以 swiftc 一起编译平台包的 CompressedFramer.swift 与
`tool/m3/FramerCheck.swift`，运行时传仓库绝对路径；JVM 命令沿用上节。
支持边界、容量与 EOF 决策见 [0004](decisions/0004-compressed-streams.md)。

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

## M4 原始 AAC packets 验证（2026-09-29，基于 1fa3701）

新增范围见 [0005](decisions/0005-aac-packets.md)。从 M3 原创 ADTS fixture 去掉每帧
头部导出 access units，保持编码内容不变，未引入新来源音频。

| 检查 | 结果 | 日志（build/validation） |
| --- | --- | --- |
| macOS 完整集成 | 22 项通过 | m4-macos.log |
| iOS 27 模拟器完整集成 | 22 项通过 | m4-ios.log |
| Android 16 真机完整集成 | 最终22项通过，含额外批次重复 | m4-android-diagnostic.log |
| Dart 契约 | 30 项通过 | m4-dart.log |
| Kotlin/JVM | 9 项通过 | m4-android-unit.log |
| Swift ASC/packet queue | 通过 | m4-swift.log |
| 静态分析 | 通过 | m4-analyze.log |
| macOS release | 通过 | m4-macos-release.log |
| iOS release（未签名） | 通过 | m4-ios-release.log |
| Android release | 通过（模板debug key） | m4-android-release.log |

新增 4 项集成测试覆盖两种声道的 packet 批次等价性、原生协议错误、暂停 EOF 和
背压取消/重新开流。1/3/整批（上限64）写入与 ADTS 基线比较 decodedFrames、
pcmHash、positionUs，要求同平台精确相等；不把跨平台 decoder hash 当作一致性指标。

| 平台 | AAC mono 帧数 / hash | AAC stereo 帧数 / hash |
| --- | --- | --- |
| macOS / iOS | 9216 / 1198566256 | 16384 / 3731515442 |
| Android | 9216 / 3290405245 | 16384 / 3758369825 |

单声道位置384000μs；双声道341333μs。延续 M3 的 priming/padding 处理，未裁剪。
非法 ASC 覆盖截断、HE profile、960标志、显式频率和额外扩展；packet envelope 覆盖
空包、非 bytes、ADTS 前缀、单包8192上限、批次数量与聚合字节上限，以及误用 write。
这不是完整 raw AAC 语义校验；payload 损坏仍可能被系统 codec 隐藏。

原生单元检查独立覆盖队列字节预算、完整包 FIFO、1024包上限、三轮环绕与clear。
iOS 真机、最低版本、更多采样率、长时 RSS/资源和音频路由/焦点仍未在 M4 验收。

Android 执行历史：m4-android-device.log 为安装被拒绝；用户允许安装后，
m4-android-device-retry.log 跑出21通过/1超时，失败在 mono 的3包批次等待最终事件。
为超时补充最后一条原生快照，并对每种声道额外重复4轮3包写入后，
m4-android-diagnostic.log 的22项全部通过，帧数/hash均一致。该次超时未复现、
原因未定位，不能宣称已修复；作为 M5 长时/反复开流测试的已知待追踪项。
本轮没有为通过测试而增加15秒完成超时或修改 native 排空逻辑。
