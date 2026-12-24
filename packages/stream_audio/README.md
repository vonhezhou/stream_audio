# stream_audio

[通过 Git 接入](../../README.md#通过-git-接入)只需声明主包，五个平台实现随主包解析。

## 选择播放入口

单个音频流使用 `StreamAudioPlayer.create()` 和 `start()`。按顺序播放多个独立文件或请求时使用 [AudioSequence](../../README.md#有序播放多个独立字节流)。每个逻辑输入只调用一次 `openStream`，依次等待各块 `write` 和最后的 `endInput`。可在上一段 `done` 之前提交下一段。用每段的 `done` 区分完成、停止和失败，结束时等待 `sequence.dispose()`。

普通序列默认接纳当前段和一个后继段。同格式短 PCM 会根据剩余播放时长和设备容量自动增加预取，最多六段。用 `AudioBufferLimits(maxPcmSegments: 2)` 可固定为双段。

解码容量 500 ms，起播水位 60 ms，恢复水位 120 ms。兼容格式可共享 PCM 输出。MP3、ADTS 和 Ogg Opus 分段独立解码，单个文件的网络分块始终属于同一输入。序列无需依赖 TTS 框架。若 `needsRecreation` 为真，销毁失效序列并给新请求创建新序列。

## 单流接口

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
