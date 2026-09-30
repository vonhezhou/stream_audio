# 0008 — 格式能力分层与成熟解析／解码接入核查

日期：2026-09-30。状态：能力查询已实现；成熟解析／解码替换与 Opus 播放接入尚未完成。
本轮不新增生产第三方依赖，不改变现有 MP3/AAC 播放路径。

## 决定

1. 增加 `StreamAudioPlayer.capabilities()`，返回平台、OS、插件输入路径和相关系统 decoder，
   两组能力独立表达。查询无播放器 ID、无会话激活，保留自定义 backend 的明确不支持错误。
2. 三平台通过已有 control MethodChannel 查询，不提前进行 M8 传输改造。
3. 系统枚举到 Opus 不意味着插件能接收 Ogg/WebM/裸 Opus。支持范围见 FORMAT_SUPPORT，
   设备上的 codec 名单也不保证所有 profile/采样率配置可创建成功。
4. 继续优先核查 libmpg123 feed 的 MP3 接入；暂不将 Apple AudioFileStream 直接替换到生产路径。
   后者需要额外解决小切块和截断边界，不能仅根据“系统 API”身份推定满足契约。
   AAC 和 Opus 仍分别选择成熟的解析／demux 路径，不能由 MP3 选型推导其实现。

## 实测证据

使用既有原创 tone/tone_stereo MP3/ADTS fixture；hash 与工具版本记录在
`tool/m7/results/2026-09-30/sources.json`。可复跑入口见 tool/m7/README。

- macOS 27.0.1 原生枚举包含 MP3/AAC/Opus；48 kHz 单／双声道均成功构造对应 AVAudioConverter。
  后续补充本机 libopus 1.6.1 生成的 15×960 样本原始 packets，mono/stereo 均解码出非静音 PCM 并到达 EOF。
  但实际 14280 帧与 packet 时长对应 14400 帧相差 120，primeMethod=.none 且 primeInfo 两字段均为0；
  差异未定位，不能宣称尾音／时序正确，也没有验证 Ogg cookie、pre-skip 或移动平台。
- 同一枚举在受限沙箱中返回空列表，放开系统服务访问后正常；这是环境差异，不能当作格式能力差异。
  Flutter macOS、Android 16 真机、iOS 27 模拟器集成查询均返回三个 codec、四个已实现输入。
- AudioFileStream 对四个 fixture 做 1/17/511/8192 字节切块与删去尾字节对照（32 组），
  EOF 均调用 SDK 明确要求的 null/0 flush。
  完整 mono MP3 单字节直接输入仅产出 1 包，其他切块产出 15 包；stereo 同样有切块差异。
  这是本机探针的调用方式下的结果，不代表该 API 无法通过输入聚合正确使用。
- 对 8192 字节切块，删去最后一个字节后四份文件均少输出一包，但 parse/flush 都返回 noErr。
  直接替换会放宽当前 truncatedInput 保证，必须先解决，不能静默丢弃尾包。
- 本机现有 libmpg123 1.33.7：两份 MP3 × 四种切块 × 完整/截断（16 组）。
  完整文件 PCM 数量和 hash 均跨切块一致；mono 17280 bytes，stereo 64512 bytes。
  截断最后一字节后分别剩余 191/383 feed bytes；完整文件为 0。
  两种情况均返回 NEED_MORE，不能把该返回值当作已正常 EOF。

libmpg123 探针关闭 gapless、开启 NO_RESYNC、保留 read-ahead，输出限制 s16。
不启用 NO_READAHEAD，因为该参数会同时关闭自动 free-format 探测（除非提供帧大小）。
FEEDPOOL/FEEDBUFFER 是复用池与最小块参数，不是硬性总缓冲上限；16 组测试未证明总内存有界。

## 来源与接入前待办

本机 libmpg123 1.33.7 的公开 header、COPYING 以及 pkg-config 版本已核对并记录 hash。
COPYING 标注 LGPL v2.1；本轮仅链接本机已安装库做宿主探针，未分发或集成库本体。
移动平台生产接入前仍需固定源归档、审查具体构建范围、打包和许可文件安排。
这不是已完成完整依赖审查或最终选型的声明。

- 验证 libmpg123 超短 MP3、ID3 尾部、格式变化、损坏／重同步及 EOF 剩余量的解释；
  找到无需重写分帧器且保留截断错误契约的接入方式。
- 验证在消费停滞时输入许可、内部缓存与解码输出的硬性边界，避免只限制外层队列。
- 比较 Android Media3 extractor 的适配：ExtractorInput 的 readFully/peekFully 等使用 EOF 语义，
  暂时无网络数据不能直接返回 EOF；需可取消的等待机制并核查内部 peek 缓冲。
- 对 Apple 系统 Opus 做真实 packet 解码及最低 OS 核查，再决定系统 decoder 或 libopus 路径。
  Ogg/WebM 是单独 demux 工作，不使用手写“识别几个帧头”的捷径。
- 三平台成熟解析／解码打包、实际播放和回归完成后，才能标记 M7 完成。

参考：
- [libmpg123 feed API](https://www.mpg123.de/api/group__mpg123__input.shtml)
- [libmpg123 参数](https://www.mpg123.de/api/group__mpg123__init.shtml)
- [AudioFileStreamParseBytes](https://developer.apple.com/documentation/audiotoolbox/audiofilestreamparsebytes(_:_:_:_:))
- [Media3 ExtractorInput](https://developer.android.com/reference/androidx/media3/extractor/ExtractorInput)

Apple 探针以 Xcode 27 SDK 的 AudioFileStream.h／AudioFormat.h 为调用依据，未将在线主分支能力
直接视为所有最低目标 OS 的保证。
