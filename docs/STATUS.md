# 开发状态

日期：2026-09-29。M0–M2 完成；M1 提交 `a05b7d8`，M2 提交 `91dfad2`。
M3 MP3 / AAC-ADTS 已完成当前验收，三平台各 18 项集成测试通过。
M3 工作区变更尚未提交；未配置远端。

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
  恢复、停止、随机切块和抖动。裸 AAC packets 留待 M4。

## 本轮验证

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

## 边界

- Flutter 3.47.5 / Dart 3.13.4；Xcode 27.0 / Swift 6.4；Android API 24 / compile 36。
- Apple 验证 SPM；CocoaPods、iOS 真机、最低 OS 设备未测。
- 不裁剪 encoder delay/padding；跨平台解码 hash 不同，不承诺位精确互换。
- 无完整 bitstream 完整性/CRC 检查；系统 codec 可能隐藏压缩 payload 损坏。
- audioSessionPolicy 为 external；路由/焦点在 M5。没有声学回环、蓝牙延迟或长时 RSS 验收。
- Android API 24–30 短 EOF 补零路径与 MPEG-2.5 fixture 尚无设备验证。
- 构建/集成测试串行；Android CLI 测试后恢复 false，下载源只在命令中临时覆盖。
  未修改手机安全设置；本轮启动的 iOS 模拟器测试后恢复关闭。

## 下一步

1. M3 变更尚未提交；当前验收已补齐。
2. M4 裸 AAC packets + ASC；M5 路由/焦点和长时资源压力。

记录：[VALIDATION](VALIDATION.md)、[PLAN](PLAN.md)、
[PCM 边界](decisions/0003-pcm-output.md)、[压缩流边界](decisions/0004-compressed-streams.md)。
