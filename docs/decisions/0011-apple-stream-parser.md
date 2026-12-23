# 0011 — Apple MP3/ADTS 使用系统增量解析器

日期：2026-09-30。M7 子阶段；Android 的替换单独推进。

## 决定

iOS/macOS 用 AudioFileStream 替换 CompressedFramer 的手写 MP3、ADTS、ID3
解析规则。AVAudioConverter 和原有 PCM 输出、背压、取消、Dart 状态通道保持原架构。
使用系统提供的 ASBD 和 magic cookie 初始化 converter，不再从 ADTS 位字段重建 ASC。
裸 AAC packets 仍使用显式 ASC；Opus/Ogg 路径不受此次替换影响。

AppleStreamParser 只管理有界字节缓冲、callback 数据所有权、资源上限和 EOF。
不读取帧同步位、计算帧长或维护第二套损坏流检查器。

## 任意切块适配

macOS 27.0.1 系统探针确认：重复单字节 MP3 ParseBytes 调用只返回一个包；
同一输入每次 2、4、8、16、17、32、64、511、8192 字节时均返回完整包序列。
ADTS 在允许系统音频组件访问的进程中无此问题；受限沙箱的 -9405 不作为格式结论。

2026-12-21 更新。相同的带 Xing 头 MP3 在旧策略下会因网络写入大小而产生不同的首包，部分切分甚至会触发 unsupportedFormat。MP3 非 EOF 时固定按 512 字节提交给 AudioFileStream，显式 EOF 交付余数。生产入口容量至少 8192 字节，解析器独立测试中的小容量取容量与 512 的较小值。非 EOF 最多等待 511 字节，供给较慢时可能增加等待时间。
ADTS 仍在累计至少 64 字节后解析，每次最多 512 字节，保留 32 字节供下次调用或显式 EOF 合并。两种格式均不解析帧头，不将临时断供当作 EOF。

容量分开说明：配置限制入口 ring；系统 callback 产生的独立 packet 数据最多 64 KiB、
4096 包，magic cookie 最多 64 KiB，另有至多 512 字节提交临时块及一个正在解码的包。
队列出包后才继续调用 ParseBytes；超过 callback 预算明确 inputTooLarge。
系统解析器/codec 自身缓存不属于入口容量，未声称可控制其内部所有分配或进程 RSS。

## 错误与能力边界变更

- 完整 mono/stereo MP3、AAC-LC ADTS 的包和 PCM 需保持切块不变性。
- 系统报告解析失败、非法描述或不可创建 converter 时明确失败。
- 非空输入 EOF 后没有产生有效包，报 malformedInput；空流正常完成。
- 系统可能丢弃残缺尾包、跳过垃圾或不兼容的后续数据。completed 表示系统返回的音频
  已播放完，不证明源文件完整，也不保证每一种流内格式变化都被检测并报错。
- 已上报的 ASBD 采样率/声道/codec/profile/每包样本变化仍明确 unsupportedFormat。
  宿主探针拼接 24k mono 与 48k stereo MP3/AAC 时，系统只输出前段，不上报新格式；
  因此取消此前“所有流内格式变化都会失败”的 Apple 保证，不为恢复它重写帧头解析。
- 不新增 seek、拼接独立音频流或 MP3 gapless 裁剪承诺。当前验证 AAC-LC；更多
  profile/最低 OS 仍须实测，不能从去除手写拒绝推定系统一定支持。
  本机额外 MPEG-2.5/VBR 探针能拆包；400kbps stereo free-format 样本却只得到一个
  包且声道错误，因此 free-format 不列入 Apple 支持范围，也未尝试用手写规则修复。

本决定替代 0004 中 Apple 的严格 ID3、同步与 truncatedInput 保证；Android 在完成替换前
保留原严格路径。公共字节/packet 入口和生命周期契约不变。

[流内参数变化对照](../VALIDATION.md#apple-流内参数变化对照)进一步确认，仅变更 MP3 声道数时也可能在首段格式下输出完整帧数，但后段音调严重失真。已知独立的不同格式音频应分别交给 AudioSequence，输出声道数变化时重开 PCM。未知网络分块不推定为独立文件。

## 宽松许可候选核查

minimp3 固定提交 ea99364f61c14656440e8d77e9c233ccf3124633 的高级回调接口需要 seek，
默认读缓冲 128 KiB，短读具有 EOF 语义。dr_mp3 的稳定 tag mp3-0.7.3 对应
5690d4671d7ad07ae6021756d7222eb159745f06，header SHA-256 为
d80e6800ddde29d50988ce894affe601858802d1bb8f047f98b84b33ae66c11a；提供 public-domain/MIT-0 选择。
其公开 read callback 要求填满请求或真正 EOF，默认预读 64 KiB；无 seek 初始化还会
读掉最初 10 字节后依赖重同步。未将这些配置直接用于实时 TTS，也没有使用内部帧头
函数拼装自写分帧器。这是源码筛选结果，不是两库所有配置的性能/兼容性结论。
这两份候选源码仅在忽略目录；没有引入生产依赖。mpg123 的 LGPL 方案继续仅作对照。

来源：[Apple AudioFileStream](https://developer.apple.com/documentation/audiotoolbox/audio-file-stream-services)、
[minimp3 固定源码](https://github.com/lieff/minimp3/tree/ea99364f61c14656440e8d77e9c233ccf3124633)、
[dr_mp3 固定源码](https://github.com/mackron/dr_libs/blob/5690d4671d7ad07ae6021756d7222eb159745f06/dr_mp3.h)。

## 验证

生产适配器宿主 ASan 回归及三平台相关验证见 VALIDATION 最新记录。
tool/m7/AppleStreamParserCheck.swift 可重现包内容、切块、环绕、所有权与 EOF 语义。
历史 M3/M6 手写 Swift 分帧测试和基准应在其原提交执行，不能作为新解析器验收入口。
