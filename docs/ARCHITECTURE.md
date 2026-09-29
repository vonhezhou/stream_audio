# 架构约定

## 已确定

- Federated Plugin：入口 → 平台接口；平台实现 → 平台接口，不反向依赖入口。
  入口通过 endorsed default_package 引入 Darwin/Android 实现。
- iOS/macOS 共享一个 Darwin 包与 Swift 核心；平台音频会话、路由事件分别处理。
- Android 使用 Kotlin 优先；解码器候选为 MediaCodec，输出候选为 AudioTrack。
- Apple 候选为 AudioFileStream/AudioConverter 与 AVAudioEngine/AVAudioPlayerNode。
- 输入按连续流处理，不通过 localhost HTTP、临时文件或有限 source 播放列表拼接。
- 同一编码流保留解析与解码状态；decoded PCM 在 native 内部交给播放器。
- 包不认识 TtsChunk、requestKey、SSE、Base64 或 Provider；由上游适配。

## 输入契约（待 M1 落实为代码）

| 输入 | 必需信息 | 首期边界 |
| --- | --- | --- |
| raw PCM | 采样率、声道、采样格式、布局、字节序 | 至少 s16le interleaved |
| MP3 bytes | 输入类型；从流开头输入 | 任意 chunk 切分；说明 ID3/编码版本支持 |
| AAC/ADTS bytes | 输入类型；从流开头输入 | 任意 chunk 切分；优先 AAC-LC |
| raw AAC packets | 完整 access unit 边界 + ASC | 无 ADTS；优先 AAC-LC |

网络 chunk 不等于编码 frame。裸 AAC 不保证从拼接字节中恢复边界。
字节输入与 packet 输入应类型区分。配置不能只用 MIME type 或采样率猜测。
完整 MP3 frame 也可能依赖前序解码状态。不同请求不是同一编码流。
Opus/Ogg、seek、变速、转码、混音和自动修复损坏流暂不做。
流内参数变化首期允许明确失败，不按旧配置静默继续。

## 生命周期

初始设计：每个播放器一个活动流；多个实例独立；结束/停止后可开新流。
input-open/closed 与 playing/paused/buffering/draining 等状态应分开建模，
避免 endInput 隐式取消 pause。最终 API 在 M1 决定。

- 无数据不是 EOF；欠载保留解码器，后续数据可恢复。
- endInput 关闭输入并 drain，返回不等于物理播放结束。
- completed / stopped / failed 是互斥终态；一次流只报告一次。
- stop/dispose 解除所有背压等待；用户 pause 不被数据到达覆盖。
- 原生回调携带流代次，不能影响下一个流。
- 内容进度不计入暂停、欠载或补静音时间。
- 完成以系统实际可提供的播放完成信号判断，写明精度和路由延迟限制。
- 宿主的音频会话和焦点策略可配置，不擅自覆盖应用策略。

## 性能演进空间

第一期先正确实现功能，不锁定 FFI/JNI/channel；优先验证直接互操作的可行性。
公共 API 不暴露传输类型、native 地址或 ring buffer。
原生侧分离接收、解析/解码、缓冲、播放；只做必要边界，不堆抽象。
普通 write(Uint8List) 可复制，必须定义何时输入可修改/复用。
后续可增加批量写入、native buffer lease 或所有权转移，保持普通入口兼容。

有界缓冲和背压是功能要求；Dart 和 native 两侧都要受限。
FFI 同步调用不能阻塞 UI 等待容量。实时音频回调不能等待 Dart、进行 IO。
回调和输入内存在 dispose 时仍必须安全；不能单靠 finalizer 处理有序释放。

ring buffer / buffer pool / 原生共享内存均为候选。
若共享内存，原子发布、回收、lease 生命周期由 native 协议保证，
不能让 Dart 和 native 无同步地共享读写索引。
网络 Uint8List 到 native、codec 自有缓冲、系统播放端分别统计复制。
不承诺端到端零拷贝，也不要求每一层必须 ring buffer。

## M1 待定决策

1. 审查 audio_stream_player / flutter_pcm_sound 的原生输出、许可证、测试与漏洞边界；
   选择性移植或自行实现，记录固定版本和原因，不先整体 fork。
2. Swift ffigen / Kotlin jnigen / Pigeon Native Interop 的发布版本、生成和构建验证。
   Swift 通常经 Objective-C 兼容接口，Kotlin/JVM 经 JNI；不要求手写 C wrapper。
3. 传输先实现哪个方案，内部替换边界和输入所有权如何定义。
4. 字节流 parser 的位置和复用策略；Android 不把网络 chunk 直接当 access unit。
5. 最低 OS、Flutter/Dart、Swift/Kotlin/Gradle 版本与 CocoaPods/SPM 支持范围。
6. startup/rebuffer 水位、容量上限、超大写入与 empty stream 语义。

记录决策时使用 docs/decisions/NNNN-topic.md：问题、选项、决定、证据、影响。

## 参考（初始化时查阅，采用前检查当前发布版）

- https://docs.flutter.dev/packages-and-plugins/developing-packages
- https://dart.dev/interop/objective-c-interop
- https://dart.dev/interop/java-interop
- https://github.com/flutter/packages/blob/main/packages/pigeon/native_interop_guide.md
- https://github.com/adrianczuczka/audio_stream_player
- https://github.com/chipweinberger/flutter_pcm_sound
