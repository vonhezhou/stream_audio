# Google / Gemini TTS PCM 样本

从本机 `tts_flow/apps/tts_flow_flutter_example/assets/fixtures/gemini/` 复制，
保留原始分块、音频字节和 manifest。来源工程通过 `googleai_dart` 和
`tts_flow_gemini` 调用 `gemini-3.1-flash-tts-preview`，声音为 `Kore`。
这里测试原生播放器接收 PCM 的路径，不包含供应商 SDK、HTTP/SSE 解包或线上调用。

三组均为 PCM s16le、24000 Hz、单声道，每块 1920 字节（40 ms）：

| 目录 | 块数 | 字节数 | 音频时长 | 首块到末块到达跨度 |
| --- | ---: | ---: | ---: | ---: |
| continuous | 63 | 120960 | 2.52 秒 | 1677 ms |
| jitter | 63 | 120960 | 2.52 秒 | 2527 ms |
| long_continuous | 1210 | 2323200 | 48.40 秒 | 14253 ms |

来源工程记录：短样本于 2026-10-21 使用固定文本 `This is a provider fixture.`
采集；长样本于 2026-10-22 使用独立固定测试段落采集，没有剪裁、填充或重复音频。
时间偏移在适配器输出处采集，从首块音频开始计时，不是原始 HTTP 分块，
也不包含请求到首块音频的等待时间。manifest 中的 `verifiedPlatforms` 保留来源记录，
本项目验证应以本文的验证结果为准。

`jitter` 与 `continuous` 的音频完全相同，首块之后的所有到达时间额外增加 850 ms。
这是派生时间序列，不代表供应商真实延迟。原始短样本自身也有 196 ms、235 ms 的
早期供给间隔，不能把目录名 `continuous` 理解为保证无断粮。

拼接音频的 SHA-256：

- continuous / jitter：`1bb527f5edddda64702eb0e763b3ad477edca8b6851f98d94aeae3f1d6de4786`
- long_continuous：`e78c699120a21cce79b1fe20fa458675ef97f988951790ec337851cfde6edd5a`

源工程的 `invalid` 未复制：它只把首块到达时间写成 1 ms，用于验证来源工程的
manifest 加载器拒绝非法元数据，不能验证 stream_audio 的原生解码错误。

## 验证方式

`integration_test/gemini_fixture_test.dart` 已加入完整回归入口。正常与长样本使用默认
缓冲配置，允许真实供给间隙触发 buffering，但每次播放后的 buffering 都必须恢复。
抖动用例将 startupWatermark 设为 20 ms，其他参数保留默认值：首块只有 40 ms，
若使用默认 60 ms 启播阈值，额外的 850 ms 间隙可能仅推迟启动，不能验证播放后断粮。
抖动用例明确要求至少一次播放后断粮并恢复。

与 MiMo 共用 PCM 回放检查：顺序 await write，按目标时间调度，受背压延迟时立即发送
下一块；验证完整排空、精确播放时长、单调进度和快照缓冲上限。长样本还要求写入被
有限容量约束，不能在 14.253 秒内把 48.40 秒音频全部接管到无限队列。
这不等于进程 RSS 或系统音频缓冲的内存测量。

从仓库的 `example` 目录运行：

```sh
flutter test integration_test/gemini_fixture_test.dart -d <device-id>
```

## 本项目验证结果

2026-10-22 在 macOS 27.0.1 原生路径通过 3/3：

- continuous、jitter 均完整播放至 2520000 µs，各观察到两次播放后断粮并恢复。
- long_continuous 完整播放至 48400000 µs，未观察到播放后断粮；写入耗时
  42489225 µs，快照缓冲峰值 5961333 µs，符合默认输入加解码容量上限。
- 三者均 completed、无错误、最终 buffered 为零；检查通过的缓冲数值来自快照，
  不表示每个瞬时值均被采样，也不表示已验证进程总内存上界。

同日 iPhone 17 / iOS 26.5 模拟器通过相同 3/3：短样本和抖动均观察到两次断粮
及恢复；长样本完整排空至 48400000 µs、无播放后断粮，写入耗时 42500186 µs，
快照缓冲峰值同为 5961333 µs。Android 和 iOS 真机本次未验证。

共用辅助逻辑后的 MiMo 5 项 macOS 回归也全部通过，静态分析通过。
首次 macOS 合并执行两个测试入口时，Gemini 3 项已通过，但 Flutter 切换至 MiMo
入口未能建立调试连接；随后独立运行 MiMo 入口通过 5/5，没有跳过断言或增大超时。
原始日志保存在 example 的 `build/validation/gemini-2026-10-22/`，不提交 Git。
iOS SDK 下载遇到镜像 404 后，仅对验证命令临时设置
`FLUTTER_STORAGE_BASE_URL=https://storage.googleapis.com`，未修改全局镜像配置。
