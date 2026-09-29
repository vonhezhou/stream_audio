# stream_audio

通用 Flutter 流式音频播放器，采用 Federated Plugin 架构。
接收持续到达的音频字节或编码 packets，通过原生解码器和播放器输出。

**当前状态：前期初始化。尚无播放 API、解码器或可用播放器。**

首期目标：iOS、macOS、Android；raw PCM、MP3、AAC/ADTS、裸 AAC-LC + ASC。
后续接入 Windows/Linux。独立于 tts_flow、网络协议和具体 TTS Provider。

## 工程结构

| 目录 | 职责 |
| --- | --- |
| packages/stream_audio | 应用入口，关联默认平台实现 |
| packages/stream_audio_platform_interface | 共享模型和平台契约（M1 实现） |
| packages/stream_audio_darwin | iOS/macOS 共用 Swift 源码与原生注册 |
| packages/stream_audio_android | Android Kotlin 源码与原生注册 |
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
原生工程由 Flutter 3.47.5 模板创建；最低 OS/构建要求将在 M1 验证后确定。

## 开发入口

- [分阶段计划与验收](docs/PLAN.md)
- [架构边界与待定事项](docs/ARCHITECTURE.md)
- [测试与性能验证](docs/VALIDATION.md)
- [继续开发的 Prompt](docs/IMPLEMENTATION_PROMPT.md)
- [本次初始化验证记录](docs/STATUS.md)

首先完成 M1，再推进 PCM。功能实现前不强制 FFI、零拷贝或共享内存。
背压、缓冲上限、取消和内存所有权属于首期正确性要求。

## 发布状态

所有包暂设 publish_to: none。尚未选择本项目许可证、注册包名或配置远端。
复用第三方代码前记录版本、许可证和修改范围，并保留相应许可与署名。
