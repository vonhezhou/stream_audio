# 0012 — Android MP3/ADTS 接入 Media3 解析

日期：2026-09-30。M7 子阶段；用户解锁配合后，Android 16 真机最新完整 39 项回归通过，见 VALIDATION 第八轮。

## 决定与职责

删除 Kotlin CompressedFramer，使用固定 Media3 1.9.3 的 Mp3Extractor / AdtsExtractor。
复用原有 MediaCodec、AudioTrack、PCM 背压和 Dart 状态通道，不引入 ExoPlayer 播放器。
格式使用 Media3 输出的 Format，ADTS 的 codec-specific data 直接来自 initializationData；
编码包时间戳来自 sampleMetadata，不在插件中读取帧头或计算编码帧长度。
裸 AAC/Opus packets 和 Ogg 路径保持既有入口。

Media3 的 DataReader 在独立解析线程等待有界 ring 输入；暂时断供时等待，不返回 EOF。
样本输出至多保留一个完整包，队列满则仅解析线程等待。codec worker 的 append/next
不阻塞等待容量，继续处理控制和 PCM 输出。stop/dispose 唤醒输入/输出等待并 join；
join 不在 UI 线程执行。库提前宣布音频结束时，适配器仍接受并丢弃余下字节至显式 EOF，
不提前关闭仍开放的 Dart 输入流。

## 资源保护与依赖补丁

- 入口 ring 受 inputCapacityBytes 限制，另有既有 maxWriteBytes 待接收批次。
- 一个 64 KiB 样本组装区、一个完整输出包、最多 64 KiB 初始化数据；部分尾包随 EOF 丢弃。
- DefaultExtractorInput 的通用预读距离限制为 512 KiB，其扩容余量另计；禁止 seek/index 累积。
- Media3 即使禁用 ID3 展示仍会按声明长度分配 tag 数组，故复制两个固定版本类并重命名，
  只在 Id3Peeker 分配前添加累计 256 KiB 标签预算。没有重写 ID3 或 MP3 语法。
  过大标签和预读以 inputTooLarge 失败；上限属于资源政策，不是 codec 格式限制。
- 官方 sources.jar SHA-256、逐文件来源/补丁 hash、Apache-2.0 许可证及同步脚本一并保留。
  详见 Android third_party/media3/README.md。该资源补丁使用同版本 package-private helper，
  因此 Gradle 严格固定 1.9.3；宿主使用不同 Media3 版本须先对齐，不能宣称任意版本互换。
- minimp3、dr_mp3、mpg123 未加入生产依赖。

## 格式和错误语义

MP3 Layer III 和 AAC-LC ADTS 的 mono/stereo 既有范围为本轮回归目标；free-format
仍受 Media3 MpegAudioUtil 的支持限制，不因系统 decoder 存在而宣称可播放。
AdtsReader 对非 LC 声明有假定 LC 的上游行为，更多 AAC profile 不列入支持承诺。

成熟库可以重同步或丢弃残缺尾包。完全没有有效音频的非空输入仍失败；有效前缀后
截断可能 completed，含义为库输出的音频播放完，不证明源完整。已上报格式变化拒绝；
未上报的变化/损坏不再由插件平行解析保证识别。不支持拼接独立流、seek、MP3 gapless 裁剪。
此决定替代0004的Android严格同步、ID3及残尾保证；API所有权/取消/终态保持不变。

[同源格式变更对照](../VALIDATION.md#api-24-与-macos-同源格式变更)在 API 24 复现 MP3 解码输出格式变化报错。相同条件下 ADTS 单声道接双声道可能仍按前段参数完成。已知格式不同的文件分别开流，不能依赖发生错误后再寻找边界。

## 验证入口

Media3StreamParserTest 覆盖任意切块、ring环绕、消费后修改源数据、空/坏/残缺输入、
大ID3标签、分配前拒绝及30轮取消输入/输出等待。Android JVM14项、Release构建通过。
完整播放矩阵以 VALIDATION 最新记录为准。历史 M3/M6 手写分帧基准在旧提交复现。

来源：[Media3发布记录](https://developer.android.com/jetpack/androidx/releases/media3)、
[1.9.3官方源码](https://github.com/androidx/media/tree/1.9.3/libraries/extractor)。
