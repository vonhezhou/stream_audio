# Android 真机音频焦点争用

此辅助应用使用独立 applicationId `dev.streamaudio.interrupter`，真实申请和放弃
`AudioManager` 焦点，不调用被测宿主的监听器，也不模拟运营商来电。
Android 15+ 要求焦点申请者位于顶层或运行前台服务；辅助应用在整个争用窗口保持顶层，
释放焦点后结束 Activity，回到先前的被测宿主。测试不需要 SIM 卡或电话权限。

构建与安装（仓库根目录）：

```sh
bash tool/m9/android/build.sh
adb -s <device-id> install -r tool/m9/android/app/build/outputs/apk/debug/app-debug.apk
```

脚本复用示例现有 Gradle wrapper，只构建独立原生辅助 APK，不构建 Flutter 宿主。
Android SDK 优先使用 `ANDROID_HOME`，其次读取 `example/android/local.properties` 的 `sdk.dir`；
默认在没有 `JAVA_HOME` 时使用 Android Studio 自带 JDK。

先在一个终端启动被测宿主：

```sh
cd example
flutter drive --debug -d <device-id> \
  --driver=test_driver/transport_driver.dart \
  --target=integration_test/android_interruption_test.dart \
  --dart-define=M9_PHASE=playing --dart-define=M9_FOCUS=transient
```

看到单行 `M9_READY {"platform":"android",...}` 后，在另一个终端启动辅助应用：

```sh
adb -s <device-id> shell am start -n dev.streamaudio.interrupter/.MainActivity \
  --es focus transient --ei delayMs 3000 --ei holdMs 2000
```

完整矩阵为 `M9_PHASE=playing|paused|buffering|draining` × `M9_FOCUS=transient|permanent`。
每次只测一组，辅助应用的 `focus` 参数须与 Dart 定义一致。
临时焦点使用 `AUDIOFOCUS_GAIN_TRANSIENT`，永久焦点使用 `AUDIOFOCUS_GAIN`。
delayMs 默认 3000，holdMs 默认 2000；辅助应用在请求失败时直接退出，不将失败当成中断。
`adb logcat -s M9Interrupter:I '*:S'` 可查看请求、系统回调与释放的 `M9_HELPER` JSON。

DEBUG 宿主 channel `dev.streamaudio/example-focus`：

| 方法 | 返回与用途 |
| --- | --- |
| `beginCapture` | 清空记录、请求 GAIN；返回设备资料、`focusRequestResult` 和 `elapsedRealtimeMs` |
| `events` | 最多 128 条原始系统回调：`focusChange`、`elapsedRealtimeMs`、`source=system` |
| `requestFocus` | 永久失焦后显式重新申请 GAIN；返回申请结果和时间 |
| `endCapture` | 放弃焦点、结束记录并恢复保持亮屏前的状态 |

焦点策略属于 external 宿主。测试在真实 `LOSS_TRANSIENT` 后调用 `pause()`，确认位置停止、
写入背压和无提前终态；真实 `GAIN` 后恢复原本播放的流，保留用户原本暂停的意图。
EOF 排空恢复后必须仍为 inputClosed 且进度继续；永久 `LOSS` 则立即 stop 旧流并解除等待写入，
宿主回到顶层后显式重新申请焦点。两种模式最后均由同一个播放器开新流精确播放 300ms。
临时模式旧流在恢复验证后主动 stop，不能把这个测试收尾解释为插件自动终止。

`M9_RESULT` 以及 `reportData` 保存四状态、焦点回调与时间、状态流、终态次数和恢复结果。
只有完整 JSON 中 `passed=true` 且 flutter drive 成功退出才通过，超时或没有系统焦点回调均失败。
此工具覆盖真实音频焦点竞争，不能替代运营商来电、接听 UI、通话路由或厂商电话策略验证。
