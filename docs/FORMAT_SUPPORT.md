# 格式支持与能力查询

更新：2026-09-30，M7 收尾（Android 16 真机最新完整 39 项通过）。下表描述当前插件，不是操作系统所有音频能力的列表。
Android 最低 API 24、iOS 15、macOS 12 是部署目标，不代表这些最低版本已经实机验收。

## 当前插件输入

Windows（2026-12-18）使用 WinMM 输出。无 waveOut 设备时 inputs 为空，否则提供
pcm 和可创建对应 Media Foundation 解码器的 mp3、adts、aacPackets。
随包的 Opus DLL 可用时，softwareDecoders 含 opus，有输出设备时 inputs 增加 oggOpus 和 opusPackets。
systemDecoders 独立报告可实例化的 mp3 和 aac，实际采样率及声道组合仍需系统协商。

Linux（Ubuntu 24.04 x64）通过 PulseAudio 输出，无法连接服务时 inputs 为空。
MP3 与 AAC 来自系统 FFmpeg，Opus 来自系统 libopus，均列在 systemDecoders。
运行时需要安装构建时链接的共享库，已验证 [PipeWire 1.0.5 的 PulseAudio 兼容服务](VALIDATION.md#linux-pipewire)，未验证其他发行版。

Windows 和 Linux 共用以下分帧与输入约束。

- PCM 沿用 PcmInput 的 s16le 范围。
- MP3 支持 MPEG-1/2 Layer III、索引码率、前导 ID3v2.2–2.4（每个标签内容至多 16 MiB）
  和尾部 ID3v1。暂不支持 MPEG-2.5、free-format 或流内变更声道数和采样率。
- AAC-LC 支持索引频率 8–96 kHz、单声道或双声道。ADTS 每帧仅允许一个 raw_data_block，
  可带 CRC（跳过，不验值）。裸 AAC 需要规范双字节 ASC，1024 样本，每包非空且不超过 8192 字节。
  不支持 HE-AAC、PCE、MP4 容器或流内换格式。
- MP3 / ADTS 残缺帧在 EOF 报 truncatedInput，不保证探测编码载荷中的所有损坏。
- Opus 输出 48 kHz 单声道或双声道。Ogg 接受任意切块的单逻辑流，支持 mapping family 0/1、
  pre-skip、末尾裁剪和增益。裸包须按序提供完整 packet，每包至多 65536 字节，无容器裁剪。
  不支持 WebM、RTP 封装或链式 Ogg。
- 裸 Opus 的 inputCapacityBytes 至少 65536，其余压缩格式至少 8192，裸包队列至多 1024 包。
  设备与样本见 [Windows 对齐验证](VALIDATION.md#windows-parity)、[Opus](VALIDATION.md#windows-opus) 和 [MP3 / AAC](VALIDATION.md#windows-mp3-aac)。

Android、iOS 和 macOS 三平台共用以下公开输入范围；具体设备还必须有对应 decoder。

| 输入 | Android | iOS | macOS | 当前范围与限制来源 |
| --- | --- | --- | --- | --- |
| PCM bytes | 已接入 | 已接入 | 已接入 | s16le interleaved、8–192 kHz、1/2 声道；输入／输出契约限制 |
| MP3 bytes | 已接入 | 已接入 | 已接入 | Android 改为 Media3 Layer III 解析（JVM/构建及 Android 16 真机通过），free-format 不支持；Apple 已改 AudioFileStream，验证 MPEG-1/2 mono/stereo，free-format 不列入支持；更多变体以系统能力及实测为准 |
| AAC ADTS bytes | 已接入 | 已接入 | 已接入 | Android 改为 Media3 AdtsExtractor，当前承诺 AAC-LC mono/stereo（Android 16 真机通过）；Apple 已改 AudioFileStream + 系统 ASBD/cookie，当前验证 AAC-LC，输出限 mono/stereo |
| AAC packets + ASC | 已接入 | 已接入 | 已接入 | 双字节 AAC-LC ASC、索引频率 8–96 kHz、1/2 声道、1024 样本；配置解析／decoder 适配限制；每包≤8192 bytes |
| Opus packets | 已接入 libopus | 已接入 libopus | 已接入 libopus | 完整有序包、48 kHz 输出、1/2 声道；不含容器 pre-skip/尾部裁剪，验收见 VALIDATION |
| Ogg Opus bytes | 已接入 | 已接入 | 已接入 | libogg/opusfile/libopus；单逻辑流、mono/stereo（mapping family 0/1已在macOS、iOS模拟器和Android真机验证）、48kHz；裁剪与gain；验收见 VALIDATION |
| WebM Opus bytes | 未接入 | 未接入 | 未接入 | 另需 WebM demux，不能当作 Ogg 或裸 packets 输入 |

[MPEG-2.5 专项](VALIDATION.md#旧版-android-与-apple-接入)仅验证 8 kHz、单声道、24 kbps CBR 的 Layer III。
Android API 24、28、37 模拟器、iOS 27.2 模拟器和 macOS 27.3 通过。该样本不扩展 Windows / Linux 的格式范围，
也不代表其他系统解码器、码率或 free-format 均可用。

MP3/ADTS 的输入可任意切块；AAC packets 必须保留 access unit 边界。
`Mp3Input` 不表示支持 MP4/WebM 中的音轨，`AdtsInput` 不表示支持 .m4a/MP4 或任意 AAC profile。
MP3/AAC 不支持切换流内参数，不做 gapless encoder delay/padding 裁剪。两端依成熟解析器行为，可能丢弃残尾、垃圾或不兼容后续数据，不保证所有变化都报错。
非空且完全没有有效包会失败；completed 不证明源文件完整。Apple 资源和错误边界见 [0011](decisions/0011-apple-stream-parser.md)，
Android 新路径见 [0012](decisions/0012-android-media3-parser.md)，raw AAC 见0005。
Android MP3 的 ID3 总预算为256KiB（资源限制）；Media3严格固定1.9.3，宿主其他版本须对齐。

## 系统能力与验证范围

| 平台 | 系统证据 | 插件／设备验证边界 |
| --- | --- | --- |
| Android | 官方列出 MP3、AAC-LC/HE-AAC 等及 Android 5.0+ Opus 解码；运行时枚举普通非 encoder codec 的 MIME | 已有 Android 16 PCM/MP3/AAC 播放测试；不因系统支持而宣称插件支持 HE-AAC/Opus；最低 API 未测 |
| iOS | 运行时通过 AudioFormat 的 DecodeFormatIDs 查询；不能从 macOS 结果推定所有 iOS 版本 | 历史 iOS 模拟器功能矩阵及 iPhone 12 Profile 已通过；本轮 iOS 27 模拟器查询含 MP3/AAC/Opus，不代替最低 OS 或真机 Opus 解码验证 |
| macOS | 本机 27.0.1 枚举到 MP3/AAC/Opus，48 kHz 单/双声道 AVAudioConverter 创建成功 | 另有合成 Opus packets 解码出 PCM 的探针，但样本数有未解释差异，不是 Opus 播放验收；最低 macOS 未测 |

来源：[Android 官方支持表](https://developer.android.com/media/platform/supported-formats)、
[Apple Opus format ID](https://developer.apple.com/documentation/coreaudiotypes/kaudioformatopus)、
[Apple Audio Format Services](https://developer.apple.com/documentation/audiotoolbox/audio-format-services)。
Apple 本地 SDK `AudioFormat.h` 说明 DecodeFormatIDs 返回可用作 converter 输入的格式 ID。

## 业务查询

```dart
final capabilities = await StreamAudioPlayer.capabilities();
if (capabilities.inputs.contains('mp3')) {
  // 可以选择插件已接入的 MP3 路径；音源还须满足上表的格式范围。
}
// OS 与软件解码器分开报告；分别查询 opusPackets / oggOpus 输入。
print(capabilities.systemDecoders);
print(capabilities.softwareDecoders);
```

- 查询不创建播放器、不打开音频输出，也不激活音频会话。
- `inputs`：插件已实现、且有系统或 bundled decoder 的输入标识；PCM 不依赖压缩 decoder。
- `softwareDecoders`：插件随包提供的解码器，当前为 opus；无需依赖 OS Opus 支持。
- `systemDecoders`：仅列出与本项目相关的 mp3/aac/opus，不是系统全部 codec 清单。
- 枚举不能保证某个采样率/profile 的 converter 一定创建成功，也不能保证任意音频数据可解码。
  `start`/播放期间的 `unsupportedFormat` 等错误仍需处理。
- 本轮查询是输入路径级能力，精确 profile/参数查询尚未实现；限制以本页为准。
- 查询失败明确报错，不能把失败当作“支持列表为空”；自定义旧 backend 默认返回 unsupportedOperation。
- 输入标识集合不可修改；后续增加格式可扩展标识，不使旧客户端的解析失败。


原始Opus packets使用方式：

```dart
final stream = await player.start(AudioStreamConfig(input: OpusPacketInput(channels: 1)));
await stream.writePackets(packets); // 完整编码包，不能传Ogg/WebM网络chunk
await stream.endInput();
final result = await stream.done;
```

限制与依赖来源见 [0009](decisions/0009-opus-packets.md)。

Ogg Opus 使用方式：

```dart
final stream = await player.start(AudioStreamConfig(input: const OggOpusInput()));
await for (final chunk in responseBytes) { await stream.write(chunk); }
await stream.endInput();
final result = await stream.done;
```

不接受WebM、链式/多路Ogg；metadata packet≤256KiB、audio packet≤65536bytes，
这是插件资源预算而非codec限制。libogg/opusfile可能重同步或丢弃坏页/残尾，
缺少EOS也可能完成且保留padding；completed不证明源完整。
初始化、裁剪与有界缓冲方案见 [0010](decisions/0010-ogg-opus.md)，
最新职责及错误边界见 [0013](decisions/0013-ogg-parser-responsibility.md)。


## 单流切块与多个独立 Ogg 文件

`OggOpusInput()` 的多次 `write` 始终属于同一个连续逻辑流，写入边界不是新文件边界。
单个文件可任意切块；两份独立 Ogg 文件即使采样率、声道相同，也不属于这个契约。
不要把播放列表中两个文件的字节依次传入同一个 `OggOpusInput`：它会以
`malformedInput` 失败，而不是自动切换文件或静默忽略后半段。

独立文件应逐个 `player.start(...)`，写完后 `endInput()`，等待 `done` 再启动下一条流。
这也能保留各文件自己的初始化、pre-skip 和尾部裁剪；不承诺跨文件无缝连接。

2026-10-22 新增回归复用了 `tts_flow/derived_opus/jitter` 的两份实际独立文件，
复制为本仓库自包含资产，来源与 SHA-256 记录在
`example/assets/audio/opus_independent_segments.json`。用例覆盖整串送入、分文件送入
（间隔 2500 ms）、第二个 Ogg 文件头跨 write 拆开三种情况；失败后仍能在同一播放器
分别开流完整播放 1 秒和 1.72 秒。它与单文件重切块、已起播后欠载恢复测试是不同的输入契约。
