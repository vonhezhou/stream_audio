# stream_audio_platform_interface

包含输入配置、缓冲上限、状态/结果模型，以及可替换的 `AudioConnection` 平台契约。
默认 MethodChannel/EventChannel 适配器负责 ready 握手、协议编码和错误映射。

M2 已接入 s16le interleaved PCM 输出；MP3/AAC 的 `start` 仍返回 `unsupportedFormat`。
公共类型中的 MP3/AAC 是后续实现契约，不代表格式已经可用。

详见[公共契约](../../docs/decisions/0002-stream-contracts.md)、
[开发计划](../../docs/PLAN.md)和[实际验证记录](../../docs/VALIDATION.md)。
