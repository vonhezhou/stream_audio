# iOS 真实会话中断辅助 App

辅助 App 的 bundle ID 为 `dev.streamaudio.interrupter`，与 Flutter 示例宿主独立。
它在前台激活非混音 `.playback` 会话、循环播放短音，再按时停止并通过
`.notifyOthersOnDeactivation` 释放会话。通知来自 iOS，不向被测 App 注入通知。
窗口与前台激活使用 UIScene 生命周期，兼容 iOS 27 对场景生命周期的要求。

```sh
python3 tool/m9/ios/build.py --device <iphone-udid> --team <development-team-id>
python3 tool/m9/ios/build.py --simulator
```

产物默认为 `build/m9/ios-helper/products/Debug-iphoneos/Interrupter.app`；模拟器目录
为 `Debug-iphonesimulator`。`--output <directory>` 可指定独立构建目录。构建不安装或启动 App。

启动参数为 `--delay-ms 0 --hold-ms 2000`，其中 delay 范围 0–60000ms，hold 范围
100–30000ms。自动化 runner 应在被测流就绪后启动本 App，等待 `M9_HELPER_ACQUIRED`
后立即切回被测 App。辅助 App 仅为保持本轮占用声明后台音频权限，释放后不再播放。
不能先切回被测 App 再让辅助 App 在后台抢占非混音会话；iOS 会以
[`cannotInterruptOthers`](https://developer.apple.com/documentation/coreaudiotypes/avaudiosession/errorcode/cannotinterruptothers)
拒绝这类激活。

stdout 输出 `M9_HELPER_STARTED`、`M9_HELPER_ACQUIRING`、`M9_HELPER_ACQUIRED`、
`M9_HELPER_RELEASED` 或 `M9_HELPER_ERROR`，每个标记后是一行 JSON，包含系统单调时钟
`uptimeMs` 和 `applicationState`。runner 需检查占用与释放都成功，并核对宿主实际收到的
非注入中断通知；辅助 App 打出日志本身不代表被测播放器已通过。

此工具覆盖其他 App 音频竞争，不覆盖运营商来电、接听／拒接和通话路由。
