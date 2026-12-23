# 开发状态

[默认参数业务验收](VALIDATION.md#默认参数业务验收)覆盖相邻 TtsFlow 示例和 Linux 单路回采。默认参数可用于离线联调。短队列高并发、物理路由与发布验证单独跟踪。

2026-12-22：[Apple Ogg 封口后的合并交付](VALIDATION.md#ogg-封口后的合并交付)已接入独立解码。macOS 混合和纯 Ogg 各 9600 段零欠载。三路各 5760 段，650 ms 注入时 36 次欠载，历史共同长停顿未复现。[Linux GTK 宿主](VALIDATION.md#linux-gtk-自动注册)通过生成注册入口和三编码排空验证。

2026-12-21：[解码器创建取消与释放背压](VALIDATION.md#解码器创建取消与释放背压)修复在途创建无法取消、提前关闭和重复清空期间的资源竞争。新增 48,000 段桌面轮转和回收后对象采样。

2026-12-21：[连续播放](VALIDATION.md#连续播放验收)新增[桌面独立解码加速轮转](VALIDATION.md#桌面独立解码加速轮转)、工作线程断连保护、桌面共享核心满载故障恢复、Apple 节点波形与引擎隔离、iOS 模拟器原生 9,600 段长播及 Android API 24 PCM 和独立解码回采。API 33 回采中的 66 帧位移匹配[虚拟声卡填充](VALIDATION.md#api-33-虚拟声卡填充)，原始宽窗仍未通过。macOS [并行调度观察](VALIDATION.md#并行调度观察)复现了注入阻塞导致的欠载，[历史时钟对照](VALIDATION.md#历史并行欠载时钟对照)显示无注入组 14 次中有 10 次与其他组报告相距不超过 100 ms，原因未定。保留失败证据与原有缓冲上限。

2026-12-20：[macOS 跨请求长播](VALIDATION.md#macos-按编码对照事件通道复用)完成分编码验证。Darwin 与 Android 复用独立解码器的事件通道名。macOS Release 四组各 9600 个请求，单输出、零欠载。三种压缩编码的稳态物理占用增量由 4.48–4.91 MiB 降至 0.63–0.81 MiB。[混合轮转](VALIDATION.md#混合编码小时长播与停顿恢复)在 macOS 单独运行及 Android API 37 模拟器上通过。macOS 并行压力测试中三组分别发生 14、12、71 次欠载，恢复后保持原输出，连续性未通过。

2026-12-19：[独立 Flutter 应用通过 Git 接入](VALIDATION.md#独立应用-git-接入)只需声明主包，五端实现及共享包使用同一提交。

2026-12-19：[兼容性回归](VALIDATION.md#旧版-android-与-apple-接入)修复 API 24–30 短输入起播停滞和 CocoaPods 接入失败，增加 MPEG-2.5 样本、Apple 解析分配对照与 Android 长播内存明细采样。

2026-12-19：[M10 原生路由注入](VALIDATION.md#m10-原生路由注入)通过 12 项。三端覆盖四状态失败及异格式重开，真实硬件切换另行验收。

2026-12-19：[桌面 CPU 专项](VALIDATION.md#桌面-cpu-专项)完成。Windows 压缩流改为先回收再解码，按设备余量调度，Release AAC 小时级长播单核 CPU 7.774%，零欠载。Linux 小块主要成本来自逐次确认，提供可选的已到达片段合并示例，保留原传输和背压契约。

2026-12-19：[NUC 桌面稳定性回归](VALIDATION.md#nuc-桌面稳定性回归)完成。Windows 共享模块 AAC 长播 61 分 26.4 秒，20 项单测、70 项集成检查、六种输入回录通过。Linux 完成 300 次开关流，MP3、Ogg Opus、裸 Opus 各 20 分钟，73 项集成检查含两套音频服务重启恢复。两端长播均零欠载。修复 Windows PowerShell 长播脚本编码问题。

2026-12-18：NUC Linux PipeWire [背压优化](VALIDATION.md#linux-背压写入优化)将 17 字节写入 p99 从约 43 ms 降至 23 ms。71 项集成检查通过，61 分 26.4 秒长播零欠载，稳态单核 CPU 从最初 32.523% 经合并轮询后的 8.766% 到本次 8.999%。[内存复测](VALIDATION.md#linux-长播内存归因)未复现此前约 19 MiB 的增长，大页合并可产生相近增量，原轮缺少归因数据。[此前 Windows 共享模块回归](VALIDATION.md#windows-桌面共享模块回归)通过。

2026-12-18：Linux 实现包已接入六种输入，复用 Windows 桌面播放队列与分帧器。NUC Ubuntu 24.04 容器已通过 Debug / Release 构建、PulseAudio 虚拟声卡回录和跨采样率默认输出切换。见 [Linux 验证](VALIDATION.md#linux)。

2026-12-18：Redmi K70 Pro / Android 16 完成[解码和输出调度优化](VALIDATION.md#android-解码与输出-cpu-对照)后的真机回归，55 项全部通过。Release 小时长播零欠载，稳态单核 CPU 从 16.801% 降至 13.192%。两轮 Dart 版本不同。RSS 平稳，PSS 约第 13 分钟上升后趋稳，原因待查。

2026-12-18：iPhone 12 mini / iOS 27.3 完成相同 AAC 负载的 Release 小时长播，零欠载，单核 CPU 6.135%，稳态 RSS 后段中位数比前段低 1.453 MiB。

2026-12-18：Apple 共享输出改为渲染后回收，流尾等待播放确认。macOS Release 复测 61 分 26.4 秒，稳态 RSS 增加 0.047 MiB，零欠载。iOS 模拟器 PCM 8 项通过，见 [Apple 长播回收复测](VALIDATION.md#apple-长播回收复测)。

2026-12-18：NUC 完成 300 次开流与 MP3、Ogg Opus、裸 Opus 各 20 分钟长播。事件通知未稳定降低 CPU，保留轮询。macOS 小时级播放通过，流内内存持续增长，见[长播扩展与回收策略](VALIDATION.md#长播扩展与回收策略)。

2026-12-18：Windows NUC + VB-CABLE 完成 61 分 26.4 秒 Release AAC 长播及 8 组 Profile 对照，未观测到欠载，私有字节中后段中位数均为 23.125 MiB。见 [长播与性能](VALIDATION.md#windows-长播与性能)。

2026-12-18：Windows 增加默认输出及会话失效监听、同步输入所有权转交和 8–96 kHz AAC-LC。NUC 上 37 项播放器、30 项解码与可靠性、1 项真实默认输出切换通过，见 [Windows 验收](VALIDATION.md#windows-parity)。

2026-12-18：Windows 已接入 Ogg Opus 和裸 Opus 包。NUC 上 11 项 Opus 集成测试通过，VB-CABLE 回录验证了两种输入的单声道和双声道播放。见 [Windows Opus 验收](VALIDATION.md#windows-opus)。

2026-12-18：Windows 新增 MP3、AAC-LC ADTS 和裸 AAC，NUC 上 11 项 Windows 包测试、8 项压缩音频集成测试和 7 项 PCM 回归通过。详见[压缩音频验收](VALIDATION.md#windows-mp3-aac)。

2026-12-17：Windows 独立实现包及示例 runner 首次接入 PCM。NUC Windows 11 x64 已通过 Debug / Release 构建、7 项 Windows 包测试和 7 项 PCM 集成测试，VB-CABLE 回录确认测试音与声道映射。物理输出设备尚未验证。见[验证记录](VALIDATION.md#windows-pcm)。

当前状态（2026-11-19）：**M9 已完成；M10 未完成**。M10仍缺少部分独立通知通道的接入证据及原生四状态处理注入覆盖。
真实物理切换是接入验收和相关bug复测专项，不纳入常规测试流程；已通过的macOS证据继续保留。

日期：2026-09-30。M0–M2 完成；M1 提交 `a05b7d8`，M2 提交 `91dfad2`。
M3 MP3 / AAC-ADTS 已完成当前验收，三平台各 18 项集成测试通过。
M3 已提交 `1fa3701`；M4 已提交 `c4ceae7`；M5 已提交 `85bdcdf`；M6 已阶段收尾；M7 已按当前支持矩阵验收，未配置远端。

## 已实现

- M1 公共输入/生命周期契约、复制、代次隔离、可取消写入和实例生命周期。
- M2 三平台 s16le PCM，AVAudioEngine / AudioTrack 输出、半帧、有界缓冲和 drain。
- M3 两端严格增量分帧：MP3 Layer III、AAC-LC ADTS、ID3 标签增量跳过；
  任意网络切块，明确拒绝截断、格式变化与非法同步头。
- Darwin 持续 AVAudioConverter；Android 持续 MediaCodec；EOF 排空 decoder 后再
  关闭 PCM 输入，完成仍等待播放端。解码 PCM 不回传 Dart。
- compressed parser / codec 输入共用容量预算；PCM 输入与已调度内容共用 decoded
  预算，另有一个有上限的解码输出块。暂停/stop/dispose 可解除等待。
- 原创 mono/stereo MP3/AAC fixture；示例选择 PCM、MP3、AAC-ADTS，并支持暂停、
  恢复、停止、随机切块和抖动。新增 AAC packets 选项。
- M4 双字节 AAC-LC ASC、完整 access unit 批量输入、原生有界 packet 队列，
  直接配置 AVAudioConverter / MediaCodec，不补 ADTS 头。

## M3 基线验证

- 30 项 Dart 契约回归、静态分析通过。
- macOS 本机、iOS 27 模拟器：最终各 18 项集成测试通过（9 项既有 + 9 项压缩格式）。
- MP3/AAC，24 kHz mono 与 48 kHz stereo：整块、单字节、随机切块的原生 PCM
  帧数/hash 在同平台完全一致；包含截断、非法同步头、空 EOF、暂停背压取消。
- Android 16 真机最终 18 项测试全部通过，包含双声道与收紧后的输入槽预算。
  整块、单字节、随机切块的帧数/hash 一致；日志 m3-android-device-verified.log。
  此前安装被拒绝的尝试保留为历史记录。
- Swift 独立分帧检查通过；Android JVM 7 项通过，含不同切块、跨容量 ID3、
  截断/非法同步头、格式变化和既有容量/生命周期测试。
- 三平台 release 构建通过；iOS 未签名、Android 使用模板 debug key，均不是发布配置。

## M4 本轮验证

- macOS / iOS 27 模拟器各 22 项完整集成测试通过。
- 裸 AAC 24 kHz mono / 48 kHz stereo，1/3/整批写入与同源 ADTS 的帧数、hash、
  position 完全一致；错误 ASC/envelope、批次上限、暂停 EOF、背压取消与重启通过。
- 30 项 Dart、9 项 JVM、Swift ASC/队列独立检查通过。
- Android 最终22项通过，单/双声道各额外重复4轮3包批次亦通过。
  前一轮出现一次 mono 完成超时，尚未复现/定位，保留为 M5 待追踪项；详见 VALIDATION。
- 三平台 release 构建通过（iOS 未签名，Android 模板 debug key）；静态分析通过。

## M5 本轮进度

- Apple engine/iOS会话通知和 Android AudioRouting 已接入输出失败与清理；保持外部会话策略。
- EOF连续10秒无进度报 decoderStalled/outputStalled；暂停和网络欠载不计时。
- 三平台各24项完整集成通过，包含每平台60轮AAC开流与约30秒双实例持续播放。
- Android M4 偶发完成超时本轮未复现，原因仍未定位，不能宣称已修复。
- Android短时资源采样16次：线程61–67，内存峰值后回落；不是小时级无泄漏证明。
- 30项Dart、12项JVM、Swift计时检查与静态分析通过；活跃输出detach已补单元测试。
- 三平台release构建通过；Android开关恢复false，iOS模拟器恢复关闭。
- 补充Android真实次级engine销毁20次，线程均回到0且写入取消；Darwin配置通知注入10轮通过。
- Android五分钟连续AAC通过，额外整套soak共4项通过；70次资源采样显示后段内存回落，
  原生Heap Alloc中/后段42488→41868KiB；不将此视为小时级无泄漏证明。
- 新增debug测试宿主的Android release已重建，类表确认没有ReliabilityHarness定义。
- iOS模拟器新增8项通知注入通过：四类通知、四种输入、双实例取消和重启。
- 用户明确本轮跳过真实耳机；真实来电/媒体服务重启仍不是模拟通知可替代的验证。
- Android一小时重试通过：9600批AAC、61分26.4秒，精确位置3686400000µs，缓冲≤500ms，EOF正常。
- 小时采样121次，线程57–61；PSS约286.9→344.0 MiB，原生Heap Alloc约38.4→76.0 MiB。
  后续Profile归因见下；不能由Debug整进程数据直接归因于插件或宣称无泄漏。
- 小时测试/采样已结束，enable-android恢复false；详见VALIDATION。
- Profile重试约34分钟两轮通过；EOF/stop后dispose均使音频worker回到0并回收约6MiB codec缓冲。
- heapprofd与匹配Build ID符号将阶跃定位到Dart VM Timeline异步轨道元数据；运行中关闭Timeline后
  连续播放约11分41秒，后段原生分配稳定。普通清空事件不会清掉整张元数据表。
- 内存驱动默认关闭Timeline，保留显式对照开关；更新驱动已接入当前测试并正常收取通过结果。
  静态分析/格式通过，未改插件生产代码；真实耳机支持/验收按用户要求放到最后。

## M6 阶段收尾

- 分帧优化与微基准已提交 `bb24727`；建立 Swift / 宿主 JVM 的 MP3/ADTS 可复跑对照工具。
- 两平台逐字节 ring 复制改为最多两段连续复制；Swift 去掉 packet 临时 map 数组。
- 保留单字节快速路径、输入与 packet 的独立所有权、有界容量和公共 API。
- 新增74组 CRC/小容量反复环绕与保留 packet 校验；性能与回归结果见 VALIDATION。
- 新增公共API Profile基线：macOS、Android前后各8组全部通过（共32组），Android各组dispose后worker为0。
- 已记录write次数/p50/p95/p99、playing事件延迟、进程CPU、堆/RSS和buffering转换；不将状态事件当声学延迟。
- VM累计分配字段实际为current别名，已修正为只保留堆快照；已补Swift真实分配与macOS播放CPU归因，更多格式与其他平台分配仍待补充。

- Instruments确认Swift 90,000包减少90,000次、净28MB分配；macOS实际播放分帧约0.1%采样权重，不宣称整体CPU收益。
- iOS 27.0.1 / iPhone 12 Profile前后各8组通过；三平台共48组完整对照，缓冲≤500ms且播放后buffering转换为0。

## M7 第一轮

- 已接入三平台原生能力查询与 Dart `StreamAudioPlayer.capabilities()`，区分插件输入和系统 decoder。
- 支持矩阵见 FORMAT_SUPPORT；当前自写分帧器限制不等于 OS decoder 限制。
- macOS 27.0.1 实际合成 Opus packets 已解码出 PCM，但存在待定位的120帧差异，尚不能视为播放验收。
- 三平台能力查询集成、34项Dart测试、15项JVM回归及iOS Release构建通过；详细环境见VALIDATION。
- Apple AudioFileStream / libmpg123 1.33.7 宿主探针归档，前者直接单字节 MP3 与截断 EOF 行为
  不满足当前契约；后者完整 MP3 切块结果一致，后续核查 EOF、内存边界及移动平台打包。
- 首轮探针之后，已通过固定 libopus 1.6.1 接入三平台原始 Opus packets，见决策 0009。
  完整14400帧、批次内容一致、2.5ms/120ms包时长及欠载/暂停/错误重启验证通过。
- iOS模拟器/Android真机各30项完整回归通过；macOS29项完整回归及新增时长后的5项Opus测试通过。
- MP3/ADTS生产分帧器替换及Ogg/WebM demux仍未完成，M7继续进行。

## 边界

- Flutter 3.47.5 / Dart 3.13.4；Xcode 27.0 / Swift 6.4；Android API 24 / compile 36。
- Apple 验证 SPM；iOS真机已完成Profile性能对照、四状态系统竞争及Siri中断恢复，完整集成/真实来电验收仍未完成；CocoaPods 本地路径已验证，最低 OS 真机未测。
- 不裁剪 encoder delay/padding；跨平台解码 hash 不同，不承诺位精确互换。
- 无完整 bitstream 完整性/CRC 检查；系统 codec 可能隐藏压缩 payload 损坏。
- audioSessionPolicy 为 external；宿主管理焦点。M5已接入输出失效处理，真实路由仍待验收。
  没有声学回环或蓝牙延迟验证；已有Android小时级RSS采样与Profile分配归因；Android 冷启动 Release 基线见上方真机对比。
- Android API 24、28 模拟器短 EOF 补零通过，MPEG-2.5 覆盖范围见[格式说明](FORMAT_SUPPORT.md)。
- 构建/集成测试串行；Android CLI 测试后恢复 false，下载源只在命令中临时覆盖。
  未修改手机安全设置；本轮启动的 iOS 模拟器测试后恢复关闭。

## 下一步

活动清单统一维护在 [PLAN](PLAN.md)，已完成任务不再作为下一步重复执行：

1. P1：跟踪 M10 硬件格式／引擎变化处理及独立通知通道接入证据。
2. P2：跟踪偶发超时与 MiMo 原始样本，补充设备和兼容性覆盖；真实耳机最后处理。
3. P3：按需求恢复性能测量或平台扩展，不阻塞 M10。

M0–M9 已按各自范围完成或阶段收尾，M10 未完成。下文保留各轮历史，
其中“下一步”“未完成”“等待安装”等表述仅代表当时状态，当前执行以 PLAN 为准。

## M7 Ogg Opus 接入

- libogg1.3.6 + opusfile0.12复用既有libopus，新增OggOpusInput字节入口与oggOpus能力标识。
- 任意切块、pre-skip/尾部裁剪/gain、可取消reader、有界输入和输出；严格CRC/序号/EOS校验。
- mono/stereo、单逻辑流；metadata≤256KiB、audio packet≤65536bytes，边界来源见决策0010。
- macOS、iOS27模拟器、Android16真机完整各35项通过，包含Ogg5项；三平台Release构建通过。
- MP3/ADTS手写分帧尚未替换，WebM未接入；M7仍进行中。

## M7 Apple 系统解析接入

- iOS/macOS MP3/ADTS 手写分帧已替换为 AudioFileStream，系统 ASBD/cookie 用于 converter。
- 适配器保留有界缓冲、所有权和 EOF/欠载边界；小块合并解决已复现的单字节 MP3 丢包。
- macOS 完整35项 + 新增断供2项、iOS模拟器完整37项通过；Apple两平台Release和静态分析通过。
- 宿主ASan448组切块/环绕/残尾/垃圾/格式变化观察通过，另有空流和无有效包测试。
- Apple不再保证所有截断/格式变化都报错；系统可能丢弃后续数据，详见0011和FORMAT_SUPPORT。
- Android仍使用原手写分帧器；Ogg额外校验层尚未调整。M7未完成，下一步继续Android成熟解析接入。


## M7 Android Media3 接入（真机待验收）

- MP3/ADTS手写Kotlin分帧已替换为Media31.9.3，仍通过MediaCodec和原有PCM输出播放。
- 私有可取消解析线程、单包输出和通用预读上限；ID3分配前256KiB上限为固定来源最小补丁。
- JVM14项、Android Release47.5MB、workspace analyze通过；资源/版本限制见0012。
- 新包真机安装再次被INSTALL_FAILED_USER_RESTRICTED拒绝，已请求解锁配合。
  当前不能把原实现的历史Android播放结果当作新路径已验收。
- M7继续：Android真机矩阵及Ogg额外校验层复核未完成。


## M7 Ogg职责复核

- 保留libogg分配前预算，删除自行维护的页序号/continuation/残尾/EOS完整性策略。
  CRC失步恢复和OP_HOLE按成熟库行为处理；不保证损坏输入必定失败。
- 删除重复OpusHead解析及family0限定；mono/stereo mapping family1在macOS/iOS模拟器通过，PCM与family0一致。
- Host ASan+UBSan70组、2100轮取消通过；macOS/iOS各7项Ogg集成通过；三平台最终Release构建通过。
- Android新路径真机安装仍待用户解锁配合；M7保持进行中，不提前进入M8。


## M7 第八轮：Android 真机通过，当前矩阵收尾

- 用户解锁后新包安装成功；Android 16 / 23117RK66C 完整39项回归全部通过。
- 覆盖新的 Media3 MP3/ADTS 路径、200ms/1s/2s断供恢复、Ogg恢复及mapping1、
  PCM、裸AAC/Opus、60轮AAC开流、多实例与取消。此前安装阻止已解除。
- 与既有Apple验证、宿主资源检查和三平台Release记录共同完成M7当前矩阵验收。
  历史各轮的待办状态由本节更新；最低OS/CocoaPods/iOS真机完整矩阵等边界仍保留。
- Android CLI恢复false，未改变手机安全设置或全局下载源。下一阶段M8通信通道。

## M8 第一轮（历史，安装等待已由第二轮解除）

- 三平台FFI音频载荷已接入；控制/票据确认和EventChannel状态保留。同步输入复制契约不变。
- 进程唯一owner/ticket、每播放器单槽1MiB硬限、原生接收后释放和engine清理；详见0014。
- C ASan/UBSan1000轮功能/1000轮销毁竞争、Dart36项、JDK17 JVM14项、Apple各42项有效回归通过。
- 三平台Release与导出符号检查通过。macOS Profile四轮对照证实大载荷编码/准备成本减少，
  小块确认延迟收益有限；不宣称整体CPU提升。
- Android新包安装被手机拒绝，等待用户解锁后执行43项及真实engine载荷清理20轮。
  Android Profile对照待设备可安装；M8未完成。M9/M10尚未开始。

## M8 第二轮（当前：验收完成）

- 用户解锁后安装成功，Android16 / 23117RK66C完整43项通过（2分4秒），验证生产代码802999a。
- 包含20轮真实次级engine销毁未投递FFI载荷；另补既有活跃PCM/ADTS输出detach20轮，
  全部取消等待写入并恢复worker至0。原生回收、格式hash、立即复用、背压与旧流隔离无回退。
- Android Profile四轮新旧对照通过：64KiB准备p50旧5–7/新1–2μs，1MiB旧1070–1186/新43–44μs。
  写入确认和p95波动明显，不宣称所有大小/尾延迟或播放CPU都改善；完整数据归档。
- 联合第一轮Apple、宿主测试及三平台Release，M8按当前矩阵收尾；Android开关恢复false。
  不再等待安装确认。最低OS/CocoaPods/iOS真机格式矩阵仍有既有覆盖边界；M9/M10未开始。

## M9 第一轮（2026-09-30：真实事件待验证）

- DEBUG 示例宿主独立记录中断开始/结束、options、挂起标记与注入标记，覆盖流终止后的通知。
- 新增四状态中断工具：播放、暂停满队列、实际播放后欠载、EOF排空；真实模式不注入通知。
- 模拟器8项新回归、原有四格式双实例8项通知回归与静态分析通过。
- 明确 external 职责：插件终止旧流；宿主决定并激活会话后由同一player创建新流。
- 真实来电/Siri需用户操作，尚无真实事件通过记录。M9未完成，M10未开始。

## M9 真机竞争自动化（2026-10-22）

- 已保留两端独立辅助 App、四状态测试和 `tool/m9/run.py`，原始系统事件与结构化结果分别归档。
- Android CPH1803 / 8.1 / API 27 四状态 × 临时／永久失焦8/8通过；DEBUG宿主执行暂停／停止策略，生产插件不接管焦点，原本暂停的流不自动续播。
- iOS 模拟器注入8/8通过，辅助App模拟器及真机arm64无签名编译通过；自动模式拒绝把注入或应用挂起事件记作音频竞争通过。
- iOS 真机开发描述文件不可用，尚未运行真实竞争矩阵；来电／Siri及通话路由仍是单独覆盖边界。
- 结果判定与真实进程超时清理14项检查、workspace静态分析通过；归档见 `tool/m9/results/2026-10-22/`。

## M9 模拟器继续验证（2026-10-23）

- iOS 开发账号、描述文件及钥匙串授权已恢复，辅助 App 已通过真机签名构建与校验。
- 按用户安排改用模拟器，真实 iPhone 四状态竞争尚未验收；来电／Siri仍保留单独边界。
- iPhone 17 / iOS 26.5 模拟器注入8/8通过，新增中断前目标状态断言，归档在 `tool/m9/results/2026-10-23/`。
- 跨应用模拟器探测中，辅助 App 取得／释放会话成功，但宿主中断通知为空，探测未通过。
- 保留模拟器诊断入口和明确的模式标记；先刷新生成配置，遇到缺失产物或 READY 模式不符立即失败，避免运行缓存旧包。
- 自动化工具17项检查、workspace静态分析、Dart格式及差异检查通过。

## M9 iOS 真机系统竞争（2026-10-28，当前）

- iPhone 12 / iOS 27.0.1 四状态分轮4/4通过，原始 began/ended 均非注入、无挂起标记。
- 每轮中断前状态正确，旧流单次 failed/audioInterrupted、等待写入解除、缓冲归零；宿主显式激活后同一player新流精确播放300ms。
- 辅助App采用UIScene，修复iOS27旧窗口生命周期启动崩溃；进程清理失败仍保留日志与结果，工具18项检查通过。
- 首次矩阵欠载项在READY前因调试连接超时失败；停止本项目遗留Xcode调试后单独完成欠载、排空。通过结果及原始失败一并归档在 `tool/m9/results/2026-10-28/ios-system-competition.json`。
- 本轮环境为Flutter3.47.8/Dart3.13.7、Xcode27.1；依赖源与LLDB开关仅在命令中覆盖，生产播放器无改动。
- Siri四状态自动恢复分轮4/4通过；用户触发并结束Siri，测试宿主在真实began/ended和旧流终态确认后自动激活会话、开新流，归档在 `tool/m9/results/2026-10-28/ios-siri-auto-recovery.json`。
- 增加独立M9_AUTO_RECOVER开关，保留手工触摸恢复模式。手工排空改为有界的三批20秒PCM；原20秒锁屏未触发、手工点击失效及调试启动阻塞均保留失败证据。
- 真实来电、接听/拒接与通话路由仍待验收，M9未完成，M10未开始。


## M9 收尾与 M10 启动（2026-10-28）

用户确认按已验证范围收尾 M9：Android 焦点8/8、iOS 真机系统竞争4/4、Siri恢复4/4。
真实来电接听／拒接及进程挂起不作为完成门槛，保留未验证兼容性边界；通话路由随 M10 跟踪。
上文“M9未完成”反映当时验收口径，本节覆盖其当前状态。
M10 开始准备 macOS 四状态真实输出切换验证，用户可配合 Mac mini 内置扬声器与小米显示器扬声器切换。
硬件通过结果以 VALIDATION 和归档为准；有线／蓝牙及移动平台路由尚未验收。


## M10 macOS 第一轮（2026-10-28，当前）

- Mac mini 内置扬声器 ↔ Mi Monitor 显示器：playing / paused / buffering / draining × 双向，8/8通过；两端默认输出均48kHz。
- 首轮真实输出已改变，但旧流90秒未终止。补上 CoreAudio 默认输出设备监听，弥补相同采样率时不触发引擎配置通知的缺口。
- 所有通过轮次均记录真实默认设备ID与名称变化，旧流单次failed/routeChanged、缓冲归零；暂停中的等待写入解除，同一player新流精确完成300ms，旧流未复活。
- `tool/m10/results/2026-10-28/macos-output-switch.json` 归档8项原始报告与修复前失败。新工具只在DEBUG宿主记录诊断，原单状态跨平台耳机入口保留。
- 原生生命周期10轮回归通过，检查其他engine通知隔离、单次失败、满队列取消与输出对象释放；workspace静态分析、macOS Release构建及差异检查通过。
- M10仍进行中：有线／蓝牙、移动平台及通话路由兼容性尚未覆盖；本轮未覆盖输出采样率／声道变化或声学质量。

## M10 回归边界调整（2026-10-28）

按用户确认的口径分开处理：路由事件后的处理持续自动回归；真实系统回调在首次接入、监听代码／
生命周期修改或相关平台依赖升级时专项复验，不要求每个 PR 跑物理设备矩阵。
macOS 默认输出监听抽为生产观察器，通过 CoreAudio API 边界替身验证独立订阅默认输出属性、
无引擎配置通知时识别设备 ID 变化，以及去重、撤销、读失败和释放。
Dart 四状态 routeChanged 回归独立在 `packages/stream_audio/test/route_contract_test.dart`，与通用播放器测试共享平台替身；公共层通过不代表三平台原生处理已全部覆盖，原生四状态注入仍需补齐。
真实设备结果保留为接入与兼容性证据，未新增硬件验收结论；命令见 `tool/m10/README.md`。


## M9 测试分层重构（2026-10-28）

M9保持已完成，测试组织拆为独立contract / system入口，两层复用实际播放器和宿主策略。
处理契约由iOS四状态×两种ended选项、Android四状态×临时／永久焦点的注入矩阵验证。
系统接入默认playing，只保留代表性真实事件验证；Android两个焦点分支仍各测一次。
不再要求所有中断来源各自重跑完整矩阵，`--phase all`保留为可选诊断。
历史真机竞争与Siri报告保留为已有接入证据，不追溯改写为本次新入口运行结果。
新报告明确layer及注入／系统来源，run.py拒绝注入层READY，避免触发辅助App或混算验收。

本轮分层验证：iOS模拟器处理契约8/8、Android模拟器处理契约8/8、脚本检查21/21通过；
本轮集成目录及最终全仓静态分析均通过。
首次Android注入场景失败及修正后结果一并归档 `tool/m9/results/2026-10-28/test-layers.json`。
真实接入继续引用已有真机报告，本轮未重跑；临时Android模拟器已关闭，未改全局Flutter设置。


## M10 状态与物理验收口径（2026-10-29）

明确标记M10未完成，不因Dart公共层回归或macOS单个平台接入通过而标记整个阶段完成。
真实物理切换按独立通知通道选择代表场景，用于接入验收；已验收且实现未变时，仅在相关bug出现后针对性复测。
新增通道或接入实现改变视为新的接入验收。真实切换不进入常规测试、PR或发布门槛，也不要求日常重跑四状态双向硬件矩阵。
通知注入、处理契约和API边界测试持续作为自动回归；各平台原生注入尚未覆盖的部分继续列为待完成。
本次仅调整状态及测试策略，没有新增验证结果。
