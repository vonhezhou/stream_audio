# 开发计划

状态：M0–M4 已通过当前功能矩阵（M4 提交 c4ceae7）；M5 已提交 `85bdcdf`（硬件覆盖边界保留），M6 已阶段收尾（`c1194f2`），M7、M8 已按当前支持矩阵验收；M9 已按系统竞争与 Siri 的已验证范围收尾（真实来电保留为覆盖边界），M10 正在推进。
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

## M6 — 基于测量的性能优化（阶段收尾）

- [x] Swift / 宿主 JVM 分帧微基准：固定 M5 基线、相同 fixture/切块、前后吞吐与结果核对。
- [x] 两平台 ring 批量复制，Swift 移除 packet 临时数组；单字节路径与所有权保持。
- [x] 新增74组环绕/CRC/输入限额/保留 packet 测试及回归，记录见 VALIDATION。
- [x] 公共API Profile测试与macOS前后对照，记录调用次数、CPU、状态事件延迟、写入分位耗时和buffering转换。
- [x] Android真机Profile前后各8组通过，与macOS对照一起归档（共32组）。
- [x] Swift Instruments真实分配前后对照、macOS实际播放CPU/分配采样归因；没有证据宣称整体CPU收益。
- [x] iOS真机Profile前后各8组通过；三平台合计48组，未证实整体CPU收益。
- [ ] 更多格式和平台分配归因覆盖（本轮真实分配对照为Swift/macOS）。
- [ ] 根据端到端热点决定是否进一步优化传输或批处理，并完成对应平台压力验收。

本轮决策：[0007](decisions/0007-framer-performance.md)；复跑：[tool/m6](../tool/m6/README.md)。
微基准吞吐不等于播放器整体 CPU/功耗收益。用户于2026-09-30确认按现有成果收尾，
剩余性能覆盖与进一步优化延后，不作为功能开发前置条件；不宣称原计划所有覆盖均已完成。

- 先记录基线：复制次数、分配、跨语言调用、CPU、延迟、欠载。
- 根据热点选择直接互操作、批处理、buffer pool、ring buffer、lease。
- 新旧通道共用公共 API 与契约测试，逐项比较吞吐量和尾延迟。
- 压力下验证所有权、环绕、回收和 dispose，不以吞吐量换数据正确性。

## M7 — 格式能力梳理与成熟解析／解码方案接入

执行顺序（用户于2026-09-30最新确认）：M7 格式与解析／解码 → M8 通信通道 →
M9 真实 iOS 中断 → M10 耳机／输出路由切换。此安排替代此前“整体功能完成后再评估解析器”的待办顺序。
M6 保持阶段收尾，不继续扩展手写分帧器局部优化或性能覆盖。
M7 目标是兼容性与可维护性，完成方案接入，不止于调研；不以吞吐提升作为主要验收标准。

职责边界（用户于2026-09-30确认，优先于先前严格分帧错误要求）：

- 插件管理任意网络切块的缓冲、已消费字节、所有权、背压、EOF/欠载、取消、原生输出和Dart状态通知。
- 编码/容器格式规则交给成熟库：同步、帧长、编码变体、标签/初始化信息及编码延迟/尾部裁剪。
  优先使用完整公开流式接口，不默认采用库内部帧头函数再由插件拼装完整分帧器。
- 不以保留现有手写分帧器的全部错误行为作为替换前提。根据库的实际能力说明截断、损坏、
  重同步与残尾处理，不额外维护平行格式解析器来保证识别所有损坏；错误语义变更须明确记录。
- 保持流式生命周期与内存边界；资源上限与编码格式支持分开说明。
- 裸AAC/Opus packet入口保留调用者已有的access unit/packet边界；字节流入口由成熟库恢复边界。
  不能把HTTP读取chunk等同于编码packet，也不要求普通MP3/ADTS/Ogg使用者自行分帧。
- Ogg额外层已复核：保留分配前资源检查，移除人为严格序号/残尾策略和family0限定，见0013。
- 依赖许可优先BSD/MIT等宽松许可；mpg123的LGPL2.1方案不作为默认生产选型。

- [x] 建立当前 Android / iOS / macOS × OS 版本 × 编码/profile × 输入封装的支持矩阵（FORMAT_SUPPORT），
  分别标注系统解码能力、插件接入能力、已实测范围和限制来源。
  当前限制不全来自 native decoder：分帧、输入契约和输出能力也会收窄支持范围。
- [x] 梳理 PCM、MP3、AAC 的现有限制，采用成熟增量解析器或可接收连续字节的解码库，
  替换自写分帧路径；具体平台与格式的替换范围按选型证据落实并记录。
- [x] 将 Opus 纳入接入目标，首批选择裸 packets与Ogg，WebM明确未接入；初始化参数与能力查询已落实。
  分别验证系统解码接口及最低目标 OS，必要时评估成熟软件解码库，不能将容器不支持等同于 codec 不支持。
- [x] 接入输入路径级能力查询 `StreamAudioPlayer.capabilities()`，分别返回插件输入与系统 codec；
  精确 profile/参数能力仍以支持矩阵为准，不将枚举结果作为任意配置可播放的保证。


第五轮：Apple MP3/ADTS 已改为 AudioFileStream + 既有 AVAudioConverter，
小块合并适配、所有权、EOF 行为和验证见 [0011](decisions/0011-apple-stream-parser.md)。
Android 替换和 Ogg 重复校验层评估仍待推进，M7 尚未完成。

历史第一轮进展：能力接口与支持矩阵已落地；Apple AudioFileStream 与 libmpg123 宿主探针已完成。
发现 Apple 直接小切块／截断边界不满足现有契约，继续优先核查 libmpg123 feed。
生产 MP3/ADTS 分帧器尚未替换，M7 未完成。首轮证据见 [0008](decisions/0008-format-capabilities.md)。
第二轮已通过固定 libopus 接入三平台原始 Opus packets（[0009](decisions/0009-opus-packets.md)）；
原始包的三平台播放验证和剩余边界见 VALIDATION。
第三轮libogg1.3.6宿主40组增量解析边界通过。
第四轮采用libogg + opusfile接入 `OggOpusInput`，包含裁剪、gain、有界流式适配与取消；
平台验收见VALIDATION，决策见[0010](decisions/0010-ogg-opus.md)。WebM保持未支持。

背景：用户曾在MiMo TTS排查中遇到疑似MP3扩展格式，担心手写分帧遗漏变体。
旧tts_flow仓库保留Dart MP3帧头解析、约200ms断供后不恢复的记录，以及采样率/声道变化诊断。
尚未找到能确认该扩展格式的原始MP3样本；不能把它认定为MPEG-2.5、free-format，
也不能将格式兼容性问题与断供恢复问题直接归为同一根因。

- [ ] 找回或重新采集MiMo MP3样本及chunk到达时序，确认格式与问题触发条件；样本不含凭据。
- [x] 优先评估宽松许可的成熟MP3解析/解码方案；libmpg123 feed保留为对照候选，不默认引入LGPL依赖。
  将MP3解析和连续解码交给成熟库，PCM接入现有原生输出；核查构建/包体、许可、首播与内部缓冲边界。
- [x] 对照平台方案：Apple AudioFileStream + AVAudioConverter；Android Media3 Mp3Extractor + MediaCodec。
  核查持续输入、格式覆盖与适配成本；成熟解析器也有支持边界，不能默认覆盖所有扩展。
  minimp3作为轻量备选，重点核查同步所需数据量、短流/EOF与低延迟行为。
- [x] 用已归档夹具和已知变体比较完整输入、单字节/随机切块、200ms/1秒/2秒断供后的续播。
  MiMo原始真实样本仍缺失，单独保留上述未勾选追踪，不宣称已复现。
  补充流内参数变化、截断、损坏、尾音完整性、stop/restart/dispose及多实例回归。
- [x] 核对错误语义与现有契约：暂时缺数据不等于EOF；明确库的跳过损坏/重同步行为，
  按成熟库能力修订并记录错误保证，不重新实现格式规则以模拟旧行为；输入、解码输出和库内部缓存均需有界，PCM不回传Dart。
- [x] 根据兼容性、维护成本与实测结果决定替换范围，再更新支持矩阵和决策记录。
  AAC/PCM路径是否调整另行依据证据决定，不因MP3选型自动扩大范围。

参考：[libmpg123 feed API](https://www.mpg123.de/api/group__mpg123__input.shtml)、
[AudioFileStream](https://developer.apple.com/documentation/audiotoolbox/audio-file-stream-services)、
[Media3 Mp3Extractor](https://developer.android.com/reference/androidx/media3/extractor/mp3/Mp3Extractor)、
[minimp3](https://github.com/lieff/minimp3)。实施时复核固定版本源码、许可证与实际支持范围。

M7 验收：支持矩阵与实际实现一致；成熟解析／解码路径及选定 Opus 输入在三平台验证，
未支持的封装明确报错；现有 PCM/AAC/MP3 播放、背压、所有权、终态和取消契约不回退。
选型、依赖版本、许可证、包体影响及设备覆盖留档；原始样本缺失不阻塞其他格式工作。

## M8 — 通信通道优化

已接入 FFI 音频载荷 + MethodChannel 票据确认；控制和 EventChannel 状态保留。
实现和限定对照见 [0014](decisions/0014-native-data-transport.md)。

- [x] 梳理真实数据路径与复制次数，区分 Dart 所有权复制、消息序列化、平台桥接和 native 队列复制；
  不预设 channel 固定产生两次完整数据复制，也不将 FFI 等同于零拷贝。
- [x] 优先将音频数据入口迁移至 FFI／直接互操作，绕过消息序列化，写入 native 有界缓冲；
  明确 Swift 与 Kotlin/JNI 接口、异步背压和内存释放边界。
- [x] 保持普通 write 调用后即可复用输入的契约；未增加公开 lease 接口。
- [x] 控制及低频状态通知保留 channel；每次写入仍有小消息确认，不承诺消除往返。
- [x] 对新旧通道做限定工作量的复制／分配、写入开销与延迟对照，复用现有正确性回归，
  覆盖取消、stop/restart/dispose、engine detach、多实例及旧流事件隔离。

Apple 各42项、Android真机43项回归、原生所有权/销毁竞争、Dart 契约均已通过。
用户解锁后Android新包安装成功，含20轮未投递FFI载荷engine回收；另补20轮活跃输出detach通过。
macOS/Android各四轮Profile对照完成，三平台Release与导出符号通过；M8按当前矩阵验收完成。
新通道减少音频消息序列化，大块准备成本降低，小块和尾延迟收益不一致；不扩大性能覆盖范围。

验收：三平台数据通道接入和构建通过，减少的序列化／复制环节有证据，缓冲有界、无主线程等待容量；
报告收益与限制，不承诺整体 CPU 收益，不重新展开无终点的性能覆盖。

## M9 — 中断处理契约与系统通知接入

2026-10-28 按职责分层验收：

- 处理契约层：使用原生通知／焦点事件注入，完整覆盖四状态、重复通知、等待写入解除、资源清理、单次终态和恢复；iOS覆盖ended options=0/1，Android覆盖临时／永久失焦。
- 系统接入层：按平台文档检查订阅、参数解析、线程与监听清理，默认playing验证一次iOS真实began/ended，Android临时／永久焦点各一项。
- 无需穷举Siri、辅助App、来电等所有触发来源，也无需为每种来源重复四状态矩阵。`--phase all`仅保留为扩展诊断。
- 新报告区分handling-contract / system-integration；通知注入不能算真实系统接入通过。旧测试入口和原始验收报告保留。

以下为历史扩展覆盖证据，不代表日常验收必须重复这些真实矩阵：

2026-09-30 第一轮：已补充 DEBUG 宿主的中断开始/结束记录、显式会话恢复和同一播放器
新流验收工具。四种状态 × 两种结束选项的8项注入回归、原有四格式双实例8项回归通过。
复跑及真实操作步骤见 [tool/m9](../tool/m9/README.md)。

2026-10-22：新增独立辅助 App 与真机自动化脚本，覆盖 iOS 非混音会话竞争和
Android 临时／永久失焦。系统竞争、通知注入与真实来电分别记录，不互相替代。

- [x] 保留可重复运行的辅助 App、自动编排、系统事件日志和失败归档；生产插件保持 external 策略。
- [x] Android 真机四状态 × 临时／永久失焦验证：CPH1803 / Android 8.1 / API 27，8/8通过；原始事件见 `tool/m9/results/2026-10-22/android-system-focus.json`。
- [x] iOS 真机四状态非混音会话竞争验证：2026-10-28，iPhone 12 / iOS 27.0.1 分轮4/4通过；原始事件及启动失败轮次见 `tool/m9/results/2026-10-28/ios-system-competition.json`。

2026-10-23：改用模拟器继续，通知注入8/8通过；跨应用竞争探测未收到系统中断通知，
结果明确未通过，不据此勾选真机验收。运行入口已防止切换设备后装载缓存旧包。

- [x] 在真实 iOS 设备验证 Siri 四状态中断及自动恢复，检查中断开始／结束的 native → Dart 状态与错误通知：2026-10-28分轮4/4通过，见 `tool/m9/results/2026-10-28/ios-siri-auto-recovery.json`。
- 真实来电接听／拒接及可能的进程挂起保留为未验证兼容性场景，不作为 M9 收尾门槛；通话路由纳入 M10 的未覆盖范围。辅助 App 或 Siri 结果不代表这些场景已通过。
- [x] 验证暂停、播放、欠载及 EOF 排空期间的系统音频竞争中断，确保等待写入解除、资源释放与互斥终态正确；真实来电另行验收。
- [x] 明确 external 会话策略下宿主与插件的职责，验证会话恢复后重新开流与继续播放；
  不擅自抢占焦点，不自动重放无法确认已播放的数据。
- [x] 已验证宿主显式激活会话后同一 player 开新流恢复；当前证据未要求修改生产恢复逻辑。真实事件、设备、OS 及触发失败条件已归档。

验收：真实中断后无死锁、旧回调污染或永久无法重新播放；状态和恢复行为符合文档。
通知注入仅保留为回归，不能替代真实中断验收。本阶段先于耳机路由适配。

M9 收尾决定（2026-10-28）：用户确认按 Android 焦点、iOS 真机系统竞争和 Siri 的已验证范围完成，推进 M10；不扩大为真实来电已验收。

## M10 — 耳机与输出路由切换

2026-10-28 开始：优先验证 macOS 的 Mac mini 内置扬声器与小米显示器音频输出切换，
覆盖 playing / paused / buffering / draining，记录真实 CoreAudio 默认输出事件、采样率及新流恢复。
首轮真实切换发现同采样率时引擎不发配置通知，已补 macOS 默认输出监听；修复后四状态 × 双向共8/8通过（两端均48kHz）。
归档：`tool/m10/results/2026-10-28/macos-output-switch.json`，保留原始超时失败。
此项不能替代有线耳机或蓝牙连接／断开验收，工具见 [tool/m10](../tool/m10/README.md)。

- [x] macOS Mac mini 内置扬声器 ↔ Mi Monitor：四状态双向8/8真实切换与同一player新流恢复通过。
- [ ] 在 Android / iOS / macOS 首次接入或监听实现变更时验证实际路由回调；有线耳机、蓝牙等设备兼容性独立记录，不作为每个 PR 的门槛。
- [ ] 检查路由引起的采样率／声道／输出引擎变化，补齐失效检测、输出重建与恢复策略。
- [x] Dart 公共层四状态路由失败注入：独立入口 `packages/stream_audio/test/route_contract_test.dart`，验证终态去重、暂停写入解除、缓冲归零、新流恢复与代际隔离。
- [x] macOS 默认输出观察器 API 边界测试：独立属性订阅、无引擎通知的设备 ID 改变、去重与撤销。
- [ ] 补齐三平台原生层播放、暂停、欠载和排空期间的事件注入，检查背压解除、资源清理及重新播放；无需物理设备切换。
- [ ] 记录设备和 OS 的接入验证覆盖；未覆盖的硬件兼容性单列，不用模拟结果代替硬件证据，也不阻止处理逻辑回归。

验收：已覆盖路由切换行为可预测，失败可诊断且恢复后可重新播放；无重复完成或旧流污染。
路由失效可能影响整个输出会话，不能假设切回扬声器必然自动恢复。
真实耳机验证按用户安排最后处理，不阻塞 M7–M9。
日常回归与接入验证按上述边界分开；不建设虚拟设备或物理插拔 PR 门槛，命令见 `tool/m10/README.md`。

## 后续平台

Windows/Linux 添加独立实现包，沿用输入与生命周期契约；
系统解码器/音频输出方案另做调查，不在首期创建无功能实现。


M7第六轮进展：Android已接入固定Media31.9.3 MP3/ADTS解析及ID3分配前资源补丁，
JVM14项和Release通过；真机新包安装被INSTALL_FAILED_USER_RESTRICTED拒绝，等待用户解锁配合。
新路径不能提前标记设备验收完成。Ogg额外校验层职责复核继续推进。


M7第七轮：Ogg额外层已按0013精简为资源/单逻辑流约束，移除严格序号/残尾策略和family0限定；
70组ASan/UBSan、2100轮取消、Apple各7项Ogg播放及三平台Release通过。
三平台生产MP3/ADTS手写分帧器均已删除；M7收尾的主要缺口为Android新路径39项真机矩阵，
安装等待用户解锁配合。MiMo原始样本缺失仍单独留档，不据此声称已复现旧问题。


M7第八轮收尾：用户解锁后Android16真机完整39项全部通过，覆盖最新Media3与Ogg改动。
结合Apple既有完整矩阵及新增用例、宿主资源检查和最终三平台Release，M7当前范围验收完成。
本节更新前述各轮的进行中/等待安装状态；MiMo原始样本追踪、最低OS、CocoaPods和iOS真机完整
格式矩阵仍是明确的覆盖边界，不宣称已经验证。下一阶段按既定顺序推进M8。
