# 新仓库接续开发 Prompt

你正在实现 stream_audio：独立 Flutter Federated Plugin，首期覆盖 iOS、macOS、Android。
先阅读 README.md、docs/STATUS.md、docs/ARCHITECTURE.md、docs/PLAN.md、docs/VALIDATION.md。
并阅读 docs/decisions/0001-native-foundations.md 和 0002-stream-contracts.md。
M1 提交 a05b7d8；M2 提交 91dfad2，三平台 PCM 已验收。
M3 已接入 MP3/AAC-ADTS 增量分帧与持续解码，阅读 0004-compressed-streams.md。
Apple 最终各 18 项集成、三平台 release、30 项 Dart 和 7 项 JVM 测试通过。
Android 最终 18 项真机测试全部通过，覆盖双声道和收紧后的输入槽预算。
M3 当前验收完成，已提交 1fa3701。
M4 裸 AAC packets + ASC 已接入，三平台各22项集成、release、30项Dart/9项JVM通过。
M4 尚未提交，阅读 0005-aac-packets.md；一次 Android 完成超时未复现，详见 VALIDATION。

下一阶段 M5 先追踪 Android 偶发超时，再补路由/焦点和长时压力；保留 M1–M4 回归测试。
从 PLAN 中第一个未完成里程碑开始，按可审查的逻辑变更推进。
优先复用合适的原生输出代码，保留来源与许可证；不要未经审查整体 fork。

目标是连续输入、持续解码和原生播放；不使用 localhost HTTP、临时文件或
播放列表伪装流式。网络 chunk 与编码 packet 分开，欠载与 EOF 分开，
提交完成与播放完成分开。解码后 PCM 在 native 内部流转。

先保证功能正确、背压有界、取消可靠、尾音完整，再做性能优化。
FFI/JNI、ring buffer、共享内存不是首期硬性要求；数据传输和解码/播放分离，
公共接口不暴露传输机制，所有权清晰，确保后续减少拷贝无需整体重构。
Swift/Kotlin 优先；必要时使用小型原生辅助层，不强制手写 C wrapper。

不要提前实现 Windows/Linux、Opus、seek、混音和通用音频图。
以当前工具链实际构建验证决策，不把上游主分支文档当作已发布能力。
新增功能同时完成有价值的契约、native 和设备测试；未验证条件准确留档。
每个里程碑结束更新 STATUS 和 PLAN。不要自动发布包或远端仓库。
