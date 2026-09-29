# 开发状态

日期：2026-09-29。M0、M1 完成；M1 已提交为 `a05b7d8`。
M2 PCM 输出已完成当前验收，macOS / iOS 模拟器 / Android 真机各 9 项集成测试通过。
M2 工作区变更尚未提交；未配置远端。

## M2 已实现

- iOS/macOS：AVAudioEngine + AVAudioPlayerNode，s16le 转 planar float32。
- Android：AudioTrack 非阻塞写入、播放头计数与 32 位回绕处理。
- 独立工作队列、有界环形输入、半帧保留、单个待接收块与可取消背压。
- 原生独立校验格式/容量/在途写入；完整接管后应答，非完整 EOF 报 truncatedInput。
- 启动/恢复水位、暂停意图、短尾音 drain、空流完成与代次过滤。
- stop/dispose 释放输出、取消写入；自然完成与失败释放音频输出。
- 原创 440 Hz PCM fixture、随机分块/输入抖动示例、暂停/恢复/停止与缓冲进度显示。
- MP3/ADTS/AAC packets 仍明确 unsupportedFormat。

## 验证

- M1：30 项 Dart 契约测试、三平台 release、三平台生命周期运行与原生清理测试已通过。
- M2：30 项 Dart 测试再次通过，静态分析通过。
- macOS 本机、iOS 27 模拟器：各 9 项最终 PCM + 生命周期集成测试通过。
  包含 mono/stereo 随机切块、单字节、精确尾部帧数、暂停短 EOF、截断失败、
  满队列 stop/dispose、长断供恢复、满容量块加半帧、多实例和快速重启。
- Android 16 真机初测运行成功：4 项 PCM 场景通过；暂停满队列断言发现容量换算错误。
  已修正并加入精确缓冲量断言及 JVM 换算回归测试。此前安装被拒绝的尝试保留；
  本次修复版安装成功，最终 9 项集成测试全部通过（m2-android-device-verified.log）。
- 三平台 release 构建通过；Android JVM 3 项测试通过，含容量换算回归。

## 支持与验证边界

- Flutter 3.47.5 / Dart 3.13.4；Xcode 27.0，Swift 6.4。
- 开发部署目标 iOS 15 / macOS 12 / Android 24，compileSdk 36；最低 OS 设备未测。
- Apple 验证 SPM；CocoaPods、iOS 真机未测。
- audioSessionPolicy 为 external：应用管理会话/焦点；路由恢复在 M5。
- 系统播放进度证据不等于声学回环；听感、蓝牙延迟与长时间 RSS 压力未验收。
- Android API 24–30 的短 EOF 补零路径未做设备验证。
- 原生容量、调度块大小和系统输出边界见 [0003](decisions/0003-pcm-output.md)。
- Flutter 各平台构建/集成测试串行执行；Android CLI 临时启用后恢复 false，
  使用命令级官方 storage 下载源，不修改长期下载配置或手机安全设置。

## 下一步

1. M2 变更尚未提交；下一阶段 M3/M4 实现压缩格式。
2. M5 验证实际路由/焦点和长时资源压力。

记录：[VALIDATION](VALIDATION.md)、[PLAN](PLAN.md)、
[公共契约](decisions/0002-stream-contracts.md)。
