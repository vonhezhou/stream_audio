# 0003 — M2 PCM 输出与容量

日期：2026-09-29；实现及当前三平台验收已完成，设备与未验证边界以 VALIDATION 为准。
M1 基线提交 `a05b7d8`。本轮不增加第三方音频实现依赖。

## 输出和线程

- Darwin：独立串行 DispatchQueue 处理输入、s16le → planar float32 转换和调度；
  AVAudioEngine + AVAudioPlayerNode 输出。播放回调只把完成通知送回串行队列，
  不在音频回调中移动输入缓冲或调用 Flutter。
- Android：每流 HandlerThread 持有 AudioTrack，以 WRITE_NON_BLOCKING 写入。
  控制不排在等待容量的 Future 后；起播、短缓冲和排空时每 10 ms 检查播放头。
  播放中 AudioTrack 已接管的未播内容至少 120 ms 时，下次检查延至 30 ms。
  write、暂停、恢复与 EOF 仍直接触发处理。
- Flutter 结果与事件回到主线程。写入入口在入工作队列前独立限制字节数及单个在途写入。
  事件带固定 generation，实例再次核对代次。相同状态的进度最多 10 Hz；状态变化立即发送。
- audioSessionPolicy 仍为 external；插件不设置 AVAudioSession，也不请求 Android focus。

## 输入与内存边界

每流预分配 inputCapacityBytes 环形字节缓冲，含不完整帧；另最多一个 maxWriteBytes
待接收块。待接收块可分段移入环形缓冲，只有全部接管才应答，避免满容量块加半帧死锁。
原生拒绝容纳不了一帧的 inputCapacity 或 decodedCapacity 配置。

- Darwin 已调度未渲染的 float32 内容帧数不超过 floor(decodedCapacityUs × rate / 1e6)。
  每帧 channels × 4 字节；转换块最多 50 ms，且受剩余 decoded 容量约束。
  小写入优先合并为 10 ms 块；小输入容量和 EOF 可以产生更小的块。
  系统 buffer 对象数量也受已调度帧数约束，不存在无限 buffer 列表。
- Android 已写入但播放头尚未消费的内容帧数不超过相同 decoded 上限。
  临时写入块最多 50 ms，s16le 每帧 channels × 2 字节。
  AudioTrack 系统缓冲申请 max(getMinBufferSize, decodedFrames × frameBytes)，
  实际系统分配可按设备要求取整，不属于插件环形输入队列。
- 内存边界另外包含系统输出缓冲、线程及系统对象开销；不是整个进程的 RSS 上限。
  测试断言暂停时内容缓冲边界，长播采样见 [验证记录](../VALIDATION.md#apple-长播回收复测)。

## 水位、EOF 与完成

无 EOF 时分别使用 startup/resume 水位启动和欠载恢复。暂停保留输入与调度音频，
非空暂停 EOF 等待 resume；零样本 EOF 直接完成。最后一小段在 EOF 后绕过水位。
EOF 遇到非完整帧返回 truncatedInput 并释放输出，禁止静默截断。

Darwin 逐块用 dataRendered 归还容量并推进 position。设备输出仍有延迟，位置可能领先听到的声音。
2026-12-18 的 macOS 长播显示，逐块请求 dataPlayedBack 会在节点停止前持续累积资源。
因此非空 EOF 在最后一个内容块之后调度一个静音帧，只对它请求一次 dataPlayedBack。
该帧不计入 position 和 buffered。即使 EOF 晚于欠载，也需启动节点送出此帧。
确认播放且所有内容块已回收后才能 completed，不能仅凭 buffered 为零判断完成。
Android 扩展 32 位 playbackHeadPosition 为单调 64 位计数，夹在已写内容范围内；
只有输入为空且内容播放头追上全部已写帧才 completed，不使用时间超时模拟 drain。
API 31+ 将启动阈值设为 1 帧。API 24–30 在每次 play 前按当前起播或续播水位（至少 1 帧）
请求调整有效缓冲，系统可限制实际大小。主动暂停和断供时恢复到配置的解码容量，
避免小输入队列加上缩小后的系统缓冲仍达不到续播水位，导致写入和播放互相等待。
短 EOF 仍按系统有效缓冲补零，补零不计入内容 position。见 [API 24、28 模拟器验证](../VALIDATION.md#旧版-android-与-apple-接入)。

stop/dispose 取消 pending write、清空输入并停止/释放输出；等待确认后才可复用。
自然完成/失败释放音频输出；Android 控制线程在该流被替换或 dispose 时退出。
Darwin 关闭后取消轮询并丢弃迟到的播放回调。

这里的播放完成来自系统播放 API，不是麦克风录音或声学回环证据；设备、蓝牙和路由的
额外延迟未量测。iOS 真机、最低版本系统、音频路由变化和长时资源压力留在后续验证。

参考：[Apple AVAudioPlayerNode](https://developer.apple.com/documentation/avfaudio/avaudioplayernode)、
[Android AudioTrack](https://developer.android.com/reference/android/media/AudioTrack)。
