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

## 输入契约（M1 已落实为代码）

| 输入 | 必需信息 | 首期边界 |
| --- | --- | --- |
| raw PCM | 采样率、声道、采样格式、布局、字节序 | 至少 s16le interleaved |
| MP3 bytes | 输入类型；从流开头输入 | 任意 chunk 切分；说明 ID3/编码版本支持 |
| AAC/ADTS bytes | 输入类型；从流开头输入 | 任意 chunk 切分；优先 AAC-LC |
| raw AAC packets | 完整 access unit 边界 + ASC | 无 ADTS；优先 AAC-LC |

网络 chunk 不等于编码 frame。裸 AAC 不保证从拼接字节中恢复边界。
字节输入与 packet 输入应类型区分。配置不能只用 MIME type 或采样率猜测。
完整 MP3 frame 也可能依赖前序解码状态。不同请求不是同一编码流。
M7 已接入裸 Opus/Ogg Opus；seek、变速、转码、混音暂不做。
Apple MP3/ADTS 已使用系统增量解析器，残尾/重同步/未上报格式变化按其行为处理，见0011。
Android 已接入 Media3 增量解析（0012）并通过 M7 真机验收；此前严格分帧错误保证已被替代。
流内参数变化首期允许明确失败，不按旧配置静默继续。

## 生命周期

当前契约：每个播放器一个活动流；多个实例独立；结束/停止后可开新流。
input-open/closed 与 playing/paused/buffering/draining 等状态应分开建模，
避免 endInput 隐式取消 pause。完整 API 与限额见 [0002](decisions/0002-stream-contracts.md)。

- 无数据不是 EOF；欠载保留解码器，后续数据可恢复。
- endInput 关闭输入并 drain，返回不等于物理播放结束。
- completed / stopped / failed 是互斥终态；一次流只报告一次。
- stop/dispose 解除所有背压等待；用户 pause 不被数据到达覆盖。
- 原生回调携带流代次，不能影响下一个流。
- 内容进度不计入暂停、欠载或补静音时间。
- 完成以系统实际可提供的播放完成信号判断，写明精度和路由延迟限制。
- 宿主的音频会话和焦点策略可配置，不擅自覆盖应用策略。
- macOS 同时监听引擎配置与 CoreAudio 默认输出设备变化；即使前后采样率相同，默认设备切换仍以 `routeChanged` 终止旧流，由宿主决定开新流，不自动重放旧缓冲。
- 默认输出监听独立为 `DefaultOutputObserver`，在 CoreAudio API 边界注入测试替身，检查属性订阅和设备身份判断。事件后的处理持续自动回归；系统实际发出回调在首次接入或监听实现变更时专项验证，不要求每个 PR 重跑硬件矩阵。

## 性能演进空间

M8 已实现 FFI payload + MethodChannel 票据确认，默认音频不再编码进消息。
Swift/JNI 复制接收缓冲后交既有有界队列，控制和状态保留 channel；每次写入仍有消息往返。
协议、同步复制和 engine 清理见 [0014](decisions/0014-native-data-transport.md)，验收状态见 VALIDATION。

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

## 决策与后续边界

已完成的基础决策见 [0001](decisions/0001-native-foundations.md)：自行实现有界 PCM 核心，
参考候选库的系统 API 用法；初版 MethodChannel/EventChannel，保留内部替换边界。
Swift FFI、Kotlin 2.4 JNI 最小调用已通过；Pigeon FFI 生成/Swift 编译已通过。
这些独立探针不等于三平台插件构建或播放验收。

公共输入、所有权、容量与生命周期契约已由 [0002](decisions/0002-stream-contracts.md)
固定。三平台 release、native 清理测试和宿主生命周期运行验证通过，M1 已完成。
Android 使用 Android 16 真机；iOS 使用模拟器；macOS 使用本机。

M2 已接入 native PCM 容量/残余/水位/完成判定，实现边界见 [0003](decisions/0003-pcm-output.md)；
设备验收见 STATUS。M3 parser / codec 与支持边界见 [0004](decisions/0004-compressed-streams.md)；
M5 验证设备路由和音频资源清理。部署目标为 iOS 15 / macOS 12 / Android 24，
当前 Apple 构建验收 SPM；最低 OS 设备和 CocoaPods 未验证。

记录决策时使用 docs/decisions/NNNN-topic.md：问题、选项、决定、证据、影响。

## 参考（初始化时查阅，采用前检查当前发布版）

- https://docs.flutter.dev/packages-and-plugins/developing-packages
- https://dart.dev/interop/objective-c-interop
- https://dart.dev/interop/java-interop
- https://github.com/flutter/packages/blob/main/packages/pigeon/native_interop_guide.md
- https://github.com/adrianczuczka/audio_stream_player
- https://github.com/chipweinberger/flutter_pcm_sound
