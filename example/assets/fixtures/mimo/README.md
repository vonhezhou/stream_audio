# MiMo PCM provider fixture

从本机 `tts_flow/apps/tts_flow_flutter_example/assets/fixtures/mimo/` 复制，
保留原始音频块和 manifest。来源工程记录：2026-10-20 使用 `mimo-v2.5-tts`、
`mimo_default` 和固定测试文本 `This is a provider fixture.` 采集；
这里只包含音频字节、音频参数和相对到达时间，无需凭据或网络即可回放。

- 格式：PCM s16le，24000 Hz，单声道；8 块，130560 字节，65280 帧，2.72 秒。
- `continuous`：原始音频事件，首块到末块到达跨度 484 ms。
- `jitter`：相同音频，在首块之后的所有到达时间加 850 ms；这是派生抖动，
  不能用来评价供应商的真实网络延迟。时间从首个音频事件起算，不包含首包延迟。
- 两份音频拼接后的 SHA-256 均为
  `9c28b994d4de15ecec1e77c271e5fe3da16e0f49076ac7e374e55b484d4b973b`。

源工程的 `invalid` 未复制：它把首块到达时间写成 1 ms，用于测试该工程的
manifest 加载器，不能验证 stream_audio 的原生解码错误。PCM 本身也无法识别
所有语义上的损坏；任意完整样本字节通常仍然是合法 PCM。

2026-10-20 在 stream_audio 的 macOS 原生路径上实测两项通过：连续播放无播放后
断粮；抖动触发播放后的 buffering 并恢复；均 completed、无错误、最终 position
精确为 2720000 µs、buffered 为零。此处未验证 Android 或 iOS。
manifest 中的 `verifiedPlatforms` 保留源工程记录，本项目验证以本说明为准。

从仓库的 `example` 目录复跑：

```sh
flutter test integration_test/mimo_fixture_test.dart -d macos
```

测试已纳入 `integration_test/all_test.dart`。回放按 manifest 时间调度，顺序 await
每次 write；若 native 背压超过下一块的目标时间，则该块在前一写入完成后立即发送，
不会并发写入或在 Dart 中累积待写队列。
