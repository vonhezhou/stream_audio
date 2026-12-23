# M7 格式与成熟解析／解码核查

前半部分为选型探针；后半部分包含已接入生产的Opus/Ogg源码同步与回归工具。
这些工具不测试性能，也不代表 M7 已完成。
从仓库根目录执行；Apple 探针须能访问系统音频组件服务。沙箱中可能枚举不到
已有 codec，不能据此得出该 OS 不支持解码的结论。

```sh
mkdir -p build/validation/m7
swiftc -module-cache-path build/validation/m7/swift-cache \
  packages/stream_audio_darwin/darwin/stream_audio_darwin/Sources/stream_audio_darwin/AudioCapabilities.swift \
  tool/m7/AppleCodecProbe.swift -o build/validation/m7/apple-codecs
build/validation/m7/apple-codecs > build/validation/m7/apple-codecs.json
swiftc -parse-as-library -module-cache-path build/validation/m7/swift-cache \
  tool/m7/AppleParserProbe.swift -o build/validation/m7/apple-parser
build/validation/m7/apple-parser . > build/validation/m7/apple-parser.json
```

AppleCodecProbe 枚举 decoder 并尝试 48 kHz 单／双声道 converter 构造，不解码 Opus 数据。
AppleParserProbe 对四个既有原创 fixture 做 1/17/511/8192 字节切块，对照完整输入与删去尾字节，
按 SDK 约定在 EOF 传 null/0 flush；记录 packet 数、输出字节 hash 与 OSStatus。
本机完整 MP3 单字节直接输入与其他切块结果不同；截断 MP3/ADTS 均可返回成功，少一个 packet。
因此不能直接用此 parser 替换后就宣称保留现有切块与截断错误契约。

libmpg123 探针使用本机已安装的 1.33.7；不自动下载／安装，不将 dylib 加入插件依赖。
`MPG123_NO_RESYNC` 开启、gapless 关闭，read-ahead 保留，以免禁用 free-format 检测。
只允许 s16 输出，设置 feed pool/minimum buffer 参数；这些参数不是总内存上限。

```sh
cc -Wall -Wextra -Werror -I/opt/homebrew/opt/mpg123/include \
  tool/m7/mpg123_probe.c -L/opt/homebrew/opt/mpg123/lib -lmpg123 \
  -o build/validation/m7/mpg123-probe
build/validation/m7/mpg123-probe example/assets/audio/tone.mp3 17 0
build/validation/m7/mpg123-probe example/assets/audio/tone.mp3 17 1
```

第二、三个参数为切块大小和删去的尾部字节数。对两份 MP3 分别运行 1/17/511/8192 切块。
本轮完整输入的 PCM 数量/hash 在四种切块下一致，残缺尾部留在 feed buffer。
`NEED_MORE` 不是 EOF 成功；尚未证明该剩余量足以识别所有元数据／截断情况。
MP3 read-ahead 对超短流的影响、损坏流、真实 MiMo 样本、内存边界和移动平台打包仍需验证。

集成查询：在 example 下运行 `flutter test integration_test/capabilities_test.dart -d <device>`。
既有 all_test 已包含该用例。各平台构建与集成串行执行。
结果归档见 results/2026-09-30，契约及阶段判断见 docs/decisions/0008-format-capabilities.md。


补充 Opus packet 解码探针（本机既有 libopus 1.6.1，只用于生成原创测试信号）：

```sh
cc -Wall -Wextra -Werror -I/opt/homebrew/opt/opus/include tool/m7/opus_packets.c \
  -L/opt/homebrew/opt/opus/lib -lopus -o build/validation/m7/opus-packets
build/validation/m7/opus-packets 1 build/validation/m7/opus-mono.packets
build/validation/m7/opus-packets 2 build/validation/m7/opus-stereo.packets
swiftc -parse-as-library -module-cache-path build/validation/m7/swift-cache \
  tool/m7/AppleOpusProbe.swift -o build/validation/m7/apple-opus
build/validation/m7/apple-opus build/validation/m7/opus-mono.packets 1
build/validation/m7/apple-opus build/validation/m7/opus-stereo.packets 2
```

该文件使用探针私有的双字节长度前缀保存包边界，不是新增生产音频格式或 Ogg demux。
本机两种声道均成功解码并 EOF，但得到14280帧而非包时长对应的14400帧。
primeMethod=.none、primeInfo前后均0，120帧差异未定位；不据此宣称尾音完整或 Opus 已接入。


## 生产原始 Opus packets 接入

固定官方1.6.1归档的校验与同步脚本：

```sh
python3 tool/m7/vendor_opus.py build/validation/m7/sources/opus-1.6.1
```

需同目录保留opus-1.6.1.tar.gz，脚本先核对固定archive SHA-256，再逐文件比对解包内容。
Android、Darwin 和 Windows 包独立包含相同 portable 源码，Windows 用 USE_ALLOCA 适配 MSVC。
wrapper/JNI的规范源位于tool/m7/native，禁止单独改平台复制件。

原创fixture使用既有生成器（默认960samples）；2.5ms输入用第三参数120，120ms输入用5760：
后者由upstream repacketizer将两个60ms包合成，不手写Opus framing。

```sh
build/validation/m7/opus-packets 1 example/assets/audio/opus_short.packets 120
build/validation/m7/opus-packets 2 example/assets/audio/opus_long.packets 5760
cd example
flutter test integration_test/opus_packets_test.dart -d macos
```

生产libopus路径单/双声道15×960均输出14400帧；这与先前Apple系统converter探针是不同解码路径。
每个平台的完整回归已在VALIDATION记录，不把旧探针结果改写成已修复。

## libogg push 解析探针

官方 [libogg 1.3.6](https://downloads.xiph.org/releases/ogg/libogg-1.3.6.tar.gz)，
archive SHA-256：`83e6704730683d004d20e21b8f7f55dcb3383cdf84c0daedf30bde175f774638`。
解包到build/validation/m7/sources/libogg-1.3.6。仅在忽略目录构建，不是新增生产依赖。

```sh
cmake -S build/validation/m7/sources/libogg-1.3.6 \
  -B build/validation/m7/libogg-build -DBUILD_TESTING=OFF -DINSTALL_DOCS=OFF
cc -Wall -Wextra -Werror -g -O1 -fsanitize=address,undefined -fno-omit-frame-pointer \
  -Ibuild/validation/m7/sources/libogg-1.3.6/include \
  -Ibuild/validation/m7/libogg-build/include tool/m7/ogg_probe.c \
  build/validation/m7/sources/libogg-1.3.6/src/framing.c \
  build/validation/m7/sources/libogg-1.3.6/src/bitwise.c \
  -o build/validation/m7/ogg-probe
python3 tool/m7/check_ogg_probe.py > build/validation/m7/ogg-push-probe.json
```

脚本用本机ffmpeg/libopus生成300ms mono/stereo Ogg，各测1/17/511/8192字节切块，
覆盖完整、删尾1byte、CRC损坏、拼接第二逻辑流及尾部额外1byte，共40组。
完整输入18packets（含两个header）、末granule14712，packet hash跨切块一致。
探针显式把libogg同步丢失视为错误，并要求EOS与无残余；不是让库默认重同步后继续播放。
这里拼接流被拒绝是探针策略，并非libogg不支持chaining。

源码核查：libogg可跨page持续扩展body/lacing存储，不能仅限制单次feed便声称总内存有界。
探针先排空packets，再在pagein前检查未消费body+新page及lacing数量；保留上限只是初步策略。
实测峰值sync storage17373bytes、body16384bytes、lacing1024项；不是所有输入的内存上限。
跨page巨型packet/header、缺页、序号环绕和多流策略仍需专项验证。

下一步接入必须处理[Ogg Opus规范](https://www.rfc-editor.org/rfc/rfc7845.html)中的
pre-skip、initial granule、end trim及gain；当前探针不解码、不解析OpusHead，不能据此开放Ogg输入。
优先核查成熟opusfile能否承担这些语义及其回调的欠载/取消适配成本，避免再次手写容器帧边界。

## Ogg Opus 生产路径

官方libogg1.3.6和opusfile0.12 archive与解包源码均放在build/validation/m7/sources。

```sh
python3 tool/m7/vendor_ogg.py build/validation/m7/sources
python3 tool/m7/check_ogg_stream.py > build/validation/m7/ogg-stream-core.json
cd example
flutter test integration_test/ogg_opus_test.dart -d macos
```

check_ogg_stream使用包内完整portable源码编译ASan/UBSan测试，不链接本机Homebrew libopus。
两份原创300ms fixture生成命令：

```sh
ffmpeg -f lavfi -i sine=frequency=440:sample_rate=48000:duration=0.3 -ac 1 \
  -c:a libopus -page_duration 100000 -fflags +bitexact -flags:a +bitexact opus_mono.ogg
ffmpeg -f lavfi -i sine=frequency=660:sample_rate=48000:duration=0.3 -ac 2 \
  -c:a libopus -page_duration 100000 -fflags +bitexact -flags:a +bitexact opus_stereo.ogg
```

生产行为与内存/线程边界见docs/decisions/0010-ogg-opus.md。

## Apple 系统增量解析（0011）

生产路径已用 AudioFileStream 替换 Swift 手写分帧，ASBD/cookie 直接交给 converter。
完整错误/资源边界见 docs/decisions/0011-apple-stream-parser.md。
宿主回归使用生产代码，需在能够访问 Apple 音频组件的环境运行：

```sh
swiftc -module-cache-path build/validation/m7/module-cache -sanitize=address -g \
  packages/stream_audio_darwin/darwin/stream_audio_darwin/Sources/stream_audio_darwin/EncodedPacket.swift \
  packages/stream_audio_darwin/darwin/stream_audio_darwin/Sources/stream_audio_darwin/AppleStreamParser.swift \
  tool/m7/AppleStreamParserCheck.swift -o build/validation/m7/apple-stream-parser-check
build/validation/m7/apple-stream-parser-check .
```

4 fixtures × 4 variants × 14 chunk sizes × 2 ring capacities = 448 cases；
另检验空流、无有效包输入、所有权、重复清理。独立的 Xing 回归将 16 种写入大小与整块输入比较，要求包数、内容哈希和格式一致。原始测试信号由 FFmpeg 9.1 合成，生成命令如下。

```sh
ffmpeg -f lavfi -i 'sine=frequency=741:sample_rate=24000:duration=0.413' -c:a libmp3lame -q:a 4 -id3v2_version 0 tool/m7/tone_xing.mp3
```

截断/尾垃圾/异格式拼接按系统行为记录，
不再断言所有损坏都失败。归档 apple-stream-parser.json；设备播放另见 VALIDATION。
历史 M3/M6 Swift 手写分帧测试应在对应旧提交运行；不对新实现继续做旧分帧微基准。


## Android Media3 解析（0012）

Maven依赖固定media3-extractor1.9.3；两个资源补丁类通过以下命令从官方sources.jar/许可证再生：

```sh
python3 tool/m7/vendor_media3.py build/validation/m7/sources
```

具体URL和SHA-256见Android third_party/media3/manifest.json。补丁只重命名和限制ID3分配，
完整格式解析继续来自Media3。该版本为严格约束，升级须复核package-private helper。
生产适配器测试为Android Media3StreamParserTest，Gradle入口与原Android单元测试相同。
真实安装/播放状态见VALIDATION；不能将JVM解析成功当作MediaCodec/AudioTrack设备验收。


## Ogg职责复核（0013）

`check_ogg_stream.py` 当前验证 80 组，每组 30 轮取消，共 2400 轮。新增单声道和双声道慢消费对照，覆盖禁用、960、4800、5760 和越界 5761 帧。[原始结果](../m6/results/2026-12-22/ogg-batch/core.json)保留首块、最大块、块数与全段校验值。
保留分配前资源检查，损坏恢复交给libogg/opusfile；不再断言所有CRC/截断都报错。
新增noEos、tailJunk和mapping1用例。mapping1 fixture用已构建的ogg-repack从原夹具重建：

```sh
build/validation/m7/ogg-repack example/assets/audio/opus_mono.ogg example/assets/audio/opus_mono_mapping1.ogg mapping1
build/validation/m7/ogg-repack example/assets/audio/opus_stereo.ogg example/assets/audio/opus_stereo_mapping1.ogg mapping1
```

上文最初40组纯libogg严格探针为历史选型证据，不代表最新生产错误策略。
