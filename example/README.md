# Development harness

在仓库根目录运行 `flutter pub get`，然后进入此目录运行：

```sh
flutter run -d macos
flutter run -d <ios-or-android-device-id>
```

当前提供原生实例生命周期检查按钮，不播放音频。后续在这里增加格式选择、分块、抖动注入、
缓冲量、进度和事件显示。主包通过 default_package 关联原生插件。
应用标识 dev.streamaudio 是开发占位，不代表已注册域名或发布身份。


集成测试：`flutter test integration_test/lifecycle_test.dart -d <device-id>`。
各平台 Flutter 构建/集成测试需串行执行，因为它们更新共享的插件注册文件。
测试结束后临时 Dart 入口会被清理；若随后执行 Xcode XCTest，请传
`FLUTTER_TARGET=lib/main.dart` 或先重新构建普通 example。
