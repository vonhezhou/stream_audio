# M8 数据通道验证

实现与复制边界见 [0014](../../docs/decisions/0014-native-data-transport.md)。
以下宿主命令在仓库根目录执行；Flutter/Xcode/Gradle 使用已有工具链和缓存。
不要并行启动不同平台的 Flutter 构建，以免共享产物冲突。

```sh
python3 tool/m8/check_data.py
STREAM_AUDIO_DATA_TEST_LIBRARY="$PWD/build/validation/m8/libdata.dylib" \
  flutter test packages/stream_audio/test packages/stream_audio_platform_interface/test
flutter analyze
```

check_data.py 在 macOS 编译生产 C 核心的 ASan/UBSan 检查及供 Dart 测试加载的 dylib。
覆盖 1000 轮边界、隔离、重复消费、已销毁 owner、未投递释放和 1000 轮发布/销毁竞争。
Android 与 Darwin 的 stream_audio_data.c/.h 必须保持一致，脚本先做内容核对。
没有设置 dylib 环境变量时，仅跳过这一个宿主 FFI 测试，其余 Dart 测试照常执行。

```sh
cd example
flutter test integration_test/all_test.dart -d macos
flutter test integration_test/all_test.dart -d <ios-simulator-id>
flutter test integration_test/all_test.dart -d <android-device-id>
```

all_test 包含 43 个用例；Apple 跳过 Android engine 专项，执行 42 个。
原有低层解码 hash 工具现在默认使用 FFI，不会因直接调 MethodChannel 而漏测新路径。
transport_test 单独包含 4 个专项；Android 真实次级 engine 创建/投递前销毁 20 轮。
较早的 soak_test 中活跃输出 engine detach 回归仍可单独运行。

限定工作量的对照在同一个 Profile 二进制内交错运行新旧通道，每组四轮：

```sh
flutter drive --profile -d macos \
  --driver=test_driver/transport_driver.dart \
  --target=integration_test/transport_benchmark_test.dart \
  > ../build/validation/m8/benchmark-macos.log 2>&1
cd ..
python3 tool/m8/report.py build/validation/m8/benchmark-macos.log \
  tool/m8/results/2026-09-30/macos-profile.json
```

同样命令可选 Android 真机。Android logcat 会截断单行 JSON，应使用驱动写出的完整数据：

```sh
python3 tool/m8/report.py example/build/integration_response_data.json \
  tool/m8/results/2026-09-30/android-profile.json
```

该文件每次 drive 会覆盖，应在下一次运行前归档。iOS 模拟器不支持 Profile，不拿 Debug 数值替代 AOT 对照。
Dart preparation: 17/512/8192/65536 bytes 各 500 次，1 MiB 各 100 次；
只计同步复制/发布和编码。native admission: 每组 64 次 512/8192 bytes，
暂停的 1 MiB PCM 输入队列不会填满，不包含渲染和背压；预热轮不计入报告。
不测整体 CPU，不将 current heap 快照当累计分配次数。

Android JVM 使用已验证 JDK 17：

```sh
cd example/android
JAVA_HOME=/Users/rivervon/Library/Java/JavaVirtualMachines/jbr-17.0.14/Contents/Home \
FLUTTER_STORAGE_BASE_URL=https://storage.googleapis.com \
  ./gradlew :stream_audio_android:testDebugUnitTest
```

默认 Android Studio JBR 25 超过当前 Mockito/ByteBuddy 的支持范围，不能把该工具链失败当作插件回归。
Android CLI 若需临时开启，应在命令结束恢复原值；不修改手机安全设置。
安装被手机拒绝时保留日志并等用户解锁，不能引用历史安装成功代替本次验证。
