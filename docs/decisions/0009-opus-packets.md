# 0009 — 使用固定 libopus 接入原始 Opus packets

日期：2026-09-30。范围：完整原始 Opus packets；Ogg/WebM demux 与 MP3/AAC 解析替换另行推进。

## 决定与原因

使用官方 libopus 1.6.1 portable float 源码，三平台共用同一 C 解码入口，
Darwin 经 SPM C target、Android 经 NDK/JNI 接入已有原生 PCM 输出。decoded PCM 不进入 Dart。
采用成熟库解析 Opus packet，不新增手写 Opus TOC/帧边界解析器。

Apple 系统 converter 的合成 packets 探针返回14280而非14400帧，添加OpusHead也未消除差异。
本次不以补静音或硬编码120帧弥补未明确的系统行为；libopus输出完整14400帧，作为可验证路径。
这不是宣称系统Opus解码器不可用；相关调查记录保留在0008。

## 输入契约

- `OpusPacketInput(channels: 1/2)`，固定48kHz、s16le interleaved输出。
- 使用 `writePackets`，每个元素是一个完整Opus packet，按序输入，不可任意网络切块。
- 不接受Ogg/WebM头、不做丢包隐藏或FEC；空packet不被解释为丢包。
- 支持Opus合法packet时长2.5–120ms，库负责解析；单packet最多65536bytes，
  输入容量至少65536bytes，并继续受maxWriteBytes/maxPacketsPerWrite约束。
- 裸packets没有容器granule position或pre-skip上下文，不裁剪编码延迟/尾部padding。
  若TTS返回Ogg/WebM，请等待对应demux接入，不能直接用该入口灌入容器字节。
- `softwareDecoders`报告bundled opus，`systemDecoders`仍仅报告OS枚举；
  `inputs`增加opusPackets不依赖系统是否自带Opus。

## 内存与生命周期

- libopus decoder由每个流的串行codec worker独占，stop/dispose/failed销毁一次并清空句柄。
- 关闭DRED/OSCE/deep PLC、ASM和CPU专用intrinsics；使用portable float与VAR_ARRAYS，开启hardening。
- 创建时分配固定decoder状态，单次解码输出最多5760samples/channel；外层packet≤65536bytes。
  codec内部持有跨包解码状态，暂时缺输入时保留，不把欠载当作EOF。
- 每次只有一个PCM传输等待；复用现有PCM背压，已接收packet队列仍计入容量预算。
- JNI在worker中解码，复制输出到原生侧ByteArray，再交AudioTrack；这不是M8的Dart数据通道改造。

## 源码、打包与许可

官方归档：https://downloads.xiph.org/releases/opus/opus-1.6.1.tar.gz
SHA-256：`6ffcb593207be92584df15b32466ed64bbec99109f007c82205f0194572411a1`。

`tool/m7/vendor_opus.py`校验归档及逐文件一致性，从upstream source lists选取137个portable C文件与所需header。
上游源文件未修改，每平台vendor-manifest.json记录hash；不复制测试、命令行工具、汇编或神经网络权重。
两个独立可分发平台包各保留一份相同源码，避免依赖仓库外相对路径；更新必须用同一脚本同步。

保留COPYING/AUTHORS和各源文件版权头。平台包根 LICENSE 保留 libopus 等第三方许可，
供 Flutter 收集使用。自有代码采用 [MIT 许可证](../../LICENSE)。
CocoaPods配置同时更新，但实际构建验证以SPM为准，不能宣称Pods已验收。
Android固定已有NDK28.2，需在后续包体／Release记录中保留新增原生库的影响。

## 验收与后续

测试原创mono/stereo15×20ms packets，按1/4/64批次验证精确样本数、进度和同平台内容hash；
另覆盖2.5ms/120ms packets、空流、暂停/EOF、欠载续播、坏包失败与同实例重启。
具体平台结果以VALIDATION为准；不得以macOS结果代替iOS/Android。

下一步仍是成熟Ogg demux + Opus、MP3/AAC解析路径替换，不提前进入M8。
