# Development harness

在仓库根目录运行 `flutter pub get`，然后进入此目录运行：

```sh
flutter run -d macos
flutter run -d <ios-or-android-device-id>
```

当前可选择 PCM、MP3、AAC-ADTS 原创测试音，提供暂停/恢复/停止、随机切块、抖动注入、
缓冲量和进度显示。PCM fixture 由 lib/fixtures/pcm_tone.dart 生成；压缩 fixture 的生成脚本为
../tool/m3/generate_fixtures.sh，解码/标签边界见 ../docs/decisions/0004-compressed-streams.md。主包通过 default_package 关联原生插件。
应用标识 dev.streamaudio 是开发占位，不代表已注册域名或发布身份。

已加入真实 MiMo PCM 的连续/抖动及 49.92 秒长样本，macOS 和 Android 模拟器各五项回归通过，
覆盖背压、多次断粮、截断帧和短尾音。
来源、验证边界与独立复跑命令见 [样本说明](assets/fixtures/mimo/README.md)。

Google/Gemini TTS 也已加入真实 PCM 短样本、派生抖动及 48.40 秒长样本，
macOS 和 iOS 26.5 模拟器各三项通过；来源和启播阈值等测试边界见
[Gemini 样本说明](assets/fixtures/gemini/README.md)。


集成测试：`flutter test integration_test/all_test.dart -d <device-id>`。
各平台 Flutter 构建/集成测试需串行执行，因为它们更新共享的插件注册文件。
测试结束后临时 Dart 入口会被清理；若随后执行 Xcode XCTest，请传
`FLUTTER_TARGET=lib/main.dart` 或先重新构建普通 example。
