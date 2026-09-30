# stream_audio_platform_interface

包含输入配置、缓冲上限、状态/结果模型，以及可替换的 `AudioConnection` 平台契约。
默认适配器通过 FFI 传递音频载荷，MethodChannel 负责控制/票据确认，EventChannel 负责状态。
保留旧消息载荷通道用于兼容和对照；同步复制契约见 AudioConnection.copiesInputSynchronously。

已接入 s16le PCM、MP3 和 AAC-LC ADTS 流式输出。压缩格式验证边界见
[0004](../../docs/decisions/0004-compressed-streams.md)；裸 AAC-LC packets + ASC 已接入，范围见 [0005](../../docs/decisions/0005-aac-packets.md)。

详见[公共契约](../../docs/decisions/0002-stream-contracts.md)、
[开发计划](../../docs/PLAN.md)和[实际验证记录](../../docs/VALIDATION.md)。
