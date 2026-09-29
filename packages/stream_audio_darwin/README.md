# stream_audio_darwin

iOS/macOS 共用 Swift 实现。已支持独立实例、事件订阅和销毁，
iOS detach 与 macOS engine 释放清理；SPM 路径参与构建验证。

当前 M1 尚不播放音频；原生 `start` 明确返回 `unsupportedFormat`。
公共类型中的 MP3/AAC 是后续实现契约，不代表格式已经可用。

详见[公共契约](../../docs/decisions/0002-stream-contracts.md)、
[开发计划](../../docs/PLAN.md)和[实际验证记录](../../docs/VALIDATION.md)。
