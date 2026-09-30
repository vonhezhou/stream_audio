# 0014 — FFI 音频载荷与票据确认通道

日期：2026-09-30。M8 实现；设备验收状态以 VALIDATION 为准。

## 决定

音频载荷由 Dart FFI 写入原生 malloc 缓冲，再发布到每播放器一个有界槽位。
MethodChannel 的 `writeNative` 只发送 playerId、generation、进程唯一票据，
裸 packet 批次另发送长度列表。Swift / Kotlin-JNI 取出数据，交给既有异步输出队列；
写入 Future 仍在原生队列接收后完成。控制、EventChannel 状态通知保持原有实现。

这是混合通道：移除了音频载荷的消息序列化，**每次写入仍有一次 channel 往返**。
没有增加后台轮询、Dart 端无界待发队列或在 FFI 内等待播放容量。
FFI 只执行分配、复制和短临界区发布；原生 worker 继续承担容量等待与解码。
不新增公开 buffer lease，也不声称零拷贝或整体 CPU 收益。

`create(protocol:1, nativeData:true)` 返回 `{playerId, dataOwner}`；旧请求仍返回整数 ID。
连接只在收到有效 dataOwner 后启用同步原生复制；旧后端保持原通道和 Dart 防御复制。
若已协商新通道但 FFI 符号缺失，明确失败，不在写入中静默切回另一条路径。
`STREAM_AUDIO_CHANNEL_DATA=true` 保留有限对照和回归入口；应用公共 API 无需改变。

## 数据路径与可证实的复制

| 环节 | 原通道 | 新通道 |
| --- | --- | --- |
| 调用者所有权 | 公共播放器同步复制到 Dart Uint8List | 连接同步复制到原生 malloc 缓冲 |
| Dart 消息编码 | Uint8List 经 WriteBuffer.setRange 复制入消息；扩容可能再复制 | 只编码票据及可选 packet 长度，无音频字节 |
| Flutter engine / 平台桥接 | 搬运完整音频消息；内部总复制次数未量化 | 只搬运小元数据消息 |
| 原生接收 | Swift FlutterStandardTypedData.data / Kotlin ByteArray | Swift Data(bytes:) / JNI SetByteArrayRegion，显式复制后释放 FFI 缓冲 |
| 有界解析/输出队列 | 既有 ring、packet、系统 codec/output 复制 | 保持原实现 |

新通道将必须的所有权复制移到 native，消除 payload 的 Dart Uint8List 防御分配和
StandardMethodCodec 音频编码复制；新增的 native→Data/ByteArray 复制仍保留。
不能简单把 channel 算作固定两次全量复制，再据此推算端到端减少几次。
源码证据为本机 Flutter 的 `message_codecs.dart` 中 Uint8List 分支及
`foundation/serialization.dart` 的 WriteBuffer._append；引擎版本
`af7e796e161ae0bb1ff0758c71a7105418bd9ded`，Dart 3.13.4。

## 所有权、上限与清理

- 公共方法仍在返回 Future 前完成复制。`AudioConnection.copiesInputSynchronously`
  默认 false；只有兑现该契约的实现可让入口省略额外 Dart 复制，测试替身和旧后端不变。
- C 分配/发布硬限 1 MiB，packet 最多 1024；公共配置及原生输出仍执行每流更小的限制。
  每个 owner 最多一个尚未被平台取走的 payload；容量不足不阻塞，只拒绝发布。
- 分配到发布之间不发生 await。Dart 复制异常释放；publish 无论成功失败都接管指针。
  原生 take 原子移走槽位并取得所有权；Swift/JNI 复制完立即释放。
  不以 Finalizer 作为有序释放路径，不承诺进程强杀后的回调。
- owner 和 ticket 都在进程内单调递增且不复用；整数溢出前拒绝继续创建。
  engine-local playerId 重复不会导致跨 engine 取走载荷；错误 owner 或旧 ticket 无法消费新票据。
- Dart finally 的 drop 在已消费、dispose 或 engine detach 后均安全。
  player dispose / engine detach 销毁 owner 并释放未送达 payload；被 take 的数据由调用方释放。
  发布与销毁使用同一短锁；复制和释放不持有全局锁。
- stop/restart 保留原有 generation 校验与输出取消语义。公开流只允许一个未完成 write，
  原生输出还会独立拒绝并发写入；旧流取消不会释放已转给新流的票据。

## 验证与收益边界

复跑工具见 [tool/m8](../../tool/m8/README.md)。原生 ASan/UBSan 检查使用生产 C 源码；
两平台复制文件在执行前逐字节校验一致。新增 Dart 宿主测试直接使用生产 FFI 适配器。
集成测试检查立即复用输入、列表修改、票据隔离/重放/销毁、实际协商；
原有解码 hash 测试现默认走 FFI，MP3/ADTS 另与旧 channel 基线核对。
Android 示例增加真实次级 engine 未投递 1 MiB 载荷销毁测试（仅 Debug/Profile）。

macOS Profile 四轮交错对照：64 KiB 音频的编码消息 65,590→59 bytes，
载荷准备 p50 为 4–5→1 μs；1 MiB 为 199–228→14–15 μs。
这些只是 Dart 所有权复制/发布/消息编码；FFI drop 在计时区外，不包含原生接收复制。
亚微秒样本被取整为零，不能用它们计算加速倍数。

同一二进制、暂停且未填满的 PCM 队列接收确认对照：512 B p50 为旧 47–53、新 53–55 μs；
8 KiB 为旧 118–120、新 114–117 μs。小块没有普遍收益，channel 往返仍在，
因此暂不迁移控制/状态、不扩大为无限性能优化。该基准无容量等待和实际播放，
不能外推到播放 CPU、功耗、欠载或物理出声延迟。完整四轮数据归档，不挑最好一轮。

Android16真机同样四轮交错Profile对照已通过。64KiB准备p50为旧5–7、新1–2μs，
1MiB为旧1070–1186、新43–44μs；音频消息编码尺寸与macOS一致。
512B接收确认p50旧152–291/新130–160μs，8KiB旧310–414/新214–484μs；
p95亦有明显波动和区间重叠，不能宣称所有负载/尾延迟都有提升。
完整56组数据从integrationDriver输出JSON归档，避免Android日志单行截断造成数据缺失。
