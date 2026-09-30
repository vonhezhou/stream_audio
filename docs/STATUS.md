# 开发状态

日期：2026-09-30。M0–M2 完成；M1 提交 `a05b7d8`，M2 提交 `91dfad2`。
M3 MP3 / AAC-ADTS 已完成当前验收，三平台各 18 项集成测试通过。
M3 已提交 `1fa3701`；M4 已提交 `c4ceae7`；M5 已提交 `85bdcdf`；M6 已阶段收尾，未配置远端。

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

## 边界

- Flutter 3.47.5 / Dart 3.13.4；Xcode 27.0 / Swift 6.4；Android API 24 / compile 36。
- Apple 验证 SPM；iOS真机已完成本轮Profile性能对照，完整集成/真实中断验收仍未完成；CocoaPods、最低 OS 设备未测。
- 不裁剪 encoder delay/padding；跨平台解码 hash 不同，不承诺位精确互换。
- 无完整 bitstream 完整性/CRC 检查；系统 codec 可能隐藏压缩 payload 损坏。
- audioSessionPolicy 为 external；宿主管理焦点。M5已接入输出失效处理，真实路由仍待验收。
  没有声学回环或蓝牙延迟验证；已有Android小时级RSS采样与Profile分配归因；尚无从干净启动关闭Timeline的一小时release基线。
- Android API 24–30 短 EOF 补零路径与 MPEG-2.5 fixture 尚无设备验证。
- 构建/集成测试串行；Android CLI 测试后恢复 false，下载源只在命令中临时覆盖。
  未修改手机安全设置；本轮启动的 iOS 模拟器测试后恢复关闭。

## 下一步

1. M6 第一轮优化已提交 `bb24727`；本次归档公共API测量工具与记录，按用户安排阶段收尾。
2. 优先推进功能开发；更多格式、其他平台分配覆盖及进一步性能优化延后，保留偶发完成超时追踪。
3. 真实耳机留到最后；真实 iOS 中断、最低 OS 等硬件覆盖边界继续留档。
4. 用户确认MP3解析／解码替代方案在整体功能开发完成后评估，属于兼容性与可维护性优化。
   先保留现有实现；MiMo疑似扩展格式尚待原始样本确认，候选与验收清单见PLAN对应章节。

记录：[VALIDATION](VALIDATION.md)、[PLAN](PLAN.md)、
[PCM 边界](decisions/0003-pcm-output.md)、[压缩流边界](decisions/0004-compressed-streams.md)、[裸 AAC 边界](decisions/0005-aac-packets.md)。
