# 开发状态

日期：2026-09-29。M0、M1 已完成；公共契约、三平台构建、原生清理与宿主生命周期运行验证通过。

## 已实现

- 四包 Dart workspace；本地初始化提交 `9297339`，本轮变更尚未提交，未配置远端。
- 固定版本 PCM 源码/许可证审查、Swift/Kotlin/Pigeon 独立探针及传输决策。
- `StreamAudioPlayer` / `AudioStream`，PCM/MP3/ADTS/AAC packets 输入配置。
- 单次字节/packet 上限、单个待完成写入、调用时复制输入、按流代次隔离。
- pause/resume、EOF 与 drain 区分、stop/dispose 取消等待、互斥终态。
- 共享 MethodChannel/EventChannel 协议，创建时等待 ready；异常/超时清理。
- Swift/Kotlin native 实例与事件通道生命周期。Android detach、iOS detach 和
  macOS engine 释放路径有原生测试。
- example 提供原生生命周期检查按钮；播放请求明确返回 unsupportedFormat。

## 验证结果

- 30 项 Dart 契约/协议测试通过；静态分析通过。
- macOS / iOS（未签名）/ Android release 构建通过。
- macOS 本机、iOS 27 模拟器各 2 项实际插件生命周期集成测试通过。
- macOS 1 项 XCTest：engine 释放后带存活实例的插件也被释放。
- iOS 1 项 XCTest：运行引擎并注册插件后，detach 清理实例、拒绝再次分配。
- Android 2 项 JVM 原生测试：真实插件类 + mock BinaryMessenger 验证单实例
  销毁、幂等性和 engine detach 取消全部处理器；不等于 ART/真机运行。
- Android 真机 23117RK66C / Android 16 API 36：debug APK 安装成功，
  2 项生命周期集成测试通过，补齐 M1 验收。此前安装被拒绝的尝试保留为历史记录，
  未修改手机安全设置。
- 为隔离验证安装了官方 Emulator 37.1.11，使用既有 API 36.1 arm64 镜像在
  `/tmp/stream_audio_m1_avd` 创建临时 AVD。宿主启动报告 hvf 未启用及 mprotect
  Permission denied；显式启用加速重试仍停留 offline，不作为通过证据。
- 上轮候选 audio_stream_player 1.1.0 的 12 项 Dart mock 通道测试、独立 Swift/JNI
  字节调用、Pigeon FFI 生成/Swift 编译通过。

完整命令、日志名与验证边界见 [VALIDATION](VALIDATION.md)。

## 工具链与支持边界

- Flutter 3.47.5 / Dart 3.13.4；Xcode 27.0 (27A266a)，Apple Swift 6.4。
- 本轮保留并选定开发部署目标：iOS 15 / macOS 12 / Android API 24，compileSdk 36。
  Kotlin 2.4.0、AGP 9.1.0、Gradle 9.3.1；未测最低版本设备。
- Apple 当前验收 SPM 路径；podspec 保留但 CocoaPods 构建尚未验收。
- Android 构建命令临时 enable-android，退出恢复原先 false；不修改长期下载源。
  镜像缺少当前引擎的 Android 归档/Maven 产物，本轮命令临时用官方 storage 源。
- 各平台 Flutter 构建/集成测试需串行，避免共享注册文件被 dev/release 模式互相覆盖。
- 原生实例当前只持有通道资源；AudioEngine/AudioTrack、decoder 和音频内存尚未创建。
  Dart 平台替身验证的是契约与取消行为，不证明实际音频缓冲有界或尾音完整。

## 下一步

1. M2：依契约实现 Darwin/Android PCM 纵向链路、残余 frame、native 有界队列、
   水位与真实 drain，再补 fixture 和播放验证。尚不声明任何格式可播放。
2. M3/M4 接入压缩格式；M5 验证实际音频资源、路由/焦点和长时间运行。

决策：[0001 原生基础](decisions/0001-native-foundations.md)、
[0002 公共契约](decisions/0002-stream-contracts.md)。
