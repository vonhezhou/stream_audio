# 初始化状态

日期：2026-09-29。M0 已完成，下一步是 M1。

## 已完成

- 本地 Git 仓库，main 分支；尚无提交或远端。
- 四包 Dart workspace，默认平台关联，Darwin 共享 Swift 与 Android Kotlin 注册骨架。
- 根目录统一依赖锁文件、lint、三平台 example；移除模板平台版本 API 和假测试。
- 架构、阶段、验证矩阵和接续 prompt。所有包禁止发布。
- flutter pub get、dart format、flutter analyze 通过。

## 工具链与环境

- Flutter 3.47.5 stable；Dart 3.13.4；Xcode 27.0 (27A266a)。
- 模板当前基线：iOS 15、macOS 12、Android minSdk 24 / compileSdk 36；
  Kotlin 2.4.0、AGP 9.1.0，均非已验证的最终支持下限。
- 本机 Flutter enable-android 原为 false。生成 Android 模板时临时启用，已恢复。
  后续 Android 构建需启用；不能把跳过 Android 当构建成功。
- 特别检查 jnigen/Pigeon 与 Kotlin 2.4 元数据兼容性，M1 不直接照搬主分支示例。
- 应用 dev.streamaudio 标识为开发占位；清除了模板自动写入的个人 signing team。

## 验证边界

- macOS debug 打包通过；GeneratedPluginRegistrant 和 SPM 依赖均包含 stream_audio_darwin。
  产物：example/build/macos/Build/Products/Debug/stream_audio_example.app。
  未启动应用；此结果只证明宿主与注册骨架可打包。
- iOS、Android 原生打包尚未验证；三平台 release、真机播放均未验证。
- 未实现播放 API/解析/解码/传输/背压，不声明任何格式已可播放。
- 本阶段没有运行播放测试，也没有用占位测试冒充功能覆盖。

## 下一步

执行 docs/PLAN.md 的 M1：固定版本审查可复用 PCM 实现与许可证，
验证 Swift/Kotlin 互操作和三平台构建，再落实公共输入与生命周期契约。
