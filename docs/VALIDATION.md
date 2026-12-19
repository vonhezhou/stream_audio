# 验证策略

## 独立应用 Git 接入

2026-12-19，Flutter 3.47.5。旧提交 97b9a39 只声明主包时，Pub 在包服务器找不到
stream_audio_windows。工作区内的 example 会解析本地包，无法发现这个问题。

在仓库根目录运行以下命令。脚本创建临时五端 Flutter 应用，仅依赖 Flutter SDK 和
[主包](../README.md#通过-git-接入)，不使用覆盖。默认检查本地已提交的 HEAD，不包含未提交改动。

```sh
python3 tool/check_git_dependency.py
python3 tool/check_git_dependency.py --url git@github.com:vonhezhou/stream_audio.git --ref main
```

脚本检查主包、四个实现包、平台接口与桌面共享包位于同一 Git 检出目录，并核对五端插件清单。
本轮提交前还用独立 Git 副本验证了以下内容。

- 更新主包后，应用锁文件中的 7 个包一起切换至同一提交，无需逐个指定来源。
- 使用主包创建和释放播放器的应用通过静态分析、Android Debug APK、iOS 模拟器及 macOS Debug 构建。
- Windows 和 Linux 检查生成的 Dart 注册代码和 CMake FFI 清单，未在本轮构建或运行原生产物。

## 旧版 Android 与 Apple 接入

2026-12-19，[测试日志摘录](../tool/m6/results/2026-12-19/compatibility.txt)保留修复前后的断言和终态。
[兼容性入口](../example/integration_test/compatibility_test.dart)组合 PCM 8 项、MPEG-2.5 1 项、Opus 裸包 5 项及原生路由注入 4 项。
Android 另有 [2 项小输入队列回归](../example/integration_test/android_refill_test.dart)。
在 example 目录运行 `flutter test --no-pub -d "$DEVICE" integration_test/compatibility_test.dart -r expanded`。
因包含可选格式，未加入五端通用矩阵。

| 环境 | 结果 |
| --- | --- |
| Android API 24、28 ARM64 模拟器 | 首轮各从 14/18 恢复到 18/18，补充小队列回归后各 20/20，含暂停 1 ms 尾音及补零进度 |
| Android API 37 ARM64 模拟器 | 20/20，新系统起播分支未改 |
| iPhone 17 模拟器 iOS 27.2、macOS 27.3 arm64 | CocoaPods 本地路径各 18/18，原 SPM 路径各通过 MPEG-2.5 专项 |

API 24 和 28 原有缺陷相同。PCM 200 ms 和 Opus 100 ms 到达后没有 EOF 时，
AudioTrack 仍在等默认 500 ms 缓冲填满，快照停在 playing。PCM 断供恢复、断供后 EOF、
Opus 断供恢复、buffering 状态路由注入失败。每次 play 前使用
[setBufferSizeInFrames](https://developer.android.com/reference/android/media/AudioTrack#setBufferSizeInFrames(int))
按水位限制有效缓冲，不提前缩减暂停预填。原断言和超时不变，设备仍可限制最小缓冲。
提交前在 API 24 复现初版修复引入的阻塞。24 kHz 单声道每次写入 480 字节，输入队列仅容纳 10 ms。
首次 play 将有效缓冲缩至 60 ms 后未恢复，断供和主动暂停后都无法预填到 400 ms 的续播水位，
第二轮写入超时。改为暂停和断供时恢复预填容量，续播时再调整。保留原 3 秒写入超时，
两条路径均验证 650 ms 内容完整排空。最初的暂停用例使用 500 ms 解码容量，在 API 37 发生正常背压：
暂停时最多剩余 200 ms，再预填 400 ms 可能超过容量。改为 700 ms 后在 API 24 旧实现上仍复现两项写入超时，修复后 API 24、28、37 全部通过。
API 28 另复跑 MP3、ADTS、Ogg 断供恢复和裸 AAC 背压 4 项，均通过。

插件 JVM 15 项、API 28 压缩输入 17 项（含 8 KiB 背压、Ogg 断供和格式错误）通过。
API 24 另通过 60 次连续 AAC 排空及双播放器独立取消，未复现历史 AAC mono 偶发超时，仍保留追踪。

CocoaPods 1.16.2 首次安装发现 podspec 缺作者与主页。补齐后 macOS 宿主仍无法解析 StreamAudioOpus：
Pod 已将 C 头导出到同一模块，Swift 又引入 SPM 独立模块。按 COCOAPODS 条件隔离导入后两端通过。
复现时使用独立工作区副本，设置临时 XDG_CONFIG_HOME，执行 `flutter config --no-enable-swift-package-manager`
和 `flutter pub get`，再运行上面的测试。确认两端 Podfile.lock 含本地 stream_audio_darwin。
不涉及发布、最低 Apple OS 运行验证或 iOS 真机完整矩阵。

MPEG-2.5 为独立合成夹具。整块和 17 字节分块均解出 6912 帧，进度 864 ms，
峰值非零且同设备哈希一致。生成命令如下。

```sh
ffmpeg -f lavfi -i 'sine=frequency=440:sample_rate=8000:duration=0.72' -ac 1 -c:a libmp3lame -b:a 24k -write_xing 0 -id3v2_version 0 example/assets/audio/tone_mpeg25.mp3
```

仓库历史仅找到原有 tone 和 tone_stereo MP3，本地代码目录未找到 MiMo 原始 MP3 与到达时序。
现有 MiMo 夹具是 PCM，不能用上述合成样本推断原始问题。

## Apple 解析分配对照

2026-12-19，macOS 27.3 arm64，Instruments Allocations，生产 AppleStreamParser，容量 8192 字节。
[统计摘录](../tool/m6/results/2026-12-19/apple-parser-allocations.json)记录同一可执行文件分别启动的三个进程。
每个进程读一次文件，重复创建解析器、整块输入与 EOF 取包 1000 次，记录包数及校验值。

| 夹具 | 包数 | 堆分配次数 | 累计分配字节 |
| --- | ---: | ---: | ---: |
| tone.aac | 9000 | 208987 | 236468080 |
| tone.mp3 | 15000 | 132074 | 30289424 |
| tone_mpeg25.mp3 | 12000 | 62020 | 22334496 |

ADTS 以 16 和 20 KiB 的 malloc 桶最突出，合计 106569728 字节。两种 MP3 最大的 malloc 桶分别为
192 和 224 字节。统计包含系统解析器及进程启动，未按调用栈区分所有者。不同样本时长与包数不同，
这里测量反复开流的累计分配，不代表稳态内存、解码或播放成本。没有据此修改传输或批处理策略。

## Android 内存采样冒烟

2026-12-19，独立 Release 入口启用 [SOAK_MEMORY](../tool/m6/README.md#android-内存明细)，12 批静音 AAC。
初次 --no-pub 构建沿用 Debug 集成测试的注册表，compileReleaseJavaWithJavac 缺少 IntegrationTestPlugin。
按标准流程重新生成注册表后，API 24、37 模拟器均到达 4608 ms，零欠载，释放后采样并正常退出。
API 37 两个采样点均有私有页、共享页和分类 PSS，API 24 无 smaps_rollup，明细为 null，原 RSS/PSS 保留。
Redmi 旧记录第 750–780 秒 PSS 增加 35.60 MiB、RSS 增加 6.64 MiB，未记录页分类，原因仍需原机复测。

## 路由格式与接入边界

审查现有 PCM 输出路径后，按通知源分别记录。三端均为每条新流创建独立输出，不重放旧流。

| 通道 | 当前可验证的失效条件 | 仍需硬件确认 |
| --- | --- | --- |
| Android AudioRouting | 已知设备 ID 变更或变为 null；首个有效 ID 建立基线 | 初次选路前、同 ID 格式变化和真实切换回调 |
| iOS AVAudioSession | 路由变化通知进入生产观察器后结束旧流 | 真机路由变化和宿主会话恢复 |
| Apple AVAudioEngine | 引擎对象匹配的配置通知结束旧流，macOS 已注入 | 系统因硬件格式变化实际投递通知 |
| macOS CoreAudio | 默认设备 ID 改变，已实测同为 48 kHz 的切换 | 硬件采样率或输出声道改变 |

不能将 Android 首次选路直接判为失效，否则正常起播可能误杀新流。缺少通知时不推断硬件已经换格式。

## M10 原生路由注入

2026-12-19，使用 [Debug 宿主](../tool/m10/README.md) 运行 [PCM 集成测试](../example/integration_test/route_contract_test.dart)。
三端分别覆盖 playing、paused、buffering、draining。buffering 要求已播放后断供；
paused 确认第二次写入仍被阻塞，失效后以 routeChanged 或 cancelled 解除。
每项检查仅一次失败终态、错误码 routeChanged、缓冲归零、旧流位置不再变化。
同一 player 从 24 kHz 单声道改开 48 kHz 双声道，静音 PCM 播放位置精确到达 300 ms。

| 环境 | 注入边界 | 结果 |
| --- | --- | --- |
| macOS 27.3 arm64 | 对实际引擎连发两次 AVAudioEngineConfigurationChange，检查引擎停止、通知监听及环形缓冲清空 | 4/4 |
| iPhone 17 模拟器 iOS 27.2 | AVAudioSession.routeChangeNotification，原因 oldDeviceUnavailable；通过写入解除及重开验证恢复，未直接检查资源释放 | 4/4 |
| Android 模拟器 API 37 arm64 | 设置模拟旧设备 ID，在工作线程用当前 AudioTrack 连调两次生产监听器，检查 track 和 pending 清空 | 4/4 |

另通过 Dart 路由契约 4 项（含旧代际晚到事件）和 CoreAudio 默认设备观察器检查。
输入格式改变不代表硬件采样率或声道改变。Android 人工提供已知旧路由，不覆盖设备 ID 尚未建立的情形。
本轮没有切换物理设备，也不证明系统实际发出了通知。

环境记录：Flutter 全局禁用 Android，使用独立 XDG_CONFIG_HOME；默认镜像缺少引擎依赖导致 mergeDebugAssets 失败，
本次进程改用官方源后构建通过。macOS 提示应用未置前，测试进程正常完成。

## 桌面 CPU 专项

2026-12-19，在 NUC 上基于 `10571c4` 验证。性能实验分别执行，未锁定 CPU 频率。
下列 CPU 为进程累计 CPU 时间除以墙钟时间，100% 对应一个逻辑核。首播按首个 playing 事件计算。

### Linux 小块传输与分帧

Ubuntu 24.04 x64 容器、PipeWire。按[小块写入归因步骤](../tool/m6/README.md#linux-小块写入归因)
对 32 批 ADTS 各切为 17 字节片段，合计 5440 次。每种路径预热后正反顺序共测四次。
[独立接收实验](../tool/m6/results/2026-12-19/desktop-cpu/linux-admission.jsonl)取中位数：

| 路径 | 进程 CPU 秒 | 墙钟秒 |
| --- | ---: | ---: |
| 同 isolate 分帧，校验 288 帧 | 低于计时粒度 | 0.00085 |
| 跨 isolate 仅传长度并逐次确认 | 2.040 | 7.901 |
| 跨 isolate 传实际载荷并确认 | 2.180 | 8.052 |
| 暂停流平台连接写入 | 2.880 | 8.583 |
| 暂停流公共 API 写入 | 2.790 | 8.451 |

独立往返已产生显著 CPU 开销。各路径使用不同调度和确认机制，不能相减得出内部函数占比。
以下两组诊断使用同一 Profile 进程按原、试、试、原顺序重复两次，每轮有声播放 12.288 秒。

- [传输对照](../tool/m6/results/2026-12-19/desktop-cpu/linux-payload.jsonl)：256 字节以内
  尝试复制为普通 Uint8List 发送。工作线程载荷还原累计墙钟中位数从 22.32 降到 1.26 ms，
  进程单核 CPU 中位数却从 23.95% 变为 25.03%。原版设备查询累计墙钟约 368 ms，
  首次接收片段约 5 ms。计时存在嵌套，不累加。
- [减少处理轮次](../tool/m6/results/2026-12-19/desktop-cpu/linux-pump.jsonl)：对设备余量至少
  80 ms、已设定时器且成功接收的非 Ogg 压缩流，尝试暂缓查询。处理轮次中位数从 5745
  降至 946.5，单核 CPU 中位数从 25.62% 变为 26.42%。两项实验改动均未保留。

针对逐次往返，提供只合并当前批次的[调用示例](../example/lib/ready_bytes.dart)。
[初测](../tool/m6/results/2026-12-19/desktop-cpu/linux-groups.jsonl)与
[正式示例复测](../tool/m6/results/2026-12-19/desktop-cpu/linux-ready.json)均采用相同的
17 字节分片，合并耗时算入写入，每轮最终位置 12.288 秒，均无再缓冲。下表为复测各三轮。

| 每次最多片数 | 写入次数 | 单核 CPU 中位数 | 首个 playing ms | 单次写入 p99 ms |
| ---: | ---: | ---: | ---: | ---: |
| 1 | 5440 | 24.54% | 64.06–89.86 | 22.90–23.07 |
| 8 | 704 | 13.47% | 13.29–13.76 | 86.13–86.34 |
| 16 | 352 | 11.69% | 9.90–22.02 | 86.30–86.68 |

16 片组的 CPU 中位数降低 52.4%。上游已有多片时可选用，单片到达仍直接写入。
单次调用包含更多数据和背压等待。没有修改播放器确认时机或对逐片调用作延迟合并。

### Windows 压缩流回收与轮询

Windows 11 x64 虚拟机，VB-CABLE。诊断构建使用 `tool/windows_soak.dart` 和
`SOAK_BATCHES=300`，每轮 115.2 秒。临时统计 collect 调用、非零归还、快速补充请求和
查询累计墙钟耗时，关闭时一次写出。每 5 秒采集进程 CPU，使用启动后第 30 至 111 秒内
首尾点差。两组均反向交替，全部排空，零欠载，以下统计仅用于定位。

| 诊断组 | 策略 | 查询次数 | 1 ms 补充请求 | 单核 CPU |
| --- | --- | ---: | ---: | ---: |
| [第一组](../tool/m6/results/2026-12-19/desktop-cpu/windows-poll1.jsonl) | 原版 | 19646–19934 | 5733–5736 | 11.86–12.80% |
| 第一组 | 只延长检查间隔 | 9094–9455 | 4428–4832 | 9.19–9.31% |
| [第二组](../tool/m6/results/2026-12-19/desktop-cpu/windows-poll2.jsonl) | 原版 | 19647–19671 | 5734–5735 | 11.39–12.19% |
| 第二组 | 按余量调度、同轮回收解码 | 5180–5336 | 0 | 6.37–8.55% |

原版每 5 ms 查询，waveOut 每块最多 20 ms，约七成检查未归还数据。队列满时先解码
再回收，往往还需安排 1 ms 后补充。最终方案只调整 Windows 压缩流，先回收再解码提交，
余量充足时最多等 20 ms，低余量及解码工作量触顶保留快路径。诊断计数未进入正式包。

去掉计数后串行对比[基线](../tool/m6/results/2026-12-19/desktop-cpu/windows-base.json)
和[优化版](../tool/m6/results/2026-12-19/desktop-cpu/windows-optimized.json)有声 Profile。
各版 8 组零再缓冲，首个 playing 在 20–27 ms 之间。小块 CPU 波动很大，不据此估算固定收益。

| 输入 | 原单核 CPU | 新单核 CPU | 原写入 p99 ms | 新写入 p99 ms |
| --- | ---: | ---: | ---: | ---: |
| ADTS 17 字节 | 11.16–46.58% | 10.40–40.23% | 45.19–54.38 | 44.85–48.49 |
| ADTS 8192 字节 | 10.26–23.58% | 6.84–16.58% | 400.49–407.22 | 404.52–420.22 |
| 裸 AAC 单包 | 24.44–25.08% | 19.11–19.62% | 98.07–100.09 | 97.59–98.08 |
| 裸 AAC 每次 9 包 | 20.63–27.46% | 17.98–19.50% | 401.35–404.65 | 406.40–409.86 |

大批次写法（ADTS 8192 字节和裸 AAC 每次 9 包）各只有 32 次调用，
p99 等于当轮最大值。可见单次背压等待有所增加，不能视为所有延迟指标都改善。

### 桌面 CPU 优化后回归

Windows 11 x64 VM、VB-CABLE，关闭 Linux 测试容器，使用无诊断计数的 Release 包。
[播放事件](../tool/m6/results/2026-12-19/desktop-cpu/windows-p3-soak/playback.jsonl)
和[外部资源采样](../tool/m6/results/2026-12-19/desktop-cpu/windows-p3-soak/resources.jsonl)
通过长播校验。9600 批 AAC，最终位置 3686.4 秒，墙钟 3686.470 秒，零欠载，
峰值缓冲 500 ms，结束归零。125 个点中第 5 至 60 分钟有 110 点。

| Windows Release 指标 | 上次共享模块基线 | 本轮优化 |
| --- | ---: | ---: |
| 单核 CPU | 13.096% | 7.774% |
| 工作集前后中位数 MiB | 37.523 → 36.371 | 37.570 → 36.699 |
| 私有内存前后中位数 MiB | 23.070 → 23.129 | 22.938 → 23.207 |
| 线程范围 | 14–17 | 14–17 |
| 句柄范围 / 释放后 | 385–386 / 332 | 385–387 / 332 |

两次单核 CPU 读数相差 40.6%，[上次基线](#windows-共享模块长播)与 Linux 长播重叠，
本次单独运行，均未锁频。归因优先看同机交替短测，第二组均值由 11.79% 降至 7.46%。

[Windows 回归](../tool/m6/results/2026-12-19/desktop-cpu/windows-integration.txt)
21 项单测、70 项集成检查和独立探针通过，六种输入的单双声道回录正常，默认设备角色已恢复。
[Linux 回归](../tool/m6/results/2026-12-19/desktop-cpu/linux-integration.txt)
73 项集成检查、3 项共享播放测试和 2 项合并示例测试通过。Linux 播放器的调度和传输
实现保持原样，本轮重点复测有声写入、回录、切换和中断恢复，未重复小时级 Linux 长播。

## NUC 桌面稳定性回归

2026-12-19，基于 `4c5522d`。Windows 11 x64 虚拟机和 Ubuntu 24.04 x64 容器
共用 NUC。两端长播时间重叠，Linux 另有隔离服务测试。CPU 是应用进程占一个逻辑核的
百分比，只记录此次运行，不能直接比较两平台效率。物理声卡和其他系统版本暂未覆盖。

### Linux 开关流和三种长流

PipeWire 虚拟输出，Release 进程 PID 221。[播放事件](../tool/m6/results/2026-12-19/linux-matrix/playback.jsonl)
和[外部采样](../tool/m6/results/2026-12-19/linux-matrix/resources.jsonl)
通过 [矩阵校验](../tool/m6/stream_matrix_report.py)。按[复现步骤](../tool/m6/README.md#linux-多格式长播与服务中断)
交替 stop 与 dispose，300 次暂停开流都在位置零终止。应用内初始及每 50 次释放后均为
19 个文件描述符。线程数从 62 到 66，空闲后恢复至 62。首次加载库等开销包含在 RSS 中。
外部采样在开关流结束后和最后一段释放后均为 18 个文件描述符。

各段去掉首尾 60 秒，各取 36 个稳态点。内存为前后各 10 点的中位数。

| 输入 | 最终秒数 | 欠载 | 单核 CPU | RSS MiB | PSS MiB | 线程 | 文件描述符 |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| MP3 | 1200.048 | 0 | 8.73% | 197.926 → 197.926 | 174.571 → 174.571 | 63 | 23 |
| Ogg Opus | 1200 | 0 | 11.58% | 197.941 → 197.961 | 174.587 → 174.606 | 64 | 23 |
| 裸 Opus | 1200 | 0 | 9.62% | 198.051 → 198.051 | 174.696 → 174.696 | 62–63 | 22 |

### Linux 音频服务恢复与小块写入

[最终回归日志](../tool/m6/results/2026-12-19/linux-integration.txt)包括 69 项集成测试、
六种输入回录、默认输出切换，以及两项[真实服务中断测试](../example/integration_test/linux_service_test.dart)，
合计 73 项通过。分别终止测试进程自建的 PulseAudio 和 PipeWire 的 pipewire-pulse 服务。
播放中的流、暂停满队列的流及其阻塞写入都返回 mediaServicesReset，缓冲清零。
停服时 capabilities 不列出输入，开流返回 nativeFailure。重启服务后两个原播放器
均可再次播放并排空 500 ms PCM。两项在长播期间的独立运行目录和长播结束后均通过。
未模拟整台宿主崩溃或物理设备断开。

单独运行有声 Profile。尝试在有定时器、设备余量至少 80 ms、尚有 PCM 待提交时，
让已成功接收的压缩写入等待既有定时器，减少逐次查询。17 字节 ADTS 的
[提交版](../tool/m6/results/2026-12-19/linux-p3-base.json)单核 CPU 24.25–28.60%，
p99 为 22.92–23.16 ms，首个 playing 事件为 56.53–83.99 ms。
[试验版](../tool/m6/results/2026-12-19/linux-p3-candidate.json)分别为
26.97–28.59%、23.02–23.13 ms、61.15–64.20 ms。两版各 8 组零再缓冲。
[提交版](../tool/m6/results/2026-12-19/p3/base.jsonl)和
[试验版](../tool/m6/results/2026-12-19/p3/candidate.jsonl)末轮频率接近 800 MHz，
首轮不同。未测得稳定收益，保留原调度，回归前核对源码哈希。

### Windows 共享模块长播

Windows PowerShell 按本地代码页读取无 BOM 的 UTF-8 脚本时，解析器将参数声明当作首行
中文注释的一部分，导致 Test-Path 收到空路径。在脚本增加 UTF-8 BOM 后，ParseFile
识别到 ParamBlock，使用默认目录成功执行。该失败发生在启动播放器之前。

Windows 11 Build 26300，VB-CABLE，Release AAC 9600 批。
[播放日志](../tool/m6/results/2026-12-19/windows-soak/playback.jsonl)和
[进程采样](../tool/m6/results/2026-12-19/windows-soak/resources.jsonl)
通过校验。PID 3172，125 个采样点，最终位置 3686.4 秒，墙钟 3686.521 秒，零欠载，
峰值 500 ms，结束缓冲归零。稳态 110 点，工作集前后中位数 37.523 → 36.371 MiB，
私有内存 23.070 → 23.129 MiB。线程 14–17，句柄 385–386，释放后 332。

稳态单核 CPU 13.096%，高于此前 Build 26200 记录的 7.244%。为区分版本和环境影响，
在当前虚拟机以旧、新、新、旧顺序依次启动保留的两个 Release 包，每次 125 秒。
每轮末次播放采样均推进到约 120 秒且零欠载。短测主动结束进程，不用于判断排空。
按[进程采样](../tool/m6/results/2026-12-19/windows-compare.jsonl)第 30 至 125 秒的
CPU 时间差计算，旧版 13.101%、13.771%，新版 13.511%、13.234%。
[宿主频率](../tool/m6/results/2026-12-19/windows-host-clock.jsonl)按虚拟机时钟约快 54 秒
对齐后各轮中位数约 800–900 MHz。旧包也能复现较高占用，未观察到稳定的版本差异。
历史轮次没有同步频率数据，无法分解系统更新、调频与其他负载各自的影响。

### Windows 最新回归与启动延迟

从提交快照在新目录离线解析依赖、运行单测及构建，使用 SSH 会话，未另外登录桌面。
[回归记录](../tool/m6/results/2026-12-19/windows-integration.txt)包含 20 项单测、
38 项播放器检查、31 项解码与可靠性检查、1 项默认输出切换。三种默认播放角色均恢复。
重新编译 AOT 探针后，12 档 AAC 各测 ADTS 和裸包、6 档双声道 MP3 通过；
VB-CABLE 六种输入单声道和双声道回录均通过。Release 仍有既有 libopus C4244 编译警告。

[首轮有声 Profile](../tool/m6/results/2026-12-19/windows-performance.json)中 17 字节 ADTS
占单核 35.46–43.22%。后续在同一虚拟机串行运行[共享重构前](../tool/m6/results/2026-12-19/windows-p1-prior.json)
和[当前实现](../tool/m6/results/2026-12-19/windows-p1-current.json)，旧工程的 worker、
playback、wave_out 及性能测试源码哈希与 `d978c17` 一致。各组两次，三个报告均零再缓冲。

| Windows 输入 | 旧首个 playing ms | 新首个 playing ms | 旧写入 p99 ms | 新写入 p99 ms |
| --- | ---: | ---: | ---: | ---: |
| ADTS 17 字节 | 24.56–32.11 | 25.28–31.25 | 43.40–54.53 | 44.96–52.31 |
| ADTS 8192 字节 | 22.02–28.72 | 22.39–25.95 | 400.56–404.57 | 400.31–403.37 |
| 裸 AAC 单包 | 20.15–20.23 | 20.08–20.61 | 99.58–100.51 | 99.89–101.22 |
| 裸 AAC 每次 9 包 | 22.10–22.54 | 21.84–22.03 | 403.18–404.22 | 398.92–405.03 |

17 字节 CPU 旧版 14.94–45.20%，新版 13.80–44.68%。单次波动大，未见一致的版本退化。
首个 playing 以应用事件计时，未测量物理扬声器出声时间。

## Linux

2026-12-18，NUC Debian 13 宿主上的 Ubuntu 24.04 x64 Docker 容器，Flutter 3.47.5 /
Dart 3.13.4，Clang 18.1.3，PulseAudio 16.1，libavcodec 60.31.102，libopus 1.4，
opusfile 0.12，libogg 1.3.5。使用 Xvfb 和两个 PulseAudio 虚拟输出，无需映射宿主声卡。
未验证独立 Ubuntu 虚拟机、物理设备或其他发行版。PipeWire 兼容服务见[专项验证](#linux-pipewire)。

Debug 集成构建和 Release 示例构建通过。共 71 项 Linux 集成测试通过。分别运行
`windows_all_test.dart`（38 项）和 `windows_decode_test.dart`（31 项），另有下述回录和路由各 1 项。
前两组在两个工作目录并行执行，也可通过 `all_test.dart` 一起运行。
MiMo 49.92 秒和 Gemini 48.40 秒连续样本均零欠载。60 次 AAC 连续开流、
双播放器独立取消和断供恢复通过。桌面共享逻辑在本机通过 18 项单测。

安装 [构建依赖](../README.md#支持范围) 及 pulseaudio、pulseaudio-utils、xvfb、xauth、
libgl1-mesa-dri 后，在**隔离的普通用户会话**运行以下命令。切换只用于测试服务。

```sh
export XDG_RUNTIME_DIR=$(mktemp -d)
pulseaudio --start --exit-idle-time=-1
pactl unload-module module-suspend-on-idle
pactl load-module module-null-sink sink_name=sa1 rate=48000 channels=2
pactl load-module module-null-sink sink_name=sa2 rate=44100 channels=2
pactl set-default-sink sa1
# 持续读取 monitor，避免空闲虚拟设备的首块调度延迟。
parec --device=sa1.monitor --rate=48000 --channels=2 --latency-msec=10 >/dev/null &
parec --device=sa2.monitor --rate=44100 --channels=2 --latency-msec=10 >/dev/null &
flutter pub get
cd example
flutter build linux --release
xvfb-run -a flutter test -d linux integration_test/linux_monitor_test.dart -r expanded
xvfb-run -a flutter test -d linux integration_test/all_test.dart -r expanded
xvfb-run -a flutter test -d linux integration_test/windows_route_test.dart -r expanded
```

路由测试打印 `LINUX_SWITCH_READY` 后，在同一服务执行 `pactl set-default-sink sa2`，
结束后恢复 sa1。NUC 实测暂停且满队列时，旧流和等待写入均报 `routeChanged`，
缓冲归零，同一播放器在新输出上播放 100 ms 成功。共享桌面测试保留原 windows 文件名。

回录读取 sa1.monitor 的 48 kHz 双声道 s16le，用 100 ms 窗口测振幅，目标频点大于 500，
非目标小于 500。以下为单次实测，单声道测试使用 440 Hz，双声道为左 440 Hz、右 660 Hz。

| 输入 | 左 440 Hz | 左 660 Hz | 右 440 Hz | 右 660 Hz |
| --- | ---: | ---: | ---: | ---: |
| PCM mono | 2000 | 14 | 2000 | 14 |
| MP3 stereo | 3113 | 44 | 43 | 3113 |
| ADTS stereo | 3304 | 23 | 3 | 3371 |
| AAC packets stereo | 3303 | 44 | 49 | 3376 |
| Ogg Opus mono | 4094 | 57 | 4094 | 57 |
| Opus packets mono | 2997 | 44 | 2997 | 44 |

原生探针初次使用零预缓冲时，300 ms 流在 5 秒后仍有一帧未确认。改用非零预缓冲后，
三次均回收 14400 字节。连续播放 3 秒并暂停 200 ms 的探针在约 3.22 秒回收 144000 字节。
播放位置按内容计时，最终完成需收到服务端 drain 确认。

## Linux PipeWire

2026-12-18，同一 NUC 的 Ubuntu 24.04.5 x64 容器，单独的运行目录和 D-Bus 会话。
`pactl info` 确认服务为 PulseAudio (on PipeWire 1.0.5)，使用 WirePlumber 0.4.17。
应用通过 libpulse 连接 pipewire-pulse。虚拟输出为 48 和 44.1 kHz 双声道，
PipeWire 图时钟为 48 kHz。容器无 RTKit 实时调度权限，测试使用普通调度。
[复跑命令](../tool/m6/README.md#linux-pipewire-与性能采样)。

[集成日志摘录](../tool/m6/results/2026-12-18/linux-pipewire/integration.txt)记录了 69 项桌面回归、
1 项六输入回录和 1 项默认输出切换，共 71 项通过。MiMo 49.92 秒和 Gemini 48.40 秒
连续样本均零欠载，含抖动的短样本能恢复。60 次 AAC 排空、两播放器独立取消均通过。
回录频点顺序和阈值同上，目标振幅最小 2000，非目标最大 61。暂停且写满时切换到 sa2，
等待写入与旧流均报 routeChanged，新流成功播放 100 ms，测试后恢复 sa1。

### Linux Profile

[原始数据](../tool/m6/results/2026-12-18/linux-pipewire/linux-performance.json)通过
`performance_report.py` 校验。关闭 Timeline 记录后预热，四种负载按正序和逆序各跑一次。
每组 32 批、12.288 秒，8 组位置均精确，最高缓冲 499.875 ms，播放后转回 buffering 共 0 次。
CPU 以一个逻辑核为 100%，使用应用进程时间，包含 Flutter 和解码输出线程，不含进程外音频服务。
首个 playing 事件只表示应用状态变化，未测扬声器延迟。

| 输入 | 每组写入 | 单核 CPU | 写入 p99（ms） | 首个 playing（ms） |
| --- | ---: | ---: | ---: | ---: |
| ADTS 每次 17 字节 | 5440 | 10.04–11.74% | 23.19–23.28 | 62.98–70.91 |
| ADTS 整批 | 32 | 5.36–5.68% | 387.02–387.04 | 7.78–9.39 |
| 裸 AAC 单包 | 288 | 5.36–6.09% | 86.99–87.07 | 8.89–8.96 |
| 裸 AAC 每次 9 包 | 32 | 5.69–5.77% | 387.05–387.39 | 8.96–9.28 |

17 字节切块在两轮中 CPU 都最高。若上游已有完整批次，直接写入可减少调用。
写入耗时包含背压，每批对应 384 ms 音频，32 次写入时 p99 等于当轮最大值。
当前数据不足以推断单个函数耗时、跨平台效率或长期内存趋势。

### Linux Release 长播

[播放事件](../tool/m6/results/2026-12-18/linux-pipewire/playback.jsonl)和
[进程采样](../tool/m6/results/2026-12-18/linux-pipewire/resources.jsonl)通过
`windows_soak_report.py` 校验。独立 Release 进程使用 24 kHz 单声道静音 AAC-LC，
每批 99 字节，9600 批 × 9 包 × 1024 帧。最终位置 3686400000 µs，墙钟 3686.419 秒，
EOF 后 1.827 秒排空，最高缓冲 499.250 ms，结束缓冲为零，观测到 0 次播放后欠载。
六种格式的有声输出由单独的 monitor 回录验证，长播未持续回录。

PID 2603 不变，每 30 秒一次共 125 点。第 5 至 60 分钟共 110 点，前、中、后各取 10 点中位数，
释放后保留进程 35 秒。最后一列取进程退出前的末次采样。

| 进程指标 | 稳态范围 | 前段 | 中段 | 后段 | 释放后 |
| --- | ---: | ---: | ---: | ---: | ---: |
| RSS MiB | 194.992–195.078 | 195.008 | 195.051 | 195.074 | 194.484 |
| PSS MiB | 172.752–172.878 | 172.808 | 172.851 | 172.874 | 172.242 |
| 线程 | 62–63 | 62 | 62 | 62 | 62 |
| 文件描述符 | 22–23 | 22 | 22 | 22 | 18 |

RSS 和 PSS 前后窗口各增加 0.066 MiB，未见明显资源累积。稳态 CPU 平均占一个逻辑核的
**32.523%**。前 120 秒平均 5.65%，第 2 至 5 分钟为 28.91%。宿主机使用 powersave，
约第 5、30、60 分钟抽查逻辑核频率约为 900、800、900 MHz。第 5 分钟附近短时抽查
DartWorker 和 Dart I/O 事件线程，3 秒分别有 1489、2986 次主动上下文切换。
原长播的频率和线程均为独立抽查，下节补充同步采样及对照。
Profile 的短时有声输入与 Release 长播负载、运行时长和宿主状态不同，不按比例推断性能退化。
Xvfb 启动时有 ATK 无障碍桥接告警，未影响播放、排空和采样。结论仅覆盖此次单流和应用进程。

### Linux 轮询与调频对照

同一 NUC、PipeWire、Release 入口和静音 AAC 输入，保留原电源策略。两版 Linux 原生插件
SHA-256 均为 `509ef672c5a53c17d98cfa84989d02d4f39b1ae63ae15a1a10fc3eec26fe2ec3`。
按[短测步骤](../tool/m6/README.md#linux-轮询与调频对照)串行采集
[优化前](../tool/m6/results/2026-12-18/linux-polling/before.jsonl)和
[优化后](../tool/m6/results/2026-12-18/linux-polling/after.jsonl)各 270 秒，每 5 秒一个点。
下表各列按旧版 → 新版列出。频率是各点全机逻辑核频率中位数再取窗口中位数，
不能代表播放器运行时的精确核频。切换是线程主动上下文切换次数，包含其他异步工作。

| 秒数与负载 | MHz | 进程单核 CPU | DartWorker 次/秒 | Dart I/O 次/秒 |
| --- | ---: | ---: | ---: | ---: |
| 120–180，无额外负载 | 1140 → 908 | 31.07% → 8.37% | 480.7 → 67.3 | 965.5 → 134.7 |
| 180–210，另一物理核忙循环 | 3988 → 3984 | 4.60% → 1.30% | 511.1 → 69.4 | 1024.3 → 140.1 |
| 210–270，撤去负载 | 900 → 901 | 30.01% → 7.95% | 484.0 → 67.6 | 971.6 → 135.0 |

同一版本升频后切换次数没有下降，CPU 却大幅下降，撤去负载后反弹。相近低频下新版切换减少
约 86%，CPU 减少约 74%。结果支持降频放大了轮询成本，无法据此精确分解原长播每分钟的变化。
旧版压缩流在解码队列满后回收 PCM，PulseAudio 插值时钟只要归还几帧就触发 1 ms 补充。
新版 Linux 按设备持有的剩余时长合并检查，最多等 20 ms。低余量和 Windows 沿用原间隔。

### Linux 优化后长播

复用短测新版 Release 包，不绑核、不施加负载。沿用原输入、输出和稳态窗口。
[播放事件](../tool/m6/results/2026-12-18/linux-polling/playback.jsonl)及
[进程采样](../tool/m6/results/2026-12-18/linux-polling/resources.jsonl)
通过相同校验。PID 1945，共 124 点，稳态 110 点。末次采样发生在 dispose 后、进程退出前。

| 指标 | 原版 | 合并轮询后 |
| --- | ---: | ---: |
| 第 5 至 60 分钟平均单核 CPU | 32.523% | 8.766% |
| 播放墙钟秒 | 3686.419 | 3686.420 |
| 最终位置 µs | 3686400000 | 3686400000 |
| 欠载次数 / 结束缓冲 ms | 0 / 0 | 0 / 0 |
| 峰值缓冲 ms | 499.250 | 492.333 |
| EOF 至排空秒 | 1.827 | 1.894 |
| 稳态 RSS 前段 → 后段 MiB | 195.008 → 195.074 | 194.957 → 214.125 |
| 稳态 PSS 前段 → 后段 MiB | 172.808 → 172.874 | 172.495 → 191.663 |
| 释放后 RSS / PSS MiB | 194.484 / 172.242 | 213.594 / 191.132 |
| 稳态线程 / 文件描述符 | 62–63 / 22–23 | 62–63 / 22 |

单核 CPU 下降 23.757 个百分点，相对下降 73.0%。新版稳态频率中位数 1160 MHz，
DartWorker 和 I/O 主动切换各为 67.3 和 134.7 次/秒。每版一次长播，原版仅有零星频率读数，
两轮频率不完全相同，调度的独立效果参照上面的近似同频短测。

新版 RSS、PSS 前后各增加 19.168 MiB，主要发生在第 30 至 33 分钟。从第 33.5 分钟到稳态
窗口末，RSS 在 214.043–214.141 MiB。释放后文件描述符回落至 18，内存仍高于初期。
当轮仅有进程级汇总，后续[复现及大页对照](#linux-长播内存归因)单独记录。

### Linux 合并轮询后的有声回归

[71 项集成检查](../tool/m6/results/2026-12-18/linux-polling/integration.txt)通过，含六种格式回录、
默认输出切换、连续播放和 AAC 排空。[首轮 Profile](../tool/m6/results/2026-12-18/linux-polling/linux-performance.json)
未同步采集频率。长播后在容器临时恢复原调度，再恢复新版，两次分别构建并按相同顺序跑 Profile，
未额外施加负载。下表使用[原调度](../tool/m6/results/2026-12-18/linux-polling/linux-profile-before.json)
和[新调度](../tool/m6/results/2026-12-18/linux-polling/linux-profile-after.json)的各两轮范围，均无再缓冲。

| 有声输入 | 原单核 CPU | 新单核 CPU | 原写入 p99 ms | 新写入 p99 ms |
| --- | ---: | ---: | ---: | ---: |
| ADTS 17 字节 | 16.44–18.46% | 21.60–25.12% | 22.69–23.34 | 43.34–43.35 |
| ADTS 8192 字节 | 25.50–25.59% | 10.23–10.24% | 385.98–387.72 | 401.47–402.19 |
| 裸 AAC 单包 | 25.98–26.97% | 11.70–12.09% | 86.08–86.44 | 86.63–107.14 |
| 裸 AAC 每次 9 包 | 25.98–27.18% | 9.74–10.23% | 385.60–387.54 | 401.03–402.09 |

[原版频率](../tool/m6/results/2026-12-18/linux-polling/profiles/before.jsonl)和
[新版频率](../tool/m6/results/2026-12-18/linux-polling/profiles/after.jsonl)每秒采集一次，
`runs` 为日志中已完成的用例数。各用例完成前最后 12 点的中位数近似反映当时的频率。
首轮大块 ADTS、裸 AAC 单包两版均约 800 MHz。17 字节两轮原版约 3213、3334 MHz，
新版约 1153、800 MHz，无法从该组断言同频 CPU 退化。小块首个 playing 事件也由
63–69 ms 延至 81–90 ms。合并轮询使背压等待可多出约一个检查间隔，延迟敏感场景需考虑此代价。

### Linux 长播内存归因

在 NUC 保留原电源和内存设置，重复使用上一轮 `libapp.so`
（SHA-256 `201f14afa80740e1fd0683c83df4ea61c8184da5d0472d68d98bacf751513555`）。
[同包复播](../tool/m6/results/2026-12-18/linux-latency/mem/playback.jsonl)
完整播放 3686.4 秒，零欠载。每 30 秒采集进程 smaps，
[124 份映射汇总](../tool/m6/results/2026-12-18/linux-latency/mapping.jsonl)
中第 30 和 33 分钟 RSS 均为 199280 KiB，主堆驻留均为 51744 KiB。
第 5 至 59.5 分钟 RSS 共增加 232 KiB，匿名大页保持 2048 KiB。
本轮主要用于归因，最后阶段另有诊断进程并行，不用于对比 CPU 或跨进程共享页的 PSS。

宿主透明大页设置为 `always`。另用[独立短播](../tool/m6/results/2026-12-18/linux-latency/thp/playback.jsonl)
在第 30 **秒**对自身主堆及 64 MiB 对齐的可写匿名区执行一次
[`MADV_COLLAPSE`](https://man7.org/linux/man-pages/man2/madvise.2.html)。
只处理部分驻留的 2 MiB 区间，不改系统配置，不在插件或正式长播中强制合并。
[合并前后记录](../tool/m6/results/2026-12-18/linux-latency/collapse.txt)
显示匿名大页从 2 增至 34 MiB，RSS 和 PSS 各增加 17932 KiB，其中主堆贡献 15088 KiB。
glibc `mallinfo2` 的 `uordblks` 仅增加 4704 字节，`hblkhd`、`arena` 不变。
这说明稀疏堆页合并即可造成相近量级的驻留增长。原异常轮没有大页或分配记录，无法追溯确认。

### Linux 背压写入优化

原来解码在回收前执行，输入已满时，解码器看不到本轮新释放的预算，重试写入可能再等一轮。
新版 Linux 分帧器阻塞时将解码移到回收和提交之间，仍只回收一次。PCM、Ogg、Windows
和没有阻塞写入的调度保持原顺序。

在同一 NUC 串行运行[合并轮询版](../tool/m6/results/2026-12-18/linux-latency/linux-latency-before.json)
与[先回收版](../tool/m6/results/2026-12-18/linux-latency/linux-latency-after.json)的有声 Profile，
两版各 8 组，均无再缓冲。每种输入两次，耗时包括背压。

| 输入 | 原写入 p99 ms | 新写入 p99 ms | 原单核 CPU | 新单核 CPU |
| --- | ---: | ---: | ---: | ---: |
| ADTS 17 字节 | 43.26–43.38 | 23.07–23.08 | 24.10–24.53% | 25.88–26.03% |
| ADTS 8192 字节 | 400.98–402.90 | 401.07–401.56 | 10.05–10.23% | 9.99–10.15% |
| 裸 AAC 单包 | 87.22–87.29 | 87.45–87.92 | 12.10–12.27% | 12.18–12.18% |
| 裸 AAC 每次 9 包 | 402.59–406.08 | 401.48–403.06 | 9.91–10.15% | 10.14–10.23% |

17 字节每次测试 5440 次写入，p99 降低约 47%，最大值从 86.35–86.38 ms 降至
66.25–66.26 ms。代价是平均单核 CPU 上升约 1.64 个百分点。首个 playing 事件从
67.53–89.31 ms 变为 83.52–94.30 ms，未观察到启动延迟改善。
按上节短测方法统计的[原版](../tool/m6/results/2026-12-18/linux-latency/latprofiles/before.jsonl)
和[新版](../tool/m6/results/2026-12-18/linux-latency/latprofiles/after.jsonl)频率，
小块两轮分别约 935、1126 MHz 和 949、1673 MHz，其他各组约 800 MHz。未固定频率。

#### 背压优化后的正式长播

[71 项集成检查](../tool/m6/results/2026-12-18/linux-latency/integration.txt)通过。
恢复标准 runner 后独立运行 Release，同一输入和限制，未施加额外负载。
[播放事件](../tool/m6/results/2026-12-18/linux-latency/playback.jsonl)和
[资源采样](../tool/m6/results/2026-12-18/linux-latency/resources.jsonl)通过原长播校验。
播放 3686.419 秒，位置 3686400000 µs，零欠载，峰值缓冲 492.208 ms，EOF 后
1.794 秒排空。124 个采样点中，110 个在第 5 至 60 分钟稳态窗口。

| 指标 | 合并轮询版 | 背压优化版 |
| --- | ---: | ---: |
| 单核 CPU | 8.766% | 8.999% |
| 全机频率中位数 MHz | 1160 | 1177 |
| DartWorker 主动切换次数/秒 | 67.3 | 67.3 |
| RSS 前段 → 后段 MiB | 194.957 → 214.125 | 194.551 → 194.762 |
| PSS 前段 → 后段 MiB | 172.495 → 191.663 | 170.813 → 171.024 |
| 释放后 RSS / PSS MiB | 213.594 / 191.132 | 194.164 / 170.427 |

相对于最早的 32.523%，单核 CPU 降低 72.3%，按本机单次测量保留了约 99% 的降幅。
新版稳态主堆映射大小 152292 KiB，驻留 52176 KiB，主堆匿名大页为零，进程匿名大页
2048 KiB，均未变化。线程数 62–63，文件描述符 22，释放后为 18。原包复播同样没有
出现约 19 MiB 的增长，不能将内存差异归功于背压优化。

## Windows 桌面共享模块回归

2026-12-18，NUC 上 Windows 11 x64 虚拟机、实际 WinMM / Media Foundation 与 VB-CABLE。
新工作目录使用当前工作树，重新编译共享 worker 和 Release 探针，未沿用旧的播放实现。
按 [Windows 验收步骤](#windows-parity) 分组执行，[日志摘录](../tool/m6/results/2026-12-18/windows-desktop-regression.txt)
记录 18 项 Windows 包单测、38 项播放器、31 项解码与可靠性、1 项默认输出切换通过。
另用 MSVC 编译执行原生路由事件测试。Debug 与 Release 构建均通过，仍有既有 libopus C4244 警告。
切换后三个默认播放角色均恢复。长 PCM 样本无欠载，60 次 AAC 连续排空和双播放器独立取消通过。
独立 AOT 探针的 12 档 AAC（ADTS 和裸包各 12 次）与 6 档双声道 MP3 通过。

初次 MP3 回录失败，归类为测试环境问题。无桌面登录会话时，系统播放器、重构前探针和当前探针
均仅录得 s16 峰值 1。播放、录音端点均未静音，重启虚拟设备和 Windows Audio 服务后仍然如此。
系统参考音的应用会话峰值约 0.084，输出端点约 2.3 × 10⁻¹⁰。登录一次测试桌面后端点恢复，
旧版与新版播放同一 MP3 的 440 Hz 左右声道峰值均为 3890.4。
当前版本六种输入的单、双声道回录均通过，PCM 分路测试为左 880 Hz、右 1320 Hz，
压缩格式双声道为左 440 Hz、右 660 Hz。注销后再次检查，端点仍有信号，默认角色未变。
本轮未复现共享模块引起的行为回归。上述现象只描述此虚拟机，不推断所有 Windows 主机的登录要求。
未覆盖物理设备拔插，也未重做 Windows 小时级长播。

## Android 解码与输出 CPU 对照

2026-12-18，Redmi K70 Pro，Android 16，arm64 Release。沿用下节的静音 AAC 和预送限制，
每次冷启动播放 480 批，取第 30 至 180 秒的进程和线程 CPU 时间差，一个逻辑核为 100%。
[七轮原始记录](../tool/m6/results/2026-12-18/android-cpu/)按执行顺序如下。
[复跑步骤和统计脚本](../tool/m6/README.md#redmi-线程-cpu-对照)也列出了换机后的功能回归步骤。

| 记录 | 版本 | 进程 % | 解码线程 % | MediaCodec_loop % | PCM 线程 % |
| --- | --- | ---: | ---: | ---: | ---: |
| before | 原版 | 12.793 | 3.580 | 3.353 | 1.420 |
| after | 仅解码调度 | 12.459 | 3.126 | 3.100 | 1.453 |
| after2 | 仅解码调度 | 15.380 | 4.686 | 4.453 | 1.413 |
| before2 | 原版 | 16.954 | 5.560 | 5.000 | 1.473 |
| paced | 最终版 | 11.054 | 2.253 | 3.060 | 0.960 |
| paced2 | 最终版 | 13.134 | 3.046 | 4.380 | 0.867 |
| before3 | 原版 | 13.320 | 3.713 | 3.473 | 1.440 |

原版三轮平均 14.36%，仅调整 MediaCodec 送取顺序、按需取输入槽及复用 BufferInfo 后两轮平均
13.92%。最终版在 PCM 接管期间暂停解码轮询，系统已有至少 120 ms 未播内容时降低播放头检查频率，
两轮平均 12.09%。解码线程均值从 4.28% 降至 2.65%，PCM 线程从 1.44% 降至 0.91%。
进程均值相差 2.26 个百分点，约 15.8%。样本少、范围重叠，USB 连接状态也有变化，不能据此推断
其他机型、编码或功耗的改善幅度。七轮均精确排空至 184.32 秒，峰值缓冲 500 ms，未记录欠载。
下节单独比较优化前后的小时级结果。

JBR 17 下 15 项 Android 单测通过，Flutter 静态分析通过。最初用 Java 25 时 Byte Buddy
无法创建 FlutterPluginBinding 的 Mockito 替身，3 项生命周期用例失败，换用 JBR 17 后全部通过。
原机器上手机取消 USB 安装，随后连接断开，未启动测试。换机后的结果如下。

## Redmi 调度优化后回归与长播

2026-12-18，代码 `d978c17`，Redmi K70 Pro / Android 16。Flutter 分析无问题，JDK 17
单测 15 项通过。[完整真机回归](../tool/m6/results/2026-12-18/android-soak-post/integration.txt)
运行 `integration_test/all_test.dart`，55 项全部通过，耗时 4 分 43 秒。覆盖 8 KiB 裸 AAC
背压、分块解码、断供恢复、取消、60 条 AAC 连续排空和双播放器独立取消。

本机镜像缺少引擎依赖，临时切到官方源。隔离旧路径缓存后，Release 构建保留 Flutter
插件注册表生成步骤，避免沿用 Debug 的 integration_test 注册。首次 USB 安装被拒，解锁后成功。
因换机签名不同，独立包临时使用 `.soakpost` 后缀，保留原包。两轮系统构建均为
`BP2A.250605.031.A3`，Dart 从 3.13.4 变为 3.13.7。

用 `tool/m6/windows_soak_report.py` 分别复算[优化前](../tool/m6/results/2026-12-18/android-soak/)
和[优化后](../tool/m6/results/2026-12-18/android-soak-post/)的 arm64 Release 冷启动记录。
沿用下节静音 AAC 负载，每批 99 字节。两轮均为 125 点，稳态取第 5 至 60 分钟的 110 点，
前、中、后段各取 10 点。两轮均完成 9600 批，位置 3686400000 µs，零欠载，峰值缓冲
500 ms，排空后为 0。优化后 PID 23217 全程不变，EOF 后 1.900 秒排空，释放后采样完整。

| 版本 | 墙钟（秒） | 单核 CPU | RSS 前 / 中 / 后（MiB） | PSS 前 / 中 / 后（MiB） |
| --- | ---: | ---: | ---: | ---: |
| 优化前 | 3686.721 | 16.801% | 256.752 / 257.441 / 255.350 | 149.813 / 150.613 / 148.457 |
| 优化后 | 3686.577 | 13.192% | 258.055 / 257.539 / 257.846 | 150.700 / 179.719 / 180.085 |

单核 CPU 下降 3.609 个百分点（相对下降 21.5%）。每版各一轮，运行时版本和系统负载
未严格控制，无法把全部差异归因于调度优化。优化后 RSS 后段比前段低 0.209 MiB，
PSS 高 29.385 MiB。第 750 至 780 秒间 RSS 与 PSS 的差值从 107.0 缩至 78.0 MiB。
第 15 至 60 分钟各 5 分钟窗口的 PSS 中位数为 179.5–182.2 MiB，未持续上升。
释放后最后一次 RSS 为 253.176 MiB，PSS 为 175.460 MiB。现有记录缺少私有页和共享页
明细，无法确定 PSS 上移原因。


## 四平台 AAC Release 长播

2026-12-18，[Redmi K70 Pro / Android 16](../tool/m6/results/2026-12-18/android-soak/)
和 [iPhone 12 mini / iOS 27.3 (24C69)](../tool/m6/results/2026-12-18/ios-soak/)
使用独立 arm64 Release 测试包冷启动，无 VM 采样驱动。与同日
[修复后 macOS](../tool/m6/results/2026-12-18/mac-drain/)和
[Windows NUC](../tool/m6/results/2026-12-18/)的记录用同一脚本复算。
四者均为 24 kHz 单声道 AAC-LC，9600 批共 3686.4 秒，输入容量 8192 字节，
最终位置 3686400000 µs，缓冲峰值 500 ms、完成时 0，起播后至 EOF 前未记录欠载。

| 平台 | 墙钟（秒） | 单核 CPU | 进程内存指标 | 前 / 中 / 后段中位数（MiB） | 后段减前段（MiB） |
| --- | ---: | ---: | --- | ---: | ---: |
| iOS | 3686.756 | 6.135% | RSS | 45.422 / 44.156 / 43.969 | −1.453 |
| Android | 3686.721 | 16.801% | RSS | 256.752 / 257.441 / 255.350 | −1.402 |
| Android | 同上 | 同上 | PSS | 149.813 / 150.613 / 148.457 | −1.356 |
| macOS | 3687.264 | 5.105% | RSS | 116.172 / 116.172 / 116.219 | +0.047 |
| Windows | 3686.445 | 7.244% | 工作集 | 36.555 / 37.250 / 37.266 | +0.711 |

每平台每 30 秒采样，共 125 点，取第 5 至 60 分钟的 110 点，前中后各 10 点。
iOS PID 6108 未变，EOF 后 1.912 秒排空。稳态 RSS 范围 43.922–45.438 MiB，未见持续增长，
释放后末次 RSS 43.969 MiB。

Android PID 692 未变，EOF 后 1.888 秒排空，释放后末次 RSS 256.641 MiB、PSS 150.211 MiB。
稳态 RSS 范围 245.547–268.629 MiB、PSS 138.790–161.635 MiB，呈反复升降，
未见持续增长。USB 中途断开，手机本地写入未中断，重连后取回并校验完整日志。
Android 既有 Debug 长播的 PSS 增长未在本轮 Release 重现，构建模式、输入与采样方法均有差异。

iOS、Android 和 macOS 使用每批 99 字节的静音样本及相同预送限制，Windows 使用每批 2882 字节的
有声样本及 VB-CABLE。移动端进程内采样，桌面外部采样。CPU 包含宿主与采样开销，设备、
输出和系统内存口径不同，仅比较各自趋势，不据此推断插件分配量或系统效率。
复跑见 [移动端步骤](../tool/m6/README.md#android-与-ios-真机-release-长播)。

Android 首次构建所用镜像缺少 Flutter Release 依赖，切换到官方源后又发现 --no-pub 沿用了
含 integration_test 的注册表，恢复插件自动生成后构建成功。USB 安装前两次被系统取消，
机主确认弹窗后安装成功。常规 Release 另行构建并核对默认包名和 MainActivity。

## Apple 长播回收复测

2026-12-18，macOS 27.3 arm64 Release。与[修复前](../tool/m6/results/2026-12-18/mac-paced/)使用同一台 Mac、
同一内置输出、同一 24 kHz 单声道静音 AAC、预送策略及采样窗口。
[修复后原始数据](../tool/m6/results/2026-12-18/mac-drain/)包含播放事件、进程采样和 vmmap 摘录。
按 [M6 步骤](../tool/m6/README.md#macos-长播与回调诊断)在新目录复跑。

| 指标 | 修复前 | 修复后 |
| --- | ---: | ---: |
| MALLOC 已分配，5 / 30 / 59 分钟（MiB） | 21.9 / 72.2 / 127.8 | 10.4 / 10.4 / 10.5 |
| 物理占用，5 / 30 / 59 分钟（MiB） | 54.8 / 111.4 / 174.2 | 42.3 / 42.5 / 42.4 |
| 释放后已分配 / 物理占用（MiB） | 10.2 / 52.5 | 9.8 / 42.3 |
| RSS 前 / 中 / 后段中位数（MiB） | 138.016 / 191.562 / 245.930 | 116.172 / 116.172 / 116.219 |
| 进程平均 CPU（单核） | 10.558% | 5.105% |
| EOF 至完成（秒） | 1.779 | 1.892 |

修复后 PID 41452，共 125 点，稳态 110 点。9600 批最终位置 3686400000 µs，墙钟 3687.264 秒，
最大缓冲 500 ms，完成时为零，未记录起播后至 EOF 前的欠载。稳态 RSS 前后相差 0.047 MiB，
未再观察到此前的持续增长。每个版本各一次长播，CPU 差异仅作本机观察。

[共享输出层](decisions/0003-pcm-output.md)在渲染后归还容量，非空流只在流尾请求一次播放完成通知。
进度可能领先实际听感，completed 仍等待系统播放确认。新增欠载后 EOF 回归，验证节点重新启动、
排空不挂起且静音帧不计入内容位置。macOS all_test 通过 53 项，另 1 项仅适用 Android。
iPhone 17 模拟器（iOS 27.2）通过 pcm_test 全部 8 项。真机长播见[四平台对比](#四平台-aac-release-长播)。

## 长播扩展与回收策略

2026-12-18。见 [复跑步骤](../tool/m6/README.md)和[原始记录](../tool/m6/results/2026-12-18/)。
CPU 以一个逻辑核为 100%，欠载按起播后至 EOF 前的 buffering 事件统计。

### NUC 多格式与反复开流

Windows 11 Release 使用默认 VB-CABLE，同一进程先轮换 MP3、ADTS、Ogg Opus 开流 300 次，
暂停后分别执行 150 次 stop 和 150 次直接 dispose。随后顺序播放三条长流，最高解码缓冲 500 ms。
[每段](../tool/m6/results/2026-12-18/win-matrix/)去掉首尾各 60 秒，剩余 36 点，前后各取 10 点中位数。

| 格式 | 最终位置（秒） | 欠载 | 平均 CPU | 私有字节（MiB） | 句柄 |
| --- | ---: | ---: | ---: | ---: | ---: |
| MP3 | 1200.026 | 0 | 7.23% | 24.535 → 24.531 | 414.5 → 414 |
| Ogg Opus | 1200.000 | 0 | 9.92% | 24.805 → 25.059 | 398 → 398 |
| 裸 Opus | 1200.000 | 0 | 10.08% | 22.875 → 23.375 | 394 → 394 |

MP3 共 50002 帧，按每帧 576 个采样、24 kHz 计为 1200.048 秒，差值 22 ms 在起始一帧裁剪容差内。
全部释放后剩 366 个句柄。长流窗口未见明显累积，开流阶段仅约 35 秒，采样不足以推断逐次释放趋势。

### WinMM 事件通知实验

原版 5 ms 轮询与 CALLBACK_EVENT 初版各跑 8 组 Profile，均无欠载。
整批 ADTS 的 CPU 从 12.28–22.64% 变为 22.55–27.88%，四类输入未见一致收益。
同进程 AOT 另做交错测试，每种策略各 4 次，下表为中位数。每行仅对比同轮的两种策略。

| 实验 | 轮询回收调用次数 | 事件回收调用次数 | 轮询 CPU | 事件 CPU |
| --- | ---: | ---: | ---: | ---: |
| 初版 win-output | 804 | 1215.5 | 7.51% | 6.51% |
| 先回收再补帧 win-refill | 805 | 646 | 4.17% | 5.38% |

初版在解码缓冲满时还会触发 1 ms 重试。调整顺序后事件版少调用约 20%，CPU 却更高。
保留生产轮询逻辑，[实验补丁](../tool/m6/results/2026-12-18/win-event.patch)仅供复现。

### macOS 小时级 Release

内置扬声器采用静音 AAC，每批 99 字节，采样率、帧数和批数与 Windows 一致。
[首次运行](../tool/m6/results/2026-12-18/mac-unpaced/)写完 9600 批时尚余约 31 秒音频，
超过 15 秒 EOF 排空时限。原因是 8192 字节的输入队列可容纳约 31.8 秒静音数据。
测试入口改为按播放位置限制预送，保留原超时。

[第二轮](../tool/m6/results/2026-12-18/mac-paced/)播放 3686.4 秒，墙钟 3687.025 秒，
EOF 后 1.779 秒排空，欠载 0，最高缓冲 500 ms。125 次采样中稳态 110 次，平均 CPU 10.56%。
RSS 前、中、后段中位数为 138.016、191.562、245.930 MiB，释放后末次采样仍为 254.516 MiB。
输入大小、预送、硬件和内存指标不同，不能据此给平台性能排名。

| vmmap（MiB） | 5 分钟 | 30 分钟 | 59 分钟 | 释放后 |
| --- | ---: | ---: | ---: | ---: |
| Physical footprint | 54.8 | 111.4 | 174.2 | 52.5 |
| MALLOC 已分配 | 21.9 | 72.2 | 127.8 | 10.2 |

播放通过，流内内存稳定性未通过。释放后已分配量明显下降，尚不能判定永久泄漏。
[独立 Swift 探针](../tool/m6/PlaybackCallbackProbe.swift)调度 4200 个静音缓冲，
在第 5、54、64 秒（最后一点已停止）测得 .dataPlayedBack 已分配量为 1433、3090、938 KiB，
.dataRendered 为 1281、1281、874 KiB。第 54 秒 dispatch_source_t 分别为 3793 和 115 个，
见[诊断摘录](../tool/m6/results/2026-12-18/mac-unpaced/diagnostics.txt)。
回调可能贡献部分增长，尚未解释全部差额。渲染完成早于实际播放完成，不能直接替换 EOF 判定。

## Windows 长播与性能

2026-12-18，NUC i7-10710U，Windows 11 x64 build 26200，Flutter 3.47.5 / Dart 3.13.4，
默认输出为 VB-CABLE。复跑命令见 [M6](../tool/m6/README.md#windows-长播和性能对照)。

### Release 连续播放

独立进程冷启动，未连接 VM 采样驱动。重用 Android 小时测试的 24 kHz 单声道 ADTS，
9600 批 × 9 包 × 1024 帧，输入容量 8192 字节。最终位置 3686400000 µs，墙钟 3686.445 秒，
播放后至 EOF 前观测到 0 次 buffering，解码缓冲最高 500 ms，排空后为零。
[播放记录](../tool/m6/results/2026-12-18/playback.jsonl)包含排空、释放、35 秒后结束三阶段。
采样脚本初次启动因输出路径参数为空而未拉起播放进程。修正后的一次完整运行中，
[资源采样](../tool/m6/results/2026-12-18/resources.jsonl)每 30 秒一次，共 125 次，PID 10044 未变。

采样器第 5 至 60 分钟内共 110 个样本，进程 CPU 平均占一个逻辑核的 7.24%。
前、中、后各取 10 点中位数，最后一列为释放后的单点值。

| 进程指标 | 稳态范围 | 前段 | 中段 | 后段 | 释放后 |
| --- | ---: | ---: | ---: | ---: | ---: |
| 工作集 MiB | 36.46–37.28 | 36.55 | 37.25 | 37.27 | 36.13 |
| 私有字节 MiB | 22.32–24.13 | 22.49 | 23.13 | 23.13 | 21.84 |
| 线程 | 14–18 | 14.5 | 14 | 14 | 14 |
| 句柄 | 407–408 | 407 | 407 | 407 | 353 |

前后窗口工作集增加 0.71 MiB，私有字节增加 0.64 MiB，中后段趋稳，未见线程或句柄累积。
Android 16 历史 Debug 同负载也精确排空，PSS 增加约 57.1 MiB，后续 Profile 另有 Timeline
元数据增长的归因证据。两次运行模式、分配器、系统指标不同，不能用 PSS 和 Windows 工作集
直接计算平台差距。iOS 和 macOS 静音样本见[四平台对比](#四平台-aac-release-长播)。
结论限于单条 AAC 流和本设备，未覆盖多次重开、其他编码或系统音频服务的分配。

### Profile 与三平台历史对照

[Windows 原始报告](../tool/m6/results/2026-12-18/windows-performance.json)及
[三平台 M6 优化版记录](../tool/m6/results/2026-09-30/)均通过 performance_report.py 校验。
Windows 系统查询为 Windows 11 专业版，Dart 的 osVersion 字符串保留原值 Windows 10 Pro，
build 26200。首次编译 Profile 时第三方 Opus 源码有 C4244 转换警告。

各平台关闭 Timeline，预热 4 批，每组 32 批、12.288 秒，两轮反向执行，表中为两轮范围。
Windows 8 组全部精确完成，最大缓冲不超过 500 ms，起播后至 EOF 前未观察到欠载。
进程 CPU 按一个逻辑核为 100% 计算。对照设备为 Android 16 真机、iPhone 12 和 arm64 Mac，
沿用 2026-09-30 的测量，三平台本次未重跑。设备、输出路径和插件版本不同，不能归因于 OS 或单一实现差异。

| 输入 | Windows CPU % | Android CPU % | iOS CPU % | macOS CPU % |
| --- | ---: | ---: | ---: | ---: |
| ADTS 17 字节 | 22.55–26.21 | 46.42–63.94 | 31.27–31.36 | 11.98–18.79 |
| ADTS 整批 | 19.63–19.79 | 30.18–30.93 | 16.27–16.59 | 5.82–13.81 |
| 裸 AAC 单包 | 13.80–17.73 | 33.91–34.11 | 17.63–17.93 | 6.35–12.39 |
| 裸 AAC 9 包 | 18.24–19.53 | 31.08–31.34 | 16.34–16.37 | 11.56–11.63 |

| Windows 输入 | 写入次数 | 首次 playing 事件 ms | 写入 p99 ms | EOF 排空 ms |
| --- | ---: | ---: | ---: | ---: |
| ADTS 17 字节 | 5440 | 24.33–24.67 | 47.76–48.80 | 1662.81–1665.40 |
| ADTS 整批 | 32 | 22.27–22.53 | 405.33–409.11 | 1658.22–1684.17 |
| 裸 AAC 单包 | 288 | 20.98–22.46 | 97.00–100.33 | 1670.84–1683.22 |
| 裸 AAC 9 包 | 32 | 22.12–22.94 | 408.61–409.91 | 1670.95–1673.66 |

Windows 首次 playing 在 20.98–24.67 ms，接近 macOS 的 19.12–21.90 ms。
iOS 为 49.06–68.38 ms，Android 为 97.62–160.59 ms。该值为首次写入到应用收到事件，
未测声学延迟。ADTS 已有整批数据时避免主动拆成 17 字节，整批为 2882 字节。
写入等待包含背压，整批和 9 包组的 p99 等于当轮最大值。裸包批量增大未呈现稳定 CPU 收益。
长播 Release 与 Profile 测试宿主、取样和写入方式不同，不将两者 CPU 差值解释为优化收益。

## Windows parity

2026-12-18，NUC Windows 11 25H2 x64，Flutter 3.47.5，VS 2022，VB-CABLE。
本地静态分析通过，按下方 PCM 说明加载测试库后 58 项通过。NUC 的 Windows 包 18 项通过。
在仓库根目录和 example 中依次运行：

```sh
flutter test packages/stream_audio_windows/test
cd example
flutter test integration_test/windows_all_test.dart -d windows -r expanded
flutter test integration_test/windows_decode_test.dart -d windows -r expanded
flutter build windows
```

- [播放器回归](../example/integration_test/windows_all_test.dart) 37 项通过。验证能力查询、
  独立生命周期、调用后立即改写输入及六种输入路径的播放行为。MiMo 49.92 秒与
  Gemini 48.40 秒长流均排空至预期位置，短流抖动后恢复，覆盖 MiMo 三次断供及截断重开。
- [解码内容与可靠性](../example/integration_test/windows_decode_test.dart) 30 项通过。
  Windows 测试在真实 waveOut 提交点统计帧数、峰值及 PCM 哈希，比较同设备同实现的不同切块
  与裸包批次。另测 Ogg 残尾和独立文件、8 秒语音中途断供 2.5 秒、连续 60 次 AAC 排空及
  双播放器独立取消。MP3 / ADTS 保留明确的截断错误。与 VB-CABLE 回录的测量点不同。
- Debug 和 Release 构建通过。独立 AOT 探针搭配 Release DLL，在 VB-CABLE 上验证单、双声道
  PCM 均完成 100 ms。另用 FFmpeg 生成 440 Hz 测试音，对单声道 AAC-LC 的全部 12 个索引频率
  （8000、11025、12000、16000、22050、24000、32000、44100、48000、64000、88200、96000 Hz）
  分别按 31 字节切分 ADTS 和逐包去头加 ASC 播放。24 次位置均等于包数 × 1024 帧折算的微秒值。
  双声道 MPEG-1/2 Layer III 的 16、22.05、24、32、44.1、48 kHz 样本均完成播放。
  采样率探针在 NUC 工作目录独立执行，检查播放完成和位置，不逐档回录频谱。
- 上述两个集成入口分别执行。Windows 上的 `all_test.dart` 组合两组，移动端和 macOS 继续走
  原有通道测试。Windows 使用独立 isolate 转交音频数据，不使用其他平台的原生票据或通道协议。
- Windows 包用替身注入 playing、paused、buffering、draining 四状态失效；
  [C++ 事件测试](../packages/stream_audio_windows/test/route_test.cpp) 用 MSVC 编译通过并执行，
  覆盖端点和角色过滤、首个原因保留、设备失效及六种会话断开原因。
- [默认输出切换专项](../example/integration_test/windows_route_test.dart) 1 项通过。暂停中写满缓冲后，
  将 Windows 默认播放从 VB-CABLE 普通端点切至 CABLE In 16 Ch。等待写入和旧流均报
  `routeChanged`，缓冲归零，同一 player 在新端点完成 100 ms PCM。恢复后逐一核对
  eConsole、eMultimedia、eCommunications 三个默认角色。操作步骤见 [M10](../tool/m10/README.md)。
  未触发真实独占抢占、系统音频服务重启、物理拔插或蓝牙切换。未复跑其他平台设备测试。

## Windows Opus

2026-12-18，NUC Windows 11 x64，工具链及虚拟声卡同下方 PCM 记录。
macOS 静态分析通过，按 PCM 一节加载测试库后 52 项测试通过。Windows 包 12 项、
[Opus 集成](../example/integration_test/windows_opus_test.dart) 11 项、MP3 / AAC 回归 8 项、PCM 回归 7 项通过。
另在 NUC 上用临时界面测试分别选择 Ogg Opus 和 Opus packets，点击 Play，均显示 `completed · 300 ms`。
示例 Release 构建成功，Debug 用于集成测试。首次编译第三方源码时 MSVC 报 C4244 数值转换警告。
对照随包清单校验了 libopus、libogg、opusfile 共 293 个上游文件的 SHA-256。

```sh
flutter test packages/stream_audio_windows/test
cd example
flutter build windows
flutter test integration_test/windows_opus_test.dart -d windows
flutter test integration_test/windows_compressed_test.dart -d windows
flutter test integration_test/pcm_test.dart -d windows
```

- 经公共 API 验证 Ogg 单双声道、mapping family 0/1、跨页切块与首尾裁剪。8 秒语音用
  8192 字节输入环验证 EOF 前播放、断供和恢复。暂停时测试写满后停止、等待头部和输出槽时取消。
- 裸包按 1、4、64 的批量上限写入，验证单双声道时长、2.5 ms 和 120 ms 包经 40 ms
  解码缓冲排空。另测错误包与链式 Ogg 失败后重开、空 Ogg 和暂停后恢复至完成。

NUC 专项回录使用独立 AOT 探针、同一播放 worker 和 Release 的 `stream_audio_opus.dll`，
按下方 MP3 / AAC 的方法从 VB-CABLE 采样并检查频点。Ogg 每次送 31 字节，裸包逐包发送。
仓库双声道 Ogg 的两路都是 660 Hz，回录改用 FFmpeg 的 libopus 编码 300 ms 双声道
48 kHz 正弦波（左 440 Hz、右 660 Hz，各振幅 0.09）。其余三组用仓库夹具。
单声道期望两路均为 440 Hz。下表单位为 s16 振幅，非目标取两声道较大值。

| 输入 | 播放位置（ms） | 左侧目标峰值 | 右侧目标峰值 | 非目标峰值 |
| --- | ---: | ---: | ---: | ---: |
| 单声道 Ogg Opus | 300 | 4097.5 | 4097.5 | 125.0 |
| 单声道裸 Opus | 300 | 3003.5 | 3003.5 | 117.2 |
| 双声道 Ogg Opus | 300 | 2948.3 | 2962.1 | 155.7 |
| 双声道裸 Opus | 300 | 3015.9 | 3015.8 | 148.9 |

首组峰值窗口距开始采集 7050 ms，包含启动探针进程等耗时，未单独测量起播延迟。
集成命令不含专项回录。本次未验证物理声卡、设备切换或其他 Windows 版本。

## Windows MP3 AAC

2026-12-18，沿用下方 Windows 11 x64 和 VB-CABLE 环境。macOS 静态分析通过，
按 PCM 一节的方式加载 M8 测试库后 51 项测试通过。NUC 上 Windows 包 11 项、
[压缩音频集成](../example/integration_test/windows_compressed_test.dart) 8 项、
PCM 回归 7 项通过。Windows 直接使用 Dart 插件与 FFI，压缩集成通过公共播放器调用，
不依赖其他平台专用的 MethodChannel 诊断计数器。

```sh
flutter pub get
flutter test packages/stream_audio_windows/test
cd example
flutter test integration_test/windows_compressed_test.dart -d windows
flutter test integration_test/pcm_test.dart -d windows
flutter build windows
```

- 直接探测 MFT 时，MFAudioFormat_AAC 将 24 kHz 单声道协商为 48 kHz 双声道，
  按原格式设置输出收到 0xC00D36B4。改用 MEDIASUBTYPE_RAW_AAC1 和两字节 ASC 后，
  两种 AAC 样本均保留原采样率、声道数。最后 1024 帧在 drain 后才返回。
- 整批与跨帧切块比较播放位置，断供后要求在 EOF 前恢复。ADTS 与裸包比较位置，
  另按包数断言完整时长。连续输入测试用 8192 字节输入容量、80 ms 解码容量，
  从首个单字节开始跨帧写满批次，63 个 AAC 包共 2688 ms。另测暂停取消、残帧失败和重开。
- 用独立 AOT 探针调用同一输出 worker 和 Release 解码 DLL，字节流每次 31 字节，
  裸 AAC 从同一 ADTS 样本去头后逐包写入。回录使用下方 PCM 的 waveIn 采样和频点测量方法。
  单声道要求左右两路均有 440 Hz，双声道要求左 440 Hz、右 660 Hz。目标频点峰值须大于
  500，非目标频点小于 500。该探针是 NUC 工作目录内的专项验证，以上集成命令不包含回录。
  MP3 位置表示系统解码输出，未做 gapless 裁剪。未覆盖物理声卡、其他系统版本和长时间资源稳定性。

最终回录结果如下。峰值为 s16 振幅，非目标列取两路中的较大值。

| 输入 | 播放位置（ms） | 左侧目标峰值 | 右侧目标峰值 | 非目标峰值 |
| --- | ---: | ---: | ---: | ---: |
| 24 kHz 单声道 MP3 | 338 | 3890.4 | 3890.4 | 94.6 |
| 24 kHz 单声道 ADTS | 384 | 4187.3 | 4187.3 | 107.2 |
| 24 kHz 单声道裸 AAC | 384 | 4188.7 | 4188.7 | 113.4 |
| 48 kHz 双声道 MP3 | 325 | 3115.4 | 3113.1 | 115.3 |
| 48 kHz 双声道 ADTS | 341.333 | 3298.7 | 3460.6 | 121.4 |
| 48 kHz 双声道裸 AAC | 341.333 | 3335.1 | 3466.6 | 104.9 |

首个单声道 MP3 回录的峰值窗口在启动采集约 5.16 秒后，包含探针进程启动等时间。
这次测量没有分离进程启动、解码器初始化和首帧延迟，不能据此给出起播性能结论。

## Windows PCM

2026-12-17，Flutter 3.47.5 / Dart 3.13.4。macOS 上静态分析通过。
运行 `python3 tool/m8/check_data.py` 后设置
`STREAM_AUDIO_DATA_TEST_LIBRARY=$PWD/build/validation/m8/libdata.dylib`，
执行 `flutter test packages/stream_audio_windows/test packages/stream_audio/test packages/stream_audio_platform_interface/test`，
共 47 项通过，无跳过。Windows 包 7 项覆盖输出替身下的跨帧、环形回绕、背压解除与取消、
欠载水位、EOF、暂停停滞、写入与关闭失败，以及真实 isolate 拒绝压缩格式。

NUC Windows 11 25H2 x64，安装虚拟声卡前，SSH 会话中 Audiosrv 正在运行，无音频端点。
运行 [probe.dart](../packages/stream_audio_windows/tool/probe.dart)，真实 worker 探测到零台 waveOut 设备。
24 kHz 单声道、双声道打开均返回 MMRESULT 2（nativeFailure），随后 dispose 正常退出。

安装 VB-CABLE Pack 46 后，WinMM 可枚举输出端点。相同探测脚本在独立 Dart 和
Flutter 自带 Dart 上均报告单声道、双声道各 100 ms。使用 Flutter 3.47.5、
Visual Studio Community 2022 17.14.47、MSVC 14.44、Windows SDK 10.0.26100.0，
`flutter doctor -v` 的 Windows 和 Visual Studio 检查通过，Windows 包的 7 项测试在 NUC 上通过。
示例 Windows x64 Release 和 Debug 均构建成功。使用 VB-CABLE 执行
[PCM 集成测试](../example/integration_test/pcm_test.dart)，7 项全部通过，覆盖任意切块和精确排空、
暂停空流与短尾、残帧失败后重开、满队列取消、欠载与多实例、容量边界、快速停止重开。

另用一次性回录脚本将探测脚本的静音替换为振幅 2000 的正弦波，保留首字节切块、
暂停开流、EOF 和恢复操作。通过 waveIn 只读取 VB-CABLE 的 CABLE Output，
以 48 kHz 双声道 s16le 采样，用 50 ms 窗口、10 ms 步长测量各频点的峰值振幅。

| 24 kHz 输入 | 回录左声道 | 回录右声道 |
| --- | ---: | ---: |
| 单声道 440 Hz | 1963.4 | 1963.4 |
| 双声道左侧 880 Hz | 1998.7 | 36.8 |
| 双声道右侧 1320 Hz | 48.5 | 1997.4 |

目标声道峰值均超过 100，非目标声道均低于 80。回录确认测试音及声道映射，
不覆盖物理扬声器听感、硬件延迟、设备拔插或切换。

具备 Flutter Windows 工具链及输出设备后，从仓库根目录运行：

```sh
flutter pub get
cd example
flutter build windows
dart compile exe ../packages/stream_audio_windows/tool/probe.dart -o build/windows/x64/runner/Release/pcm_probe.exe
build/windows/x64/runner/Release/pcm_probe.exe
flutter test integration_test/pcm_test.dart -d windows
```

接入路由监听后，探测程序需要与 `stream_audio_route.dll` 同目录。探测脚本使用 100 ms 静音，只有两种声道均报告 100 ms 才算通过输出路径。
无设备时脚本只检查错误处理。听感另用示例中的 PCM 测试音验证。

## 当前阶段

M0 只检查依赖、格式、静态分析和工程结构，不写镜像实现的占位测试。
原生构建能验证注册与打包，不能证明播放正确。后续真实功能必须有对应测试。

M1 技术评估记录（2026-09-29，基于 `9297339`）：

- `bash tool/m1_interop/run.sh` 完整复跑通过：Swift 字节调用、Kotlin 2.4 JNI
  字节/空值调用、Pigeon FFI 生成及 Swift 编译。固定版本与环境见
  [0001 决策记录](decisions/0001-native-foundations.md)。
- 发布包 audio_stream_player 1.1.0 的 12 项 Dart mock 通道测试通过。
- 仓库 `flutter analyze` 与 `git diff --check` 通过。
- 均不包含真实播放、Android ART、iOS 运行或三平台 release 验证。

## M1 公共契约与宿主验证（2026-09-29）

本轮基于初始化提交 `9297339` 的工作区变更。Flutter 3.47.5、Dart 3.13.4、
Xcode 27.0 (27A266a)、Swift 6.4；Android AGP 9.1.0 / Kotlin 2.4.0 / Gradle 9.3.1。
测试代码与命令可复跑；完整本机日志在根目录 `build/validation/`（不入 Git）。

| 检查 | 结果 | 日志 |
| --- | --- | --- |
| Dart 公共契约 + 通道 | 30 项通过 | dart-tests.log |
| macOS release | 通过 | macos-release-final.log |
| iOS release --no-codesign | 通过，未签名产物不是设备验证 | ios-release-final.log |
| Android release APK | 通过，使用模板 debug key 签名，不是发布配置 | android-release-final.log |
| macOS 本机集成 | 2 项通过，macOS 27 arm64 | macos-integration.log |
| iOS 模拟器集成 | 2 项通过，iPhone 17e / iOS 27 | ios-integration.log |
| macOS XCTest | 1 项通过，engine 释放连带清理插件 | macos-native-tests.log |
| iOS XCTest | 1 项通过，detach 后 ID 失效且不能再创建 | ios-native-tests-final.log |
| Android JVM 原生测试 | 2 项通过，mock messenger 验证真实插件清理 | android-unit.log |
| Android 真机集成 | 2 项通过，debug；型号 23117RK66C / Android 16 API 36 | android-device-integration-final.log |
| Android 隔离模拟器 | 未启动成功；Emulator 37.1.11 + API 36.1 arm64，offline | android-emulator-hvf.log |

Dart 场景包括：输入复制、ASC/packet 边界、超大/并发写入拒绝、暂停满队列停止、
销毁取消、停止确认后再开流、旧代次回调、互斥终态、EOF 与 done 区分、
开流中销毁、恢复播放的事件/应答竞争、事件 ready/超时清理与协议错误。
Dart 测试使用平台替身，不声称已经验证 native 音频缓冲或实际出声。

宿主集成每次创建两个独立实例，验证 unsupportedFormat 路径、销毁隔离，
再做 30 轮 create/dispose；另验证协议版本和 disposed ID。原生 XCTest/JVM
验证通道资源清理，尚不涉及 AudioEngine/AudioTrack/decoder。

### 复跑命令

根目录：

```sh
flutter analyze
flutter test packages/stream_audio/test packages/stream_audio_platform_interface/test
```

example 目录中逐个执行（不要并发运行各平台 Flutter 构建/测试）：

```sh
flutter build macos --release
flutter build ios --release --no-codesign
flutter build apk --release
flutter test integration_test/lifecycle_test.dart -d macos
flutter test integration_test/lifecycle_test.dart -d <ios-simulator-id>
flutter test integration_test/lifecycle_test.dart -d <android-device-id>
./android/gradlew -p android :stream_audio_android:testDebugUnitTest
xcodebuild test -workspace macos/Runner.xcworkspace -scheme Runner \
  -destination 'platform=macOS,arch=arm64' -only-testing:RunnerTests FLUTTER_TARGET=lib/main.dart
xcodebuild test -workspace ios/Runner.xcworkspace -scheme Runner \
  -destination 'platform=iOS Simulator,id=<simulator-id>' \
  -parallel-testing-enabled NO -only-testing:RunnerTests FLUTTER_TARGET=lib/main.dart
```

Android CLI 原为禁用，本轮命令临时启用并在退出恢复。若使用的镜像缺少该引擎版本，
对 Flutter **和 Gradle** 命令设置 `FLUTTER_STORAGE_BASE_URL=https://storage.googleapis.com`；
不能只对 APK 构建设置而让 JVM 测试继续访问缺失的镜像 Maven 产物。

集成测试会留下已删除的临时 Dart 入口，XCTest 显式指定 lib/main.dart。iOS XCTest
使用默认模拟器签名并禁止并行克隆；测试引擎必须先 run 再注册插件。
这些是本次复跑修复后的方式，失败尝试不计为通过。

Android 真机首次安装返回 INSTALL_FAILED_USER_RESTRICTED（android-integration.log）。
用户随后授权使用真机，重新安装成功，2 项生命周期集成测试通过；未修改设备安全策略。
隔离 AVD 的 -accel-check 报 Hypervisor 可用，但实际启动仍报告 hvf 未启用和
mprotect Permission denied，显式加速/宿主 GPU 重试也未能上线。
模拟器失败保留为历史记录；Android 真机验证已补齐最后一项，M1 完成验收。

部署目标选择 iOS 15 / macOS 12 / Android 24；最低 OS 实机没有验证。
Apple 本轮只验证 SPM；CocoaPods、iOS 真机、所有音频播放、
性能及音频系统资源压力测试仍未验证。

## M2 PCM 验证（2026-09-29，基于 a05b7d8）

本轮在 M1 提交上增加真实 PCM 输出；日志仍位于本机 build/validation/。

| 检查 | 当前结果 | 日志 |
| --- | --- | --- |
| Dart 契约 | 30 项通过 | m2-dart-final.log |
| 静态分析 | 通过 | m2-analyze-final.log |
| macOS 本机 | 9 项集成通过 | m2-macos-final.log |
| iOS 27 模拟器 | 9 项集成通过 | m2-ios-final.log |
| Android 16 真机初测 | 4 项通过、1 项失败，发现容量换算错误 | m2-android-pcm-retry.log |
| Android 修复版 | 9 项全部通过，23117RK66C / Android 16 API 36，debug | m2-android-device-verified.log |
| macOS release | 通过，39.0 MB | m2-macos-release.log |
| iOS release | 通过，未签名，14.5 MB | m2-ios-release.log |
| Android release | 通过，模板 debug key，44.7 MB | m2-android-release.log |
| Android JVM | 3 项通过，含容量换算回归 | m2-android-unit.log |

9 项集成 = 2 项原生句柄生命周期 + 7 项 PCM 场景。测试使用原创 440 Hz fixture：
24 kHz，mono/stereo，s16le interleaved，最大振幅 2000，首尾 120 帧淡入淡出；
生成源 example/lib/fixtures/pcm_tone.dart。随机切块种子 42；含 1 字节和容量大小块。
可从根目录运行 `dart run example/tool/generate_pcm_fixture.dart` 导出 6000 帧 raw PCM：

- mono（12000 字节）SHA256：`b77a302a435c6ffafad820908815766b84b8b709656e529df2844198364a6965`
- stereo（24000 字节）SHA256：`3af8c3caf65b1d09b8cd10a59560a60c05c4df02a3208633d5de97f5dd680442`

精确断言内容帧数和终态，暂停 200 ms 验证 EOF 不抢先完成，650 ms 断供后恢复；
暂停满队列要求 position=0、buffered=200 ms、第三个写入等待且可被 stop/dispose 取消。
另做 10 轮快速停止/再开流，验证旧 handle 不影响新流。

Android 初测容量单位错误已修复；JVM 回归明确断言 24 kHz × 100 ms = 2400 帧。
修复版本已在 Android 16 真机安装并完整重跑，9 项全部通过，补齐 M2 当前验收。
此前安装被拒绝的尝试仍保存在 m2-android-final.log，不计为运行结果。

复跑：在 example 串行执行 `flutter test integration_test/all_test.dart -d <device-id>`。
此统一入口只需每平台安装一次；不要同时再扫描目录运行其被导入的独立测试文件。
release 与 JVM 命令沿用上节；最终构建日志分别为 m2-macos-release.log、
m2-ios-release.log、m2-android-release.log，JVM 日志为 m2-android-unit.log。

系统输出判定与容量边界见 [0003](decisions/0003-pcm-output.md)。
测试不包含声学回环、逐样本录音对比、最低版本设备或长时间内存测量。

## M3 压缩流验证（2026-09-29，基于 91dfad2）

| 检查 | 结果 | 日志（build/validation） |
| --- | --- | --- |
| Dart 契约 | 30 项通过 | m3-dart-final.log |
| 静态分析 | 通过 | m3-analyze-final.log |
| Swift 分帧 | 7 种切块同 packets、截断拒绝、跨容量 ID3 通过 | m3-swift-framer.log |
| Android JVM | 7 项通过，含格式变化拒绝 | m3-android-unit-final.log |
| macOS / iOS 模拟器 | 最终各 18 项集成通过 | m3-macos-final.log / m3-ios-final.log |
| Android 16 真机初测 | 5 项 mono 压缩格式通过 | m3-android-retry.log |
| Android 最终扩展测试 | 18 项全部通过，23117RK66C / Android 16 API 36，debug；含双声道及输入槽预算 | m3-android-device-verified.log |
| macOS release | 通过，40.2 MB | m3-macos-release.log |
| iOS release | 通过，未签名，15.1 MB | m3-ios-release.log |
| Android release | 通过，模板 debug key，46.1 MB | m3-android-release.log |

Android 最终测试版已成功安装并通过全部测试，补齐 M3 当前验收。此前安装被拒绝的
日志 m3-android-all.log 保留为历史记录，不计为运行结果。

18 项为 9 项既有回归 + 9 项压缩流测试。四种 fixture 各比较整块、单字节与固定
种子 42 的随机切块；同一平台原生 PCM hash/帧数/position 完全相等，容差为零。
另测截断最后一字节、非法同步字、暂停空 EOF、满队列取消及 decoded 内容上限。
未将 PCM bytes 回传 Dart；测试读取 native 的帧数、FNV-1a hash 与 peak 诊断。

| fixture | 解码帧数 | Apple hash | Android 最终 hash |
| --- | ---: | ---: | ---: |
| mono MP3（24 kHz） | 8640 | 3001680924 | 3525751261 |
| mono ADTS（24 kHz） | 9216 | 1198566256 | 3290405245 |
| stereo MP3（48 kHz） | 16128 | 1782426381 | 4104743597 |
| stereo ADTS（48 kHz） | 16384 | 3731515442 | 3758369825 |

跨平台系统 codec 不同，hash 不相等不作为错误；本轮不做跨 codec 波形误差认证。
源信号时长 0.3 s，mono 为 440 Hz，stereo 左 440 Hz/右 660 Hz；解码帧数包含
encoder priming/padding，未解析 gapless 元数据或裁尾，不能直接等同源的 7200/14400 帧。

生成：`sh tool/m3/generate_fixtures.sh`（FFmpeg 9.0.2；libmp3lame、AAC-LC 编码器）。
脚本与原始压缩 fixture 均入库，无第三方录音；FFmpeg 不随插件分发。

| 文件（example/assets/audio） | SHA256 |
| --- | --- |
| tone.mp3 | d4ae463914ae2d0d315a388250226cb4007d9416613efab1e37b695a0dbbea32 |
| tone.aac | 5083ea10cac98278ca79cdc0285948f8aa93d574c9e4722761a45883f661ed92 |
| tone_stereo.mp3 | 453ab5b5f5c12db2427ac798bdbf3f49c037a70e4c6fc2694683a6ae7aca8504 |
| tone_stereo.aac | 7c07e35c5e870a00e406df8bac19226e54ba5cab7eb8e5e9c214743142be3bf9 |

复跑统一入口仍为 example 中 `flutter test integration_test/all_test.dart -d <device-id>`。
独立 Swift 分帧：以 swiftc 一起编译平台包的 CompressedFramer.swift 与
`tool/m3/FramerCheck.swift`，运行时传仓库绝对路径；JVM 命令沿用上节。
支持边界、容量与 EOF 决策见 [0004](decisions/0004-compressed-streams.md)。

## 必测矩阵

每个格式在 iOS / macOS / Android 分别记录：

| 场景 | 预期 |
| --- | --- |
| 1 字节、随机切块、普通块、多帧同块 | 顺序正确，无重复丢帧 |
| 半头部、半 PCM frame、跨 chunk packet | 保留残余；结束时残缺数据报错 |
| 供数快于播放 | 队列与等待输入内存有界 |
| 短/长断供后恢复 | buffering 非终态；解码状态保留 |
| pause 时队列满，再 stop/dispose | 等待者结束，无死锁 |
| endInput 尾部/空流/暂停状态 | 语义明确；不抢先 completed |
| cancel/error/completed 交错 | 恰好一个终态，无旧回调污染 |
| 多实例/重复开流/快速销毁 | 互不覆盖，无泄漏或越界 |
| 平台中断/路由变化 | 与配置策略一致，可恢复或明确失败 |

## Fixture 与断言

提交可再生成、可再分发且无隐私数据的短 fixture；记录生成脚本、工具版本、
格式、采样率、声道、ASC、packet 长度、样本数和 SHA256。
AAC/ADTS 与 raw packets 从同一编码流导出，不把任意 chunk 当 packet。
MP3 明确 encoder delay/padding，不能用原始 PCM 长度简单断言解码长度。

分层测试：Dart 契约、native parser/decoder、native 输出生命周期、设备集成。
离线 decode 对比同源不同切块的 PCM 和样本数，说明容差。
真实播放检查 drain 和欠载恢复，不仅依赖听感。

## 性能（M6）

分别计量 Dart→native、解析重组、decoder 输入输出、PCM→系统的复制/分配。
测试单路 TTS、较高采样率立体声和多实例；记录缓冲配置。
首包到调度、首包到可验证出声分开记录；无法测实际出声就写未测。
指标包括 CPU、峰值/稳态内存、调用次数、首音延迟、停止延迟、欠载数。

## 记录格式

日期 / commit / 工具链 / 平台设备与 OS / debug 或 release /
fixture / 输入切块与到达时间 / 配置 / 结果 / 日志 / 未验证项。

## 命令入口

当前：根目录 `flutter pub get`、`flutter analyze`、格式检查。
有测试后在各包使用 `flutter test`；集成测试放 example/integration_test。
release 构建命令：在 example 运行 `flutter build macos --release`、
`flutter build ios --release --no-codesign`、`flutter build apk --release`。
未签名 iOS 构建不是设备运行验证。开发调试权限不代表播放器要求网络权限。

## M4 原始 AAC packets 验证（2026-09-29，基于 1fa3701）

新增范围见 [0005](decisions/0005-aac-packets.md)。从 M3 原创 ADTS fixture 去掉每帧
头部导出 access units，保持编码内容不变，未引入新来源音频。

| 检查 | 结果 | 日志（build/validation） |
| --- | --- | --- |
| macOS 完整集成 | 22 项通过 | m4-macos.log |
| iOS 27 模拟器完整集成 | 22 项通过 | m4-ios.log |
| Android 16 真机完整集成 | 最终22项通过，含额外批次重复 | m4-android-diagnostic.log |
| Dart 契约 | 30 项通过 | m4-dart.log |
| Kotlin/JVM | 9 项通过 | m4-android-unit.log |
| Swift ASC/packet queue | 通过 | m4-swift.log |
| 静态分析 | 通过 | m4-analyze.log |
| macOS release | 通过 | m4-macos-release.log |
| iOS release（未签名） | 通过 | m4-ios-release.log |
| Android release | 通过（模板debug key） | m4-android-release.log |

新增 4 项集成测试覆盖两种声道的 packet 批次等价性、原生协议错误、暂停 EOF 和
背压取消/重新开流。1/3/整批（上限64）写入与 ADTS 基线比较 decodedFrames、
pcmHash、positionUs，要求同平台精确相等；不把跨平台 decoder hash 当作一致性指标。

| 平台 | AAC mono 帧数 / hash | AAC stereo 帧数 / hash |
| --- | --- | --- |
| macOS / iOS | 9216 / 1198566256 | 16384 / 3731515442 |
| Android | 9216 / 3290405245 | 16384 / 3758369825 |

单声道位置384000μs；双声道341333μs。延续 M3 的 priming/padding 处理，未裁剪。
非法 ASC 覆盖截断、HE profile、960标志、显式频率和额外扩展；packet envelope 覆盖
空包、非 bytes、ADTS 前缀、单包8192上限、批次数量与聚合字节上限，以及误用 write。
这不是完整 raw AAC 语义校验；payload 损坏仍可能被系统 codec 隐藏。

原生单元检查独立覆盖队列字节预算、完整包 FIFO、1024包上限、三轮环绕与clear。
iOS 真机、最低版本、更多采样率、长时 RSS/资源和音频路由/焦点仍未在 M4 验收。

Android 执行历史：m4-android-device.log 为安装被拒绝；用户允许安装后，
m4-android-device-retry.log 跑出21通过/1超时，失败在 mono 的3包批次等待最终事件。
为超时补充最后一条原生快照，并对每种声道额外重复4轮3包写入后，
m4-android-diagnostic.log 的22项全部通过，帧数/hash均一致。该次超时未复现、
原因未定位，不能宣称已修复；作为 M5 长时/反复开流测试的已知待追踪项。
本轮没有为通过测试而增加15秒完成超时或修改 native 排空逻辑。

## M5 可靠性验证（2026-09-29，基于 c4ceae7，进行中）

代码新增输出中断/路由失效、EOF 后10秒无进度的失败机制，范围见
[0006](decisions/0006-lifecycle-reliability.md)。继续使用 external 会话策略。

| 检查 | 结果 | 日志（build/validation） |
| --- | --- | --- |
| macOS 完整集成与压力 | 24项通过 | m5-macos.log |
| Android16 真机完整集成与压力 | 24项通过 | m5-android-full.log |
| iOS27 模拟器完整集成与压力 | 24项通过 | m5-ios.log |
| Swift 停滞计时独立检查 | 通过 | m5-swift-guard.log |
| Kotlin/JVM | 12项通过，含活跃输出detach与停滞时钟 | m5-android-unit.log |
| Dart与静态分析 | 30项通过 / 无问题 | m5-dart.log / m5-analyze.log |
| 三平台 release | 全部通过；iOS未签名，Android模板debug key | m5-*-release.log |
| 实际耳机路由切换 | 待用户硬件配合 | route_test.dart |
| 实际 iOS 来电/媒体服务中断 | 未测，无 iOS 真机 | — |

新增两项自动压力测试：连续60轮同源裸 AAC 三包写入，每轮比较 ADTS 基线帧数/hash/
position；双实例中一个暂停填满后销毁，另一个连续写入80段ADTS，约30秒内容完整播放。
所有终态/写入等待均设测试超时，暂停实例销毁不影响另一实例。
Android 本轮60次连续开流未复现 M4 的偶发超时；仍不宣称根因已修复。
EOF watchdog 只能将永久挂起转为明确失败，不能当作修复或正常 completed。

Android Debug 进程采样16次、跨度约83秒：线程61–67；TOTAL PSS 291521–306312 KiB，
末次295818 KiB；TOTAL RSS 459844–483456 KiB，末次473536 KiB。未见按开流次数持续
累积线程的趋势。这是包含 Flutter VM/图形/系统 codec 的整进程短时观测，不是插件
堆用量，也不是小时级泄漏或稳态性能结论。日志 m5-android-resources.jsonl。
采样脚本只读取示例进程 meminfo/线程数，不采集手机 logcat 或其他应用内容。

手动耳机测试单独运行，不混入默认自动测试：连接耳机后在 example 执行
`flutter test integration_test/route_test.dart -d <device-id> --reporter expanded`，
看到 ROUTE TEST 提示后断开耳机，断言 routeChanged、写入解除和下一流可完成。
Android 安装仍需用户允许，不能绕过手机安全策略。

待完成：真实中断/耳机路由，最低OS与iOS真机、长时资源稳定性；M5未标记完成。

### M5 补充自动验收（同日，继续执行）

用户当前无耳机，真实断开路由测试暂不执行，不能用通知注入代替该结果。

- `tool/m5/DarwinLifecycleCheck.swift` 直接编译实际 PcmOutput，与 FlutterMacOS/
  AVFoundation 链接；10轮实际 AVAudioEngine 实例上的配置通知注入全部通过。
  验证其他 engine 的通知被忽略、本 engine 仅一个失败终态、满队列写入取消、
  close 后不再发事件，弱引用确认输出对象释放。日志 m5-darwin-lifecycle.log。
  这是 native 通知/清理验证，不是物理路由切换或 iOS 来电测试。
- Android `ReliabilityHarness` 只位于示例 app 的 debug source set，release 不包含。
  为每轮创建真实次级 FlutterEngine，挂载实际插件，暂停填满PCM/ADTS输出，随后
  destroy engine；检查等待写入取消、所有 stream-audio 线程回到基线。
  共10轮×2格式=20次销毁，全部通过；PCM峰值1线程、ADTS峰值2线程，销毁后均0。
  日志 m5-android-soak.log。未启动次级Dart isolate，不把这项表述为Dart isolate销毁验证。
- 同一APK随后继续60轮AAC和双实例回归，再执行800批AAC（约5分钟）持续播放。
  四项测试全部通过，总运行6分21秒；五分钟连续流正常drain，未触发超时或500ms缓冲上限断言。
  进程资源样本在 m5-android-soak-resources.jsonl。

补充测试入口：`flutter test integration_test/soak_test.dart -d <device-id>`。
它包含平台特有的真实engine销毁检查（Android）和持续播放，未加入日常all_test，
以避免每次普通回归都等待五分钟。

本轮资源采样70次、跨度368秒：线程60–69；TOTAL PSS 238485–300287 KiB，
末次242329 KiB；TOTAL RSS 417000–478488 KiB，末次421036 KiB。后段有明显回落。
Native Heap 表内 Heap Alloc 从中段42488 KiB到后段41868 KiB；对应原生堆PSS
29470→29220 KiB（m5-android-soak-heap-mid.txt / heap-late.txt）。本轮未见原生堆
持续累积，但这仍是Debug模式分钟级观测，不是小时级泄漏证明。

补充静态分析和格式检查通过；Android release重新构建通过，APK类表检查未包含
ReliabilityHarness（debug源码集专用）。日志 m5-followup-analyze.log、
m5-followup-format.log、m5-followup-android-release.log、m5-release-dex-packages.txt。
本轮未改动插件生产实现，仅补测试宿主、测试和记录；既有三平台24项/单元/release结果保留。

### iOS 中断/媒体服务通知验证

`notifications_test.dart` 在 iOS 27 模拟器执行8项测试全部通过
（m5-ios-notifications-retry.log）：中断开始、路由变化、媒体服务丢失与重置四类通知，
分别同时运行PCM/ADTS与MP3/裸AAC两个实例。验证中断结束不会误终止或自动恢复暂停流；
失效通知导致正确错误码、等待写入解除、每流一个终态；重复通知不重复终止；随后可重新开流。

通知经示例AppDelegate的Debug专用通道注入NSNotificationCenter，调用实际插件监听器。
这不是来电/媒体服务真的重启测试，不能推导所有真实iOS设备场景。
首轮测试入口未编译（Runner Debug没有Swift DEBUG条件）与重复MP3 ID3头的问题已修正，
不是通过放宽插件错误断言来绕过。首轮日志 m5-ios-notifications.log 保留。
用户明确本轮跳过真实耳机测试；不再把耳机配合设为继续自动验证的前置条件。

通知测试后静态分析通过，iOS未签名release构建通过，二进制未包含调试通知通道字符串。
日志m5-notifications-analyze.log、m5-notifications-ios-release.log。

### Android 一小时连续播放（用户允许安装后重试）

首轮APK安装被系统拒绝（m5-android-hour.log），没有启动播放；用户确认准备好后
重试安装成功。`soak_test.dart --plain-name 'AAC continuous'
--dart-define=SOAK_BATCHES=9600` 在 Android 16 真机通过，进程退出码0，
日志 m5-android-hour-retry.log：`61:27 +1: All tests passed!`。

9,600批×9个AAC access unit×1024样本/24,000Hz，共61分26.4秒。
每次写入5秒超时和500ms缓冲上限断言均通过；EOF后15秒内完成，最终公开position
精确为3,686,400,000µs。跨过32位有符号微秒边界后继续正常推进。
这次仅运行持续播放用例，不能把它记作重新跑过全部集成测试。

资源采样121次，跨度3,637.25秒，同一PID29051；线程57–61，末次58。
TOTAL PSS从293827增至352254 KiB（+58427 KiB，约57.1 MiB）；
TOTAL RSS从470956增至531320 KiB；Native Heap表中Heap Alloc从39336增至
77872 KiB（约38.4→76.0 MiB）。前/中/后各10个样本的平均Heap Alloc为
40497.6 / 57059.4 / 72445.5 KiB；末段出现明显阶跃，未回落到初始水平。

因此仅将长时播放/有界缓冲/完成结果标记通过，**长时内存稳定性仍未通过验收**。
这是Debug模式整进程数据，包含Flutter VM、测试宿主与系统codec；不能直接归因于插件，
也不能宣称无泄漏。后续应通过profile/release对照与分配归因定位增长来源。
数据：m5-android-hour-resources.jsonl；半程/末段完整分布：
m5-android-hour-heap-mid.txt、m5-android-hour-heap-late.txt。

已停止本次资源采样进程，确认Flutter enable-android恢复false。Debug宿主仅在
前台测试窗口设置保持亮屏，不修改手机全局设置。真实耳机按用户要求跳过。

### Android Profile 内存定位准备

用户明确将真实耳机支持/验收推到最后，先处理内存增长；不再把耳机配合设为当前前置条件。
新增 `integration_test/memory_test.dart` 和 `test_driver/memory_driver.dart`：
使用 `flutter drive --profile`（本地Flutter test命令强制Debug），两轮各2400批AAC，
首轮EOF排空且精确位置断言，次轮主动stop；dispose后音频worker回到基线，
记录播放前/播放中/结束/dispose后空闲/Java GC后的原生Heap Alloc。
Java GC仅是单独观察，不代表Dart或所有native分配已回收。

Profile构建复用示例debug目录中的ReliabilityHarness；新增resources/collectJava方法，
均为测试宿主功能，未修改插件生产逻辑。常规Release仍排除此目录。
静态分析通过（m5-memory-analyze.log），Profile与Release构建通过；APK定义类表确认
Profile有ReliabilityHarness、Release没有（m5-memory-profile-classes.txt、
m5-memory-release-classes.txt；Release构建日志m5-memory-release-build.log）。

本轮Profile安装被手机拒绝：INSTALL_FAILED_USER_RESTRICTED。Flutter三次内置尝试均失败，
测试未启动，没有Profile播放/回收/内存结论。日志m5-memory-profile.log。
已询问用户允许安装后重试，命令如下（在example目录，临时开启Android，结束恢复false）：
`flutter drive --profile -d c7a3d160 --driver=test_driver/memory_driver.dart --target=integration_test/memory_test.dart`。
约34分钟；驱动记录到build/validation/m5-memory-driver-response.json。

### Profile 重试通过与内存增长归因（同日）

用户准备允许安装后重试成功，Android 16真机PID31616运行约33分46秒。
两轮各2400批AAC：第一轮EOF完成且最终position精确921600000µs，第二轮主动stop；
所有写入5秒超时、500ms缓冲上限、dispose后worker回到基线的断言通过。
原驱动与更新后的驱动均退出0。日志m5-memory-profile-retry.log、
m5-memory-controlled-driver.log；结构化结果m5-memory-driver-response.json、
m5-memory-profile-controlled-response.json。

| 阶段 | Native allocated bytes | 音频worker |
| --- | ---: | ---: |
| 播放前空闲一分钟 | 31892352 | 0 |
| 第一轮EOF完成 | 48079440 | 2 |
| 第一轮dispose | 41727072 | 0 |
| 第一轮空闲及Java GC后 | 41835456 | 0 |
| 第二轮stop完成 | 42070752 | 0 |
| 第二轮dispose | 42029584 | 0 |
| 第二轮空闲及Java GC后 | 42028608 | 0 |

资源采样99次、跨度1990.75秒；线程47–57，末次53；PSS163323–207539 KiB、
末次199666；RSS331100–392464 KiB、末次378136。含分配采样和诊断配置切换，
不能把整轮首尾差当作单一模式下的插件增量。

**分配归因证据：**

- 第一轮后段至第二轮开始，使用Perfetto heapprofd仅采样该PID，330秒、4096字节
  采样间隔、每30秒dump。期间观察到的6MiB阶跃调用栈为
  `dart::SimpleHashMap::Resize` →
  `TimelineEventRecorderWithPerfettoSupport::AddAsyncTrackMetadataBasedOnEvent`。
  新一轮codec启动另有6MiB来自`ABuffer`/`LinearOutputBuffers`；其缓冲在dispose时回收。
- 使用本地Gradle缓存的未剥离libflutter.so符号化；Build ID
  `ee891bc9842ae223a56bddd164867b87b21d0be5` 与手机trace完全一致。
  文件m5-profile-heap.pftrace、m5-profile-heap-top.txt、m5-profile-flutter-all-symbols.txt、
  m5-profile-flutter-build-id.txt。heapprofd从运行中开始，只追踪窗口内新分配/释放；
  其net bytes不等于整个进程的live heap，不用它替代全量Heap Alloc。
- 与本地Dart SDK revision `b530c21f7de367b94fb04787bfed9d8e989d75e8` 对应的
  [Timeline源码](https://github.com/dart-lang/sdk/blob/b530c21f7de367b94fb04787bfed9d8e989d75e8/runtime/vm/timeline.cc#L1639)
  显示异步事件ID进入元数据表；普通ClearLocked只重置事件块，元数据表随recorder销毁清理。
  [Perfetto采样说明](https://perfetto.dev/docs/data-sources/native-heap-profiler)用于解释采样边界。

**运行中对照：**13:13:37 UTC关闭VM Timeline，原配置为Ring recorder，流为
Dart/Embedder/GC/Microtask，关闭后为空。音频继续播放约11分41秒直至stop。
第二轮600–1300批的约4分29秒窗口，原生分配49156416–49162224 bytes，仅增加5808 bytes。
13:18:33 UTC清空历史Timeline后下降约0.7MiB；随后1800–2300批的约3分12秒窗口为
48519504–48523344 bytes，首尾差-176 bytes。中间新驱动连接有一次约74KiB变化，
不将它误作持续增长。控制日志m5-profile-timeline-control.jsonl。

结论：本轮已定位主要增长来自VM Timeline元数据，且关闭后未继续出现原来的增长趋势；
没有证据需要通过修改插件缓冲或所有权逻辑修复此次现象。该结论不是所有设备/模式的
无泄漏保证，也不是从干净启动就关闭Timeline的一小时release内存基线。

为避免后续测试被诊断记录污染，memory_driver默认关闭Timeline并清空记录，
可用MEMORY_KEEP_TIMELINE=1保留原设置作对照。更新后的驱动已接入本次运行中进程，
执行控制分支并收取完整通过结果；未另行重跑一轮从启动即关闭Timeline的长测。
新增flutter_driver为显式开发依赖，静态分析与格式检查通过；未改插件生产代码。
复现入口见tool/m5/README.md。

所有测试与采样进程已结束，手机临时trace已拉取并清理，enable-android恢复false。
真实耳机支持/验证依用户要求放到最后。2026-09-30按用户要求将M5实现与验收记录纳入本次提交。


## M6 第一轮：分帧器复制基线与优化（2026-09-30）

基线 M5 `85bdcdf`；同一 arm64 macOS 27.0.1 宿主。
Swift 6.4 `-O`；JVM 微基准 JBR 25.0.3，Gradle 9.3.1 / Kotlin 2.4.0。
前后均每组1000轮、7次测量；Swift预热20轮，JVM预热200轮。
4个fixture×4种切块，包数和checksum一致；不包含磁盘读取、平台消息、codec或音频输出。

| 切块大小 | Swift 分帧吞吐倍率范围 | 宿主 JVM 分帧吞吐倍率范围 |
| --- | --- | --- |
| 1 byte | 1.03–1.09× | 1.09–1.14× |
| 17 bytes | 2.83–3.01× | 1.72–2.05× |
| 511 bytes | 11.41–18.21× | 5.33–7.71× |
| 8192 bytes | 14.12–24.94× | 6.90–9.60× |

范围覆盖mono/stereo × MP3/ADTS。批次较短、JIT/系统调度会影响数值；不是稳定性能保证，
更不是实际播放器CPU或功耗的同比改善。7次批次测量的最大值不是单次写入p99。
单字节最初下降约6–8%，补直接赋值路径后，上表为最终重测。
Swift对照与最终JVM对照在其它构建/测试结束后运行；完整数值已保存在
[本次结果](../tool/m6/results/2026-09-30/)，运行入口见[tool/m6](../tool/m6/README.md)。

本轮验证：

- 30项Dart契约测试和静态分析通过。
- Java 17下13项JVM回归通过；性能测试默认跳过，另在Java 25显式执行通过。
  第一次完整回归使用Java 25时，3项既有Mockito测试因不支持class版本失败；
  换本机Java 17后全部通过，未修改Mockito或生产依赖。
- Swift既有真实MP3/ADTS分帧检查通过，7种切块完全一致、截断/ID3检查通过。
- 新增两平台各74组小容量反复环绕/CRC测试，保留packet至覆盖与clear后逐字节比对；
  输入复用与limit边界通过，Swift另覆盖Data切片。Swift AddressSanitizer运行通过。
- macOS最终24项完整集成通过，含MP3/ADTS切块后原生PCM帧数/hash一致、
  AAC packet回归、60轮开流及双实例持续输入/取消。
- 本轮未重新运行Android真机/iOS集成或三平台release构建；M5历史通过记录不能替代本轮结果。
  未改Flutter Android开关、设备或模拟器状态。

本地完整日志：`build/validation/m6/` 中 `dart-tests.log`、`analyze.log`、
`jvm-tests.log`、`jvm-before.log`、`jvm-after.log`、`swift-asan.log`、`macos-integration.log`。
本轮M6完成的是原生分帧微基准与局部优化；端到端调用/分配/CPU/首播和写入尾延迟、
欠载、Android ART与iOS设备性能对照仍待完成，不能标记整个M6完成。


## M6 第二轮：公共 API Profile 前后对照（2026-09-30）

第一轮分帧优化已按用户要求提交为 `bb24727`。
本轮新增公共API测量测试、驱动、示例CPU探针和报告工具；生产插件逻辑未再修改。
基线在独立临时M5 `85bdcdf`副本构建，只覆盖相同测试/驱动及示例诊断文件，不回退当前工作区。
macOS与Android各运行旧版/新版×2轮×4种供数方式，共32组；每组32批、12.288秒音频。
每个进程先关闭Timeline再预热4批，第二轮反转用例顺序；不并行运行播放器或构建。
Android为23117RK66C / Android 16，Flutter Profile AOT；macOS为arm64 / macOS 27.0.1。

### 结果

- 32组全部通过：每组位置精确12288000µs、最大decoded缓冲≤500ms，未观察到首个playing后、EOF前的buffering转换。
- Android 16组每组dispose后worker都为0；短时RSS/native heap边界数据不构成小时级无泄漏证明。
- macOS新版首次playing状态事件19.12–21.90ms；Android新版97.62–160.59ms。
  起点为首次write前，终点为Dart收到状态事件，不是声学输出延迟。
- write Future时间含背压：每批9包/整fixture只有32个样本，p99为本次样本最大值，不能当作稳定长尾估计。
  同一数据每批拆17字节则有5440次write，数据输入完后仍需约1.6–1.8秒drain，不能省略等待done。

| Android输入 | 每组write次数 | 旧版进程CPU % | 新版进程CPU % | 新版write p99 ms |
| --- | ---: | ---: | ---: | ---: |
| ADTS 17字节 | 5440 | 45.67–62.96 | 46.42–63.94 | 42.16–53.69 |
| ADTS整fixture（2882字节） | 32 | 30.71–30.87 | 30.18–30.93 | 469.47–471.26 |
| AAC每次1包 | 288 | 33.31–34.32 | 33.91–34.11 | 143.10–152.19 |
| AAC每次9包 | 32 | 30.99–31.45 | 31.08–31.34 | 456.77–472.33 |

100%代表一个核，包含Flutter、测试仪器、codec/output等整个进程，不是插件专属CPU。
macOS新版CPU波动更明显：ADTS小块11.98–18.79%、整fixture5.82–13.81%；
未改动的AAC packet控制组同样波动，故不宣称微基准提速转换成整体CPU同比收益。
设备调频、运行顺序等因素未受控；只有两轮，不作为正式性能保证。

### 分配数据口径修正

最初macOS驱动把VM `accumulatedSize/instancesAccumulated`求和当作累计分配。
检查发现它们与current字段逐项相同；上游当前
[ClassTable::AllocationProfilePrintJSON](https://github.com/dart-lang/sdk/blob/main/runtime/vm/class_table.cc)
也从同一堆遍历计数填入两组字段。当前SDK revision对应源码未取得，因此以本次实测限制结论。
修正驱动只保留current堆快照，显式`allocationCountsAvailable: false`，不把活跃堆差或别名当累计分配。
旧macOS原始JSON保留在build；提交的结果由`performance_report.normalized()`删除错误解释，
保留时间/CPU/当前堆原始值，并写明规范化说明。Android两版使用修正后的驱动。
后续仍需真正的分配采样/归因，而非重复读取这些计数。

### 工具与验证

- [运行说明](../tool/m6/README.md)、`performance_test.dart`、`performance_driver.dart`与`performance_report.py`。
- 四份完整结果位于[测量目录](../tool/m6/results/2026-09-30/)，文件名`{macos,android}-performance-{before,after}.json`。
- 静态分析通过。macOS Release构建通过，二进制检查Profile含CPU诊断通道、Release不含。
  Android Profile两版实际构建/安装/运行通过；本轮未重跑Android Release或iOS构建/测试。
- Android首次安装三次被手机拒绝；用户确认允许后重试通过，未修改手机安全设置。
  每次测试用退出trap恢复Flutter enable-android=false；结束时已确认恢复。
- 本地日志`build/validation/m6/`：`macos-performance.log`、`macos-performance-before.log`、
  `android-performance.log`（首次安装失败）、`android-performance-retry.log`、
  `android-performance-before.log`、`performance-analyze.log`、`macos-performance-release.log`。

M6仍有实际分配/CPU热点归因、更多输入格式和iOS设备性能覆盖未完成；不引入未经热点证据支持的传输替换。
真实耳机验收继续留到最后。本轮继续测量的改动与数据尚未提交。

## M6 原生分配与播放 CPU 归因（2026-09-30）

以 Instruments Allocations 对同一 Swift `-O -g` 有限工作量比较 M5 `85bdcdf` 和
M6 `bb24727`：tone.aac 整块输入，10,000轮，双方均输出90,000包、checksum43,900,000。
测试程序以本机临时开发调试 entitlement 签名，采集包含启动和退出；不修改系统安全设置。

| 原生堆统计 | M5 | M6 | 减少 |
| --- | ---: | ---: | ---: |
| 累计分配次数 | 271,107 | 181,107 | 90,000 |
| 累计分配字节 | 175,335,776 | 147,335,776 | 28,000,000 |
| 结束时存活字节 | 111,664 | 111,664 | 0 |

`_ContiguousArrayStorage<UInt8>`减少90,000次/33,760,000字节，与移除每包map临时数组一致；
Malloc尺寸桶变化抵消5,760,000字节，因此净减少28,000,000字节，不能表述为零复制。
这是分析器统计，区别于之前VM current堆快照；也不是端到端或iOS的分配下降比例。
默认导出的Allocations List仅包含存活对象，不能据此声称拿到了已释放临时数组的调用栈。
完整累计类别统计与差值归档于`tool/m6/results/2026-09-30/swift-native-allocations.json`。

另外从公共API实际播放采集macOS Time Profiler：ADTS整fixture输入64批，24.576秒音频，
Timeline关闭，采集器就绪后才放行测量。1,974个样本、1,974ms权重，其中5ms没有调用栈。
分帧函数2ms（0.101%）；audio system inclusive约57.95%，Flutter inclusive约21.53%，
plugin inclusive约9.17%，Dart Profiler线程约4.00%。这些类别包含子调用且彼此重叠，
不能相加，plugin inclusive也不等于插件自身耗时。归档`macos-cpu-attribution.json`。
这一负载下分帧占比很小，与前后端到端CPU范围重合相符；仍无证据给出整体CPU收益比例。
此采样只有优化后版本，不是受控的CPU前后差值估计。

同一24.576秒实际播放另外采集Allocations+Time Profiler：累计原生堆305,443次、
33,286,096字节，结束时存活14,109,440字节；包含引擎、codec、输出和测量工具。
保存类别统计`macos-playback-allocations.json`。没有前后配对，不能用于归因净收益；
原生malloc/VM统计也不等于Dart逐对象分配次数。两次instrumented测试都精确完成、
缓冲≤500ms且播放后buffering转换为0；CPU/延迟数据单独归档为`mac-*-large.json`，
报告工具拒绝把instrumented数据混入普通性能对照。

iOS：iPhone 12 / iOS 27.0.1 的签名Profile构建、安装与普通启动已成功；
Flutter/Xcode自动启动回执异常后改用devicectl，性能模式再次启动时设备返回Locked。
此处是初次尝试记录；后续已通过USB鉴权服务接通驱动，完整结果见下。

新增驱动静态分析通过；iOS Release未签名构建通过，产物不含性能诊断通道字符串。
第一次已接通的iOS测量完成7组后VM断连，随后设备返回Locked；该轮单独标记incomplete
归档于ios-interrupted-run.json，不纳入前后对照。测试宿主现仅在测量期间临时保持亮屏，
通过tearDown恢复原有idle timer状态；随后完整重跑通过。

### iOS 真机完整性能对照

iPhone 12 / iOS 27.0.1，签名Profile包，AVAudioSession由测试宿主准备。
关闭Timeline后预热；每版8组（4种负载×2轮反向顺序），每组12.288秒，共16组全通过。
顺序为完整优化版、完整M5基线；基线位于独立M5归档，核对源码hash与SPM解析路径。
两版使用完全相同测试宿主与临时亮屏保护；不是随机交叉、多设备或功耗试验。
全部精确完成、缓冲≤500ms、播放后buffering转换为0。CPU为进程占一个核的百分比。

M5

| Input / chunk | Calls per case | Process CPU % (one core) | Write p99 ms | First playing event ms | Buffering transitions |
| --- | ---: | ---: | ---: | ---: | ---: |
| adts / 17 | 5440 | 31.25–31.54 | 56.88–59.30 | 57.27–66.58 | 0 |
| adts / 8192 | 32 | 16.24–17.10 | 415.41–417.70 | 55.80–58.33 | 0 |
| aacPackets / 1 | 288 | 17.97–17.97 | 129.54–131.41 | 39.44–50.19 | 0 |
| aacPackets / 9 | 32 | 16.64–16.73 | 417.81–429.68 | 49.13–54.10 | 0 |

M6

| Input / chunk | Calls per case | Process CPU % (one core) | Write p99 ms | First playing event ms | Buffering transitions |
| --- | ---: | ---: | ---: | ---: | ---: |
| adts / 17 | 5440 | 31.27–31.36 | 58.77–73.47 | 59.17–68.38 | 0 |
| adts / 8192 | 32 | 16.27–16.59 | 417.56–418.03 | 49.06–55.97 | 0 |
| aacPackets / 1 | 288 | 17.63–17.93 | 129.56–149.93 | 51.93–57.44 | 0 |
| aacPackets / 9 | 32 | 16.34–16.37 | 416.71–417.73 | 51.19–56.83 | 0 |

ADTS小块/整块CPU范围均重合，raw AAC控制组也有变化；本轮不能证明分帧优化带来整体CPU收益。
写入p99包含背压，不能当成单次平台消息延迟，也不承诺尾延迟改善。
最终三平台未instrumented前后对照合计48组全部通过；macOS另有2组归因采样通过。
iOS完整Profile签名构建与最终Release未签名构建均通过；Release二进制不含新增诊断通道，
Profile包含。Dart静态分析、报告校验及diff检查通过。本轮没有改变插件生产源码。
真机测试结束后已终止测试进程、关闭USB转发，并重新安装优化版Profile包；没有保留M5基线安装。


## 2026-09-30 — M7 第一轮：能力查询与解析／解码探针

生产变更仅新增能力查询；现有音频输入、分帧、解码和输出路径未替换。

- Dart：`flutter test packages/stream_audio/test packages/stream_audio_platform_interface/test`，34项通过。
  新增能力通道查询、codec/插件能力分离、不可变集合、畸形响应与原生错误测试。
- `flutter analyze` 通过。Android JBR17 Gradle `:stream_audio_android:testDebugUnitTest`：
  15项通过，1项原有性能 benchmark 按默认跳过。
- 能力查询集成在 macOS 27.0.1、Android16真机23117RK66C、iOS27模拟器iPhone18 Pro Max各1项通过。
  覆盖创建前、暂停流期间、dispose之后查询，未改变暂停流状态。
  三平台均报告 inputs=pcm/mp3/adts/aacPackets，systemDecoders=mp3/aac/opus。
- iOS Release `--no-codesign` 构建通过。macOS/Android/iOS测试宿主构建通过；
  本轮没有重复三平台完整播放矩阵或 Android/macOS Release，无生产播放路径改动。
- Android CLI开关临时开启后已恢复false，本轮启动的iOS模拟器测试后关闭。

宿主探针：

- Apple converter枚举／创建：MP3/AAC/Opus × mono/stereo，48kHz，共6组构造成功。
- AudioFileStream：四fixture × 四切块 × 完整/截断，共32组。直接单字节MP3与其他切块包数不同；
  完整与删尾字节都可返回noErr，后者少一包。不能直接替换并保持现有严格EOF契约。
- libmpg1231.33.7：两MP3 × 四切块 × 完整/截断，共16组。完整PCM数量/hash跨切块一致；
  完整与截断均返回NEED_MORE，截断残余191/383 bytes，EOF语义与内部内存边界仍待核查。
- 本机libopus1.6.1生成15包×960样本，Apple原始Opus解码mono/stereo均产出非静音PCM并EOF；
  但实际14280帧比包时长14400少120，priming信息均0，差异未定位，不作为Opus播放验收。

日志：build/validation/m7 下 dart-tests.log、analyze.log、android-unit.log、
{macos,android,ios}-capabilities.log、ios-build.log；该目录忽略提交。
可保留结果：tool/m7/results/2026-09-30；复跑工具与局限：tool/m7/README.md；选型记录：0008。
M7仍进行中：未新增生产第三方依赖，未替换分帧器，未开放Opus输入。


## 2026-09-30 — M7 第二轮：原始 Opus packets 生产接入

采用固定官方libopus1.6.1源码与两平台包内桥接，见决策0009。未改MP3/ADTS分帧路径。

- Dart35项测试与最终静态分析通过。新增Opus输入/packet所有权、参数边界和软件decoder能力模型。
- Android JVM单元测试15项通过，1项原有性能benchmark按默认跳过（opus-jvm.log）。
- macOS27.0.1：完整29项回归通过；随后增加2.5ms/120ms时长用例，最终5项Opus测试通过。
- iOS27模拟器iPhone18 Pro Max：完整30项回归通过，含Opus5项与原PCM/AAC/MP3/可靠性测试。
- Android16真机23117RK66C：首次安装被系统拒绝，用户确认配合后安装成功，完整30项回归通过。
- 三平台mono/stereo均为14400frames、300000µs，1/4/64批次输出hash一致；本组fixture观察到
  跨平台hash也一致，但不将其升级为所有输入的跨平台位精确承诺。
- 极短2.5ms、最长120ms包分别输出1800/86400frames；空EOF、欠载后续播、暂停EOF、坏包失败及重启通过。
- Host ASan+UBSan使用生产portable源码和C wrapper，四份fixture各30轮create/decode/bad packet/destroy通过。
  不等于覆盖所有损坏输入或整个播放器无泄漏证明。
- 三平台Release构建通过（iOS为--no-codesign）；AndroidAPK含libstream_audio_opus.so：
  arm64-v8a 405512 bytes、armeabi-v7a 299364 bytes、x86_64 464888 bytes（库未压缩尺寸）。
  iOS Runner15.3MB、macOS应用40.6MB为整体构建产物，不据此计算纯库增量。
- CocoaPods配置已更新，仍未实测。最低OS与真实iOS Opus播放保留设备边界，不能用模拟器结果替代。
- Android CLI开关已恢复false；本轮启动的iOS模拟器已关闭。安装失败日志保留，不再等待旧安装确认。

归档：tool/m7/results/2026-09-30/opus-packets-integration.json，含fixturehash、原生计数与库尺寸。
日志：build/validation/m7/opus-{all-macos,macos-final,all-ios,all-android-retry,dart,analyze-final}.log，
以及opus-{android,ios,macos}-release.log。官方源码哈希见每平台vendor-manifest.json。
M7仍未完成：Ogg/WebM解析、MP3/ADTS成熟解析／解码替换继续推进。

## 2026-09-30 — M7 第三轮：libogg 增量解析边界

固定官方libogg1.3.6源码，在host以ASan+UBSan构建探针。mono/stereo × 四种切块 ×
完整/截断/CRC损坏/拼接流/额外尾字节，共40组通过。完整拆包hash与granule跨切块一致；
错误策略及复跑步骤见tool/m7/README.md，结果见ogg-push-probe.json。
此轮未改插件生产代码，未进行设备构建，不重复播放回归。
尚未验证Opus容器裁剪和跨页巨型packet，不能视为Ogg播放验收或整体内存有界证明。

## 2026-09-30 — M7 第四轮：Ogg Opus 生产接入

核心提交51432ce：固定libogg1.3.6/opusfile0.12与现有portable libopus1.6.1，
有界ring、可取消reader与严格页校验；公共输入为OggOpusInput，详见决策0010。

- 随包完整源码以ASan+UBSan编译：46组host用例通过，每组30轮取消，共1380轮。
  覆盖1/17/511/8192切块、精确样本数、CRC/截断/拼接/空流、200KB跨页metadata、
  超额metadata/audio packet拒绝；不是所有损坏输入或整体无泄漏证明。
- Dart35项、静态分析通过。Android JVM15项通过，1项原benchmark默认跳过。
- macOS27.0.1：Ogg5项通过，随后完整35项通过。
- iOS27模拟器iPhone18 Pro Max：完整35项通过，测试后恢复关闭。
- 三平台mono/stereo均14400frames、300000µs；whole/single-byte/random切块hash一致，
  mono1403094840/stereo2911305825；与host portable核心结果一致，不承诺任意流跨平台位精确。
- Android16真机：首次构建因配置镜像缺少Flutter引擎制品失败；本次进程切官方源后debug构建通过。
  首次安装被手机以INSTALL_FAILED_USER_RESTRICTED拒绝；用户解锁配合后安装成功，
  Android16真机23117RK66C完整35项通过（1分42秒），含Ogg5项、既有格式和可靠性回归。
- 三平台Release构建通过（iOS --no-codesign，Android模板签名不是发布包）。
  Android原生库未压缩尺寸：arm64-v8a 462384、armeabi-v7a 345112、x86_64 526720 bytes；
  iOS Runner15.4MB、macOS应用40.7MB为整体产物，不是库增量。
- CocoaPods、最低OS及真实iOS Ogg播放未验证；不以模拟器替代实机中断/路由验收。
- Android CLI开关恢复false，未修改全局下载源。

日志：build/validation/m7/ogg-{macos,all-macos,all-ios,all-android,all-android-retry,all-android-device,analyze,dart,jvm}.log；
Release为ogg-{android,ios,macos}-release.log。归档ogg-stream-core.json、ogg-integration.json。
M7仍进行中：MP3/ADTS手写分帧待替换，WebM未开放。


## 2026-09-30 — M7 第五轮：Apple MP3/ADTS 系统解析替换

实现和错误语义见0011；无新增生产第三方库。纯Swift分帧规则已删除，原生播放架构不变。

- 生产AppleStreamParser以Swift ASan构建：4 fixtures × 4 variants × 14 chunks × 2 capacities = 448组通过。
  对照packet内容/hash/format；127字节容量强制环绕；消费后修改调用者数据验证所有权。
  另检验空流、12字节无效输入、临时空拉取和重复清理。ASan不覆盖闭源系统库内部实现。
- 完整MP3 mono/stereo各15/14包，AAC-LC mono/stereo各9/16包；截断丢尾包、尾垃圾/异格式拼接
  按系统实际行为记录，不以completed证明原始输入完整。归档apple-stream-parser.json。
- macOS27.0.1压缩格式9项先通过，完整35项随后通过；增加断供测试后单独2项通过。
- iOS27模拟器iPhone18 Pro Max完整37项通过，包括200ms/1s/2s断供后继续播放，PCM数量/hash/位置不变。
- macOS MP3 mono8640frames/hash3001680924、stereo16128/hash1782426381；AAC mono9216/hash1198566256、
  stereo16384/hash3731515442；整块/单字节/随机切块一致。未宣称不同OS解码位精确一致。
- macOS Release40.7MB、iOS Release --no-codesign 15.4MB构建通过，为整体应用尺寸；workspace静态分析通过。
- 额外macOS系统探针：8kHz MPEG-2.5和48kHz VBR能拆包；LAME400kbps stereo free-format只出1包且声道错误，
  不列入支持。这里只验证系统拆包，不将新变体写成设备播放验收。
- Android生产代码未改，本轮未重跑Android回归；新增通用断供用例尚待Android运行。
- 本轮启动的iOS模拟器已关闭。iOS真机、最低OS、CocoaPods仍未验证。

日志：build/validation/m7/apple-parser-{macos,all-macos,gaps-macos,all-ios,ios-release,macos-release,analyze-workspace}.log。
宿主原始数据apple-stream-parser-check.json；命令见tool/m7/README.md。
M7仍进行中：Android成熟解析替换、Ogg额外校验层职责复核待推进。


## 2026-09-30 — M7 第六轮：Android Media3 接入（真机待验收）

- 固定Media3-extractor1.9.3及两个重命名源文件；ID3累计256KiB分配前保护；Apache-2.0归属和hash归档。
- Android JVM14项通过，包含4项新生产解析适配测试：任意切块/127字节ring环绕/源所有权、
  空/坏/截断输入、20KB标签/声明268MB标签分配前拒绝、30轮取消输入和输出等待。
- Android Release构建通过，APK47.5MB为整体三ABI应用尺寸；workspace analyze通过。
- 初次Gradle调用使用配置镜像未找到Flutter引擎制品；重试只在进程中指定官方源后通过。
- 真机全量第一次因共享测试条件残留Platform引用导致编译失败，已修复。
  第二次debug构建通过，但手机安装返回INSTALL_FAILED_USER_RESTRICTED，未开始播放测试。
- Android CLI开关已由trap恢复false；未修改全局下载源或手机安全设置。已向用户请求解锁配合。

日志：build/validation/m7/media3-{jvm,jvm-retry,all-android,all-android-retry,android-release,analyze}.log。
当前不能把新路径写成Android设备验收完成，后续重试结果另行追加。


## 2026-09-30 — M7 第七轮：Ogg资源保护与格式职责分离

最新策略见0013，替代第四轮的严格页错误保证。上游libogg/opusfile/libopus版本和源码未变。

- 生产portable核心ASan+UBSan70组通过，每组30轮取消（2100轮）；包括原始切块、资源上限和新增
  tailJunk/noEos/mapping1。固定完整夹具14400frames；截断/CRC坏尾由库丢弃后为14088frames；
  无EOS标志为15048frames。各变体四种切块一致，非完整输入不承诺精确时长恢复。
- 200KB metadata通过，300KB metadata/70KB audio packet仍以资源错误拒绝；单逻辑流范围保留。
- 新mapping1 mono/stereo夹具由ogg_repack从原夹具构建；host和Apple PCM hash与原family0相同。
- macOS27.0.1、iOS27模拟器各7项Ogg集成通过，含mapping1两项、恢复语义、错误后重用、暂停/断供/取消。
- 最终三平台Release构建通过：AndroidAPK47.5MB、iOS Runner15.4MB（--no-codesign）、macOS40.8MB；
  均为整体应用尺寸。此前Apple完整矩阵/MP3-ADTS断供记录继续有效，未因只改Ogg重复全矩阵。
- Android当前新Media3和本轮Ogg的完整真机矩阵仍未执行成功，手机安装阻止未解除。
  历史Android35项结果不代替这些最新变更的验收；最低OS/CocoaPods/iOS真机亦保持既有边界。
- iOS模拟器已关闭；Android CLI由最终构建trap恢复false，源地址仅本次进程覆盖。

归档：tool/m7/results/2026-09-30/ogg-resource-core.json；日志：build/validation/m7/ogg-resource-{macos,ios,android-release,ios-release,macos-release}.log。
最终Android JVM记录为media3-jvm-final.log。M7未标记完成，等待Android安装配合后继续验证。


## 2026-09-30 — M7 第八轮：Android 新路径完整真机验收

用户解锁后安装成功，23117RK66C / Android 16 API36运行
`flutter test integration_test/all_test.dart -d c7a3d160`，39项全部通过（测试计时1分59秒）。
验证源码提交30f235b，包含57bf63a Apple与ba821eb Android解析替换。

- MP3/ADTS mono/stereo整块、单字节和随机切块的PCM frames/hash/位置各自一致；
  mono分别8640/9216frames，stereo分别16128/16384frames。
- 200ms、1s、2s断供后恢复与基准一致，未将暂时缺数据当作EOF。
- Ogg7项通过，含mapping family1 mono/stereo与family0输出一致、库残尾恢复、
  错误后重用、暂停、空流和取消；完整夹具14400frames。
- PCM、裸AAC/Opus、能力查询、60轮AAC开流排空和双实例持续播放均通过。
- Android CLI由trap恢复false；官方Flutter下载源仅本次进程覆盖。未更改手机安全设置。

摘要归档：tool/m7/results/2026-09-30/android-final-integration.json；
原始日志：build/validation/m7/m7-all-android-device.log，配置恢复日志m7-android-device-config.log。
本轮解除第六/七轮安装阻止，M7按当前矩阵收尾。iOS仍为模拟器格式验证，最低OS、
CocoaPods及MiMo原始样本问题保留，真实iOS中断和耳机切换按M9/M10推进。

## 2026-09-30 — M8 第一轮：FFI 载荷接入与 Apple 验收

决策见0014，复跑入口tool/m8。音频载荷走FFI，控制/票据确认/事件保留channel；
每次写入仍有一次小消息往返，不宣称零拷贝。

- 生产C核心ASan/UBSan：1000轮限额、所有权、隔离、重放和1000轮发布/销毁竞争通过。
  Android/Darwin C与头文件逐字节一致；未知owner、消费后drop和重复销毁安全。
- Dart36项通过，含实际加载生产FFI核心的宿主复制/限额/关闭测试；静态分析通过。
- Android JDK17 JVM14项全部通过。首次使用Android Studio JBR25时Mockito不支持该Java版本，
  3项mock失败；切回原验证工具链后通过，未改测试断言绕过问题。
- macOS27.0.1完整39项通过，随后新增transport专项3项通过（Android专项跳过），合计42项。
- iOS27模拟器完整42项通过，跳过1项Android engine检查。首次缺少生成的App.framework，
  串行重试构建与运行通过；安装阶段曾等待较久，最终正常完成，不记为播放故障。
- 新专项证明公开write返回后立即清零源数据、writePackets返回后清零并清空列表均不改变结果；
  协商的FFI确实启用，跨实例ticket、重复消费、销毁后发布正确拒绝。
- 低层解码hash测试现默认走FFI；MP3/ADTS还与旧channel完整输入基线比较，frames/hash/position一致。
  裸AAC/Opus/Ogg、单字节/随机切块、断供、背压、stop/restart/dispose、多实例和旧流隔离通过。
- 三平台Release通过：macOS40.8MB、iOS15.4MB（--no-codesign）、AndroidAPK47.5MB，均为整应用尺寸。
  Apple最终可执行文件保留7个sa_data符号；Android三ABI各保留6个公开FFI符号和3个NativeData JNI入口。
  consumer-rules已增加NativeData名称保留。最低OS和CocoaPods仍未验证。
- macOS Profile同一二进制四轮交错旧/新通道对照完成，全部原始分位数归档。
  64KiB载荷消息65,590→59bytes、Dart准备p50 4–5→1μs；1MiB准备p50 199–228→14–15μs。
  512B原生接收确认p50旧47–53/新53–55μs，8KiB旧118–120/新114–117μs。
  小块没有普遍收益；只测准备和暂停未满队列确认，不外推播放CPU/功耗/实际出声延迟。
- AndroidDebug新包构建成功，但安装返回INSTALL_FAILED_USER_RESTRICTED，未开始本轮设备播放。
  已请用户解锁配合；完整43项及新增真实次级engine未投递载荷回收20轮尚待执行。
  不能引用M7旧包39项通过代替本轮；Android Profile对照也尚未执行。
- Android CLI已恢复false；下载源仅命令进程覆盖，未更改手机安全设置。

归档：tool/m8/results/2026-09-30/macos-profile.json、validation.json、release-symbols.json。
日志：build/validation/m8/{native-data,dart-tests-final,analyze-final,android-jvm-java17,
all-macos,transport-macos,all-ios-retry,all-android,benchmark-macos,macos-release-final,
ios-release,android-release}.log。失败尝试单独保留。M8进行中，尚未标记验收完成。

## 2026-09-30 — M8 第二轮：Android 真机通过与收尾

用户明确解锁后，Android16 / API36 / 23117RK66C（c7a3d160）安装成功，
`all_test.dart`完整43项全部通过，测试计时2分4秒，验证生产代码802999a。
本轮未修改播放器生产逻辑，不重复第一轮已经通过的Apple/Release矩阵。

- 20轮真实次级engine创建、发布未投递1MiB载荷、销毁、旧票据drop和销毁后拒绝写入通过。
- 同步复用bytes与packet列表、跨实例票据/重放、PCM/MP3/ADTS/裸AAC/Opus/Ogg、单字节/
  随机切块、断供恢复、满队列取消、快速重开、60轮AAC排空和双实例持续播放均通过。
  解码工具实际使用FFI，MP3/ADTS与旧channel基线frames/hash/position一致。
- 另单独运行既有`soak_test.dart --plain-name 'real secondary engine detach cancels paused native writers'`：
  PCM/ADTS各10轮全部通过（11秒），等待写入均cancelled，worker从峰值1/3回到0。
  此项复用原有channel投递的活跃输出检查；与本轮FFI未投递载荷检查覆盖不同阶段，不混为同一个测试。
- Android Profile同一二进制新旧交错四轮全部通过，共56组结果，与macOS有限对照范围相同。
  64KiB编码消息65,590→59bytes，Dart准备p50旧5–7/新1–2μs；1MiB旧1070–1186/新43–44μs。
  512B原生接收确认p50旧152–291/新130–160μs，p95旧458–505/新171–600μs；
  8KiB p50旧310–414/新214–484μs，p95旧463–1103/新260–945μs。
  区间重叠及尾部波动保留，不能推断所有大小都有收益，更不能外推整体CPU/功耗。
- Android logcat截断长JSON行，因此从integrationDriver的完整`integration_response_data.json`
  归档结果。report.py现在同时支持驱动JSON及未截断日志，检查固定56组；没有丢弃不利轮次。
- 三次Android测试结束均由trap恢复CLI开关false；未修改手机安全设置。

归档：tool/m8/results/2026-09-30/android-profile.json、validation.json。
日志：build/validation/m8/all-android-retry.log、benchmark-android.log、android-active-detach.log。
本轮解除第一轮安装阻止，M8按当前支持矩阵验收完成；M9/M10未开始。
最低OS、CocoaPods、iOS真机完整格式矩阵与MiMo样本追踪保持既有边界。

## M9 第一轮：四状态回归与真实中断工具（2026-09-30）

本轮未更改生产播放器；补齐 DEBUG 示例宿主的独立中断通知记录与显式会话激活、
`ios_interruption_test.dart` 和操作说明。记录器上限128条，包含type/options/wasSuspended、
单调时钟及注入标记，测试结束移除observer并恢复idle timer。已终止的AudioStream不承担
会话结束通知；宿主在自己的会话订阅中决定恢复，激活成功后start新流。

| 检查 | 结果 | 证据 |
| --- | --- | --- |
| iPhone17 / iOS27.0模拟器四状态×两种结束选项 | 8/8通过 | `tool/m9/results/2026-09-30/simulator-injected.json`；`build/validation/m9-injected.log` |
| 原有四格式双实例通知回归 | 8/8通过 | `build/validation/m9-notifications.log` |
| workspace静态分析 | 无问题 | `flutter analyze` |
| iPhone真机DEBUG签名构建 | 通过；仅构建，未运行真实事件 | `build/validation/m9-device-build.log` |

新增回归包括：暂停时确认写入停止前进；实际播放200ms后断供进入buffering；提交EOF后
进入draining；持续播放中断。全部断言failed/audioInterrupted、缓冲归零、终态仅一次；
重复began及ended(options=0/1)均不复活旧流，宿主激活后同一player新流精确播放300ms。
原有回归另覆盖PCM/MP3/ADTS/裸AAC的双实例取消、路由和媒体服务通知，未作为真实事件验收。

真实来电/Siri尚未触发，故没有真实开始/结束、挂起或恢复验收结果。
真实模式会等待结束后用户点击恢复按钮；排空场景需在20秒音频结束前触发。
未收到ended的系统情形也不能记为通过；Apple不保证每次开始都有结束通知。
操作与归档步骤见 `tool/m9/README.md`。M9保持进行中，M10尚未开始。

## 2026-10-22 — Ogg Opus 已起播后的 2.5 秒停供

此前 Ogg 生命周期用例先送短样本的一半，在尚未起播的 buffering 状态暂停，
不能证明已开始播放后发生欠载还能续播。本次新增独立回归，保留原用例。

- `opus_speech_8s.ogg` 从已有 MiMo 长 PCM 固定测试语音取前 8 秒，经 FFmpeg 7.1
  libopus 编为 48 kHz mono / 48 kbps，200 ms Ogg 页；49127 bytes。它是本地转码样本，
  不是 MiMo 原生 Opus。来源及 SHA-256 在相邻 JSON，未引入新服务或用户音频。
- 每次写 389 bytes，使用 8192-byte 输入预算、100 ms 解码预算；先确认 playing 且
  position > 0，再在文件中途停供 2500 ms。必须观察到 buffering、缓冲归零，且未终结。
- 恢复写入后，必须在 `endInput` 前再次观察到 playing，防止完整缓存后回放也被误算为恢复。
- 与不插入延迟的同文件基线比较，均 completed，384000 decoded frames、8000000 µs，
  PCM hash 一致。macOS 单项原生验证通过；这不等于声学回环无爆音，Android/iOS 本次未跑。

普通测试只读取入库素材。可从仓库根目录重新生成：

```sh
python3 tool/m7/generate_ogg_speech_fixture.py --ffmpeg /path/to/ffmpeg --overwrite
cd example
flutter test integration_test/ogg_opus_test.dart -d macos \
  --plain-name 'Ogg speech resumes after 2.5s starvation following playback'
```

后续相关回归使用同一 macOS 宿主运行 14 项：全部 Ogg 用例，以及 MP3/AAC 的整段、
单字节、随机分块和 200 ms / 1 s / 2 s 断供恢复，全部通过；两份修改的 Dart 测试静态分析无问题。
命令：`flutter test integration_test/all_test.dart -d macos --no-pub --name 'Ogg|decoder output is invariant|resumes after 200ms'`。


## 2026-10-22 — 两个独立 Ogg 文件的输入契约

新增自包含资产 `opus_independent_first.ogg`（6154 bytes）和
`opus_independent_second.ogg`（10503 bytes），逐字节复制自 tts_flow 的
`derived_opus/jitter`；元数据保留来源、SHA-256、预期帧数及单独播放时长。
两段都是 48 kHz mono，因此这里的拒绝不依赖采样率或声道变化。

新增原生回归验证三种错误送入方式：拼成一个 write、分两次 write（间隔 2500 ms），
以及把第二个文件的 OggS 首部拆到两个 write。中间暂停不能令尚未 endInput 的流提前终结；
接收第二个逻辑流后必须以 failed / malformedInput 结束，不能静默忽略它。
每次失败后复用同一播放器分别开两条新流，确认各自 completed、排空至 1000000 和
1720000 µs，buffered 为零。原单文件任意切块与起播后欠载测试保留。

macOS：`flutter test integration_test/ogg_opus_test.dart -d macos --no-pub`，9/9 通过。
新增测试和公共 API 注释静态分析无问题，fixture SHA-256 与原始资产均核对一致。
Android/iOS 本次未跑，播放器生产行为未改变。

## 2026-10-22 — M9 真机音频竞争自动化

新增两端独立辅助 App 与 `tool/m9/run.py`，按 `M9_READY` 启动真实系统竞争，
按驱动退出码、原始系统事件和完整结果判断通过。默认 iOS 四状态、Android 四状态 ×
临时／永久失焦；独立保存日志、失败结果和 `summary.json`。生产插件未改动，保持 external 策略。

| 检查 | 结果 | 证据 |
| --- | --- | --- |
| Android CPH1803 / 8.1 / API 27 真机焦点竞争 | 8/8通过 | `tool/m9/results/2026-10-22/android-system-focus.json` |
| iPhone 17 / iOS 26.5 模拟器通知注入 | 8/8通过 | `tool/m9/results/2026-10-22/ios-simulator-injected.json`；`build/validation/m9-final-ios-injected.log` |
| Android 独立辅助 APK 构建 | 通过，已安装并用于真机测试 | `tool/m9/android/app/build/outputs/apk/debug/app-debug.apk` |
| iOS 辅助 App 模拟器／真机 arm64 无签名构建 | 通过；编译不等于真机运行 | `build/validation/m9-ios-helper-build.log`、`build/validation/m9-ios-helper-arm64-build.log` |
| 结果判定、超时归档与真实进程清理 | 14/14通过 | `python3 -W error::ResourceWarning -m unittest discover -s tool/m9 -p 'test_run.py'` |
| workspace 静态分析、Dart格式及差异检查 | 通过 | `build/validation/m9-final-analyze.log`；`dart format`；`git diff --check` |
| iPhone 12 / iOS 27.0.1 真机系统竞争 | 未运行，开发签名不可用 | `build/validation/m9-automated-ios-build.log`：No Accounts / No profiles |

Android 观察到系统 `LOSS_TRANSIENT → GAIN`，在失焦窗口内验证暂停、位置冻结与写入背压；
原本暂停的流在焦点恢复后保持暂停，EOF 排空恢复后仍 inputClosed 且位置继续前进。
永久 `LOSS` 由宿主停止旧流，回到前台后显式重新申请焦点。两种模式都验证缓冲清零、
等待写入解除、终态一次和同一 player 新流精确播放300ms。不能要求永久失焦后自动获得焦点。

第一轮欠载准备只送200ms，Android 8.1 的 AudioTrack 系统缓冲约500ms，音频未真正起播，
测试在触发辅助 App 前失败。已改为预供1秒并等待位置前进后进入 buffering，恢复时也补足1秒；
没有增加等待超时或更改生产阈值。补强失焦窗口断言后，按影响面复跑相关组合；
最终八项均用当前脚本的完整规则重新核查。分组日志路径保存在归档 `sources` 中。
失败的欠载准备尝试保留在 `build/validation/m9/android-final/buffering-transient/`，不计入最终通过矩阵。

自定义 Flutter 镜像缺少当前引擎 Maven 依赖，首次构建失败；后续仅在测试进程中使用
`FLUTTER_STORAGE_BASE_URL=https://storage.googleapis.com`，未修改全局镜像设置。

iOS 当前已有 Runner 描述文件于2026-10-07过期，且辅助 App 无匹配描述文件；需要恢复
Xcode开发账号并为两个 bundle 配置签名，不能把旧 Profile 构建或模拟器结果视为真机通过。
iOS 自动竞争还将检查辅助 App 取得／释放时序、唯一系统 began／ended、无注入及非挂起事件，
并验证旧流 audioInterrupted 后由同一 player 新建流恢复。
真实来电的接听／拒接、Siri、通话路由与进程挂起仍单独保留，不能用音频竞争结果替代。
M9未完成，M10未开始。运行说明见 [tool/m9](../tool/m9/README.md)。

## 2026-10-23 — iOS 模拟器回归与竞争能力探测

开发签名与钥匙串授权恢复后，辅助 App 签名构建、`codesign --verify --deep --strict` 及
真机安装成功。Runner 真机构建也成功，但手机当时要求解锁，未启动测试，240秒驱动超时；
没有产生任何真机中断事件。随后按用户要求改用模拟器，不继续请求手机操作。

| 检查 | 结果 | 证据 |
| --- | --- | --- |
| iPhone 17 / iOS 26.5 模拟器通知注入 | 新包8/8通过 | `tool/m9/results/2026-10-23/ios-simulator-injected.json`；`build/validation/m9-2026-10-23-ios-injected-fresh.log` |
| 模拟器辅助 App 跨应用会话竞争 | 未通过：会话取得／释放成功，但无系统中断通知 | `tool/m9/results/2026-10-23/ios-simulator-competition-probe.json` |
| iOS 辅助 App 真机签名构建 | 通过 | `build/validation/m9-ios-helper-signed-build.log` |
| 结果与模式判定、旧包拒绝、真实进程超时清理 | 17/17通过 | `python3 -W error::ResourceWarning -m unittest discover -s tool/m9 -p 'test_run.py'` |
| workspace静态分析、Dart格式和差异检查 | 通过 | `build/validation/m9-2026-10-23-analyze-final.log`；`dart format`；`git diff --check` |

注入回归现在还断言失败前的最后一个非终态等于本轮目标状态，并记录
`preInterruptionState`，不能以启动辅助 App 前的 readyState 替代实际中断前状态。
物理竞争与模拟器竞争分别使用 `system-competition`／`simulator-competition`，注入仍为 `injected`。
本次模拟器辅助 App 使用非混音会话并播放音频，系统没有交付 began／ended，播放器旧流继续运行，
60秒等待后明确失败；未放宽事件断言，也不把该结果计为系统竞争或真机通过。

首次从真机切换至模拟器时，Flutter 3.47.7 在更新生成配置前缓存了真机遗留的
`CONFIGURATION_BUILD_DIR=…/iphoneos`。实际生成了新 Debug-iphonesimulator 包，却按旧路径查找复制源，
打印缺失产物后仍返回成功，随后装载缓存旧包。那次运行不计入新增断言的验收。
已用实际 kernel 内容、两处产物时间及 Flutter 源码核对，和 SDKROOT／设备误识别无关。
模拟器 runner 每轮先在独立进程执行同 target／defines 的 config-only 准备，再构建和驱动；
遇到缺失产物日志即失败，并在启动辅助 App 前检查 READY 模式。新包复跑8项，全部记录了正确的
`preInterruptionState`。没有修改 Flutter SDK，也没有清空整个工作区。

`--team` 仅通过本轮 xcconfig 传给 Flutter 子进程；签名检查在真机辅助 App 安装前执行，
不提交个人团队配置。辅助 App 必须在构建成功、签名校验通过后安装，未签名产物在准备阶段失败。
当前可用的 iOS 模拟器自动回归是通知注入；真机竞争与真实来电仍未验收，M9未完成，M10未开始。

## 2026-10-28 — iOS 真机系统竞争及 Siri 自动恢复

环境：iPhone 12（iPhone13,2）、iOS 27.0.1（24A446），Flutter 3.47.8 / Dart 3.13.7，
Xcode 27.1。辅助 App 与 Runner 使用本轮开发签名，生产播放器无修改。

### 系统音频竞争

四状态分轮4/4通过，完整原始摘要归档在
`tool/m9/results/2026-10-28/ios-system-competition.json`。

| 状态 | 中断前状态序列 | 原始系统事件 | 旧流终态 / 恢复位置 |
| --- | --- | --- | --- |
| playing | buffering → playing | 非注入 began / ended，options=1 | 单次 failed/audioInterrupted / 300000µs |
| paused | paused，满队列写入等待 | 非注入 began / ended，options=1 | 单次 failed/audioInterrupted / 300000µs |
| buffering | buffering → playing → buffering | 非注入 began / ended，options=1 | 单次 failed/audioInterrupted / 300000µs |
| draining | paused → buffering → draining | 非注入 began / ended，options=1 | 单次 failed/audioInterrupted / 300000µs |

每轮均记录辅助 App 取得、释放会话及系统单调时钟，began 不早于本轮激活，
无 wasSuspended=true；失败后缓冲归零、等待写入解除，显式激活后同一player新流完成，旧流终态不变。

首次矩阵在playing、paused通过后，buffering因Flutter未发现VM Service在READY前超时，
未触发该轮辅助App；失败原样保留在归档runs[0]，不计为中断通过或播放器失败。
停止本项目遗留Xcode调试会话后分别完成buffering、draining；后两轮临时设置
`FLUTTER_LLDB_DEBUGGING=true`，未增加240秒总超时或更改全局Flutter配置。

### 测试工具修复与检查

- 辅助App原先在真机以SIGTRAP退出；崩溃主线程为
  `___UIApplicationEvaluateRuntimeIssueForNoSceneLifecycleAdoption_block_invoke`。
  改用UIScene窗口与前台回调后，真机构建、签名、安装及上述真实会话竞争通过。
- 进程清理曾出现Operation not permitted并导致该轮归档中止；现在将清理错误计为失败，
  仍排空日志并保存结果。只有实际启动过helper才额外等待其结束日志。
- 手工Siri首轮收到真实began/ended、旧流正确终止，但Flutter测试绑定默认丢弃物理触摸，
  用户点击只打印finder，最终Recovery not requested失败；不算完整恢复通过。
  手工点击模式已显式启用触摸并收尾恢复绑定设置；按用户要求另加`M9_AUTO_RECOVER=true`，
  在收到真实结束通知并检查旧流终态后自动激活会话、新开流，仍使用mode=real且不注入通知。
- Python工具18/18、Info.plist检查、Dart格式与静态分析通过；
  静态分析日志为`build/validation/m9/2026-10-28-analyze-final.log`。

### Siri 真实中断与自动恢复

四状态分轮4/4通过，用户逐轮确认触发并结束Siri。归档为
`tool/m9/results/2026-10-28/ios-siri-auto-recovery.json`，与辅助App竞争分开记录。
每轮均为mode=real、automaticRecovery=true，记录非注入began/ended（options=1），
中断前状态分别为playing、paused、buffering、draining；旧流单次failed/audioInterrupted，
宿主收到ended后自动显式激活会话，新流精确完成300000µs，用户无需点击恢复按钮。

首次手工点击轮次Recovery not requested未计通过。原20秒排空轮次因锁屏未触发中断，
旧流自然completed、nativeEvents为空，同样保留为失败；用户确认后改为手工场景预供
三批20秒PCM（每批960000字节、总输入容量2880000字节，仍在配置上限内），
提交EOF后恢复并在draining触发，最终轮次记录drainDurationSeconds=60。
辅助App自动竞争仍使用20秒，未延长事件等待时间或以playing替代draining。

60秒首次重测被调试启动阻塞，手工停止后Flutter返回0但没有READY/RESULT，不计通过。
停止本项目旧Xcode会话并清理其Runner后，最后一轮以240秒总上限启动并完成；
用户额外确认该轮触发来源为Siri。以上失败与成功报告均在Siri归档中保留。

真实来电、接听/拒接、通话路由及完整格式矩阵仍未验收，不由音频竞争或Siri结果替代。
M9未完成，M10未开始。


## 2026-10-28 — M9 按已验证范围收尾，M10 启动

用户确认：M9 以 Android 焦点8/8、iOS 真机系统竞争4/4、Siri恢复4/4为收尾范围。
真实来电接听／拒接及进程挂起保留为未验证兼容性场景，不作为 M9 完成门槛；通话路由随 M10 跟踪。
这是验收范围调整，没有新增真实来电通过记录；本节覆盖此前“M9未完成”的当前状态。

M10 首先准备 macOS 四状态真实默认输出切换与恢复工具，用户可配合 Mac mini 内置扬声器和小米显示器扬声器切换。
CoreAudio 原始事件与测试终态分别记录，设备ID必须实际改变，通知注入不能代替硬件结果。
首次 Flutter 构建因已配置镜像缺少当前 macOS 引擎产物返回404，日志
`build/validation/m10/macos-playing-mini-to-display.log`；随后仅进程内覆盖官方源，未改全局设置。
硬件结果待下方追加；有线耳机、蓝牙、移动平台路由仍未验收。


M10 首轮 playing：真实默认设备多次变化，但旧流未收到 routeChanged，90秒超时失败。
原始报告 `build/validation/m10/macos-playing-mini-to-display.json` 与命令日志保留，不计通过。
根因：仅依赖 AVAudioEngineConfigurationChange 无法覆盖本机同48kHz默认输出设备切换。
已在 macOS PcmOutput 增加 CoreAudio 默认输出监听，回调在现有串行队列处理，shutdown撤销；
iOS仍使用既有会话／引擎通知，external职责不变。
默认 stable SDK 缺少缓存，官方源下载等待后改用已有完整缓存的同版本 `/Users/von/fvm/versions/3.47.8`，未切换全局SDK。
修复后 playing 通过：Mi Monitor(77) → Mac mini扬声器(71)，均48kHz，非注入；
旧流单次failed/routeChanged、等待写入解除、同一player新流精确完成300000µs。
报告 `build/validation/m10/macos-playing-fixed.json`；workspace静态分析通过。


### M10 macOS 双向完整矩阵

| 状态 | Mac mini → Mi Monitor | Mi Monitor → Mac mini |
| --- | --- | --- |
| playing | 通过 | 通过 |
| paused | 通过，满队列写入解除 | 通过，满队列写入解除 |
| buffering | 通过，确认起播后欠载 | 通过，确认起播后欠载 |
| draining | 通过，EOF后切换 | 通过，EOF后切换 |

8项均在目标状态下观察到非注入CoreAudio默认输出变化，旧流单次failed/routeChanged、缓冲归零，
同一player新流精确完成300000µs，旧流位置及终态不再改变。
归档 [macos-output-switch.json](../tool/m10/results/2026-10-28/macos-output-switch.json)
包含八项完整原始报告与首轮失败，日志在 `build/validation/m10/`。
macOS27.0.1(26A434)，Flutter3.47.8；默认输出 deviceId71/77，均48000Hz。
输入为24kHz mono PCM，不能据此宣称输出采样率变化、声道变化、压缩格式全矩阵或声学质量验收。

`tool/m5/DarwinLifecycleCheck.swift` 直接编译修复后的实际PcmOutput，10/10轮通过：
其他engine通知不影响本流、当前engine仅一次失败、满队列写入取消、close后无事件、弱引用确认对象释放。
构建及结果分别为 `build/validation/m10/native-build.log`、`darwin-lifecycle.log`。
新增Dart测试与driver已通过workspace静态分析；`git diff --check`通过。
M10整体仍进行中；有线耳机、蓝牙、iOS／Android及通话路由尚未验收。

macOS Release构建通过，日志 `build/validation/m10/macos-release.log`；新生产CoreAudio监听在Release配置下正常链接。
构建保留既有Swift捕获警告和旧路径stale-file警告，未发生编译／链接错误。
除macOS外没有重跑Android／iOS构建，本次生产改动位于 `#if os(macOS)` 分支。

## 2026-10-28 — M10 自动回归与回调接入验证分离

按用户确认的边界：事件后的处理持续自动回归；系统实际回调在首次接入、监听代码／生命周期
修改或相关平台依赖升级时专项验证，不要求每个 PR 执行硬件矩阵。

- `python3 tool/m10/check_default_output.py` 通过。直接编译生产 `DefaultOutputObserver`，
  仅在 CoreAudio API 边界使用替身：检查默认输出属性订阅、无引擎通知时识别设备 ID 变化、
  同 ID 不失效、重复及晚到回调去重、撤销和对象释放、初次读取／注册／回调读取失败。
  此检查不加载音频引擎，不需要物理输出或虚拟驱动，不能代替系统实际送达回调的接入证据。
- `flutter test --no-pub packages/stream_audio/test/player_test.dart` 28/28通过，新增四状态
  routeChanged 用例，覆盖公共层终态去重、缓冲归零、暂停等待写入解除、新流完成与旧代际事件隔离。
  使用平台替身，不代表三平台原生缓冲清理和真实出声均已验证。
- `dart analyze packages/stream_audio/test/player_test.dart` 无问题；macOS Debug构建通过。
- 重新编译现有 `tool/m5/DarwinLifecycleCheck.swift`，包含新观察器源码；在允许访问本机音频服务
  的环境下10/10通过，验证实际PcmOutput的引擎通知隔离、单次失败、等待写入取消和输出释放。
  首次沙箱内运行因 `AVAudioPlayerNode` 无法创建系统组件而异常退出，不计通过；
  此项依赖可用系统音频环境，不纳入上述无设备的观察器单元检查。
- `git diff --check` 通过；构建保留既有Swift捕获和本机新SDK弃用警告，未重跑iOS／Android构建。

没有新增物理切换结果；先前macOS 8/8继续作为接入验证证据。
仓库未新增GitHub Actions工作流，各平台原生四状态注入覆盖仍需补齐。

### M10 测试文件拆分

路由公共契约移至 `packages/stream_audio/test/route_contract_test.dart`（4项），
`player_test.dart` 保留通用播放器测试（24项）。平台替身和辅助函数移至
`test/support/player_test_support.dart` 共享；生产代码及测试断言未改变。
两文件联合运行28/28通过；CoreAudio观察器检查和真实设备专项继续使用各自独立入口。
当前运行命令见 `tool/m10/README.md`，上文 `player_test.dart` 28项为拆分前记录。


## 2026-10-28 — M9 处理契约／系统接入分层重构

新增ios/android的contract与system独立测试入口，共用support中的实际播放器场景；旧入口保留兼容。
run.py只编排系统接入层，默认phase=playing；Android保留临时／永久两个系统分支，iOS一个代表场景。
`--phase all`为可选扩展诊断，M9不要求穷举中断来源或为每个来源重跑四状态矩阵。
READY和RESULT必须明确layer=system-integration，注入层或未标记的证据被拒绝，且不会启动真实辅助App。

| 检查 | 结果 | 证据 |
| --- | --- | --- |
| iOS26.5模拟器：四状态×ended options=0/1 | 8/8通过 | `build/validation/m9/refactor/ios-contract.log` |
| Android16 API36模拟器：四状态×临时／永久失焦 | 8/8通过 | `build/validation/m9/refactor/android-contract-fixed.log` |
| Python判定、层级隔离、默认范围与进程清理 | 21/21通过 | `build/validation/m9/refactor/python-tests.log` |
| 本轮集成测试目录静态分析、差异检查 | 通过 | `build/validation/m9/refactor/analyze-integration-final.log`；git diff --check |
| 最终全仓静态分析 | 通过 | `build/validation/m9/refactor/analyze-workspace-final.log` |

原始报告归档 [test-layers.json](../tool/m9/results/2026-10-28/test-layers.json)。
iOS通过原生NotificationCenter注入，经过实际插件监听和native→Dart通知；覆盖重复began及单次终态，恢复流精确完成300ms。
Android DEBUG宿主与实际系统回调共用原生事件记录，注入capture不申请真实系统焦点，模拟重新申请结果明确标注source=injected；
宿主的pause/stop/resume策略和实际AudioTrack输出没有被Mock替代。两端均显式标记handling-contract，不计作系统通知接入结果。

首次Android新注入轮暴露旧场景边界问题：无辅助App却等待foreground，以及固定150ms后的位置仍有延迟上报变化。
修正为仅系统接入层等待辅助App退场；暂停后要求连续至少三个位置一致的暂停快照且稳定200ms，再观察失焦窗口。
稳定等待有原10秒上限，位置持续前进会失败；仍检查观察期间无GAIN、播放位置和接受写入数不变，不放宽事件超时。
首次失败报告及中止日志保留于归档和 `android-contract-mirror.log`。

最初SDK下载等待后，iOS复用已缓存同版本stable SDK，Android仅为本轮使用可用镜像storage.flutter-io.cn，未修改全局配置。
临时启动的Android模拟器已关闭，原本已启动的iOS模拟器保持不变。
本轮没有重跑真实Siri／辅助App矩阵，也没有把历史报告改写为新入口通过；既有Android8/8、iOS系统竞争4/4、Siri4/4作为已验证接入证据继续保留。
本轮仅修改测试、DEBUG宿主及文档，未增加生产插件的焦点或会话策略。

初次全仓分析曾报告本轮范围外player_test_support.dart的unnecessary_import，日志保留；
工作区后续更新后的最终全仓分析无问题，本任务未修改该文件。


## 2026-10-29 — M10 状态与物理验收频率确认

M9已完成；M10明确标记未完成，保留已有macOS真实切换结果，不新增硬件验收结论。
真实物理切换按独立通知通道选代表场景作为接入验收；已验收且接入实现未变时，仅在相关bug后针对性复测。
新增通道或接入实现改变视为新的接入验收。物理切换不进入常规测试、PR或发布流程，也不要求日常执行四状态双向矩阵。
通知注入、处理契约和API边界测试继续常规回归；各平台原生四状态注入及其他通知通道接入缺口仍保留。
本次仅更新文档，执行差异检查，不重跑代码或硬件测试。

## 2026-11-19 — 剩余清单清理与优先级整理

从 PLAN 活动清单移出已完成里程碑和过时接续步骤，保留完成范围摘要及既有历史证据。
剩余任务按 P1（M10 处理与接入）、P2（问题追踪与兼容性）、P3（延后优化与扩展）排序；
同步 README 入口、STATUS 下一步及 IMPLEMENTATION_PROMPT 当前执行入口。
保留工作区已有的 M10 未完成状态与物理验收策略调整，没有新增功能或硬件通过结论。

验证：`git diff --check` 通过；六份变更文档的本地 Markdown 链接目标均存在；
PLAN 无已完成复选项，P1 / P2 / P3 顺序检查通过。本次仅修改文档，未运行代码或硬件测试。

## 七包发布预演

Flutter 3.47.5、Dart 3.13.4 下，`dart run tool/publish.dart --dry-run` 依次检查
platform_interface、darwin、android、desktop、linux、windows 和主包（均为 0.0.1）。
七次 Pub 预演均为零警告。归档清单包含各包 LICENSE、平台构建文件和随源码分发的第三方许可。
仓库中七个包的 pubspec.yaml 保持不变。

`flutter test --no-pub test/publish_test.dart` 五项通过，涵盖临时副本、依赖转换、
参数和工作区保护、循环依赖、模拟续发和失败中止。`flutter analyze --no-pub` 通过。
未向 pub.dev 上传，首发依赖通过临时 workspace 解析。线上包名、账号权限和服务端检查未验证。
