# 0001 — 原生 PCM 基础与初始传输

日期：2026-09-29。状态：M1 第一项评估完成；实现与三平台集成验收未完成。
基于仓库 `9297339`，本次不引入第三方播放器依赖或移植实现。

## 问题与决定

需要持续输入的三平台播放器，必须提供有界缓冲、可取消背压、明确输入所有权、
完整 drain、互斥终态和多实例隔离。现有库可提供系统 API 使用参考，不能替代这些契约。

决定：

1. 自行实现小型 Swift/Kotlin PCM 核心。Darwin 采用 AVAudioEngine + AVAudioPlayerNode，
   Android 采用 AudioTrack MODE_STREAM。参考 audio_stream_player 的输出结构，
   不直接依赖、整体 fork 或移植其队列/生命周期状态机。
2. 初始内部传输采用 MethodChannel（请求/应答）+ EventChannel（状态/进度），
   用显式实例 ID、流代次和可验证的消息契约隔离；公共 API 不暴露通道。
   这是一项实现复杂度选择，不是“FFI/JNI 不可用”或性能优劣结论。
3. 保留 native 接收层与播放器核心的边界。直接 FFI/JNI 已证明最小调用可行，
   但异步容量等待、回调生命周期、engine detach 和三平台打包仍需独立验证。
   后续仅在性能测量或集成需求支持时替换传输。
4. 本次不降低 Kotlin 2.4.0，也不宣布最终最低 OS/SDK 或 CocoaPods/SPM 支持矩阵。
   维持初始化开发基线；最低版本由 M1 的 native-build-smoke 决定。

## 固定审查来源

审查对象为 pub.dev 发布归档，而非 GitHub main。
下载后校验发布 API 提供的 SHA-256；完整归档 URL、hash 和 LICENSE hash 见
[0001-sources.json](0001-sources.json)。以下链接均绑定审查版本：

| 包 | 版本 | 发布包许可证 | 用途 |
| --- | --- | --- | --- |
| [audio_stream_player](https://pub.dev/packages/audio_stream_player/versions/1.1.0) | 1.1.0 | MIT，Copyright 2026 Adrian Czuczka | PCM 候选 |
| [flutter_pcm_sound](https://pub.dev/packages/flutter_pcm_sound/versions/3.3.3) | 3.3.3 | Unlicense 正文，末尾残留冲突标记 | PCM 候选 |
| [ffigen](https://pub.dev/packages/ffigen/versions/22.0.0) | 22.0.0 | 见归档 LICENSE | Swift 绑定 |
| [jnigen](https://pub.dev/packages/jnigen/versions/1.0.0) | 1.0.0 | 见归档 LICENSE | Kotlin 绑定 |
| [pigeon](https://pub.dev/packages/pigeon/versions/29.0.4) | 29.0.4 | 见归档 LICENSE | Native Interop 评估 |

运行依赖固定为 objective_c 9.6.0、jni 1.0.3、ffi 2.2.0；
Pigeon FFI 额外需要 swiftgen 0.2.0、swift2objc 0.3.0。
探针的完整解析版本保存在 `tool/m1_interop/pubspec.lock`。

## audio_stream_player 1.1.0

主要审查文件（路径相对发布包）：

- `lib/src/audio_stream_player.dart`：create/feed/endOfStream/events。
- `darwin/audio_stream_player/Sources/audio_stream_player/PcmStreamPlayer.swift`。
- 同目录 `AudioStreamPlayerPlugin.swift`。
- `android/src/main/kotlin/com/adrianczuczka/audio_stream_player/PcmStreamPlayer.kt`
  和 `AudioStreamPlayerPlugin.kt`。
- `test/audio_stream_player_test.dart`、`test/web/web_pcm_player_test.dart`、
  `example/integration_test/streaming_test.dart`。

可借鉴的结构：Darwin float32 deinterleaved 转换、引擎混音器重采样、
`.dataPlayedBack` 回调与 generation 过滤；Android 独立写线程、非阻塞写入、
播放头计数；原生按 ID 管理多个播放器，Android detach 释放所有实例。

不直接采用的原因（源码审查发现，未全部做设备故障复现）：

- `feed` 不提供容量许可，Android `LinkedBlockingQueue()` 无容量参数；
  Darwin 连续 schedule 无容量上限。Dart README/API 也明确 buffering unbounded。
  外部轮询 bufferedDuration 不能保证并发生产者下的硬性容量限制。
- Dart `endOfStream` 直接清空 `_carry`，会静默丢弃残缺 frame；本项目要求报错。
- `_carry = Uint8List.sublistView(...)` 保留调用者存储；调用者复用输入时可能改变
  后续拼接数据。需要独立定义写入完成后的输入可复用时间点。
- Android `awaitPlayout` 在活跃播放头停滞超过 2 秒后跳出等待，仍发出 `drained`；
  本项目必须区分输出失败和完整播放结束，不能以超时冒充完成。
- Android `writeChunk` 在 dequeue 后才取得 generation；stop 与 dequeue/写入交错
  存在旧数据取得新代次的窗口。写入成功后更新 `framesWritten` 也未重新核对代次。
  外发事件只含播放器 ID，没有每个流的代次。
- Android 写错误作为普通 map 的 `event=error` 发出，但 Dart 事件 switch 未处理它；
  `onError` 只处理通道错误，因此不能依赖现有错误路径完成等待者。
- Darwin 插件中的音频会话开关是 static，多个实例的配置会互相覆盖；
  该插件源码未实现显式 engine detach 清理。

测试：本机执行发布包 `flutter test test/audio_stream_player_test.dart --reporter expanded`，
12/12 通过。这些测试模拟 MethodChannel/EventChannel，不执行原生音频。
归档有 5 个设备集成场景（drain、欠载、pause/stop、空流、多实例），本次未运行；
Web 测试也未运行，未发现专门的 Swift/Kotlin 原生测试。

## flutter_pcm_sound 3.3.3

审查 `lib/flutter_pcm_sound.dart`、`ios/Classes/FlutterPcmSoundPlugin.m`、
`macos/Classes/FlutterPcmSoundPlugin.m` 和
`android/src/main/java/com/lib/flutter_pcm_sound/FlutterPcmSoundPlugin.java`。
iOS/macOS 的 `.m` 文件逐字相同。发布包没有自动测试目录。

可参考 AudioUnit/AudioTrack 格式配置和低水位通知思路，但不复用其播放核心：

- Dart 是 static 单播放器 API；feed 自动启动，不具备所需 pause/endInput/互斥终态模型。
- Apple `NSMutableData` append 与 Android 无容量 `LinkedBlockingQueue` 都无硬上限。
- Apple render callback 对共享数据加锁，前删 `NSMutableData`，并构造对象/派发任务；
  不满足本项目实时回调不等待生产者、避免动态工作量的设计目标。
- iOS 非活跃且未允许后台音频时，feed 清空数据并报告成功/零剩余，属于静默丢弃。
- Android WRITE_BLOCKING 的返回值未处理，不能证明部分写入和错误不会丢数据；
  cleanup 在调用线程无超时 join 写线程，取消延迟没有可靠边界。
- 低水位 remaining_frames 主要统计软件队列，不能当作系统实际播完信号。

LICENSE 的 Unlicense 正文后存在 `<<<<<<< HEAD` / `=======` / `>>>>>>>`，
冲突集中在最后的链接，不据此断言许可证无效；本次不复制代码。
若以后移植，应确认规范许可证文本、保留原始来源与修改范围。
MIT 候选若移植代码，必须保留版权和许可文本。项目自有代码采用 [MIT 许可证](../../LICENSE)。
这是一轮适用性/正确性审查，不是完整安全审计或“无漏洞”认证。

## 直接互操作实测

环境：Flutter 3.47.5 / Dart 3.13.4 / macOS 27.0 arm64 /
Xcode 27.0 (27A266a) / JBR 17.0.14 / Kotlin 2.4.0。

| 探针 | 实际结果 | 不代表什么 |
| --- | --- | --- |
| Swift header + FFIgen 22 | 生成并执行 checksum，结果 511，进程退出 0 | 未验证 iOS/插件打包/异步回调 |
| Kotlin 2.4 + JNIgen 1 | 编译、metadata 解析、生成、桌面 JVM checksum=511 与 nullability 均通过 | 未验证 Android ART/AGP 宿主集成 |
| Pigeon 29.0.4 useFfi | 补齐依赖后生成成功，生成 Swift 编译为 dylib 成功 | 未运行生成的 Flutter Dart API；未验证 Pigeon JNI |

复跑入口：[tool/m1_interop](../../tool/m1_interop/README.md)。
字节包含 0、1、127、128、255，验证跨有符号字节边界的传输，不是音频性能测试。

关键工具链发现：

- JNIgen 1.0.0 发布源码 `java/build.gradle.kts` 使用 `kotlin-metadata-jvm:2.4.0`，
  `KotlinClassMetadata.readStrict` 能处理本机 Kotlin 2.4 探针。Pigeon 发布包指南中
  “Kotlin <=2.1.0” 的说明不能直接用于决定降级。
- Pigeon 29.0.4 指南建议 ffigen 21，但发布包自身 dev_dependencies 是 ffigen 22。
  其生成器还导入 swiftgen/swift2objc，单独安装指南列出的依赖会编译失败；
  本次用上述完整固定组合通过，不能只复制主分支说明。
- Swift 探针初稿错误调用了 Objective-C 的 `release()`，导致退出时 finalizer
  重复释放；修正为 wrapper 的 `ref.release()` 后通过。此为探针用法错误，
  不是认定上游缺陷；说明显式资源清理必须与绑定的引用管理配合。
- FFIgen 解析 SDK 中不使用的声明仍有警告；最终绑定过滤为探针类型。
  没有引入受警告影响的 enum API，也没有声称支持全部 Foundation API。

## 传输与后续契约要求

平台通道初版仍必须限制每次消息大小和并发写入，不允许把无界队列搬到 Dart。
在 native 容量不足时保留有限的异步写入应答，控制命令必须能越过等待写入执行，
stop/dispose/failed 释放等待者；不能在主线程阻塞等容量。
具体容量、超大写入、并发 write 的拒绝/等待规则在 define-stream-contracts 固定。

写入应答表示 native 接管/复制了约定的数据，不表示播放完成；等待期间输入的
修改规则要明确。所有异步事件携带实例 ID 和流代次，旧流事件必须丢弃。
空流、暂停时 endInput、尾部残缺数据和输出停滞都要有明确可测的结果。

压缩格式仍计划在 native 增量解析/解码，decoded PCM 不回 Dart；Android 网络 chunk
不能直接作为 MediaCodec access unit。本次不选择或实现压缩 parser。

M1 下一步：实现输入/生命周期/背压公共契约及契约测试，随后执行三平台
create/dispose、detach 和 release 构建验证。M1 整体仍未验收，PCM 尚不可播放。
