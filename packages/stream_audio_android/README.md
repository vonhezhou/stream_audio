# stream_audio_android

Android Kotlin 实现。已支持独立实例、事件订阅、销毁和 engine detach 清理。
采用 API 24 / compileSdk 36 / Kotlin 2.4 开发基线。

已接入 s16le PCM、MP3 和 AAC-LC ADTS 流式输出。压缩格式验证边界见
[0004](../../docs/decisions/0004-compressed-streams.md)；裸 AAC-LC packets + ASC 已接入，范围见 [0005](../../docs/decisions/0005-aac-packets.md)。

详见[公共契约](../../docs/decisions/0002-stream-contracts.md)、
[开发计划](../../docs/PLAN.md)和[实际验证记录](../../docs/VALIDATION.md)。

Opus使用固定libopus1.6.1；裸packets与Ogg字节入口均已接入。
Ogg解析/裁剪采用libogg1.3.6和opusfile0.12；线程、资源上限与验证边界见
[0010](../../docs/decisions/0010-ogg-opus.md)。第三方源码校验manifest及许可随包保留。
