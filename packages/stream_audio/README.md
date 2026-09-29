# stream_audio

应用入口：`StreamAudioPlayer.create()`、`start()` 和按流隔离的 `AudioStream`。
Dart 层实现输入复制、单写入背压入口、取消与互斥终态。

已接入 s16le PCM、MP3 和 AAC-LC ADTS 流式输出。压缩格式验证边界见
[0004](../../docs/decisions/0004-compressed-streams.md)；裸 AAC-LC packets + ASC 已接入，范围见 [0005](../../docs/decisions/0005-aac-packets.md)。

详见[公共契约](../../docs/decisions/0002-stream-contracts.md)、
[开发计划](../../docs/PLAN.md)和[实际验证记录](../../docs/VALIDATION.md)。
