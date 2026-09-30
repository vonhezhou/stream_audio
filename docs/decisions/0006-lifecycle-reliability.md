# 0006 — 外部会话策略与输出失效

M5 开发中，基线 M4 `c4ceae7`。实际验收以 VALIDATION 为准。

## 会话与焦点

当前唯一策略是 `audioSessionPolicy: external`，宿主负责 iOS AVAudioSession 的
category/activation 与 Android audio focus；插件不抢占其他播放器的焦点，多个插件
实例也不相互请求/放弃同一个应用的焦点。Android 宿主在失焦时调用 pause/stop，
获得焦点后按用户意图 resume 或开新流。外部会话配置必须在开流前完成。
不支持的会话策略拒绝为 unsupportedFormat，不静默忽略。

当前恢复保证是明确失败后可开新流，不承诺跨路由无缝续播：

- Apple engine configuration change -> routeChanged；iOS interruption began ->
  audioInterrupted，route notification -> routeChanged，媒体服务丢失/重启 -> mediaServicesReset。
- Android 每个 AudioTrack 注册 AudioRouting listener，首次获得设备建立基线，
  后续路由改变/丢失 -> routeChanged。
- 失效在输出工作队列上终结本代流，释放 observer/listener、codec、音频输出和等待写入。
  Apple 不在引擎内部通知回调同步销毁 engine，避免死锁。
- 不自动重放已调度内容，不把系统清空的缓冲假装成已经播放。宿主在环境恢复后开新流。

Android 的外部焦点丢失本身不注册插件焦点回调：只有宿主请求焦点才能正确处理其所有权。
这不是完整托管音频会话模式；后台服务、后台播放 entitlement、蓝牙和焦点 UI 由宿主配置。

## EOF 防挂起

原生 EOF 后、未暂停且连续10秒无进度，明确报 decoderStalled/outputStalled，释放等待。
计时使用单调时钟；正常网络断供、用户暂停不计时，实际输出进度更新后重新计时。
等待 PCM 背压时 codec 不单独超时，由 PCM 播放进度负责判断。
该机制报告失效，不伪造 completed，也不能代替修复根因。

M4 曾出现一次 Android mono 三包批次完成等待超时。追加60轮短流与双实例持续输入
测试用于追踪，并保留最终快照诊断。未复现不等于已证明修复；结果与资源采样另记。

## 参考

- [Apple engine configuration change](https://developer.apple.com/documentation/foundation/nsnotification/name-swift.struct/avaudioengineconfigurationchange)
- [Apple interruption notification](https://developer.apple.com/documentation/avfaudio/avaudiosession/interruptionnotification)
- [Android audio focus](https://developer.android.com/media/optimize/audio-focus)
- [Android AudioTrack](https://developer.android.com/reference/android/media/AudioTrack)
