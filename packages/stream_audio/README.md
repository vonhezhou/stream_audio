# stream_audio

应用入口：`StreamAudioPlayer.create()`、`start()` 和按流隔离的 `AudioStream`。
Dart 层实现输入复制、单写入背压入口、取消与互斥终态。

当前 M1 尚不播放音频；原生 `start` 明确返回 `unsupportedFormat`。
公共类型中的 MP3/AAC 是后续实现契约，不代表格式已经可用。

详见[公共契约](../../docs/decisions/0002-stream-contracts.md)、
[开发计划](../../docs/PLAN.md)和[实际验证记录](../../docs/VALIDATION.md)。
