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
- macOS 默认输出监听注册前后各读一次设备 ID。注册期间切换设备时撤销监听并以 routeChanged 拒绝本次开流。复读失败保留 nativeFailure。回调只作用于本次注册。
- Android 每个 AudioTrack 注册 AudioRouting listener。起播和恢复调用 play 后主动核对设备，尚未选路时在播放头首次推进补查，若仍未读到有效设备则按播放头再前进 100、200、400 ms 的间隔依次补查。每次 play 后最多四次按播放头退避的补查，初次建立基线后结束补查。恢复播放时若已有基线，即使立即读取或通知仍为原 ID，也保留首次推进复核。推进后读到有效设备即停止退避补查。另在播放中到达共享段末或非空输出排空时[复核已知设备](../VALIDATION.md#android-共享段末和排空时的路由复核)，两种检查在同一轮只查询一次。未知设备时的空通知不会取消补查。首次有效设备建立基线，主动查询暂时为空保留原基线。已知设备 ID 改变或路由通知报告原设备丢失时以 routeChanged 终结本代。无有效 ID 且没有后续通知时仍无法识别路由。
- 桌面 worker 注册监听或创建输出时若同步收到失效通知，保留首个原因并在资源交接后清理，开流回执返回失败。Windows 注册期间默认端点失效报告 routeChanged，音频服务未运行报告 mediaServicesReset，其他错误保留 nativeFailure 和 HRESULT。见[桌面开流期间的路由失效](../VALIDATION.md#桌面开流期间的路由失效)。
- 失效在输出工作队列上终结本代流，释放 observer/listener、codec、音频输出和等待写入。
  Apple 不在引擎内部通知回调同步销毁 engine，避免死锁。
- 不自动重放已调度内容，不把系统清空的缓冲假装成已经播放。宿主在环境恢复后开新流。

Android 的外部焦点丢失本身不注册插件焦点回调：只有宿主请求焦点才能正确处理其所有权。
这不是完整托管音频会话模式；后台服务、后台播放 entitlement、蓝牙和焦点 UI 由宿主配置。

## 封口前的输出背压

未封口时设备若不再归还容量，生产者可能无法提交剩余音频或 EOF。此时也需要在连续 10 秒无播放进度后报告 outputStalled。桌面端从空队列首次向设备提交 PCM 起计时，归还字节后重新计时。Android 和 Apple 在已起播且有写入等待容量时检查，避免把预填或短片段等待更多输入误判为设备停滞。主动暂停不计时，恢复后重新计算。具体故障通知仍按原路径立即处理。

计时依赖输出线程能够继续轮询，无法打断阻塞在系统调用中的线程。失败快照先于清理，清理中未完成的原生写入可能收到 cancelled。调用方应保留流终态的具体原因。Linux 暂停与恢复另有独立的 250 ms 控制回执期限。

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
