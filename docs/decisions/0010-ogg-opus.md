# 0010 — 有界流式 Ogg Opus 接入

日期：2026-09-30。状态：已实现，具体平台验收以 VALIDATION 为准。

> 最新职责复核见 [0013](0013-ogg-parser-responsibility.md)：已移除额外严格错误策略，
> 保留分配前资源限制；mapping family不再硬编码为0。下文严格错误部分为历史决策。

## 选择

使用官方 libogg 1.3.6 + opusfile 0.12 + 已固定的 libopus 1.6.1。
libogg负责页/包边界和CRC；opusfile负责OpusHead/Tags、pre-skip、initial granule、
尾部裁剪、输出增益和连续解码。插件不新增手写Ogg分帧器或Opus时间戳裁剪实现。

[opusfile回调](https://opus-codec.org/docs/opusfile_api-0.12/group__stream__callbacks.html)
没有暂时无数据返回值：0表示EOF。用每流一个可取消pthread，通过有界ring读取；
没有输入时等待condition，endInput才允许返回0，stop/dispose唤醒等待。
平台codec worker只执行非阻塞feed/poll，销毁时取消并join；UI线程不等容量或join。
库不承担网络请求，不包含opusurl/HTTP/TLS。

## 公开契约

`OggOpusInput()` + `write(bytes)`，接受从开头开始的单一连续Ogg Opus逻辑流，任意网络切块。
首批支持mapping family 0的mono/stereo，固定48kHz s16输出，应用header gain和裁剪。
库可支持更广范围，但当前PCM输出只支持1/2声道；不冒充系统codec限制。
不接受multiplex/chaining、缺页、CRC错误或EOS之后额外内容。
空输入endInput完成；有输入但缺少完整EOS视为malformedInput。
完整结束仍等待原生PCM输出排空，解码后的PCM不进入Dart。

## 严格错误与内存

opusfile默认可重同步且可能容忍截断，因此在其read callback前使用另一个libogg状态
校验完整页、序号、serial、continuation、CRC和EOS，再把原始页交给opusfile。
这是重复解析的成本，换取明确错误和在库分配大metadata前执行资源限制；M8不在这里展开。
页序号按32-bit模数递增。opusfile不负责执行本插件的严格错误契约。

- inputCapacityBytes仅限制输入ring，仍保留一笔maxWriteBytes以内的待写入数据。
- Ogg页最大65307bytes，每次从ring读取最多4096bytes；页缓存与sync缓存独立有界。
- OpusHead/Tags单packet最多256KiB，音频packet最多65536bytes。超过返回inputTooLarge，
  这是插件资源预算，不是格式或系统decoder的固有限制。
- 每页pagein前检查跨页未消费body和lacing，并在packetout后排空、再检查残余；
  最多一页额外lookahead，避免大跨页packet让库无限增长。
- 只保留一个logical stream，避免多路/链式header和decoder累计；
  opusfile非seekable模式不建立全文件索引。库的metadata/decode工作区属于额外有界开销。
- 输出有5760帧×2声道的worker局部块、一个共享输出槽、一个平台待交付块，
  另有平台复用scratch buffer（JNI poll有同尺寸调用栈临时块）及opusfile内部解码buffer。
  再复用PCM输出的已有背压；这些额外块不计入PCM已调度音频预算。
- cancel可同时唤醒输入和输出等待；destroy独占句柄并join后销毁mutex/condition/ring。
  不在持锁时解码或访问Flutter。shared状态均由mutex保护，parser/decoder仅worker访问。

固定容量不是零拷贝承诺。为跨切块稳定验证，opusfile关闭整数输出随机dither，保留其soft clipping。

## 依赖与复跑

官方源：[libogg归档](https://downloads.xiph.org/releases/ogg/libogg-1.3.6.tar.gz)、
[opusfile归档](https://downloads.xiph.org/releases/opus/opusfile-0.12.tar.gz)。
libogg SHA256 `83e6704730683d004d20e21b8f7f55dcb3383cdf84c0daedf30bde175f774638`；
opusfile SHA256 `118d8601c12dd6a44f52423e68ca9083cc9f2bfe72da7a8c1acb22a80ae3550b`。

`tool/m7/vendor_ogg.py`同时核对archive与选中文件，生成两个可独立分发平台包的相同源文件，
保留COPYING/AUTHORS，并写manifest。上游源码不修改；config_types.h按支持的C99 ABI生成。
自有bridge规范源在tool/m7/native，不单独修改平台复制件。两库BSD式第三方notice加入平台LICENSE，
自有代码采用 [MIT 许可证](../../LICENSE)。SPM/CMake/Pods均更新，Pods实测状态单独记录。

`tool/m7/check_ogg_stream.py`使用生产portable源码、ASan/UBSan，检查切块、损坏、
跨页metadata/超大packet及反复取消。`ogg_repack.c`用libogg生成跨页fixture，不手写lacing/CRC。
移动/桌面集成另测准确300ms输出、欠载恢复、暂停EOF、失败重启及停止等待。
这批测试不等于最低OS覆盖、所有畸形输入证明或真实iOS中断验收。

M7仍有MP3/ADTS成熟解析替换；WebM暂不在本次Ogg输入范围内，不提前开放能力标识。
