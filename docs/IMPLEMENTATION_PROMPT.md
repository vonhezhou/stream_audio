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
M4 已提交 c4ceae7，阅读 0005-aac-packets.md；一次 Android 完成超时未复现，详见 VALIDATION。
M5已接入外部会话策略下的路由/中断失败处理与EOF停滞检测，阅读0006。
三平台24项集成通过，含各60轮AAC开流和双实例持续播放。M5可靠性变更纳入本次提交，完整硬件验收仍保留边界。

M5 已提交 `85bdcdf`，继续 M6 性能优化；内存增长已定位VM Timeline，保留M1–M5已增加的回归，真实耳机本轮跳过。
用户明确当前没有耳机，先做其他验证；实际路由仍未测，不重复要求立即配合。
补充Android次级engine销毁20次、Darwin实际输出通知注入10轮、Android五分钟soak通过。
70次分钟级资源采样后段内存回落；后续小时级播放已通过，后续Profile已定位Timeline诊断元数据增长，详见VALIDATION。
真实耳机/iOS物理中断仍未验证，通知注入不能替代真实事件。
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

最新：用户明确跳过真实耳机，继续其它验证。iOS通知注入8项已通过、release已验证。
Android一小时测试首次安装受限；用户允许后重试通过，9600批共61分26.4秒，精确位置断言通过。
小时采样121次，线程57–61，Heap Alloc约38.4→76.0 MiB；
该历史观测已在后续Profile中定位为VM Timeline元数据，不要再当作插件泄漏证据。测试及采样已结束，Android开关恢复false。
使用soak_test.dart --plain-name 'AAC continuous' --dart-define=SOAK_BATCHES=9600。
采样脚本支持 --samples 132 --interval 30，可记录原生堆；计时必须从成功启动测试后算。
M5实现与验收记录按用户要求提交，真实耳机继续放到最后。

用户最新授权：先定位Android内存增长，真实耳机支持/验收放到最后，不重复请求耳机配合。
新增memory_test.dart和memory_driver.dart，使用flutter drive --profile（flutter test强制Debug）。
Profile复用示例诊断宿主，release仍不包含；测试两轮2400批AAC，EOF和stop两种结束方式，
记录baseline、dispose、空闲和Java GC后资源。Java GC不等同Dart/native GC，不能混淆。

Profile首次安装三次被系统拒绝，历史日志保留；用户之后允许安装，重试已通过。
静态分析、常规Release构建、Profile包含/Release排除诊断类检查均通过。
日志m5-memory-profile.log、m5-memory-analyze.log、m5-memory-release-build.log。

最新重试已完成：约34分钟Profile两轮通过，EOF与stop/dispose均回收worker至0。
heapprofd+匹配Build ID符号证明6MiB阶跃来自Dart VM Timeline异步轨道元数据表扩容。
运行中关闭Timeline后继续约11分41秒播放，原生堆不再持续增长；Java GC不清元数据表。
memory_driver已默认关闭Timeline，MEMORY_KEEP_TIMELINE=1可保留原设置；新增flutter_driver显式dev依赖。
更新驱动接入本次进程验证通过，静态分析/格式通过；没有再跑干净启动关闭Timeline的小时级release基线。
当前全部测试/采样进程已结束，Android开关false，手机临时trace已清理。
资料和复现入口tool/m5/README.md、VALIDATION最新章节。不要再重复等待此前安装确认。
内存定位阶段未改插件生产逻辑；本次提交包含此前M5生命周期实现与全部验收记录，真实耳机仍放到最后。


2026-09-30 接续：M6 第一轮为 Swift/Kotlin CompressedFramer 的批量 ring 复制。
读取 0007-framer-performance.md、tool/m6/README.md 和 VALIDATION 最新章节。
已有宿主微基准和环绕/所有权回归，不把分帧吞吐比例当成实际播放 CPU 收益。
下一步补 Profile 端到端调用、分配、CPU、延迟和欠载测量后再决定进一步优化；M6 尚未完成。
