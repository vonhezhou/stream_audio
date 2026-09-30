# 开发计划

状态：M0–M4 已通过当前功能矩阵（M4 提交 c4ceae7）；M5 已提交 `85bdcdf`（硬件覆盖边界保留），M6 进行中。
M4 Android 曾出现一次完成超时，额外重复未复现；M5 优先追踪，未宣称修复。
每个里程碑通过验收后再标记完成。
一期交付 M1–M5；M6 是功能完成后的性能优化；Windows/Linux 为后续阶段。

## M0 — 仓库准备

- [x] 四包 workspace、Darwin/Android 注册骨架、三平台示例。
- [x] 架构、阶段、验收和接续 prompt。
- [x] 依赖解析、格式、静态分析；记录实际验证与环境限制。

## M1 — 技术验证和契约

进度：

- [x] 固定版本源码/许可证/测试审查、独立互操作探针与初始传输决策。
  见 [0001 决策记录](decisions/0001-native-foundations.md)。
- [x] 公共输入、生命周期与有界写入契约，30 项 Dart 测试。
  见 [0002 决策记录](decisions/0002-stream-contracts.md)。
- [x] 三平台 release 构建、部署目标选择和 native 清理测试。
- [x] macOS / iOS 模拟器宿主创建/销毁集成验证。
- [x] Android 真机宿主运行验证：23117RK66C / Android 16 API 36，
  2 项生命周期集成测试通过，含 30 轮创建/销毁。

建议拆为三个可审查提交/PR：

1. `evaluate-native-foundations`：审查两个 PCM 库的固定版本、许可证和测试；
   记录哪些原生逻辑可复用。评估直接互操作工具链，避免仅依据 README 决策。
2. `define-stream-contracts`：输入配置、bytes/packet 区分、控制、事件、所有权、
   背压、空流、错误和互斥终态；平台契约测试；不暴露传输实现。
3. `native-build-smoke`：三平台创建/销毁实例，选定最低版本和初始传输。
   native 资源与 engine detach 清理可验证，记录 release 构建结果。

验收：三平台构建与实例生命周期可验证；决策文档说明复用与传输选择；
公共契约足以实现 PCM，尚不声明压缩格式可用。

## M2 — 三平台 PCM 纵向链路

当前进度：

- [x] AVAudioEngine / AudioTrack 输出、半帧保留、有界队列与可取消写入。
- [x] 原创 PCM fixture、暂停/恢复/停止与输入抖动示例。
- [x] macOS / iOS 模拟器各 9 项 PCM + 生命周期集成测试通过。
- [x] Android 修复版完整运行验收：Android 16 真机 9 项集成测试全部通过，
  含容量换算回归、满队列取消和快速重启；三平台 release 构建均通过。


建议提交：`pcm-darwin` → `pcm-android` → `pcm-example-and-contract-tests`。

- s16le interleaved，显式输入参数；native 解码/渲染线程边界。
- 任意字节切块的残余处理、有界缓冲、背压、启动/恢复水位。
- pause/resume/stop/endInput/dispose，内容进度、欠载和 drain 完成。
- 多实例、连续开新流、流代次过滤；stop 解锁等待者。
- 示例提供 fixture 播放、切块和抖动、缓冲量/事件显示。

验收：三平台确定性 PCM 连续播放；尾音完整，完成仅一次；
暂停队列满后仍能停止；长时间供数不足可恢复；内存有界。

## M3 — MP3 / AAC-ADTS 字节输入

- [x] MP3/ADTS 增量分帧、标签/配置变化/截断边界，Swift/Kotlin 原生检查。
- [x] AVAudioConverter / MediaCodec 持续解码，共用有界 PCM 输出。
- [x] 原创 mono/stereo fixture，Apple 两平台各 18 项最终集成测试与三平台 release。
- [x] Android 首轮 5 项 mono 压缩格式运行验证。
- [x] Android 16 真机最终 18 项回归全部通过，含双声道与收紧后的输入槽预算。


建议提交：`incremental-framing` → `decode-darwin` → `decode-android`。

- 任意网络切块下保持增量解析状态，获取真实格式并持续解码。
- MP3 帧与 AAC/ADTS 完整 access unit；配置、标签和错误处理范围明确。
- 复用 PCM 输出；不让 decoded PCM 回到 Dart。
- endInput 排空 parser/decoder；截断和损坏输入明确失败。

验收：三平台 MP3/AAC-LC ADTS；不同切块同源解码结果一致
（记录数值容差和 encoder delay/padding），无重复、丢帧或尾部截断。

## M4 — 裸 AAC packets + ASC

- [x] 双字节 AAC-LC ASC 校验、完整 packet 有界队列、两端原生 decoder 映射。
- [x] macOS 22 项集成测试通过，含 mono/stereo 同源 ADTS 精确比对。
- [x] JVM 9 项、Swift ASC/队列独立检查与 30 项 Dart 测试通过。
- [x] iOS / Android 各22项完整集成回归与三平台 release 构建。
- Android 前轮1次完成超时原因未定位，最终重复通过；记录在 VALIDATION，M5追踪。

建议提交：`aac-packet-input` → `aac-platform-mapping`。

- 完整 access unit + ASC，支持批量 packet 且保留边界。
- ASC 转平台配置；明确不支持 profile 和参数变化错误。
- 与同源 ADTS 输入比较样本数和内容；错误 ASC/packet 可诊断。

验收：三平台裸 AAC-LC 可持续解码与播放；不依赖 ADTS 补头绕过协议。

## M5 — 可靠性和一期验收

- [x] M4 提交 `c4ceae7`。
- [x] 外部会话策略保持；原生中断/路由失效与 EOF 停滞错误已接入。
- [x] 每平台60轮开流、双实例持续播放、Android短时资源采样与三平台24项完整回归。
- [x] Android engine detach 对活跃输出清理的单元测试。
- [x] Android真实次级engine销毁：20次暂停输出/等待写入取消与线程回收；Darwin通知注入10轮。
- [x] Android五分钟及61分26.4秒连续AAC通过，小时级精确位置/缓冲/EOF验收通过。
- [x] Profile两轮内存/回收对照通过，heapprofd定位VM Timeline元数据增长；关闭后约12分钟观察稳定，驱动默认关闭记录。
  此项不等于全平台无泄漏保证或从干净启动关闭Timeline的一小时release基线。
- [x] iOS模拟器四类系统通知注入×四种输入/双实例，共8项通过。
- [ ] 真实来电/物理路由切换：用户明确真实耳机支持/验收推到最后，不阻塞当前内存定位；真实iOS事件留为设备边界。
- [x] 三平台 release 与公共支持/错误/所有权文档。


建议提交：`platform-lifecycle` → `stress-and-release-matrix` → `public-docs`。

- Apple 会话中断、路由；Android audio focus、路由和 engine detach。
- 多实例、快速 stop/restart、取消/完成/错误交错、长时间运行。
- 三平台 release 验证，设备、OS、采样参数和未验证项留档。
- README 使用示例、支持矩阵、线程/内存契约、限制和错误码。

验收：docs/VALIDATION.md 中必测矩阵通过；无无界内存、旧回调污染、
死锁、重复完成。真机未验证必须明确，不能用模拟器结果代替。
不自动发布 pub.dev；许可证、包名、维护者与发布身份另行确定。

## M6 — 基于测量的性能优化

- [x] Swift / 宿主 JVM 分帧微基准：固定 M5 基线、相同 fixture/切块、前后吞吐与结果核对。
- [x] 两平台 ring 批量复制，Swift 移除 packet 临时数组；单字节路径与所有权保持。
- [x] 新增74组环绕/CRC/输入限额/保留 packet 测试及回归，记录见 VALIDATION。
- [ ] 端到端调用、分配、CPU、首播/写入尾延迟、欠载基线；Android ART / iOS 性能对照。
- [ ] 根据端到端热点决定是否进一步优化传输或批处理，并完成对应平台压力验收。

本轮决策：[0007](decisions/0007-framer-performance.md)；复跑：[tool/m6](../tool/m6/README.md)。
微基准吞吐不等于播放器整体 CPU/功耗收益，M6 尚未标记完成。

- 先记录基线：复制次数、分配、跨语言调用、CPU、延迟、欠载。
- 根据热点选择直接互操作、批处理、buffer pool、ring buffer、lease。
- 新旧通道共用公共 API 与契约测试，逐项比较吞吐量和尾延迟。
- 压力下验证所有权、环绕、回收和 dispose，不以吞吐量换数据正确性。

## 后续平台

Windows/Linux 添加独立实现包，沿用输入与生命周期契约；
系统解码器/音频输出方案另做调查，不在首期创建无功能实现。
