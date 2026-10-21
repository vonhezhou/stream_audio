# MiMo PCM provider fixture

从本机 `tts_flow/apps/tts_flow_flutter_example/assets/fixtures/mimo/` 复制，
保留原始音频块和 manifest。短样本的来源工程记录：2026-10-20 使用 `mimo-v2.5-tts`、
`mimo_default` 和固定测试文本 `This is a provider fixture.` 采集；
这里只包含音频字节、音频参数和相对到达时间，无需凭据或网络即可回放。

- 格式：PCM s16le，24000 Hz，单声道；8 块，130560 字节，65280 帧，2.72 秒。
- `continuous`：原始音频事件，首块到末块到达跨度 484 ms。
- `jitter`：相同音频，在首块之后的所有到达时间加 850 ms；这是派生抖动，
  不能用来评价供应商的真实网络延迟。时间从首个音频事件起算，不包含首包延迟。
- 两份音频拼接后的 SHA-256 均为
  `9c28b994d4de15ecec1e77c271e5fe3da16e0f49076ac7e374e55b484d4b973b`。

`long_continuous` 是 2026-10-21 新采集的固定合成测试段落，模型及声音仍为
`mimo-v2.5-tts` / `mimo_default`，格式同上。156 个真实音频块共 2396160 字节，
1198080 帧，49.92 秒；块大小 7680–23040 字节。首块到末块到达跨度 10541 ms，
首偏移为零、后续非递减，每块都对齐完整 PCM 帧。拼接 SHA-256：
`b1278be60fa59c94f726788541a691f4d16431d4ff64347451800b710e5dc6ea`。
这是约 10.54 秒送达的 49.92 秒音频，用于验证背压，不是实时速率供给。

长样本回放测试保留原始分块和目标到达时间，校验最终帧数、进度单调、快照缓冲量
不超过配置的输入容量加解码容量，并检查写入耗时确实受到背压约束；不代表进程 RSS
或系统音频缓冲的内存测量。其他新增场景直接从此样本派生，无需复制二进制：

- 前 24 块使用较小缓冲预算，在块 6、12、18 前各停供 1 秒，校验三次断粮和恢复。
  这是派生时间序列，不沿用原始到达时间，也不代表供应商真实延迟。
- 第一块移除末字节，校验 `truncatedInput` 失败；随后同一播放器重新开流，
  仅写入 1 ms 音频并 EOF，校验短尾音也能排空。

源工程的 `invalid` 未复制：它把首块到达时间写成 1 ms，用于测试该工程的
manifest 加载器，不能验证 stream_audio 的原生解码错误。PCM 本身也无法识别
所有语义上的损坏；任意完整样本字节通常仍然是合法 PCM。

2026-10-20 在 stream_audio 的 macOS 原生路径上实测两项通过：连续播放无播放后
断粮；抖动触发播放后的 buffering 并恢复；均 completed、无错误、最终 position
精确为 2720000 µs、buffered 为零。

2026-10-21：macOS 原生路径 5/5 通过（两个短样本、长样本、三次断粮派生测试、
截断失败及短尾音恢复测试）。长样本完整排空至 49920000 µs，默认配置的快照
缓冲上界为 5961333 µs；写入受背压约束、播放位置单调。
Android 17 / API 37 arm64 模拟器也通过相同 5 项测试。Android 16 真机
23117RK66C 的 APK 构建成功，但安装被 `INSTALL_FAILED_USER_RESTRICTED`
拒绝，未运行设备回放；需在手机端允许 USB 安装后再复跑。iOS 本次未验证。
manifest 中的 `verifiedPlatforms` 保留源工程记录，本项目验证以本说明为准。

从仓库的 `example` 目录复跑：

```sh
flutter test integration_test/mimo_fixture_test.dart -d macos
flutter test integration_test/mimo_fixture_test.dart -d <android-device-id>
```

本次原始日志保存在 example 的 `build/validation/mimo-2026-10-21/`（不提交 Git）。
本机 Flutter 镜像返回 SDK 文件 404，Android 验证时仅对命令临时设置
`FLUTTER_STORAGE_BASE_URL=https://storage.googleapis.com`。另将迁移前含旧绝对路径的
Flutter/Gradle 本地缓存保留到 `example/.dart_tool/*before_mimo_20261021` 后重新生成，
未改动项目构建配置。

测试已纳入 `integration_test/all_test.dart`。回放按 manifest 时间调度，顺序 await
每次 write；若 native 背压超过下一块的目标时间，则该块在前一写入完成后立即发送，
不会并发写入或在 Dart 中累积待写队列。
