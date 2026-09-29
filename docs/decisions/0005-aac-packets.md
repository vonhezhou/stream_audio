# 0005 — 原始 AAC packets 与 ASC

日期：2026-09-29。基于 M3 提交 `1fa3701`。沿用持续解码器与有界 PCM 输出，
不在插件内为原始 AAC 补 ADTS 头，也不引入媒体文件或第三方运行时解码库。

## 输入范围

`AacPacketInput(audioSpecificConfig: asc)` 配合 `writePackets(List<Uint8List>)`。
每个元素必须是一个完整 AAC access unit；批次和网络 chunk 不是同一概念。
ASC 在开流时固定，变更配置须开新流。

首版只接受规范的双字节 ASC：audioObjectType=2（AAC-LC），索引采样率
8–96 kHz，channelConfiguration=1/2，GASpecificConfig 的三个标志为零
（1024 样本、无核心编码器依赖、无扩展）。显式频率、HE-AAC、PCE、960 帧、
额外扩展字节均返回 unsupportedFormat；缺失或不足两字节返回 invalidInput。
Dart 构造器保留 2–64 字节 ASC 的通用契约，实际 codec 支持由 native 校验。
当前运行 fixture 为 24 kHz mono 和 48 kHz stereo；不代表所有采样率均已设备验收。

每包非空且 <=8192 字节，单批数量 <= maxPacketsPerWrite，聚合 payload
<= maxWriteBytes。空列表无操作；ADTS 同步前缀的包返回 invalidInput。
超过容量返回 inputTooLarge。byte write 与 packet write 入口混用返回 invalidInput。
不解析整个 raw_data_block，系统解码器可能隐藏损坏，不能保证任意截断或错分包均可检测。

## 原生映射

Android 用 audio/mp4a-latm，csd-0 为校验后的 ASC，每次输入槽提交完整 packet。
Darwin 用 MPEG4AAC ASBD 的真实采样率/声道/1024 帧，并设置 AVAudioConverter
magicCookie；AVAudioCompressedBuffer 每次承载一个 packet，保持输入边界。
这两个配置路径与 M3 去掉 ADTS 头后的路径一致；规范双字节 ASC 可无损重建。

原始 packet 模式不启用字节分帧环形缓冲。开流即可校验配置，但延迟到第一包才
创建 decoder/PCM；空流即使暂停也能 EOF 完成。EOF 排空 packet 队列、decoder、
PCM 与系统播放端后才完成；暂时断供不是 EOF。暂停、停止、销毁和代次规则沿用 M2/M3。

## 有界队列和所有权

队列保留完整 packet 边界，最多 1024 个已接收 packet。队列 payload、当前待送
packet 和 Android 尚未归还输入槽的 payload 共用 inputCapacityBytes（最少8192）。
一次最多一个额外待接收批次，受 maxWriteBytes/maxPacketsPerWrite 限制；只有全批
接管才回应写入。批次可能部分接管后等待，stop/dispose 拒绝等待者并清空队列。

公共 Dart 入口立即复制输入；native 接收的是通道拥有的数据。Swift Data 采用值语义，
Kotlin ByteArray 的所有权留在 native。队列不将 packet 拼成字节流，也不无界积累小包。
解码输出块、PCM 联合预算和系统固定缓冲开销沿用 [0004](0004-compressed-streams.md)。

## 验证方式

从同一原创 ADTS fixture 去掉头部得到 packets，使用原始 ASC。
对单包、3 包、整批三种写入逐一比较原生 decodedFrames、PCM FNV-1a hash、position；
同平台要求精确相等。另测非法 ASC/packet envelope、批次数量/字节上限、入口混用、
空暂停 EOF、暂停背压取消、stop 后重新开流与暂停 EOF 后恢复。
独立 Swift/JVM 检查 ASC 限制、队列字节预算、1024 包上限和多轮环绕/容量释放。
实际平台结果见 [VALIDATION](../VALIDATION.md)。

参考：[Android MediaCodec](https://developer.android.com/reference/android/media/MediaCodec)、
[Apple magicCookie](https://developer.apple.com/documentation/avfaudio/avaudioconverter/magiccookie)。
