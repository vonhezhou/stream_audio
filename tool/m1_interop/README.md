# M1 独立互操作探针

在仓库根目录运行 `bash tool/m1_interop/run.sh`。
需要 macOS、Xcode、Flutter/Dart、JDK 17、CMake 和网络。
使用现有 example 的 Gradle 9.3.1 wrapper；JNIgen 自身还会下载其 Gradle 9.6.0。
Flutter 生成的 wrapper 启动文件不在 Git 中；新 checkout 若没有该文件，
可设 `STREAM_AUDIO_GRADLE=/绝对路径/gradle-9.3.1/bin/gradle` 使用已安装版本。
不会启用 Flutter Android 或修改生产包依赖。

脚本把源文件和独立 lockfile 复制到临时目录，生成文件、二进制和日志保留在那里。
首次运行会下载 Dart/Maven/Gradle 依赖，并写入对应的用户工具缓存。
此目录不是根 Dart workspace 的成员；根分析排除它。

验证范围：

- Swift → Objective-C header → FFIgen → Dart 字节 checksum=511，显式释放 wrapper 引用。
- Kotlin 2.4.0 class → JNIgen 1.0.0 → Dart/JVM 字节 checksum=511、nullable 参数/返回值。
- Pigeon 29.0.4 `useFfi` 的生成流程和生成 Swift 的动态库编译。

Pigeon schema 使用其导出的 `Uint8List`，不额外导入 `dart:typed_data`。
FFIgen 对 SDK 中未使用声明仍可能打印解析警告；实际输出只包含探针绑定。
`run_swift.dart` 用 `ref.release()` 解除 finalizer 并释放引用；不能替换为
Objective-C 对象的原生 `release()`，否则可能在 isolate 退出时重复释放。

不验证：iOS 运行、Android ART/宿主打包、Pigeon JNI 完整插件集成、异步回调、
engine detach、音频播放或性能。同步 checksum 不代表允许在 FFI/JNI 调用中等待缓冲容量。
固定版本与结论见 [决策记录](../../docs/decisions/0001-native-foundations.md)。
