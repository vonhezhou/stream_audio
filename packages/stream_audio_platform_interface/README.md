# stream_audio_platform_interface

包含输入配置、缓冲上限、状态/结果模型，以及可替换的 `AudioConnection` 平台契约。
默认 MethodChannel/EventChannel 适配器负责 ready 握手、协议编码和错误映射。

已接入 s16le PCM、MP3 和 AAC-LC ADTS 流式输出。压缩格式验证边界见
[0004](../../docs/decisions/0004-compressed-streams.md)；裸 AAC-LC packets + ASC 已接入，范围见 [0005](../../docs/decisions/0005-aac-packets.md)。

详见[公共契约](../../docs/decisions/0002-stream-contracts.md)、
[开发计划](../../docs/PLAN.md)和[实际验证记录](../../docs/VALIDATION.md)。
