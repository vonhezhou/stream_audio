# 新仓库接续开发 Prompt

你正在实现 stream_audio：独立 Flutter Federated Plugin，首期覆盖 iOS、macOS、Android。
先阅读 README.md、docs/STATUS.md、docs/ARCHITECTURE.md、docs/PLAN.md、docs/VALIDATION.md。
并阅读 docs/decisions/0001-native-foundations.md 和 0002-stream-contracts.md。
当前 M1 已完成验收：公共契约、原生实例生命周期、三平台 release 构建、
macOS 本机/iOS 模拟器/Android 16 真机运行及 native 清理测试通过。
M2 已接入 AVAudioEngine / AudioTrack PCM 输出及原创 fixture；Apple 平台各 9 项测试通过。
Android 容量换算错误已修复，修复版真机 9 项测试全部通过；M2 当前验收完成，变更尚未提交。
先读 docs/decisions/0003-pcm-output.md。MP3/AAC start 仍返回 unsupportedFormat。

从 PLAN 中第一个未完成里程碑开始，按可审查的逻辑变更推进。
下一阶段 M3 加入 MP3、AAC/ADTS，M4 加入裸 AAC-LC packets + ASC。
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
