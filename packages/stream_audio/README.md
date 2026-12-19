# stream_audio

[通过 Git 接入](../../README.md#通过-git-接入)只需声明主包，五个平台实现随主包解析。

应用入口：`StreamAudioPlayer.create()`、`start()` 和按流隔离的 `AudioStream`。
Dart 层保证返回 Future 前完成输入复制（默认委托 FFI 连接同步复制到原生内存）、单写入背压入口、取消与互斥终态。

已接入 s16le PCM、MP3 和 AAC-LC ADTS 流式输出。压缩格式验证边界见
[0004](../../docs/decisions/0004-compressed-streams.md)；裸 AAC-LC packets + ASC 已接入，范围见 [0005](../../docs/decisions/0005-aac-packets.md)。

详见[公共契约](../../docs/decisions/0002-stream-contracts.md)、
[开发计划](../../docs/PLAN.md)和[实际验证记录](../../docs/VALIDATION.md)。

原始 Opus packets 已通过固定 libopus 接入：`OpusPacketInput(channels: 1/2)` + `writePackets`，输出48kHz。
不接收Ogg/WebM，不做pre-skip/尾部裁剪；见[0009](../../docs/decisions/0009-opus-packets.md)。

Ogg Opus 使用 `OggOpusInput()` + `write`，支持任意切块并处理pre-skip与尾部裁剪；
单逻辑流、mono/stereo，资源边界见[0010](../../docs/decisions/0010-ogg-opus.md)。WebM尚未接入。
