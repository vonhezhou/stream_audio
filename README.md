# stream_audio

通用 Flutter 流式音频播放器，采用 Federated Plugin 架构。
接收持续到达的音频字节或编码 packets，通过原生解码器和播放器输出。

**当前状态：M3 已提交（1fa3701）；M4 裸 AAC-LC packets + ASC 已接入，三平台各22项集成测试及 release 构建通过；Android 有一次未复现的超时，详见验收记录。**

首期目标：iOS、macOS、Android；raw PCM、MP3、AAC/ADTS、裸 AAC-LC + ASC。
后续接入 Windows/Linux。独立于 tts_flow、网络协议和具体 TTS Provider。

## 工程结构

| 目录 | 职责 |
| --- | --- |
| packages/stream_audio | 应用入口，关联默认平台实现 |
| packages/stream_audio_platform_interface | 共享模型、平台契约与通道适配器 |
| packages/stream_audio_darwin | iOS/macOS 共用 Swift / AVAudioEngine 输出 |
| packages/stream_audio_android | Android Kotlin / AudioTrack 输出 |
| example | 三平台开发和集成验证应用 |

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
部署目标采用 iOS 15 / macOS 12 / Android API 24；最低版本设备尚未实测。
当前 Apple 验证 SPM 路径，CocoaPods 尚未验证。

## 开发入口

- [分阶段计划与验收](docs/PLAN.md)
- [架构边界与待定事项](docs/ARCHITECTURE.md)
- [测试与性能验证](docs/VALIDATION.md)
- [继续开发的 Prompt](docs/IMPLEMENTATION_PROMPT.md)
- [当前开发状态](docs/STATUS.md)
- [原生基础与互操作评估](docs/decisions/0001-native-foundations.md)
- [公共 API、背压与生命周期契约](docs/decisions/0002-stream-contracts.md)

M1–M4 已通过当前功能矩阵；M5 继续可靠性验收，压缩格式边界见 [0004](docs/decisions/0004-compressed-streams.md)。功能实现前不强制 FFI、零拷贝或共享内存。
背压、缓冲上限、取消和内存所有权属于首期正确性要求。

## 发布状态

所有包暂设 publish_to: none。尚未选择本项目许可证、注册包名或配置远端。
复用第三方代码前记录版本、许可证和修改范围，并保留相应许可与署名。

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
