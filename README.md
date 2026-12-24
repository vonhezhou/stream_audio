# stream_audio

通用 Flutter 流式音频播放器，采用 Federated Plugin 架构。
接收持续到达的音频字节或编码 packets，通过原生解码器和播放器输出。

**当前状态：M1–M5 已完成当前功能矩阵；M6 已阶段收尾（c1194f2）；M7 格式能力与成熟解析／解码接入已按当前矩阵验收。真实中断和路由等设备边界见验收记录。**

M8 已接入三平台 FFI 音频载荷通道，控制、写入确认和状态通知保留 channel。
Apple 各42项、Android真机43项回归及有限Profile对照已通过，M8按当前支持矩阵验收完成。
复制、所有权及有限对照结果见 [0014](docs/decisions/0014-native-data-transport.md)。

首期目标：iOS、macOS、Android；raw PCM、MP3、AAC/ADTS、裸 AAC-LC + ASC。
Windows 和 Linux 已接入 PCM、MP3、AAC-ADTS、裸 AAC、Ogg Opus 和裸 Opus 包。独立于 tts_flow、网络协议和具体 TTS Provider。

## 通过 Git 接入

在应用的 `pubspec.yaml` 中添加一个依赖。公开仓库支持匿名 HTTPS 读取。

```yaml
dependencies:
  stream_audio:
    git:
      url: https://github.com/vonhezhou/stream_audio.git
      ref: v0.2.0
      path: packages/stream_audio
```

执行 `flutter pub get` 后即可 `import 'package:stream_audio/stream_audio.dart';`。
Flutter 自动选择 Android、iOS、macOS、Windows 和 Linux 的实现。仓库内 7 个包来自同一提交，
无需逐个添加子包。若过去为这些包配置过 `dependency_overrides`，请移除对应覆盖。

示例固定到七个库包共用的 Git 标签。升级时替换 `ref`，重新执行 `flutter pub get` 并核对应用的 `pubspec.lock`。
各端仍需满足下文的 SDK 和系统音频依赖，Linux 安装命令见下方使用说明。

## 工程结构

| 目录 | 职责 |
| --- | --- |
| packages/stream_audio | 应用入口，关联默认平台实现 |
| packages/stream_audio_platform_interface | 共享模型、平台契约与通道适配器 |
| packages/stream_audio_darwin | iOS/macOS 共用 Swift / AVAudioEngine 输出 |
| packages/stream_audio_android | Android Kotlin / AudioTrack 输出 |
| packages/stream_audio_windows | Windows Media Foundation 与内置 Opus 解码 / WinMM 输出 |
| packages/stream_audio_linux | Linux 系统 FFmpeg、Opus 和 PulseAudio 输出 |
| packages/stream_audio_desktop | Windows / Linux 共用的工作 isolate、分帧和播放队列 |
| example | 开发和集成验证应用 |

## 开始开发

```sh
flutter pub get
dart format --output=none --set-exit-if-changed packages example/lib
flutter analyze
cd example
flutter run -d macos
```

暂以 Flutter >=3.47.0 / Dart ^3.13.0 为开发基线，不代表最终最低支持版本。
使用 Dart workspace，共享根目录 pubspec.lock，不要求 Melos。
部署目标采用 iOS 15 / macOS 12 / Android API 24。Android 最低版本已在模拟器回归。
Apple 已验证 SPM 和 CocoaPods 本地路径接入，详见[兼容性记录](docs/VALIDATION.md#旧版-android-与-apple-接入)。

## 开发入口

- [剩余任务与优先级](docs/PLAN.md)
- [架构边界与待定事项](docs/ARCHITECTURE.md)
- [测试与性能验证](docs/VALIDATION.md)
- [继续开发的 Prompt](docs/IMPLEMENTATION_PROMPT.md)
- [当前开发状态](docs/STATUS.md)
- [原生基础与互操作评估](docs/decisions/0001-native-foundations.md)
- [公共 API、背压与生命周期契约](docs/decisions/0002-stream-contracts.md)

M1–M5 已通过当前功能矩阵；M7 已扩展格式兼容，压缩格式边界见 [0004](docs/decisions/0004-compressed-streams.md)。功能实现前不强制 FFI、零拷贝或共享内存。
背压、缓冲上限、取消和内存所有权属于首期正确性要求。

## 发布状态

当前通过 Git 分发。自有代码采用 [MIT 许可证](LICENSE)，第三方代码保留各自的许可和署名。

### 维护者发布流程

仓库中的七个包保持 `publish_to: none` 和相对路径依赖。发布前更新相关包的版本和
`CHANGELOG.md`（首行为 `## 版本号`），将新增文件纳入 Git，然后从仓库根目录运行：

```sh
flutter pub get
dart run tool/publish.dart --dry-run
```

[发布脚本](tool/publish.dart)默认只预演。它在临时目录复制 Git 跟踪的工作区文件，
排除 example，按各内部包的实际版本把路径依赖转换为版本约束（例如 `^0.2.0`），
合并项目许可与第三方声明，最后按依赖顺序运行 `flutter pub publish --dry-run`。
临时 workspace 允许首发时解析尚未上架的包。预演无法确认线上包名、发布权限或服务端审核结果。

正式发布前确认包名、发布身份和版本，保持 Git 工作区干净。显式运行
`dart run tool/publish.dart --publish` 才会在全部预演通过后逐包请求发布确认，主包最后发布。
失败会停止，已发布的版本不会回滚。续发或单独更新时，在 `--publish` 后列出待发布的包名，
用空格分隔。脚本仍会预演全部包，按依赖顺序仅发布选中的包。请先确认未选中的依赖版本已在 pub.dev 可用。

## 有序播放多个独立字节流

使用 `AudioSequence.create()` 创建独占播放器的序列。每次 `await sequence.openStream(input)` 返回一个 SequenceStream。
依次等待 write 和 endInput 后即可开下一流，不必先等待上一流的 done。每流独立解码和报告终态。
序列 pause 和 resume 控制当前及后续播放，单流 stop 可移除等待项，关闭时 await sequence.dispose()。
只有一个生产者可以等待开流，可用 cancelPendingOpen 取消等待。等待范围包括解码器创建和打开。取消后 openStream 报 cancelled，已经返回的流不受影响。
创建中和释放中的解码器也占用两个解码名额。名额用满时，下一份压缩输入等待释放确认。
并发 dispose 调用等待同一次清理，包括取消后迟到的解码器。

默认保留当前流和一个后续流。对于共享输出的同格式裸 PCM，当前段剩余和后续已封口时长均低于 60 ms 时，`AudioSequence.create()` 可继续接收短段。上游可在封口后用 `sequence.canPrefetchPcm(input)` 查询是否建议额外供给，实际开流会重新检查。查询不占名额。以设备声明的边界容量为限，最多六段。macOS 支持六段，Linux、Windows 和新版 Android、iOS 支持三段，旧后端未声明额外容量时仍限两段。输入字节、解码帧水位及解码器上限不变。

固定深度可用 `AudioSequence.create(buffers: AudioBufferLimits(maxPcmSegments: 2))`，可选 2 至 6。旧参数 `prefetchThirdPcm` 显式传 false 或 true 分别沿用双段或三段模式。若同时设置上限，true 至少允许三段，仍受设备容量限制。见 [Android 验证](docs/VALIDATION.md#android-第三段裸-pcm-预写)和 [Apple 验证](docs/VALIDATION.md#apple-第三段裸-pcm-预写)。

`prefetchDecoderAfterPcm: true` 独立于 `prefetchThirdPcm`，默认关闭。前两条必须都是已封口、共用同一可接续输出的裸 PCM，且后端支持三个边界和独立解码。此时可提前接收一条压缩输入。首块格式匹配才共用输出，格式不同则等前两条完成后另开输出。空文件按顺序完成。第四条仍等待，解码器上限不变。

PCM、MP3、AAC-LC ADTS 和 Ogg Opus 可以混排。
每份压缩文件独立开流，解码为同采样率、同声道的 s16le 后共用原生输出，跨编码也可衔接。
前一流 endInput 返回后应立即提交下一流，保证设备播放到边界前已有后续 PCM。
封装头、解码器状态和 Ogg 首尾裁剪均按文件隔离。保留解码器输出的源静音及 MP3/AAC 编码延迟和填充。

每流独立计算进度。共享输出受 decodedCapacity 限制，压缩输入各有一个有界解析缓冲和一个待确认解码块。

在 `AudioSequence.create(buffers: ...)` 中传入 `AudioBufferLimits` 可独立设置起播水位、恢复水位和解码容量。默认分别为 60、120 和 500 ms。起播水位控制开始播放前的积累量，容量还包含已经交给设备但尚未播放的 PCM。需要较早起播时，可以先调低起播水位，保留应对调度停顿的空间。水位不能超过容量。见 [Linux 短队列与水位对照](docs/VALIDATION.md#linux-短队列与水位对照)。

取消已提交段时用固定大小的恢复窗口重建设备。输出格式变化、数据迟到、旧插件或已开始最终排空时可能有间隙。
平台限制与回采范围见 [0015](docs/decisions/0015-audio-sequence.md)。
裸包输入继续使用单流接口。

## 使用入口

```dart
final player = await StreamAudioPlayer.create();
try {
  // MP3/ADTS 改用 Mp3Input()/AdtsInput()，数据入口仍为 write(bytes)。
  final stream = await player.start(AudioStreamConfig(
    input: PcmInput(sampleRate: 24000, channels: 1),
  ));
  // pcmChunks 为应用提供的 s16le interleaved 字节流，可任意切块。
  await for (final bytes in pcmChunks) {
    await stream.write(bytes);
  }
  await stream.endInput();
  final result = await stream.done;
  print(result.outcome);
} on AudioException catch (error) {
  print(error.code);
} finally {
  await player.dispose();
}
```

契约测试：`flutter test packages/stream_audio/test packages/stream_audio_platform_interface/test`。

桌面端每次写入都需要工作 isolate 确认。如果上游一次交付了很多很小的字节片段，可用
[示例函数 readyByteBatches](example/lib/ready_bytes.dart) 合并当前已有的片段，减少往返。
它按写入上限分批，默认每批最多 16 片。每次调用都会交出末尾余量，不等待新数据。
如果上游每次只提供一片，直接写入即可。批次越大，单次写入可能等待更久。

```dart
// fragments 是已到达的 List<Uint8List>，遍历完成前保持内容不变。
for (final bytes in readyByteBatches(
  fragments,
  maxWriteBytes: stream.config.buffers.maxWriteBytes,
)) {
  await stream.write(bytes);
}
```

裸 AAC 使用独立的完整 packet 入口，ASC 在开流时固定：

```dart
final stream = await player.start(AudioStreamConfig(
  input: AacPacketInput(audioSpecificConfig: Uint8List.fromList([0x13, 0x08])), // 24 kHz mono AAC-LC
));
await for (final packets in packetBatches) {
  await stream.writePackets(packets); // 每个元素是一个完整 access unit，不能任意切块
}
await stream.endInput();
await stream.done;
```

支持的 ASC、packet 大小和背压范围见 [0005](docs/decisions/0005-aac-packets.md)。

## 支持范围

Windows 支持 PCM、MP3（MPEG-1/2 Layer III）、AAC-LC（ADTS 字节流或带双字节 ASC 的完整裸包）、Ogg Opus 和裸 Opus 包。
Windows 示例可用 `flutter run -d windows`。需要当前会话有音频输出设备，MP3 和 AAC 需要对应的
Media Foundation 系统解码器。Opus 使用随包提供的软件解码器。见[支持边界](docs/FORMAT_SUPPORT.md)与[虚拟声卡验收](docs/VALIDATION.md#windows-opus)。

Linux 使用相同的六种输入。Ubuntu 24.04 安装 Flutter 桌面工具链后，补充系统依赖并运行示例。
运行环境需要可连接的 PulseAudio 或 pipewire-pulse 服务及对应动态库，版本和虚拟设备设置见 [Linux 验证](docs/VALIDATION.md#linux)。

```sh
sudo apt install libpulse-dev libavcodec-dev libavutil-dev libswresample-dev libopus-dev libopusfile-dev libogg-dev
flutter pub get
cd example
flutter run -d linux
```

下表为 Android、iOS、macOS、Windows 和 Linux 的支持范围。

| 输入 | 当前支持 | 入口 |
| --- | --- | --- |
| PCM | s16le interleaved，8–192 kHz，mono/stereo | `write(bytes)`，可任意切块 |
| MP3 | Android：Media3（Android 16 真机通过）；Apple：AudioFileStream；Windows / Linux：MPEG-1/2 Layer III；free-format不支持 | `write(bytes)`，增量解析 |
| AAC-ADTS | AAC-LC mono/stereo；Apple 使用系统解析器，Android 使用 Media3，Windows / Linux 分帧后分别交给 Media Foundation / FFmpeg | `write(bytes)`，增量解析 |
| 裸 AAC | 双字节 AAC-LC ASC，索引频率8–96 kHz，mono/stereo，1024样本 | `writePackets(packets)`，每包完整且≤8192字节 |
| Ogg Opus | libogg + opusfile + libopus，48 kHz mono/stereo，单逻辑流，包含裁剪与gain | `OggOpusInput()` + `write` |
| 裸 Opus | libopus（Linux 使用系统版本，其余平台为 1.6.1），48 kHz mono/stereo 输出，完整2.5–120ms packets | `OpusPacketInput(channels: ...)` + `writePackets`，不含 Ogg/WebM |

运行验证覆盖 PCM24k单声道/48k双声道，以及对应 MP3/AAC fixture。
MPEG-2.5 仅验证了部分平台的 8 kHz 单声道样本，见[格式边界](docs/FORMAT_SUPPORT.md)。iOS 真机已完成 Profile 对照、四状态系统音频竞争及 Siri 中断恢复，完整功能矩阵与真实来电仍保留边界。
成熟解析器可能丢弃残尾/不兼容后续数据，completed 不证明音源完整；[平台边界](docs/FORMAT_SUPPORT.md)。
系统 decoder 可能隐藏 payload 损坏；不支持 seek、混音、流内换格式或 gapless 裁剪。

## 查询设备上的输入能力

```dart
final capabilities = await StreamAudioPlayer.capabilities();
print(capabilities.inputs); // 插件已实现且设备报告相应 decoder 的输入路径
print(capabilities.systemDecoders); // 相关系统 codec；不等于插件支持的输入
```

查询不创建播放器或激活音频会话。当前是输入路径级查询，不保证任意 profile/采样率可用。
Linux 动态链接系统 libopus，在 `systemDecoders` 中报告 opus。其他平台随包提供 libopus，在 `softwareDecoders` 中报告 opus。Ogg Opus 已经 libogg/opusfile 接入，使用 `OggOpusInput()` + `write`；WebM 尚未接入。
完整的平台、格式、限制来源与验证边界见 [格式支持矩阵](docs/FORMAT_SUPPORT.md)。

## 写入、线程和所有权

- 每个 stream 同时只能有一个未完成写入；必须 await 后再写。默认单批≤64KiB、
  编码输入容量256KiB、每批≤64包、解码容量500ms。配置范围见 `AudioBufferLimits`。
- 调用返回 Future 前同步复制输入（Windows / Linux 使用 TransferableTypedData，其他平台默认复制到原生内存），可立即复用入参。写入完成表示已接管，`endInput()` 表示不再接收输入，
  `done` 才表示最终播放结果。不要把这三个阶段混为一谈。
- Windows / Linux 在独立 isolate 调用原生解码与输出，其他平台使用原生工作队列。解码 PCM 不回传应用 isolate。队列满时施加背压，
  不继续积累 Dart 写入；stop/dispose 会解除等待，旧流句柄不能写入新一代。
- 编码队列预算另允许一个受 maxWriteBytes 限制的待接收批次和一个有上限的输出块；
  系统 codec/音频缓冲和 Flutter 运行时不属于该预算。详细容量见决策0003–0005，
  不能把 inputCapacityBytes 当作进程 RSS 上限。

## 会话、路由和错误恢复

会话策略当前固定为 external。宿主在开流前设置 iOS AVAudioSession；Android 宿主
请求和管理 audio focus，失焦时主动 pause/stop，恢复时根据用户意图决定是否继续。
插件不会自动抢焦点或配置后台播放。系统路由/引擎失效会明确结束当前流；恢复环境后
调用 `player.start(...)` 创建新流。不会自动重放无法确认已经播放的缓冲内容。

iOS 中断开始会使当前流以 `failed/audioInterrupted` 结束，并解除等待写入。
宿主须独立监听 AVAudioSession 的中断结束通知；已终止的流不会再发送结束中断事件，
也不能用 `resume()` 复活。宿主根据用户意图决定恢复，`setActive(true)` 成功后重新开流；
`shouldResume` 是系统提示，不会触发插件自动重播。

仓库保留 iOS／Android 独立辅助 App 和真机自动化脚本，覆盖四种播放状态下的音频竞争。
构建、运行和真实来电的覆盖边界见 [中断验证](tool/m9/README.md)。
Windows 监听默认播放端点及进程音频会话。切换默认输出、移除设备或会话格式失效报
`routeChanged`，独占抢占或会话断开报 `audioInterrupted`，音频服务关闭报
`mediaServicesReset`。普通共享播放、音量变化和静音不会主动结束流。
见 [Windows 验收](docs/VALIDATION.md#windows-parity)。

Linux 默认输出切换或播放流被移动时以 `routeChanged` 结束旧流，PulseAudio 连接丢失报 `mediaServicesReset`。

macOS 默认输出设备切换（包括同采样率切换）以 `routeChanged` 结束旧流；
自动回归与真实回调接入专项见 [路由验证](tool/m10/README.md)。日常 PR 不要求物理插拔；
每个独立通知通道在接入时用代表性真实切换验收；已验收且接入实现未变时，仅在相关bug后针对性复测。
M10 已通过 Android、iOS、macOS 原生 PCM 四状态注入，部分系统通知通道的真实接入仍待验证；有线耳机与蓝牙的兼容性覆盖另行记录。

| 错误码 | 含义与处理 |
| --- | --- |
| invalidInput / inputTooLarge | 参数、入口或批次大小不符，检查输入与配置 |
| busy | 有写入未结束，顺序 await |
| unsupportedFormat | codec/profile/ASC/格式变化不支持 |
| malformedInput / truncatedInput | 结构非法或 EOF 残缺，修正源数据后重新开流 |
| inputClosed / cancelled / disposed | 流或实例已关闭，旧句柄不再可用 |
| routeChanged / audioInterrupted / mediaServicesReset | 输出环境失效，恢复会话后重新开流 |
| decoderStalled / outputStalled | 未暂停且排空或输出背压持续 10 秒无进度时失败并释放等待。Linux 控制回执另有 250 ms 期限，见[失效处理](docs/decisions/0006-lifecycle-reliability.md) |
| nativeFailure / protocol | 原生输出或宿主协议异常，检查平台日志和版本 |

原生写入错误可能同时终结流；处理异常后应检查 `done`，不要对失败的流继续重试。
M5 系统事件处理与当前未验证项见 [0006](docs/decisions/0006-lifecycle-reliability.md) 和
[验收记录](docs/VALIDATION.md)。
