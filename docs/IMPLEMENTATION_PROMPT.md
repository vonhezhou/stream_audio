# 新仓库接续开发 Prompt

## 当前执行入口（2026-11-19）

M0–M9 已按各自范围完成或阶段收尾，M10 未完成。仅按 [PLAN](PLAN.md) 的剩余清单推进：
P1 路由处理回归与独立通道接入 → P2 问题追踪和兼容性覆盖 → P3 延后优化与平台扩展。
已完成项不重做，真实耳机最后处理；接入验收与常规回归的边界见 PLAN 和 tool/m10/README.md。
以下为历史接续记录，阶段性“下一步”“未完成”和旧任务顺序不再作为当前指令；
实现约束与原始结果继续保留，状态以 PLAN、STATUS 和 VALIDATION 的最新记录为准。

## 历史接续记录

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
真实耳机与iOS真实来电仍未验证；iOS真机四状态系统音频竞争及Siri自动恢复已通过，通知注入不能替代真实事件。
按 PLAN 最新执行顺序从 M7 开始，按可审查的逻辑变更推进；M5/M6 延后项不作为前置条件。
优先复用合适的原生输出代码，保留来源与许可证；不要未经审查整体 fork。

目标是连续输入、持续解码和原生播放；不使用 localhost HTTP、临时文件或
播放列表伪装流式。网络 chunk 与编码 packet 分开，欠载与 EOF 分开，
提交完成与播放完成分开。解码后 PCM 在 native 内部流转。

先保证功能正确、背压有界、取消可靠、尾音完整，再做性能优化。
FFI/JNI、ring buffer、共享内存不是首期硬性要求；数据传输和解码/播放分离，
公共接口不暴露传输机制，所有权清晰，确保后续减少拷贝无需整体重构。
Swift/Kotlin 优先；必要时使用小型原生辅助层，不强制手写 C wrapper。

不要提前实现 seek、混音和通用音频图；Opus 已纳入最新 M7 计划。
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


M6第一轮已提交 `bb24727`。本轮继续新增performance_test.dart、performance_driver.dart、
示例Debug/Profile CPU诊断与performance_report.py，macOS前后Profile各8组已通过，
Android前后各8组也已通过，共32组；以VALIDATION最终记录为准。
VM的getAllocationProfile累积分配字段本次是当前堆别名，不要再将其求和当作累计分配次数。
已修正驱动只报告current堆快照，原始Mac输出由normalized()去掉错误解释后归档，时间/CPU不改。
CPU对照波动明显，未经分帧器的raw AAC控制组也变化，不宣称整体CPU同比收益；后续要做热点归因。

Android首次安装被手机拒绝；用户确认允许后重试通过，M5基线安装/测试也通过。
Android开关恢复false；macOS Release构建成功，二进制确认不含新诊断通道。
后续测量代码/数据尚未提交；本轮只按用户要求提交了先前的分帧优化commit。

M6后续补充：Instruments已验证Swift 90,000包减少90,000次/净28MB分配；macOS播放
Time Profiler中CompressedFramer仅约0.1%采样权重。保存了有限工作量分配前后数据、
优化后播放CPU归因与Allocations统计，均在tool/m6/results/2026-09-30。
新增native_trace.dart可在本机Mac按case启动/停止xctrace；不要对远端设备VM PID使用本机attach。
iOS随后已完成iPhone 12 / iOS 27.0.1前后各8组Profile测量，归档ios-performance-{before,after}.json。
三平台合计48组完整对照。iOS CPU范围也重合，未证实整体CPU收益；不对比最好一轮。
第一次接通的iOS测量7组后断连，单独归档ios-interrupted-run.json并排除。
示例测试宿主测量期间临时禁用idle timer，在tearDown恢复；不改系统锁屏设置。
Flutter捆绑iproxy在本机架构不兼容，使用tool/m6/usb_forward.py、本机loopback和已有设备配对。
devicectl启动须显式--vm-service-host=0.0.0.0，保留鉴权；Bonjour读取本次authCode再接入Dart驱动。
完整复现入口见tool/m6/README.md。最终静态分析与iOS Release构建/诊断通道排除检查通过。

用户最新安排（2026-09-30）：先完成整体功能开发，再评估替换手写MP3解析／解码方案。
此项是兼容性与可维护性优化，不是当前功能开发或M6测量的前置任务，暂不替换生产实现。
PLAN已补独立待办：MiMo原始样本/时序确认、libmpg123 feed优先验证、平台解析器与minimp3对照、
断供恢复/尾音/格式变化/有界内存/生命周期及错误契约验收；候选未定案。
旧项目200ms断供记录与疑似MP3扩展不能直接认定为同一根因，不将用户回忆当作已验证格式结论。

M6阶段收尾（用户于2026-09-30确认）：保留已有优化、工具和测量证据，本次一并提交。
停止扩展性能测量，优先推进功能；其余覆盖延后，不阻塞功能开发。
未来解析／解码方案可能替换当前分帧器，因此不继续投入手写分帧器的局部优化。


## 最新执行安排（2026-09-30，以此段和 PLAN 为准）

M6 已以 `c1194f2` 阶段收尾。上文为历史记录，不再继续 M6 性能测量，
此前“整体功能开发完成后再评估解析器”的顺序已被以下安排替代：

1. M7：梳理三平台格式/profile/封装/OS 支持矩阵，区分系统、插件和已验证能力；
   接入成熟解析／解码方案替换自写分帧路径，将 Opus 纳入目标，并评估落实能力查询。
   保留既有背压、所有权、取消、欠载恢复、尾音与终态契约；具体库未选定。
2. M8：音频数据入口 FFI／直接互操作及复制优化。当前音频与控制为 MethodChannel，
   状态为 EventChannel；控制和状态可保留，不预设固定复制次数，不承诺零拷贝。
3. M9：真实 iOS 中断处理，验证状态通知、清理及 external 会话策略下恢复／重新播放。
4. M10：三平台有线／蓝牙／扬声器路由切换兼容和恢复，真实耳机最后处理。

逐阶段依照 PLAN 验收并更新 STATUS。M7–M10 当前为待执行，不能将计划写成已支持能力。


M7 第一轮接续：阅读 FORMAT_SUPPORT、0008-format-capabilities 和 tool/m7/README。
已实现平台级 capabilities 查询，报告 inputs 与 systemDecoders；不能从 Opus decoder 推断插件支持 Ogg。
Apple AudioFileStream 探针对单字节 MP3 与残缺尾帧暴露契约差异，暂未用于替换生产解析器。
本机 libmpg123 1.33.7 完整 MP3 四种切块 PCM 一致，仍需核查 EOF、标签、内存边界及移动平台打包。
不要重跑 M6 性能测量；下一步继续成熟解析／解码实际接入和 Opus。M7 尚未完成。


M7第二轮：已有提交5997253（能力接口）、82c9ede（计划/探针）、d944a2f（固定libopus源码/桥接）。
原始OpusPacketInput已接入libopus1.6.1，三平台复用原有原生PCM输出；阅读0009。
裸包保留编码延迟/padding，不做Ogg pre-skip；Ogg/WebM尚未支持，MP3/ADTS旧分帧器尚未替换。
系统Opus120帧差异未定位，本次通过libopus输出全部14400帧，并非通过补零修复系统路径。
移动原生依赖已具备本地构建路径；vendor源码只能通过tool/m7/vendor_opus.py从固定归档同步。
用户已授权按合适粒度自动提交与继续M7，不需要每一步再确认是否推进。
Android首次安装被系统拒绝；用户配合后安装及完整30项回归已通过，不重复等待旧安装问题。

M7原始Opus packets功能已提交8420a02：Dart35项、Android JVM15项通过，
macOS完整29项+最终Opus5项、iOS模拟器/Android真机各完整30项，三平台Release通过。
Android用户已配合安装成功，不再等待旧安装确认。
后续libogg1.3.6宿主40组push探针已通过（tool/m7/ogg_probe.c及check_ogg_probe.py），
未引入生产依赖。下一步完成Ogg Opus语义/内存边界方案，优先核查opusfile复用，
随后继续MP3/ADTS成熟库替换；M7仍未完成，不提前转M8。

M7 Ogg核心已提交51432ce；libogg/opusfile承担成熟拆包/裁剪，平台已接OggOpusInput。
本轮host46组ASan/UBSan、1380轮取消通过；macOS/iOS模拟器完整各35项通过，
Dart35/JVM15/静态分析与三平台Release通过。
Android本轮首次安装被INSTALL_FAILED_USER_RESTRICTED拒绝；用户解锁配合后已安装成功，
当前Ogg完整35项回归通过，日志ogg-all-android-device.log，不再等待旧安装确认。
本次Flutter官方源仅通过进程env指定；Android开关false、iOS模拟器关闭已恢复。
Ogg平台功能提交6f2d9f4；三平台Ogg当前验收完成，接下来继续MP3/ADTS成熟库替换。
详见0010与VALIDATION第四轮。M7整体仍未完成。

最新讨论决定（2026-09-30）：用户确认插件负责流式生命周期，成熟库负责格式解析；
不以保留手写分帧器的全部严格错误行为为替换前提，不为检测所有截断再维护平行解析器。
使用完整公开接口优先；需要重新评估Ogg重复校验的必要性，资源上限保留且单独说明。
用户明确优先BSD/MIT等宽松许可。mpg1231.33.7及minimp3固定提交ea99364f61c14656440e8d77e9c233ccf3124633
目前只下载到忽略目录并做源码核查，未加入生产依赖、未替换现有MP3/ADTS路径。
当前对话正在解释bytes与裸packet输入的职责边界，勿将讨论误记为已经完成生产替换。


M7最新接续：用户理解并确认字节流/裸packet职责边界后授权继续。
本轮AppleStreamParser已通过AudioFileStream替换Swift CompressedFramer；公共模型移到EncodedPacket.swift。
用系统ASBD/cookie创建converter；非EOF累计64bytes、最多512bytes解析且保留32bytes，修复单字节MP3丢包。
依系统语义容忍部分残尾/尾垃圾；异格式拼接可能只返回前段，不再承诺所有格式变化都会失败。
阅读0011、FORMAT_SUPPORT和VALIDATION第五轮。完整macOS35项+新增断供2项、iOS模拟器37项、
host ASan448组、Apple两平台Release和workspace analyze通过。iOS模拟器已关闭。
Android生产解析未改，仍需成熟库接入；Ogg重复校验层待复核；M7未完成，不转M8。
minimp3/dr_mp3仅源码筛选（高级读接口seek/预读/EOF适配成本），未vendoring；许可优先宽松。
不要恢复严格手写错误检查作为选型前提，不重复M6性能测量。


Apple系统解析替换已提交57bf63a。之后Android已接入Media3StreamParser，删除Kotlin生产CompressedFramer。
Media3固定1.9.3严格版本、Apache-2.0；BoundedMp3Extractor/BoundedId3Peeker由vendor_media3.py从固定sources.jar生成，
只改类名和ID3分配前256KiB资源预算，不手写格式规则。EncodedPacket新增native时间戳，ASC来自Media3。
JVM14项、AndroidRelease47.5MB和静态分析通过。新的真机debug包构建通过，但安装再次被手机拒绝；
已用异步问题请用户解锁，当前等待回复。不要误用此前历史允许安装的成功记录覆盖本轮失败。
Android开关由trap恢复false，官方源仅进程env。下一步真机37项矩阵、Ogg额外校验层职责复核。


Android Media3接入已提交ba821eb，真实新包安装尚未成功，异步解锁问题仍待用户回答。
随后Ogg职责复核已完成：libogg预检保留分配前预算，删除手写页序号/continuation/完整EOS残尾策略，
CRC失步交给libogg继续同步，opusfile OP_HOLE继续读取；去掉重复OpusHead解析和mapping family0限定。
仍单逻辑流、mono/stereo输出；链式/多路不支持。新mono/stereo mapping1夹具和原family0 PCM完全一致。
Host ASan/UBSan70组+2100轮取消、macOS/iOS各7项Ogg集成及三平台最终Release通过，详见0013/VALIDATION第七轮。
iOS模拟器已关闭。原完整Apple矩阵仍有效。Android最终待跑all_test.dart现共39项（新增mapping1两项），
测试断供和EOF已按成熟库语义更新。先等用户解锁配合安装再重试，不把失败写成验收通过。
M7整体尚未完成，不转M8；用户持续授权合理粒度提交和自动推进，不需要重复询问是否继续。


最新接续（覆盖以上等待安装状态）：用户解锁手机后，新包已成功安装；Android16真机
完整39项全部通过，验证代码30f235b（含57bf63a/ba821eb）。Media3与Ogg最新路径均已验证，
摘要android-final-integration.json，详情VALIDATION第八轮。Android CLI已恢复false。
M7按当前支持矩阵验收收尾，下一阶段M8通信通道；不要再等待安装确认，也不重跑已通过矩阵。
最低OS/CocoaPods/iOS真机完整格式矩阵及MiMo样本追踪仍有明确边界，勿宣称全部实机覆盖。
用户持续授权合理粒度commit和自动推进，不需要再询问是否继续。


## M8 最新接续（2026-09-30）

M8已接入FFI音频载荷，MethodChannel只传ticket/packet长度和写入确认；控制和状态保留channel。
阅读0014、tool/m8/README及VALIDATION的M8第一轮。不要将每次写入的消息往返描述为已经消除。
公共API仍在返回Future前复制，可立即复用；AudioConnection.copiesInputSynchronously默认false，
新连接同步复制到malloc缓冲，旧后端保留Dart防御复制。Android/Darwin C核心须保持字节一致。
进程唯一owner/ticket防止跨engine ID复用；每owner一个未消费槽位，take/drop/dispose/detach都有清理。
Swift/JNI接收仍复制到Data/ByteArray，不能声称零拷贝。

已验证C ASan/UBSan1000轮功能+1000轮销毁竞争、Dart36、JDK17 JVM14、Apple各42项有效回归和三平台Release。
macOS Profile四轮完整对照归档tool/m8/results/2026-09-30；大载荷Dart编码准备降低，
512B确认延迟无改善、8KiB有限改善，不扩大为整体CPU/功耗收益。
macOS先跑完整39项再补transport3项；iOS完整42项，Android特有engine专项跳过。
最新all_test共有43项。低层decode工具已默认FFI，含MP3/ADTS对旧channel基线hash核对。

本轮Android新包安装被INSTALL_FAILED_USER_RESTRICTED拒绝，已异步请用户解锁，目前尚未收到确认。
不要误用M7第八轮旧安装成功覆盖本轮失败。解锁后重跑all_test.dart（43项，包含20轮真实次级engine
未投递1MiB载荷销毁），再跑transport_benchmark_test的Profile对照，按证据收尾M8。
可另复用soak_test的活跃输出engine detach单项，无需重跑小时soak或M6全面测量。
Android Studio当前JBR25不支持既有Mockito；JVM回归需已安装的JBR17路径，见tool/m8。
Android CLI已恢复false。三平台Flutter构建尽量串行，避免共享生成产物冲突。
最低OS、CocoaPods、iOS真机格式矩阵保持原边界；M9真实中断和M10耳机均未开始。

## M8 第二轮接续（覆盖以上安装等待）

用户解锁后Android新包安装成功，802999a完整43项通过（2分4秒），包含20轮真实次级engine
未投递FFI载荷销毁。另补旧channel活跃输出detach20轮通过，全部写入取消、worker恢复0。
Android Profile四轮交错对照也通过，完整56组数据归档android-profile.json；report.py改为
同时支持驱动JSON，避免logcat截断。64KiB准备p50旧5–7/新1–2μs，1MiB旧1070–1186/新43–44μs，
接收确认p50/p95波动和区间重叠如实保留，不宣称普遍尾延迟或整体CPU收益。
本轮无生产逻辑变更，不重跑已通过的Apple和三平台Release。Android CLI已恢复false。
M8按当前矩阵验收收尾，不再等待安装确认或扩大性能测试；下一阶段M9真实iOS中断，
随后M10耳机/路由。

M9已保留四状态注入回归、DEBUG宿主恢复工具及两端独立辅助App的真机自动化。
iOS通过真实非混音会话触发，Android由宿主处理临时／永久失焦；运行步骤见tool/m9/README.md，
Android 8.1真机四状态×两种失焦8/8通过，归档在tool/m9/results/2026-10-22/；
其余验证与覆盖边界见VALIDATION。2026-10-23模拟器注入8/8通过，模拟器跨应用竞争未收到系统通知。
2026-10-28 iPhone12/iOS27.0.1真机四状态系统竞争分轮4/4通过，旧流单次failed/audioInterrupted，新流精确播放300ms。
辅助App改用UIScene以修复iOS27旧窗口生命周期崩溃；清理错误仍归档。首次矩阵的欠载启动超时保留，停止本项目遗留Xcode调试后复跑通过。
Siri四状态自动恢复另分轮4/4通过，使用M9_REAL=true和M9_AUTO_RECOVER=true；用户仅触发并结束Siri，宿主收到真实ended后显式激活会话并开新流。
手工排空预供三批20秒PCM，保持每批小于1MiB及有界容量，给用户60秒操作窗口；原20秒未触发、启动阻塞和触摸未透传的失败记录均保留。
脚本保留按轮Team和模拟器诊断入口，并防止切换设备后运行旧包；真实来电另行验收。
M9未完成，M10未开始。


## 当前接续：M9 收尾，推进 M10（2026-10-28）

用户已确认真实来电不作为 M9 必须验收项，按 Android 焦点8/8、iOS系统竞争4/4、Siri恢复4/4收尾。
不得再因缺少来电验证阻止进入 M10，也不得声称来电／挂起已验证。
M10 优先 macOS：用户可在 Mac mini 内置扬声器与小米显示器扬声器之间切换。
真实耳机、蓝牙与移动平台路由仍按实际硬件覆盖记录，不用显示器切换结果替代。
本节覆盖上文“M9未完成，M10未开始”的接续状态。


M10 macOS首轮已完成：Mac mini扬声器与Mi Monitor显示器输出，四状态×双向8/8通过，均48kHz。
首轮默认设备确实改变但引擎未发配置通知，旧流90秒超时；已修复PcmOutput的macOS默认输出监听，
串行回调、shutdown撤销，与引擎通知共用单次终态保护。首轮失败和八项原始报告统一归档
`tool/m10/results/2026-10-28/macos-output-switch.json`。
`macos_route_test.dart` + `route_driver.dart`为新入口，原`route_test.dart`耳机断开测试保持原样。
用户已配合完成本轮8次切换，无需重复已通过的设备矩阵。后续按下述回归边界推进，
不要把本轮显示器输出验收扩大为耳机、蓝牙、采样率／声道变化或M10整体完成。

本轮最终检查：实际PcmOutput原生生命周期10/10、workspace静态分析、macOS Release构建与差异检查通过。
SDK下载失败／等待、首轮真实切换超时均保留原始日志；无需重复已通过的八项硬件矩阵。

M10 回归边界更新：事件后的处理通过注入持续回归；真实系统回调只在首次接入、监听代码／生命周期
修改或相关平台依赖升级时针对性验证。不要把耳机插拔、蓝牙断连或虚拟设备作为每个 PR 的前置条件。
已补 Dart 四状态 routeChanged 回归，入口独立为 `packages/stream_audio/test/route_contract_test.dart`，
不再混入通用播放器测试。生产 DefaultOutputObserver 的 CoreAudio API 边界检查独立验证默认输出
属性订阅和只有设备 ID 改变时的失效，防止重现仅依赖引擎配置通知的代码 bug。
仍需补齐三平台原生四状态注入覆盖；Dart 公共层回归不等于原生处理全通过。
现有真实 macOS 8/8为接入证据保留，硬件兼容性未覆盖项独立记录。


## M9 测试组织更新（2026-10-28）

用户要求将中断处理与通知接入分别验收，已拆为ios/android_interruption_contract_test.dart与
对应system入口，公共场景放在integration_test/support；旧入口保留兼容。
第一层原生通知／焦点注入跑完整8项处理矩阵；第二层默认playing真实事件接入验证，
Android临时／永久各一项，iOS辅助App或Siri选代表来源即可，无需穷举来源。
run.py默认phase改playing，all仅作可选扩展；新报告layer区分handling-contract与system-integration，
处理层证据不能进入系统接入归档。Android注入仅位于示例DEBUG宿主，不申请真实焦点。
既有真机系统竞争和Siri证据原样保留；不要为本次测试拆分要求用户重跑全部真机矩阵。

重构后的处理层已跑通：iOS26.5模拟器8/8、Android16模拟器8/8，Python脚本检查21/21，
本轮集成目录与最终全仓分析均通过。
Android注入不等待辅助App返回前台，暂停位置以连续稳定快照确认，仍验证失焦窗口内位置／背压不变且无GAIN。
结果与首次失败保存在tool/m9/results/2026-10-28/test-layers.json；历史真实接入报告保持原样。


## 非真机兼容性进展（2026-12-19）

API 24 / 28 模拟器已复现并修复短输入起播停滞。CocoaPods 双端本地接入、MPEG-2.5 8 kHz 样本、
Apple 解析分配对照已完成。Redmi 的私有页与共享页复测需设备，采样入口见 [M6](../tool/m6/README.md#android-内存明细)。
以 [PLAN](PLAN.md) 为当前清单，历史待办仅表示当时状态。

## 当前口径：M10 真实接入待补（2026-12-19）

M9已完成，M10未完成。Android、iOS、macOS 原生 PCM 四状态注入已通过，见 [M10 回归入口](../tool/m10/README.md)。缺设备时暂缓真实通知接入和硬件格式切换验收。
真实物理切换按每个独立通道选代表场景，仅作为接入验收；已验收且实现未变的通道只在相关bug后针对性复测。
新增通道或改变监听接入实现按新的接入验收处理，不因日常开发或依赖升级自动要求硬件复跑。
真实切换不纳入常规测试／PR／发布流程，不要求重复macOS已通过的8项或穷举所有耳机和切换组合。
常规回归保留通知注入、处理契约及API边界测试；未覆盖的原生处理不能写成已完成。
本节覆盖此前关于物理接入复验频率的接续口径，既有真实结果不变。
