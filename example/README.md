# Development harness

在仓库根目录运行 `flutter pub get`，然后进入此目录运行：

```sh
flutter run -d macos
flutter run -d linux  # 依赖见根目录 README
flutter run -d windows  # PCM、MP3、AAC-ADTS、AAC packets、Ogg Opus、Opus packets
flutter run -d <ios-or-android-device-id>
```

当前可选择 PCM、MP3、AAC-ADTS、AAC packets、Ogg Opus 和 Opus packets 测试音，提供暂停/恢复/停止、随机切块、抖动注入、
缓冲量和进度显示。PCM fixture 由 lib/fixtures/pcm_tone.dart 生成；Opus 样本见 [tool/m7](../tool/m7/README.md)，MP3 和 ADTS 的生成脚本为
../tool/m3/generate_fixtures.sh，解码/标签边界见 ../docs/decisions/0004-compressed-streams.md。主包通过 default_package 关联原生插件。
应用标识 dev.streamaudio 是开发占位，不代表已注册域名或发布身份。

已加入真实 MiMo PCM 的连续/抖动及 49.92 秒长样本，macOS 和 Android 模拟器各五项回归通过，
覆盖背压、多次断粮、截断帧和短尾音。
来源、验证边界与独立复跑命令见 [样本说明](assets/fixtures/mimo/README.md)。

Google/Gemini TTS 也已加入真实 PCM 短样本、派生抖动及 48.40 秒长样本，
macOS 和 iOS 26.5 模拟器各三项通过；来源和启播阈值等测试边界见
[Gemini 样本说明](assets/fixtures/gemini/README.md)。


集成测试：`flutter test integration_test/all_test.dart -d <device-id>`。
Windows 可用 `-d windows` 运行上述入口，也可分开运行 `windows_all_test.dart`（公共播放和真实语音）
与 `windows_decode_test.dart`（解码内容、断供恢复和并发）。切换设备仅在[专项](../tool/m10/README.md)执行。
各平台 Flutter 构建/集成测试需串行执行，因为它们更新共享的插件注册文件。
测试结束后临时 Dart 入口会被清理；若随后执行 Xcode XCTest，请传
`FLUTTER_TARGET=lib/main.dart` 或先重新构建普通 example。
