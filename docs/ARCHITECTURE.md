# 架构约定

## 已确定

- AudioSequence 在一个物理流上按帧划分相邻的同格式 PCM 逻辑流。下文设备打开、关闭和路由订阅均以物理流为单位。
  平台通过可选 PcmSequenceConnection 提供边界标记和冻结游标。SequenceDecoderFactory 将独立的 MP3、ADTS 或 Ogg Opus 解码器接到该输出。
  应用 isolate 只接收格式和块长，原生端或桌面输出 isolate 按文件内偏移转交音频。单流 API 仍走原来的直连路径，详见 [0015](decisions/0015-audio-sequence.md)。

- Federated Plugin：入口 → 平台接口；平台实现 → 平台接口，不反向依赖入口。
  入口通过 endorsed default_package 引入 Darwin/Android/Windows/Linux 实现。
  packages 下各包之间使用仓库内相对 path，外部 Git 消费时由 Pub 将这些依赖解析到主包所在提交。
  不要只写 hosted 版本号，工作区能解析本地包，但外部应用会改为查询包服务器。
- Windows 和 Linux 复用 stream_audio_desktop 的连接、分帧、队列、背压和终态处理，平台包注入输出和路由监听。
  Linux 通过 FFI 动态库调用 libavcodec，ADTS 去头后和裸包共用 ASC，libswresample 转为等采样率 s16。
  Opus / Ogg 适配器沿用项目内 C 实现，动态链接系统库，Ogg 解码线程等待新输入时停止解码轮询。
  每流订阅 PulseAudio 默认输出，收到首帧后按实际格式创建播放流；暂停或无数据时每 50 ms 处理服务通知。
  播放中按插值时钟回收中间帧，回收不超过服务端已读位置。撤销时单独读取[冻结位置](VALIDATION.md#pulseaudio-冻结游标逐帧对照)，尾帧等待 drain 回调。关闭时断开连接，下一流重新读取默认设备。
  Linux 播放时，设备已接收且未归还的音频至少有 20 ms 才合并轮询，间隔取剩余整毫秒数的
  1/4 向下取整，最长 20 ms。低于阈值仍按需用 1 ms 补充或 5 ms 检查。未提交的 PCM 不计入余量。
  已起播的输出等待 PulseAudio 确认暂停或恢复，暂停后再刷新时钟。恢复前复核默认输出和实际端点。已暂停的端点若仍挂起，使用不写入音频的临时流尝试唤醒空闲端点，再断开并复核。持续挂起时保留原流暂停状态。控制步骤共享 250 ms 单调时钟期限，超时报告 outputStalled。等待期间只阻塞该 worker，继续处理服务与路由事件。
  Linux 分帧器因容量不足阻塞写入时，先回收设备已播放的帧，再解码、提交和重试写入。
  同一轮只查询一次设备，不改变输入队列容量。Ogg 仍由原生队列管理背压。
- Windows 由 Dart 插件注册，每个播放器在独立 isolate 内通过 FFI 调用 WinMM waveOut。
  写入时同步复制有效字节到 TransferableTypedData，裸包另外传递长度，接收侧重建视图。
  原始 PCM 环形队列和已提交字节合计受输入容量加解码容量约束（解码容量至少一帧），另有一个待接收批次。
  环形队列预分配总容量，设备另持有不超过解码容量的原生块。每块至多约 20 ms，
  通过 WHDR_DONE 回收并计入位置。进度反映驱动归还的内容，不计设备下游延迟。
  仅在撤销已提交内容时，暂停后补查[首个未归还块内的位置](VALIDATION.md#桌面撤销时的块内游标)，不提前释放容量。
  Windows 压缩流一旦建立 PCM 输出，每轮先回收、再解码和提交。设备余量至少 20 ms 时，
  检查间隔取余量整毫秒数的 1/4 向下取整，最长 20 ms。解码单轮工作量触顶后仍等 1 ms
  继续。Windows 原始 PCM 保持 5 ms 检查，Linux 的回收顺序按前述背压条件处理。
  暂停及欠载不持续轮询，EOF 后非暂停状态连续 10 秒无进度报 outputStalled。
- Windows 每流通过独立的 `stream_audio_route.dll` 在 MTA 线程注册 IMMNotificationClient
  和默认播放端点的进程会话 IAudioSessionEvents，不改变系统设置。监听 eRender/eConsole，
  忽略采集、通信角色及无关设备。COM 回调只记录首个失效原因并唤醒监听线程。
  NativeCallable.listener 将错误发到对应 worker，核对流代际后解除阻塞写入、清理并发布失败。
  关闭时先停止并等待监听线程退出，再释放 Dart 回调。新流重新读取端点并打开设备。
- Windows MP3 和 AAC 在工作 isolate 内增量分帧，FFI 插件通过 CMake 打包
  `stream_audio_decoder.dll`。每流首次收到完整帧时在专用 COM MTA 线程创建同步
  Media Foundation Transform，逐帧送入并取尽输出。ADTS 去头后和裸 AAC 共用
  MEDIASUBTYPE_RAW_AAC1。EOF 才发送 drain，解码器和 waveOut 都排空才完成。
  编码队列按 inputCapacityBytes 预分配，允许额外一个待接收批次。解码后的 PCM
  仅在原生内存间复制，环形队列中的有效内容与设备未归还内容合计不超过 decodedCapacity
  （至少一帧），另有一个最多 64 KiB 的原生暂存块及 MF 的样本缓冲。同步系统调用
  期间无法抢占，停滞计时只在工作 isolate 能继续调度时生效。
- Windows Opus 随包编译为独立的 `stream_audio_opus.dll`，不依赖系统 Opus 解码器。
  裸包经工作 isolate 的有界队列逐包交给 libopus。Ogg 字节进入原生环形缓冲，
  专用线程用 opusfile 读流并等待单个 PCM 输出槽可用。工作 isolate 每次仅保留一个
  未提交完的 PCM 块，按 48 kHz 进入上述 waveOut 路径。缺输入时停止轮询，
  新写入或 EOF 会重新驱动解码。取消时唤醒读写等待并等待线程退出，再释放缓冲区。
- iOS/macOS 共享一个 Darwin 包与 Swift 核心；平台音频会话、路由事件分别处理。
- Android 使用 Kotlin 优先；解码器候选为 MediaCodec，输出候选为 AudioTrack。
- Apple 使用 AVAudioEngine/AVAudioPlayerNode 输出。按渲染进度回收内容块，
  非空流尾独立等待播放完成，见 [PCM 输出与容量](decisions/0003-pcm-output.md)。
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
Apple 已验证 SPM 和 CocoaPods 本地路径。Android API 24 已通过模拟器回归，最低版本硬件尚未验证。

记录决策时使用 docs/decisions/NNNN-topic.md：问题、选项、决定、证据、影响。

## 参考（初始化时查阅，采用前检查当前发布版）

- https://docs.flutter.dev/packages-and-plugins/developing-packages
- https://dart.dev/interop/objective-c-interop
- https://dart.dev/interop/java-interop
- https://github.com/flutter/packages/blob/main/packages/pigeon/native_interop_guide.md
- https://github.com/adrianczuczka/audio_stream_player
- https://github.com/chipweinberger/flutter_pcm_sound
