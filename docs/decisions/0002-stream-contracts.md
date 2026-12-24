# 0002 — 公共输入、生命周期与平台契约

日期：2026-09-29。状态：M1 契约已实现；M2 PCM 输出已接入，设备验证见 STATUS/VALIDATION。
初始传输承接 [0001](0001-native-foundations.md)，协议版本为 1。

## 公共 API

`StreamAudioPlayer.create()` 分配一个 native 实例，并在事件订阅 ready 后返回。
`player.start(config)` 返回一次流的 `AudioStream`，流代次不可变。
一个播放器只允许一个活动流；另一次 start 在活动流存在时返回 `busy`。
完成/失败/停止后可以开新流，但必须先等 native stop 清理确认。
播放器之间状态独立；旧的流 handle 不能写入、暂停或停止新流。

M1/M2 已完成；M3 MP3/ADTS 和 M4 裸 AAC packets 已接入持续解码；支持边界见 0004/0005。
以下写入和播放语义已由平台替身验证；M2–M4 必须由真实输出逐项兑现，
不能把 Dart 测试通过视为音频格式已可用。

| 输入类型 | 数据入口 | 首期边界 |
| --- | --- | --- |
| `PcmInput(sampleRate, channels)` | `write(Uint8List)` | 8–192 kHz，1/2 声道，s16le interleaved |
| `Mp3Input()` | `write(Uint8List)` | 从流开头输入；ID3/MPEG 支持细节由 M3 固定 |
| `AdtsInput()` | `write(Uint8List)` | 连续 AAC-LC ADTS；配置变化必须失败 |
| `AacPacketInput(audioSpecificConfig)` | `writePackets(List<Uint8List>)` | 一项一个完整 access unit；AAC-LC，ASC 原生验证 |

网络 chunk 可以切开 PCM frame 或编码头部；原生必须保留残余。
EOF 后残缺 frame/packet 报 `truncatedInput`，不能静默丢弃。
裸 AAC 必须保留 packet 边界，不能把任意网络 chunk 当 packet。
ASC 构造时复制，允许 2–64 字节；完整 profile/频率/声道配置验证留在原生。
类型存在不等于所有参数在每台设备上可播放，不支持配置必须明确失败。

音频会话/焦点策略本阶段固定为 external，应用管理其策略；插件不会擅自配置
AVAudioSession 或请求 Android audio focus。托管策略在 M5 增加。

## 有界输入与所有权

默认与硬限制：

| 参数 | 默认 | 合法范围 |
| --- | --- | --- |
| 单次写入字节 | 64 KiB | 1 B–1 MiB |
| 原生压缩/输入容量 | 256 KiB | 单次上限–16 MiB |
| 单次 packet 数 | 64 | 1–1024 |
| 解码后容量 | 500 ms | 大于 0，至多 5 s |
| 启动水位 | 60 ms | 0–解码后容量 |
| 欠载恢复水位 | 120 ms | 0–解码后容量 |

每个流只允许一个未完成 write/writePackets；并发调用立即报 `busy`，不排队。
超过字节/packet 上限立即报 `inputTooLarge`，不自动保留超大输入或创建待发列表。
应用需要分块并 await；入参校验错误不终止流。空 bytes/packet 列表是 no-op，
空 packet 非法。错误入口（bytes 对 packets）报 `invalidInput`。

校验通过后，Dart 在方法返回 Future 前复制输入；调用者可以立即修改/复用原数据。
原生应答表示已接管/复制本次数据，不表示播放完毕。容量不足时延迟应答，
不能阻塞平台主线程或实时回调；pause/resume/stop/dispose 不经过写入等待队列。
原生必须独立校验上限，不能信任 Dart 是唯一入口。

原生输入容量包含 parser 残余和 codec 待处理输入；接收中的单次写入最多再占一个
maxWriteBytes。解码容量包含已调度未播放音频，另允许一个有明确上限的 decoder
输出块以及系统输出缓冲；M2/M3 必须记录实际上限。不能以 decoded PCM 回传 Dart
规避原生容量约束。Dart 对每个操作的取消等待者在操作结束时删除，不长期挂在 done 上。

这些是插件输入内存边界，不包括上游应用自行积压的数据；应用暂停 snapshot 订阅
造成的事件积压也由应用负责，native 进度通知应限频（目标不高于 10 Hz）。

## 生命周期与终态

`inputClosed` 与 `AudioState` 分开；state 有 buffering/playing/paused/draining 和
completed/stopped/failed。snapshot 保存最新状态，snapshots 是不回放的广播流。

- start 默认为自动播放意图；`startPaused` 表示先缓存。无数据不是 EOF。
- pause/resume 只允许一个控制调用在途，重叠报 busy；stop/dispose 随时可打断。
  数据到达或队列中的 playing 事件不能覆盖 pause 意图。
- endInput 前必须 await 最后一次 write，否则报 busy 且输入保持打开。
  首次调用立即关闭输入；重复调用返回同一个 Future。
- endInput Future 表示 EOF 已被接受；`done` 才是本次流终态。
  若 native complete 先于 EOF 应答到达，EOF 也成功结束。
- empty stream（零样本）在 EOF 后直接 completed，即使暂停；非空暂停流必须
  等 resume 才继续 drain。最后一小段在 EOF 后不受启动/恢复水位阻挡。
- EOF 排空 parser、decoder、已调度音频。缓冲为空/固定时间到期不能冒充播放完成。
- `done` 恰好一次返回 `AudioResult`，outcome 是 completed/stopped/failed；
  failed 附 AudioException。done 不抛异常，具体操作 Future 仍会抛错。
- stop/dispose 立即确定本地 stopped 并拒绝待完成写入；等待者得到 cancelled。
  `await stop()`/`await dispose()` 才确认 native 清理；本地 stopped 不是物理静音证明。
- 同一流第一个终态获胜，之后所有终态/进度事件忽略。新流有新 generation。
  已完成的旧 handle stop 是 no-op，绝不能向新流发送停止。
- write/控制/EOF 操作失败后 Dart 发 stop 清理，下一流等待清理确认。
  stop 失败或事件通道断开会禁止复用 player，必须 dispose 后重新创建。
- dispose 幂等；开流期间 dispose 也使 start 结束，不交回活动 handle。

内容 position 不计暂停、欠载或补静音；buffered 是未播放内容，终态置零。
正常完成采用设备报告的结束位置。失败或停止通知可携带最后的有效位置，若未提供或早于已报告进度，则保留最近位置。
精度取决于 native 输出 API，设备/路由延迟将在实际播放验证中说明。

## 平台协议（内部）

创建回复含正整数 playerId 时，Dart 负责释放该实例。后续 dataOwner、playerSlot 或 decoderSlot 协商校验失败，在订阅事件前按返回的 ID 调用 dispose。解码子实例创建失败只清理子实例。缺少可用 ID 时拒绝回复，不猜测待释放的实例。

控制通道为 `dev.streamaudio/control`。Android 和 Darwin 支持在 create 时协商复用事件通道名。普通播放器发送 `reusePlayerEvents: true`，使用返回的非负整数 `playerSlot` 订阅 `dev.streamaudio/player/<playerSlot>`。独立解码器发送 `reuseDecoderEvents: true`，使用 `decoderSlot` 订阅 `dev.streamaudio/decoder/<decoderSlot>`。未协商时沿用 `dev.streamaudio/events/<playerId>`，兼容旧插件。启用原生数据通路时仍要求正整数 `dataOwner`。

Flutter 的 ChannelBuffers 会保留已取消订阅的通道名。原生按两类实例分别选择最小空闲槽，同类活跃实例不共用槽。每次创建仍分配新 playerId，Dart 丢弃复用通道中旧 ID 的迟到事件。销毁时先取消订阅，再释放原生实例。通道名数量随同时存活的实例峰值变化。

生产平台包共用 interface 包的通道适配器；API 与 native 实现的替换不要求改变应用入口。

| 控制请求 | 参数 | 成功应答 |
| --- | --- | --- |
| create | protocol=1，可选 nativeData、reusePlayerEvents、reuseDecoderEvents | 正整数 playerId 或包含 playerId 及协商字段的映射 |
| open | playerId, generation, config | null，事务式初始化成功 |
| write | playerId, generation, bytes | null，接管本次输入 |
| writePackets | playerId, generation, packets | null，保留 access unit 边界 |
| pause/resume/endInput/stop | playerId, generation | null |
| dispose | playerId | null，未知/已销毁 ID 也幂等成功 |

订阅建立时 native 发送 `{type: ready, playerId}`；Dart 等 ready 后才允许 open。
ready 5 秒未到报 backendDisconnected 并清理实例。正常 dispose 先 cancel 事件订阅，
再释放 native ID/通道，避免对已删除的事件通道发送 cancel。

状态事件：`{type: snapshot, playerId, generation, state, positionUs, bufferedUs}`；
failed 还必须含 errorCode/errorMessage。代次和时间是整数，时间非负。
所有 native 事件在实例内有序，异步工作在入队前绑定代次，完成后核对代次再发布。
原生 stop 必须失效正在执行及尚未调度的旧工作，不能在 dequeue 后才捕获 generation。

错误代码：busy、inputClosed、inputTooLarge、invalidInput、unsupportedFormat、
unsupportedPlatform、disposed、cancelled、truncatedInput、malformedInput、
protocol、backendDisconnected、nativeFailure；具体输出错误可附独立稳定 code。
未知 native code 保留，不静默降为成功。

engine 清理：Android onDetachedFromEngine 清除控制/事件处理器和所有实例；
iOS 发布插件以接收 detachFromEngine，再释放全部实例；当前 macOS FlutterPlugin
无 detach 方法，以已发布插件的 deinit 清理。原生测试验证对应释放路径。
M2 实例持有 AVAudioEngine/AudioTrack 与有界 PCM 队列；decoder 资源验收属于 M3。

## 未覆盖项

本契约不承诺压缩解码、路由恢复、硬件音频焦点或性能保证。
PCM 原生实现、播放进度与容量计量见 0003；不将模拟平台测试作为设备能力证据。
构建和设备结果另见 STATUS/VALIDATION，最低部署目标不等于最低版本设备已实测。
