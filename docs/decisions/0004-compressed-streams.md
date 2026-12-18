# 0004 — MP3 / AAC-ADTS 增量解码

日期：2026-09-29。M2 基线提交 `91dfad2`；M3 已完成当前三平台验收，设备与支持边界见 VALIDATION。
不新增运行时解码依赖，不使用临时媒体文件、localhost HTTP 或播放列表。
FFmpeg 仅用于开发时生成原创测试音，不打包进插件。

> M7 更新：Apple 手写分帧已由系统 AudioFileStream 替换；本文严格同步、残尾和格式变化错误保证
> 对 Apple 不再适用，见 [0011](0011-apple-stream-parser.md)。Android 已接入Media3，
> 资源/错误保证见 [0012](0012-android-media3-parser.md)，真机验收状态见VALIDATION。

## 支持边界

- MP3：MPEG-1/2/2.5 Layer III，有 bitrate index 的 CBR/VBR；free-format、其他
  Layer 和保留头字段明确失败。三平台运行验证覆盖 MPEG-2 mono 与 MPEG-1 stereo。
  MPEG-2.5 头部解析已实现，尚无该版本设备 fixture。
- AAC：ADTS 头声明 AAC-LC、显式 mono/stereo、每帧一个 raw_data_block；采样率
  8–96 kHz。去掉 7/9 字节头部，按完整 access unit 送持续解码器，ASC 从头部构造。
  不支持 channel_configuration=0/PCE、多 raw block、显式非 LC profile 或流内格式变化。
- MP3 前导 ID3v2.2/2.3/2.4 按 synchsafe 长度增量跳过，单 tag 上限 16 MiB；
  支持尾部 ID3v1。标签内容不解释；格式外垃圾不静默重同步。
- 参数变化报 unsupportedFormat；无效同步字/保留字段报 malformedInput；残缺 EOF
  报 truncatedInput。系统解码器报错转为失败，不将错误吞掉后继续播放。
- 不声称能检测每种压缩 payload 损坏：系统 codec 可能做错误隐藏；CRC/音频语义完整性、
  ADTS 隐式 SBR 等扩展没有完整 bitstream 验证。支持承诺针对这里定义的有效流。
- 裸 AAC packets + ASC 在 M4 接入，范围见 [0005](0005-aac-packets.md)。

## 数据流与 EOF

两端独立实现严格分帧器：保留跨 chunk 的头/帧，标签可跨输入容量增量跳过，
输出完整 MP3 帧或 AAC access unit。相同源的不同网络切块必须产生同一 packet 序列。

Darwin 每流一个 AVAudioConverter，AVAudioCompressedBuffer 每次提供完整 packet；
临时断供使用 noDataNow，只有真实 EOF 才 endOfStream。convert 输出经内部 PCM
通路送 AVAudioEngine。Android 每流一个 MediaCodec，AAC 用 csd-0 传 ASC；
每轮最多提交一个输入，再取一次输出。仅在需送包、送 EOF 或写入等候空间时回收输入槽，
避免无条件查询。等待下游接管 PCM 时暂停解码轮询，收到回执后恢复并重置解码超时计时。
输入 EOF 后继续取输出，直到输出 BUFFER_FLAG_END_OF_STREAM 才关闭 PCM 输入。
解码器的 EOS 不等于播放完成；最终完成沿用 PCM 的系统输出 drain。

首次有效头部出现后才知道采样率/声道并创建 PCM 输出。open 不等待网络数据，
所以 malformed/unsupported 内容可在后续 write/事件里失败。空流（包括纯标签）
在 EOF 完成；暂停保持 decode/输出背压，stop/dispose 仍可独立取消等待。

## 有界输入与解码输出

压缩格式要求 inputCapacityBytes >= 8192，否则 open 返回 invalidInput。
它覆盖最大 ADTS 帧；maxWriteBytes 的原有限制不变。输入为固定环形缓冲，
最多一个额外 maxWriteBytes 待接收块；完整接管才应答。

已分出的待送 packet 和 Android 已入 codec、尚未归还的输入槽 payload 计入输入预算。
槽归还时释放该预算，空闲槽只保留 ID，不积累无界 packet 列表。
另有单个最大 8192 字节 encoded packet 拷贝暂存；系统 codec 的固定缓冲池/工作内存
由系统管理，不能把 inputCapacityBytes 描述为整个解码进程 RSS 上限。

解码后数据始终留在 native。压缩通路启用 PCM 内部的联合预算：环形缓冲中 PCM
加已调度未播放 PCM 不超过 decodedCapacity 对应帧数；不是为压缩流再增加一份
无约束 PCM 输入队列。另允许一个已解码待提交块：Darwin 最多 4096 帧（mono/stereo
最多 16 KiB s16le），Android 最大 64 KiB，超出即报错；一次只提交一个块。
PCM 队列存储预分配 64 KiB，但占用的内容帧数受上述联合预算限制。
系统音频缓冲和 codec 固定池单独列为平台开销，长时 RSS 测量留待 M5/M6。

## 等价性与进度

测试原生事件附 decodedFrames、pcmHash（32 位 FNV-1a）、pcmPeak，作为 native
解码诊断，Dart 不接收 PCM bytes。它们不是稳定公共 API。整块、单字节、固定种子的
随机切块，在同一平台/codec 上必须得到完全相同的帧数和 hash（数值容差为零）。
测试也要求非静音幅度；跨平台 codec 的 hash 可以不同，不承诺位精确互换。

不解析 Xing/LAME gapless 元数据，也不自动裁 encoder delay/padding；fixture 禁用
Xing seek header，保留系统解码器输出的全部样本。不能将 0.3 s 源波形的 7200/14400
样本直接当作压缩解码输出数。原生 position 统计真正送出并播放的 PCM，包含 codec
priming/padding；具体帧数在验证记录中列出。

## 参考

- [Apple AVAudioConverter](https://developer.apple.com/documentation/avfaudio/avaudioconverter)
- [Apple magicCookie](https://developer.apple.com/documentation/avfaudio/avaudioconverter/magiccookie)
- [Android MediaCodec](https://developer.android.com/reference/android/media/MediaCodec)
- [Android MediaFormat](https://developer.android.com/reference/android/media/MediaFormat)
