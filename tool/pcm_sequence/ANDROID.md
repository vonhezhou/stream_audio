# Android 模拟器输出波形对照

仅在名为 sequence_wave 的专用临时 AVD 使用，回采包含该模拟器的所有播放。不要在有个人音频的环境运行。使用 Android SDK Emulator 37.1.11、API 33 arm64 Google APIs 与 Debug 示例。启动时加 `-grpc 8558 -grpc-use-token`，确认日志显示监听 127.0.0.1 且要求 token。记录日志中 Advertising in 对应的文件路径为 DISCOVERY，不归档其内容。使用独立 Python 虚拟环境安装 grpcio-tools（本轮 1.80.1），分析器使用 NumPy、SciPy。

在仓库根目录、已能运行示例集成测试时执行。若使用默认端口以外的模拟器，按实际 adb 序列号修改 DEVICE。先构建示例，避免首次 Gradle 构建占满采集时间。

```sh
work=$(mktemp -d)
proto="$ANDROID_HOME/emulator/lib"
python3 -m grpc_tools.protoc -I "$proto" --python_out="$work" --grpc_python_out="$work" emulator_controller.proto
PYTHONPATH="$work" python3 tool/pcm_sequence/capture_android.py "$DISCOVERY" "$work/playback.raw" &
capture=$!
(cd example && flutter test --no-pub -d "$DEVICE" integration_test/sequence_wave_test.dart -r expanded)
wait "$capture"
python3 tool/pcm_sequence/test_android_wave.py
python3 tool/pcm_sequence/android_wave.py "$work/playback.raw"
```

默认采集 45 秒，文件不存在时才创建。前半组为单请求，后半组在第 11,999 帧拆为两个请求。每组各 24,000 帧、48 kHz 单声道。暂停时预填全部帧再起播。仅 Debug 示例通过反射在 worker 上检查未绕回的环形缓冲内容、AudioTrack 写入总数和零播放头，不保存应用音频。插件私有字段变更时同步更新宿主。

分析器分别在回采的左右声道寻找参考信号接缝前后的两次匹配。before、after 各项为匹配起点减参考起点的帧数、归一化相关系数，按单请求、双请求顺序排列。shift 为相邻窗口偏移差。两边分别检查 6,000 帧宽窗口与 240 帧定位窗口，要求所有相关系数至少 0.95 且偏移差为零。低相关时偏移差不能解释为实际插入帧数。任一失败退出 1。回放归档样本可直接解压 checked.s16le.gz 后运行分析器。

## API 33 首次输出与播放顺序

专用模拟器以 `-no-audio -grpc 8558 -grpc-use-token` 启动，保持 hw.audioInput=no。采用前述双声道录制命令，增加 `--packets "$work/packets.txt"`，每组使用不同目录。先用 Debug 示例核对预填和播放头，再分别采集以下四组。在同一模拟器逐组执行，每轮一次 45 秒回采，等待采集进程正常结束。

| 归档目录 | 传给 flutter test 的额外参数 | 录音顺序 |
|---|---|---|
| forward | 无 | 单请求、双请求 |
| reverse | `--dart-define=SPLIT_FIRST=true` | 双请求、单请求 |
| warm-forward | `--dart-define=WAVE_SILENT_CONTROL=true` | 静音、单请求、双请求 |
| warm-reverse | 同时传入上述两个参数 | 静音、双请求、单请求 |

静音使用单独的原生 AudioTrack 一次写入 62,400 帧零值，释放后才创建序列。每条测试音轨均在暂停时预填 24,000 帧，再约每 20 ms 在输出工作线程读取播放头及 underrunCount。要求播放头单调，到达 18,000 帧时仍未自然排空，欠载计数为零。WAVE_TRACK 只代表观察到该位置为止的应用层状态。主验收仍以 android_wave.py 的原始窗口为准，不对齐中途位移，不补帧。

复算[归档](../m6/results/2026-12-21/android-order/)时设置 work 为临时目录，按以下命令逐一比对。exit-code 是宽窗和短窗联合验收退出码。interrupted 只有采集端中断的副本，不计入四轮对照。windows 数组始终按录音时间排列，反向录音须给周期工具添加 --split-first 以正确标记逻辑播放。

```sh
root=tool/m6/results/2026-12-21/android-order
for name in interrupted forward reverse warm-forward warm-reverse; do
  d="$root/$name"
  gzip -dc "$d/capture.s16le.gz" > "$work/order.raw"
  if [ "$name" != interrupted ]; then
    test "$(wc -c < "$work/order.raw" | tr -d ' ')" = "$(awk '{n+=$2} END{print n*4}' "$d/packets.txt")" || exit 1
  fi
  rc=0
  python3 -B tool/pcm_sequence/android_wave.py "$work/order.raw" > "$work/windows.json" || rc=$?
  test "$rc" = "$(cat "$d/exit-code")" || exit 1
  diff -u "$d/windows.json" "$work/windows.json" || exit 1
  flag=
  case "$name" in *reverse) flag=--split-first ;; esac
  for mode in single split; do
    python3 -B tool/pcm_sequence/virtio_fill.py --period 1056 --playback "$mode" $flag "$d/capture.s16le.gz" > "$work/$mode.json" || exit 1
    diff -u "$d/$mode.json" "$work/$mode.json" || exit 1
  done
done
```

## 单次写入与回采校准

专用 AVD 使用 `-no-audio -grpc 8558 -grpc-use-token`，禁用宿主音频播放后仍可使用 streamAudio。API 24 default arm64 的 AudioFlinger 报告 48 kHz，实测从 gRPC 请求 44.1 kHz 才能保留原帧数。此现象只在该环境验证，不据此改变播放器采样率。校准不重采样、不截断，不允许调整结果直到通过。

在上面的回采命令中为 capture_android.py 增加 `--rate 44100`，先在 flutter test 添加 `--dart-define=DIRECT_AUDIO_TRACK=true` 运行原生对照，在 android_wave.py 添加 `--control`。该模式将两段完全相同的信号和前、中、后各 4,800 帧静音合为 62,400 帧，一次非阻塞写入 AudioTrack，起播前检查写满，尾静音内检查应用层欠载计数。整段相关系数至少 0.95，两个起点必须相隔 28,800 帧。另取新输出文件，去掉 DIRECT_AUDIO_TRACK 和 --control 重新采集单请求与双请求，保持同一回采率。校准失败时保留记录，不将结果视为插件接缝的证据。

## 独立压缩文件

复用相同的专用 API 24 模拟器。在根目录执行，DEVICE 为 emulator-5580 等专用模拟器 ID，使用和上文相同的 work、DISCOVERY、Python 环境。需要 FFmpeg。输入文件只生成一次，后续复算复用同一份 JSON。若更换输入，重新建立原生参考。

```sh
python3 tool/pcm_sequence/decoded_wave.py "$work/decoded.json"
(cd example && flutter test --no-pub --no-uninstall -d "$DEVICE" \
  --dart-define=NATIVE_WAVE_REFERENCE=true --dart-define-from-file="$work/decoded.json" \
  integration_test/decoded_wave_probe.dart -r expanded)
mkdir "$work/references"
for i in 0 1 2 3 4 5 6 7; do
  "$ANDROID_HOME/platform-tools/adb" -s "$DEVICE" exec-out run-as dev.streamaudio.stream_audio_example \
    cat "files/wave-$i.s16le" > "$work/references/wave-$i.s16le"
done
PYTHONPATH="$work" python3 tool/pcm_sequence/capture_android.py "$DISCOVERY" "$work/coded.raw" --rate 44100 &
capture=$!
(cd example && flutter test --no-pub -d "$DEVICE" --dart-define-from-file="$work/decoded.json" \
  integration_test/decoded_wave_probe.dart -r expanded)
wait "$capture"
python3 tool/pcm_sequence/decoded_wave.py "$work/decoded.json" --capture "$work/coded.raw" --native "$work/references"
python3 tool/pcm_sequence/decoded_wave.py "$work/decoded.json" --capture "$work/coded.raw"
python3 -B -m unittest discover -s tool/pcm_sequence -p 'test_*wave.py'
```

第一遍每份文件单独建序列，暂停后只解码一个请求。Debug 宿主检查原生边界、帧格式及环形缓冲没有绕回，将完整参考写到示例私有目录。第二遍每两份共用一个输出，按首字节和剩余字节分两次写，确认两个解码器及同一代的两次标记。两遍均使用一秒测试容量。前后整段及接缝两侧各 6,000 帧须对齐，左右声道均须通过。使用 --native 时要求每份参考与独立 FFmpeg 解码的帧数相等，且中段与输入相符。记录中段偏移和尾零，不移动参考。最后一条 FFmpeg 直接比对在 API 24 的 MP3 上会失败，独立报告，不覆盖原生接缝结果。

复算[归档](../m6/results/2026-12-21/android-calibration/)时，解压各 .s16le.gz 为原始双声道数据。direct 和 control24、native24control 使用 --control，noaudio 与 native24sequence 使用普通 PCM 分析。coded24 结合归档的 decoded.json 和 references 目录复算。采集参数分别见[验证记录](../../docs/VALIDATION.md#android-原生对照与跨请求波形)。

## 连续撤销与解码窗口回绕

在 example 目录指定专用 Android 模拟器的 DEVICE，使用 Debug 示例和内置 8 秒单声道 Ogg Opus 文件。此项只核对应用缓冲，不需要外部采集器。Flutter 全局禁用 Android 时为本次命令指定独立的 XDG_CONFIG_HOME。

```sh
flutter test --no-pub -d "$DEVICE" integration_test/decoded_sequence_test.dart --plain-name 'Android decoder ring end' -r expanded
```

输出输入环设为 1 MiB，保留第一代 768,000 字节原始解码结果与 960 字节测试后继。输出环在此场景不回绕。解码器仍使用 2.5 秒加 65,536 字节的窗口。调试宿主在主线程复核实际窗口容量和已生成的字节数，在输出 worker 上核对暂停、播放头、已写入和排队的总量。第一次冻结时只复制未播放的 Ogg 部分。第二代逐字节对比并检查新的 960 字节后继，第三代只允许保留段，检查后释放参考。音频不经过 Dart 回传，也不写入文件。

日志 REPLAY_WINDOW 的 cursors 为两次实际冻结帧，matchedBytes 依次为参考长度及两次匹配长度。首个游标乘二应小于 611,072 字节，即解码环第二次绕回的位置。剩余字节应为 (384,000 − 首个游标) × 2。最终进度必须为 8,000,000 微秒。该结果不能用于判断 AudioTrack 下游的静音或重采样。

## API 33 同步双路定位

专用 AVD 上先用 `adb -s "$DEVICE" shell dumpsys media.audio_flinger` 核对扬声器的 HAL frame count 和采样率。本轮分别为 1056 帧和 48000 Hz。使用上面的 DIRECT_AUDIO_TRACK 对照，保持完整原生写入和欠载断言。先并发运行两次 capture_android.py，分别指定 --rate 48000 和 44100，输出到不同文件。可用 --packets 另存每包时间戳和帧数。第二轮只启动一个 48 kHz 客户端，同时使用以下命令录制专用模拟器。仅保留测试音轨，录制期间不在模拟器中运行个人应用。

```sh
adb -s "$DEVICE" emu screenrecord start --size 160x320 --fps 2 --time-limit 35 "$work/control.webm"
# 在录制窗口内进行原生单次写入和 gRPC 回采，播放完成后停止。
adb -s "$DEVICE" emu screenrecord stop
ffmpeg -i "$work/control.webm" -map 0:a:0 -c:a copy "$work/audio.webm"
```

在 [android-period 归档](../m6/results/2026-12-21/android-period/)上复算时，设置 archive 为归档路径。所有文件为双声道。只对诊断副本按声明的固定比例转换速率，不移动信号中间的帧。

```sh
for name in pair-48000 pair-44100 parallel; do
  gzip -dc "$archive/$name.s16le.gz" > "$work/$name.raw"
done
ffmpeg -i "$archive/audio.webm" -ar 48000 -f s16le "$work/webm.raw"
python3 tool/pcm_sequence/period_trace.py "$work/pair-48000.raw" "$work/pair-44100.raw" --period 1056 --second-rate 44100
python3 tool/pcm_sequence/period_trace.py "$work/parallel.raw" "$work/webm.raw" --period 1056
```

按原生写入起点划分输出周期，只在两份已知信号内部匹配。各块两侧去掉 32 帧滤波过渡，剩余不足 300 帧时不参与定位。逐块记录与已知信号的相对起点，比较两次采集的左右声道在相邻可匹配块之间的位移变化。无法匹配或两路不一致时退出非零。sameChanges 只说明位移变化一致，**不代表连续播放通过**。原始校准仍由 android_wave.py --control 单独判断。

## API 33 虚拟声卡填充

[归档](../m6/results/2026-12-21/android-virtio/)使用与上面相同的专用 API 33 Google APIs arm64 AVD 和已认证的本地 gRPC。hw.audioInput=no。诊断轮启动时指定 `-audio wav` 和 QEMU_WAV_PATH，退出后仍没有宿主 WAV 文件，实际分析的是 48 kHz 原始 gRPC 双声道。直接调用系统 tinyplay 播放合成文件，绕过插件、AudioTrack 和 AudioFlinger 的播放路径。仅在新建、没有个人数据的专用调试 AVD 中运行以下命令。真实设备不在此测试范围。

```sh
adb -s "$DEVICE" emu avd name  # 必须是 sequence_wave
adb -s "$DEVICE" root
adb -s "$DEVICE" wait-for-device
adb -s "$DEVICE" shell 'cat /proc/asound/cards; cat /proc/asound/pcm; tinypcminfo -D 0 -d 0'
python3 tool/pcm_sequence/virtio_fill.py --generate "$work/padded.wav"
adb -s "$DEVICE" push "$work/padded.wav" /data/local/tmp/sa-padded.wav
for args in '1056 4' '960 4' '768 4' '1920 4' '1056 12'; do
  set -- $args
  name=p$1-n$2
  PYTHONPATH="$work" python3 tool/pcm_sequence/capture_android.py "$DISCOVERY" "$work/$name.raw" --packets "$work/$name.txt" --seconds 4 &
  capture=$!
  sleep 1
  adb -s "$DEVICE" shell tinyplay /data/local/tmp/sa-padded.wav -D 0 -d 0 -p "$1" -n "$2"
  wait "$capture"
done
```

tiny1056 是首轮 62,400 帧对照，回采不足以覆盖第二段。后续五轮在文件末尾增加 22,080 帧静音至 84,480 帧，确保总长度是各周期的整数倍，两个测试信号与中间静音保持不变。每个采集文件的 .txt 为包时间戳和帧数。复算时无需模拟器。

```sh
root=tool/m6/results/2026-12-21
probe=tool/pcm_sequence/virtio_fill.py
python3 "$probe" --period 1056 "$root/android-virtio/p1056-n4.s16le.gz"
python3 "$probe" --period 1056 "$root/android-period/parallel.s16le.gz"
python3 "$probe" --period 1056 --playback split "$root/android-wave/checked.s16le.gz"
python3 -B -m unittest discover -s tool/pcm_sequence -p 'test_*.py'
```

原生单次写入用默认模式。两次独立插件播放必须分别指定 --playback single 和 --playback split，时间原点各自从零开始。API 24 录音采用同一 1,056 帧分析网格作为阴性对照，不推断其设备周期。若任一声道的周期窗口匹配低于 0.95 或两声道不一致，报告 unresolved 并退出 1。退出 0 只表示可分析。原始整段校准和宽窄窗口仍使用 android_wave.py 判断。

仅检查同一信号内相邻匹配块的正向位移。一个周期整除 16 的位移计入 candidates，其余单列为 otherShifts。去掉两端各 4 帧滤波过渡，取完整的 8 帧周期，至少 32 帧。检测双声道幅值峰值为 2、每声道基频幅值在 1.7–2.4 之间、右声道相对左声道相位约 π/4（容差 0.16 弧度）。这是对当前模拟器输出的离线特征检查，不用于修复、移动或裁剪任何回采或业务音频。所有位移均保留在 trace.changes。恰好两倍填充量时，另外按固定中点检查两半，保留整段判断。排除过渡后仅有 16 或 24 帧完整周期时仅列 shortSpectrum，不判定命中。更短窗口不计算频谱。

### 短位移与低相关块复核

在仓库根目录运行。使用已存的原始双声道录音，无需启动模拟器。两份结果分别对应 android-shifts 下的 virtio-template.json 和 period-overlap.json。

```sh
root=tool/m6/results/2026-12-21
python3 -B tool/pcm_sequence/virtio_template.py "$root"
python3 -B tool/pcm_sequence/period_overlap.py "$root"
python3 -B -m unittest discover -s tool/pcm_sequence -p 'test_*.py'
```

virtio_template 先重算并核对 android-virtio 的 15 份报告。模板只用 p768-n4 中通过原频谱判据的 8 个 48 帧区间。去掉两端各 4 帧后，按相对原始右端的帧号模 8，取各相位左右声道的中位数。比较时不改变任何边界，至少保留 8 帧。固定相位的各采样点绝对偏差至多 1，其他七个相位各自至少有一个偏差超过 1，核心峰值须为 2，左右差值绝对值须至少一次为 2。阴性检查遍历 API 24 录音全部连续 8 帧及 8 种相位，仅要求偏差不超过 1。判据来自同批数据的探索，未独立估计误报率。consistent 仅指与模板一致，不能代替频谱命中或波形验收。

stereoPhase 作为补充记录，先转浮点再取左减右，消除两声道共有的单声道信号，保留原区间边缘。取前述模板左右差值，按末端固定相位和另外七个相位分别计算归一化内积，报告固定相位及其他相位最大值。不足 8 帧或差值全零时不评分。短区间 controls 用另一遍和 API 24 同一源位置作对照，按起始偏移及此前位移定位，不在邻域内搜索，跳过对照本身也有位移的边界。edgeSamples 在不足一周期时记录原始采样及两侧各四帧。这些结果用于复核，不改变旧判据。

period_overlap 只验证根据这些录音局部相关峰提出的固定假设。假设同一源边界 B 在前后窗口的回采偏移为 A 和 C，A 大于 C。检查 [B+C, B+A) 内实际录音与两段相邻源信号、等权相加信号的归一化内积。左右外侧各隔 4 帧取 64 帧核对偏移。第二遍播放在源边界前后分别定位，保留两侧原始偏移，锚点要求至少 0.95 且双声道偏移一致。直接相加，另报残差二范数除以观测信号二范数，不拟合增益。tiny1056 仅检查预期尾部长度与最后 128 个已有帧。任何一种诊断都不对录音删帧、补帧或改写原报告。

## 首帧与混音周期对照

沿用上述专用 API 33 模拟器及 45 秒 gRPC 采集。每组在独立测试进程播放，均不加静音音轨。归档目录名末尾的 forward 表示单请求先播，reverse 使用 `--dart-define=SPLIT_FIRST=true`。其余参数按下表选择。

| 前缀 | 额外 dart-define | 音频时间线 |
| --- | --- | --- |
| default | 无，默认 testWidgets | 无 |
| drawn | WAVE_DRAW_FRAME=true，主动绘制空白首帧 | 无 |
| default-idle | WAVE_IDLE=true | 空闲时采集 |
| drawn-idle | WAVE_DRAW_FRAME=true 和 WAVE_IDLE=true | 空闲时采集 |
| deferred-idle | WAVE_DEFER_FRAME=true 和 WAVE_IDLE=true，普通 test 宿主不绘制首帧 | 空闲时采集 |
| immediate | 无，默认 testWidgets | 安装开始时采集 |

空闲组在创建音轨前统一等待 4 秒。测试日志出现 WAVE_IDLE 后 1 秒在另一终端运行下列命令，先核对启动窗口，再开始音频计时。归档 window.txt 仅保留窗口类型。immediate 组不采集窗口，在 Flutter 开始安装时直接执行第二条命令。只在专用模拟器使用，不采集个人设备上的音频。核对 `dumpsys media.audio_flinger` 输出为 48 kHz、1,056 帧周期。

```sh
adb -s "$DEVICE" shell dumpsys window windows | grep -E 'Window #[0-9]+ .*stream_audio_example'
adb -s "$DEVICE" shell atrace -t 7 -b 4096 audio > "$work/audio.trace"
gzip -nc "$work/audio.trace" > "$work/audio.trace.gz"
```

android_mixer.py 只接受两遍各 24,000 帧的暂停预填夹具。按 AudioOut 线程关联非零 nRdy 与紧随其后的 write 区间，忽略上一条音轨的剩余零值及尾部 sleep。每遍校验 23 次写入，剩余帧数从 24,000 每次减少 1,056 直至 768。按录音顺序匹配双声道一致的周期位移。endFromFirstStartUs 为本周期写入结束相对首个写入开始的微秒数，sourceOffsetUs 为该源块的标称偏移。两者都没有对齐到宿主回采的绝对时间。write 返回不能证明虚拟声卡此时已收到样本。

在仓库根目录运行以下命令复核[归档](../m6/results/2026-12-21/android-frame/)。复核要求每次的退出码和报告与实测一致，原始验收退出码 1 表示波形未通过。

```sh
set -e
root=tool/m6/results/2026-12-21/android-frame
work=$(mktemp -d)
for d in "$root"/*; do
  gzip -dc "$d/capture.s16le.gz" > "$work/out.raw"
  test "$(wc -c < "$work/out.raw" | tr -d ' ')" = "$(awk '{n+=$2} END{print n*4}' "$d/packets.txt")"
  rc=0
  python3 -B tool/pcm_sequence/android_wave.py "$work/out.raw" > "$work/windows.json" || rc=$?
  test "$rc" = "$(cat "$d/exit-code")"
  diff -u "$d/windows.json" "$work/windows.json"
  flag=
  case "$d" in *reverse) flag=--split-first ;; esac
  for mode in single split; do
    python3 -B tool/pcm_sequence/virtio_fill.py --period 1056 --playback "$mode" $flag "$d/capture.s16le.gz" > "$work/$mode.json"
    diff -u "$d/$mode.json" "$work/$mode.json"
  done
  if test -f "$d/audio.trace.gz"; then
    python3 -B tool/pcm_sequence/android_mixer.py "$d" > "$work/mixer.json"
    diff -u "$d/mixer.json" "$work/mixer.json"
  fi
  echo "$d verified, waveform exit $rc"
done
```

### 回采包边界复算

在仓库根目录执行，需已有 NumPy 和 SciPy。

```sh
root=tool/m6/results/2026-12-21
python3 -B -m unittest discover -s tool/pcm_sequence -p 'test_*.py'
python3 -B tool/pcm_sequence/android_packets.py "$root" > /tmp/android-packets-check.json
diff -u "$root/android-packets.json" /tmp/android-packets-check.json
```

固定读取 android-frame 与 android-order 的 16 个完整目录，不使用 interrupted。对照 packets.txt 的微秒时间戳、双声道帧数与 capture.s16le.gz 总长度。重新计算两次播放的双声道周期位置，逐项核对 single.json 和 split.json。边界是后一包第一帧的下标，位移按左闭右开区间分类。inside 只数严格位于区间内的边界，framesSincePreviousEdge 从终点向前找严格在它之前的边界。

从录音开头连续统计 65–67 帧的短包。若有 n 个短包，就从录音第 0 帧开始按固定 66 帧取 n 个窗口，使用 virtio_fill.signature，不逐包重置相位。后播对照从第二遍信号起点取同样数量的窗口。unconfirmed 和 secondPlaybackMatches 均记录从零开始的窗口编号。该工具不改变 android_wave 的通过条件。

### 同源周期配对复核

```sh
root=tool/m6/results/2026-12-21
python3 -B tool/pcm_sequence/android_packets.py "$root" --controls > /tmp/android-packet-controls.json
diff -u "$root/android-packet-controls.json" /tmp/android-packet-controls.json
```

先用 android-virtio/p768-n4.json 对应的独立录音重建固定模板，再逐份核对 single 和 split 定位结果。observed 取实际位移区间，control 从另一遍同一源周期起点取相同长度。若两遍在相同周期均有位移、区间越界或定位报告不一致则拒绝对照。132 帧同时保留整段和对半结果。短于 16 帧时 comparison 为空，phase 仅作观察，不能替代模板或宽窗判定。

### 两次起播之间的混音写入

先按前文复算单请求、双请求的源周期报告及 packets.txt，需有 NumPy 和 SciPy。仅使用含完整 audio.trace.gz 的八组。在仓库根目录运行以下命令复核归档，单组命令为 python3 -B tool/pcm_sequence/android_mixer.py 录音目录 --span。

```sh
python3 -B - <<'PYTHON'
from pathlib import Path
import json, subprocess
root = Path('tool/m6/results/2026-12-21/android-frame')
rows = {}
for path in sorted(root.glob('*/audio.trace.gz')):
    d = path.parent
    cmd = ['python3', '-B', 'tool/pcm_sequence/android_mixer.py', str(d)]
    assert subprocess.check_output(cmd) == (d/'mixer.json').read_bytes()
    rows[d.name] = json.loads(subprocess.check_output(cmd + ['--span']))
assert len(rows) == 8 and rows == json.loads((root.parent/'android-spans.json').read_text())
PYTHON
```

mixerPeriods 含第一遍的 23 次写入及两遍之间同一线程的 betweenWrites，不含后播首写。residualFrames 是两遍首段起点间距扣除名义周期总帧数与先播整段位移后的余量。跨线程、先播中途额外写入、时序不明或余量非零会退出非零。packetIndices 从零开始，落在包边界上的帧属于后一包。packetGapUs 比较两遍信号首帧所在回采包的时间戳，mixerStartGapUs 和 mixerEndGapUs 分别比较两遍首写的开始和末写的结束。该检查不改变原始波形通过条件。

### 待机与相邻起播

沿用首帧对照的 API 33 专用模拟器和 WAVE_IDLE=true。idle8 加 --dart-define=WAVE_STANDBY=true，adjacent 保持默认，reverse 另加 --dart-define=SPLIT_FIRST=true。四组均不加预播。启动 Flutter 前通过 adb -s "$DEVICE" shell dumpsys media.audio_flinger 保存两个 Output thread 的 Standby、Sample rate 与 HAL frame count 至 before.txt。WAVE_IDLE 出现时同时启动 18 秒回采（含 packets.txt）和 atrace -t 16 -b 8192 audio，WAVE_STANDBY 出现 6 秒后再次保存上述状态至 between.txt。归档只保留测试输出线程的这几项状态和 WAVE_ 开头的应用记录。

复算时使用“首帧与混音周期对照”的原始波形复核循环，将 root 换为 tool/m6/results/2026-12-21/android-standby。再运行以下命令。

```sh
root=tool/m6/results/2026-12-21/android-standby
for d in "$root"/idle8-*; do python3 -B tool/pcm_sequence/android_mixer.py "$d" --standby; done
for d in "$root"/adjacent-*; do python3 -B tool/pcm_sequence/android_mixer.py "$d" --span; done
```

--standby 要求 between.txt 各输出均待机，且两遍之间只有一次大于 1 秒的回采包间隔。该阈值只用于八秒间隔夹具。按此拆分包清单，signalFrame 从每次回采开始计算，shortPackets 为连续 65–67 帧的包数。待机时回采没有保留连续墙钟下的全部帧，不使用 --span 推算间距。这两种计时检查都不代替 android_wave.py 的宽窗和短窗验收。

同源复核执行 `python3 -B tool/pcm_sequence/android_packets.py tool/m6/results/2026-12-21 --standby-controls`。逐一校验四组的 single.json 和 split.json，再从独立的 p768-n4 录音学习模板。packet 给出原始回采帧坐标和跨包情况，observed 与 control 分别是位移处及另一遍相同源周期的固定窗口。待机恢复后也可能出现位移，因此按源位置选择对照，不假定后播无位移。相位并列时保留未确认结果。

### 固定宽窗与周期位移

在仓库根目录执行以下命令。使用现有 NumPy、SciPy 环境及归档，运行时不连接设备。

```sh
python3 -B -m unittest discover -s tool/pcm_sequence -p 'test_*.py'
python3 -B tool/pcm_sequence/android_wide.py tool/m6/results/2026-12-21 > /tmp/android-wide.json
cmp /tmp/android-wide.json tool/m6/results/2026-12-21/android-wide.json
```

脚本从原始录音重算两声道周期轨迹和原始窗口，要求与 single.json 和 split.json 一致。按实际播放顺序提取 rawMinimum、rawDelta 与 rawPassed。窗前位移只确定起点。对源区间 [5999, 17999)，templateOnly 仅累计窗内固定相位模板命中的位移，allOffsets 累计全部已测位移，两项都报告接缝前、后各自两声道的最低相关系数。weakestTile 取后一种映射下 50 个固定小窗的最低值及其源起点。只按周期轨迹索引样本，不搜索最优位置，不写回录音。脚本退出 0 表示诊断完成，原始验收以 android_wave.py 为准。

### 逐周期独立定位

在仓库根目录用已有的 NumPy 和 SciPy 复算，无需设备。

```sh
root=tool/m6/results/2026-12-21
python3 -B -m unittest discover -s tool/pcm_sequence -p 'test_*.py'
python3 -B tool/pcm_sequence/android_plateaus.py "$root" > /tmp/android-plateaus.json
cmp /tmp/android-plateaus.json "$root/android-plateaus.json"
```

先核对独立校准录音 noaudio-split 的既有轨迹，用它读取每个 8 帧恒值区间内下标 2 至 5 的量化值。对目标录音按 1056 源帧分块，全录音查找每个周期的双声道完全匹配，包含最后的短周期。先定位再按播放顺序对应单请求与双请求。出现不足或多于两组候选会拒绝对照。另用早期异常录音 checked 记录缺少或多出候选的周期。

ambiguous 每项给出源周期起点和录音起点候选的闭区间。definite 记录所有不含零的步长差区间，按本周期最早起点减前周期最晚起点、最晚起点减前周期最早起点，再分别减 1056。seam 以每个候选的第 11999 源帧为中心，保留左声道六帧值、双声道相等和单调性判断。工具只报告诊断，不以中间样本相同替代原始宽窗验收。

### 电平转换与相邻周期相位

在仓库根目录按上述方式复算逐周期定位，再运行以下命令。

```sh
root=tool/m6/results/2026-12-21
python3 -B tool/pcm_sequence/android_edges.py "$root" | cmp - "$root/android-edges.json"
```

取每个周期最早的中间样本匹配位置。相邻电平间取前一电平的最后三帧和后一电平的最初三帧，要求左右一致、两端等于校准电平、中间单调，等值时必须恒定。连续周期交界另查同样的六帧。只在周期内部用幅差至少 100 的转换估算相位，降低小幅度量化误差。五个相邻差分除以带符号的总幅差后，按 −2 至 2 加权求和，理想阶跃为零。

每周期将重心最小、最大值加到候选起点。后一周期最早位置减前一周期最晚位置，再减 1056，反向选端点得到上界。只有整个范围严格落在同一整数两侧半帧以内才报告 nearest，否则保留 null。gaps 包含非零和未决结果。对位移区间各端向内留出两帧，检查剩余样本是否在 ±2 内，并从两侧各三帧源信号向内检查超出 ±2 的部分是否同号且幅度单调不增。区间不足五帧时 envelope 为 null。报告只用于测量，不能按推算位移删除音频。

### 回采包时序对照

复用上节的 20 份录音和独立电平定位。只读取归档，不连接设备。

```sh
python3 -B -m unittest discover -s tool/pcm_sequence -p 'test_*.py'
python3 -B tool/pcm_sequence/android_cadence.py tool/m6/results/2026-12-21 | cmp - tool/m6/results/2026-12-22/android-cadence.json
```

每遍从第二个混音周期起检查 22 个起点。包边界是该包及之前所有包帧数之和，首帧从零计。near 表示候选起点都在边界至其后两帧内，ambiguous 表示只有部分在内，away 表示都在范围外。遇到多个包边界、缺少前一个包或跨越待机间隔时拒绝推算。cases 保留有位移或靠近包边界的周期，paired 取另一遍相同源周期。residual 等于相邻包时间戳差（微秒）乘 0.048 减当前包长，正值不等于内容丢失。原始连续性验收仍运行 android_wave.py。

### 周期位移与跳变形状

复用 2026-12-21 归档中的双遍录音和 tinyplay 直接输出，无需启动模拟器。

```sh
root=tool/m6/results/2026-12-21
python3 -B -m unittest discover -s tool/pcm_sequence -p 'test_*.py'
python3 -B tool/pcm_sequence/android_phase.py "$root" | cmp - tool/m6/results/2026-12-22/android-phase.json
python3 -B tool/pcm_sequence/android_phase.py "$root" --minimum 20
```

在每段内部取相邻两个电平交界前后各一帧，左右声道必须相同。分别减前一电平，再除以带符号的电平差。默认只取幅差至少 30 的转换，另以 20 复算。排除相邻混音周期间的边缘和疑似填充样本。用中间电平定位、跳变重心约束相邻间距，保留所有整段可行位置。

假设相位随帧号 t 按 (147 × t) mod 160 变化。147/160 取自 44100/48000，作为可检验的周期模型，不据此断定经过何种重采样器。每个电平持续八帧，因此前一周期覆盖 20 档相位，取各档中位数，环形线性插值预测后一周期。缺档时报错。每组 observed 的两个数依次为按实际位置预测、按扣除当次位移的位置预测的平均绝对误差。后者模拟先形成波形、再插入帧，后一周期的跳变形状仍沿用原相位。lateControl 取另一遍同一位置的无位移信号，只给观测位置加相同帧数，两项误差顺序不变。每组内有多行表示整体对齐有歧义。位移为 160 的倍数时两项相同，无法区分。

tinyplay 使用原始未缩放电平和原有左右声道一致的周期定位。只统计两侧完整周期都在同一段信号内的正位移。excluded 仅计原报告 candidates 和 otherShifts 中不满足此条件的位置。未能定位的录音单列。脚本完成只表示可复算，原始宽窗验收仍由 android_wave.py 执行。

### 位移后的回采包内位置

在仓库根目录运行。只读取原始双声道回采、已有诊断报告和回采包时间戳、帧数。

```sh
python3 -B -m unittest discover -s tool/pcm_sequence -p 'test_*.py'
python3 -B tool/pcm_sequence/android_packet_position.py tool/m6/results/2026-12-21 | cmp - tool/m6/results/2026-12-22/android-packet-position.json
```

沿用逐周期电平定位的全部候选和跳变重心给出的相邻位移。直接输出另复算对应双声道报告，只比较同一遍信号内部两侧周期完整的位置。包边界归入下一包。first 和 last 各为零起算包序号、包内偏移、包长。偏移的两倍小于包长为前半包，候选跨过包边界或中点时标记 uncertain。shift 和 steady 统计当前起点，before 只扣除当次位移，minusOne 和 plusOne 分别向前和向后移一帧，不搜索最佳位置。包长按位移事件计数，不去重。见[结果和反例](../../docs/VALIDATION.md#api-33-位移后的回采包内位置)。

### 模拟器音频选项对照

使用[虚拟声卡填充](#api-33-虚拟声卡填充)中的专用 sequence_wave、认证的本地 gRPC 和 84480 帧 padded.wav。API 33 Google APIs arm64，关闭音频输入，使用无窗口、无快照和 swiftshader_indirect。每次从相同初始数据盘的独立写入层启动，依次使用 silent（-no-audio）、wav（-audio wav）、back（-no-audio）、repeat（-audio wav）。每轮使用独立 QEMU_WAV_PATH。重新检查专用模拟器名称和认证端口，重新读取 DISCOVERY，推送同一文件。每轮循环四次，name 取组名加 -1 至 -4。先启动 capture_android.py，时长四秒，保留 --packets；一秒后运行 tinyplay，参数固定为 -D 0 -d 0 -p 1056 -n 4。组内不重启模拟器。

每份保留原始双声道 PCM 的 gzip 副本、包时间戳和长度 txt、virtio_fill.py --period 1056 的 JSON 及 android_wave.py --control 的退出码 .exit。后者要求双声道整段及两档窗口通过。诊断工具能够定位周期不表示波形通过。离线复验不需要设备。

```sh
out=tool/m6/results/2026-12-22/android-modes
python3 -B -m unittest discover -s tool/pcm_sequence -p 'test_*.py'
python3 -B tool/pcm_sequence/android_modes.py "$out" | cmp - "$out/report.json"
```

common 计 557、558、1114、1115 帧的包，遇到其他包长就重新划段。grids 每段从累计余差 0 开始，每包累加 147 × 包长减 160 × 对应的 512 或 1024 帧。span147 为所有前缀累计余差的极差，小于 147 表示存在一个全段共用的取整相位。打乱长短包顺序可以保持总长却不满足这个条件。firstCopy 和 secondCopy 按源帧区分两遍信号，fill66 只计两侧周期完整且命中原始频谱判据的 66 帧位移。详见[结果与限制](../../docs/VALIDATION.md#api-33-模拟器音频选项对照)。

### 来宾 ALSA 队列与位移

只在前述专用 sequence_wave 调试模拟器中运行。核对虚拟声卡身份、模拟器名称和仅本机可用的认证回采端口。使用上节生成的 84480 帧 padded.wav。该文件由 virtio_fill.py 固定生成，以下去掉 44 字节头的命令不适用于其他 WAV。按模拟器音频选项分别冷启动，均使用 adb root，关闭音频输入。

```sh
bin="$ANDROID_HOME/ndk/28.2.13676358/toolchains/llvm/prebuilt/darwin-x86_64/bin"
"$bin/aarch64-linux-android33-clang" -std=c11 -D_DEFAULT_SOURCE -Wall -Wextra -Werror -O2 tool/pcm_sequence/android_alsa.c -o "$work/alsa"
tail -c +45 "$work/padded.wav" > "$work/padded.raw"
test "$(adb -s "$DEVICE" emu avd name | tr -d '\r' | head -1)" = sequence_wave || exit 1
adb -s "$DEVICE" push "$work/alsa" "$work/padded.raw" /data/local/tmp/
adb -s "$DEVICE" shell 'chmod 700 /data/local/tmp/alsa; /data/local/tmp/alsa --starve < /data/local/tmp/padded.raw' > "$work/starve.txt"
adb -s "$DEVICE" exec-out '/data/local/tmp/alsa < /data/local/tmp/padded.raw' > "$work/play.status"
```

断供对照单独运行。正常回采时每轮在最后一条命令前一秒启动 capture_android.py，时长四秒，保存 --packets。每组四次，分别保留原始 PCM 的 gzip、包表、virtio_fill.py --period 1056 的 JSON、android_wave.py --control 的退出码和探针输出。这里的 .exit 是原始波形验收结果。trace 与 wav 两组使用 -audio wav，silent 使用 -no-audio。带 --starve 的两次对照分别为 trace-starve 和 silent-starve。

W 行依次是写入前后单调微秒和累计写入帧数。S 行是状态查询前后单调微秒、appl_ptr、hw_ptr 和状态码。读取前后依次采时，延迟打印。相邻采样只用已知提交量减后一个消费游标，负值按零处理。时间或游标回退拒绝复算。跨越位置用前一次采样开始至后一次采样结束夹住，不假定读取间隔等于计划的 1 ms。探针时间戳向下取整到微秒，游标跨越区间的右端加 1 µs 后再做区间差。spanUs 与 maxSpanUs 是原始读数差。

每遍取第 5 或 32 个周期起点至其后第 21 个周期起点，周期编号从零开始。按源帧在同一份状态表上定位，位移只计起点之后至终点处，比较 22176 帧标称时长和两次游标跨越之间的耗时范围。额外帧数上界为 (elapsedUs[1] − 462000) × 0.048。adjacentUs 将两个游标位置同时偏移 ±1056 帧，回采比较区间保持不变。全程不混用来宾和宿主的绝对时钟。

```sh
out=tool/m6/results/2026-12-22/android-alsa
python3 -B -m unittest discover -s tool/pcm_sequence -p 'test_*.py'
python3 -B tool/pcm_sequence/android_alsa.py "$out" | cmp - "$out/report.json"
```

见[验证结果与适用范围](../../docs/VALIDATION.md#api-33-来宾-alsa-队列与位移)。

## 音频定时对照

沿用上面的专用 API 33 AVD、合成输入和 ALSA 探针。每次关闭后从同一初始盘新建写入层。仅对模拟器进程设置 `QEMU_AUDIO_TIMER_PERIOD`，依次为 100、200、50、100，启动参数保持 `-no-audio -debug audio,audioout`。等系统启动、推送探针后再等十秒，每组连续四次，回采四秒，启动回采一秒后执行以下命令。首轮单独保留缺失游标的 t100-1。后续每次确认写入成功再拉取，避免复用旧状态。

```sh
adb -s "$DEVICE" shell '/data/local/tmp/alsa < /data/local/tmp/padded.raw > /data/local/tmp/status.log' &&
  adb -s "$DEVICE" pull /data/local/tmp/status.log "$base.status" &&
  grep -q '^S ' "$base.status"
```

归档格式同上，文件前缀依次为 t100、t200、t50、t100b。分析器按固定名单校验，缺少任一配对状态文件即失败。使用原始包时间戳，不把设置值换算成实测包间隔。

```sh
out=tool/m6/results/2026-12-22/android-timer
python3 -B tool/pcm_sequence/android_timer.py "$out" | cmp - "$out/report.json"
```

### 50 Hz 序列回采

在同一镜像另一次冷启动设 `QEMU_AUDIO_TIMER_PERIOD=50`，其余启动参数不变。按首次输出对照运行 sequence_wave_test.dart，每组加 `--dart-define=WAVE_IDLE=true`。依次使用 DIRECT_AUDIO_TRACK、默认顺序、SPLIT_FIRST、WAVE_STANDBY、WAVE_STANDBY 与 SPLIT_FIRST 同时启用。每个开关以 `--dart-define=名称=true` 传入。WAVE_IDLE 出现后启动回采并记录包表，前三组九秒，后两组十八秒。待机组在运行前和 WAVE_STANDBY 后六秒各保存一次输出线程状态，移除地址。本组不启用 atrace。复算时 work 指向临时目录。

```sh
root=tool/m6/results/2026-12-22/android-timer-wave
for name in direct forward reverse idle-forward idle-reverse; do
  d="$root/$name"
  gzip -dc "$d/capture.s16le.gz" > "$work/check.raw"
  test "$(wc -c < "$work/check.raw")" -eq "$(awk '{n+=$2} END{print n*4}' "$d/packets.txt")" || exit 1
  set --
  if [ "$name" = direct ]; then set -- --control; fi
  rc=0
  python3 -B tool/pcm_sequence/android_wave.py "$work/check.raw" "$@" > "$work/check.json" || rc=$?
  test "$rc" = "$(cat "$d/exit-code")" && cmp "$work/check.json" "$d/windows.json" || exit 1
  if [ "$name" = direct ]; then continue; fi
  case "$name" in *reverse) set -- --split-first;; esac
  for play in single split; do
    python3 -B tool/pcm_sequence/virtio_fill.py --period 1056 --playback "$play" "$@" "$d/capture.s16le.gz" > "$work/check.json" || exit 1
    cmp "$work/check.json" "$d/$play.json" || exit 1
  done
done
```

## 部分位移与包内余量

从 android-modes 和 android-alsa 的原始 PCM 复算双声道周期轨迹，并校验包时间戳和总帧数。保留原先每遍信号内部的完整交界。仅使用 557、558、1114、1115 帧的连续包，分别视为一个或两个 512 × 160/147 帧的区间。每段从零开始，累计余差 r 为累计实测帧数乘 147 减去区间数乘 512 × 160。首相位的整数范围为 max(r) 到 146 + min(r)，包括初始零值。范围为空则整段不使用。双区间包的内部起点为 (首相位 + 512 × 160 − 本包开始时 r) 除以 147 后向下取整。两个端点产生的可能位置都要保留。

从新周期的回采起点减去本次位移，得到位移前的位置，以此位置所在区间为准。区间内偏移为 1–65 时，预测余量为 66 减去偏移。若候选预测不同则记 ambiguous。所有候选均无余量时记 away。无有效包长模型记 outside。其余按位移除以 66 的余数是否等于预测值记 match 或 other。零位移、正整倍数和非整倍数分别统计为 steady、full 和 partial。该诊断使用同一批样本探索和复算，未独立验证预测能力。

```sh
root=tool/m6/results/2026-12-22
python3 -B -m unittest discover -s tool/pcm_sequence -p 'test_*.py'
python3 -B tool/pcm_sequence/android_partial.py "$root" | cmp - "$root/android-partial.json"
```

### 较早包末与位移余数

使用 android-timer 的 16 份配对录音探索非整倍数位移结束处至前后 4500 帧内各回采包末的距离。重复最多的两个距离为 1181 和 1180 帧，分别有 8 和 7 次。此后固定这两个候选，不在目标录音内重选距离。这两个数等于 1114 或 1115 加上 66，但没有据此认定存在特定大小的宿主队列。

每个源周期交界，取本次位移之前的回采位置 s。对每个累计包末帧号 e，保留 e+1180−s 与 e+1181−s 中落在 1 到 65 的值。若有候选，检查实测位移对 66 取余是否位于候选集。零位移和正整倍数都作为对照。双声道平台样本有多个起点时逐一计算，分类不一致则单列。时钟组仅对唯一候选包比较其时间戳和交界、下一周期的播放头区间，沿用[时钟算法](#宿主回采包与来宾播放头的先后)。

在仓库根目录复算，需要相邻日期的原始数据目录。脚本只读已归档的包表、状态和音频。输出中包编号从零开始，包末为右开端点。

```sh
root=tool/m6/results/2026-12-22
python3 -B -m unittest discover -s tool/pcm_sequence -p 'test_*.py'
python3 -B tool/pcm_sequence/android_lead.py "$root" | cmp - "$root/android-lead.json"
```

### API 33 独立压缩文件

沿用上述专用 AVD 和音频定时对照，两次从同一初始盘启动，先单独设置 `QEMU_AUDIO_TIMER_PERIOD=50`，再取消设置。其余参数相同。按[独立压缩文件](#独立压缩文件)采集，defines 直接使用 `tool/m6/results/2026-12-21/android-calibration/decoded.json`。每轮先导出八份独立参考，再运行开启 DIRECT_AUDIO_TRACK 和 WAVE_IDLE 的 sequence_wave_test.dart 校准，最后运行 decoded_wave_probe.dart 的双请求模式。两次回采均在 Flutter 输出安装提示时启动，使用 `--rate 48000 --seconds 18` 并保留包表。确认两轮参考逐字节相同后共存一份。每轮分别保存 direct、native、ffmpeg 三个报告和各自退出码。Flutter 成功仅表示应用断言通过。

在仓库根目录执行以下命令。需要 FFmpeg、NumPy 和 SciPy。复算器检查包表、双声道原始 PCM、三个报告和原始退出码。报告一致仅表示重现当时结果，包括预期保留的失败。

```sh
root=tool/m6/results/2026-12-22/android-coded
python3 -B -m unittest discover -s tool/pcm_sequence -p 'test_*.py'
python3 -B tool/pcm_sequence/android_coded.py "$root" | cmp - "$root/periods.json"
```

逐对拼接未经调整的原生参考，从第零帧按 1056 帧分完整周期，两端各留 32 帧。仅比较左右声道定位一致且相关均至少 0.95 的相邻周期。记录正负偏移，正位移另检查原始回采区间的填充频谱。未确定的周期单列，不能替代完整片段和接缝验收。见[结果与限制](../../docs/VALIDATION.md#api-33-独立压缩文件)。

## 播放头区间复算

使用 android-timer 和 android-alsa 中有对应状态的正常播放。先复算双声道 PCM，验证原报告、包表与来宾指针。无状态的 t100-1 和人为断供对照不参与，无法定位的录音单列。用源帧号对齐，避免直接相减不同系统的时间戳。

每个交界 B 取以 B 结束的周期、从 B 起的周期和随后一个周期。每次游标跨越的时间范围由跨越前读状态的开始和跨越后读状态的结束给出。只用范围上下界判定长短。allBelowShift 表示三个周期各自的耗时上界均小于 1056 帧加本次位移的标称时长。连续至少两次正位移另取整窗，从首个交界前一周期到最后一个交界。整窗分别平移 −1、0、1 个周期，仅当三个上界均低于回采对应帧数的标称时长才标记 below。

另对连续位移整窗与每遍信号内部 21 周期窗（源第 5、32 个周期边界起，左开右闭）枚举状态覆盖的所有固定帧偏移。探针的 hw_ptr 及源窗口端点都是 P = 1056 帧的整数倍，因此偏移 ((k−1)P, kP] 的两个端点分别落入相同的采样区间。只需检查右端点 kP。首端必须严格超过首次采样游标，末端可等于最终游标。非整周期的游标会拒绝复算。

possibleK 仅保留耗时上界乘 48 大于等于回采帧数乘 1000 的 k，单位为微秒和帧。sharedK 对同一录音所有增帧整窗取交集，null 表示无增帧，空数组表示无共同候选。periods 再逐一检查每处增帧前的源周期到该交界（含增帧），记录首个排除位置与剩余候选。这里检验的必要条件是固定偏移下各窗均有足够的来宾耗时。候选存在无法证明各端点同时可达，也无法说明偏移在物理上可行。

drift 另取两遍各 22 个端点，包含无位移周期。对每个能覆盖两遍的相同 k，记端点回采相对帧为 F，游标越界时间为 [a,b] µs。时差以千分之一帧计，落在 [1000F−48b, 1000F−48a]。一遍内所有下界最大值减上界最小值、再与零取大，即时差极差的保守下界。两遍取较大值，不跨遍比较绝对时间。minFrames 是全部 k 的最小结果（帧）。controlFrames 用相同游标、等间隔 1056 帧重算。pairedMinDifference 和 pairedMaxDifference 先在同一 k 下用实际下界减对照下界，再对差值取极值。下界之差不能用作实际延迟变化的下界。

```sh
root=tool/m6/results/2026-12-22
python3 -B tool/pcm_sequence/android_crossings.py "$root" | cmp - "$root/android-crossings.json"
```

## 宿主回采包与来宾播放头的先后

使用[音频定时对照](#音频定时对照)的专用 API 33 模拟器、安全设置、原始输入与 ALSA 探针。此次默认、50 Hz 和 200 Hz 各用全新的写入层，保持 -no-audio，调试端口仅本机且要求令牌。为每组选择独立文件名前缀 normal、hz50、hz200，每次采集使用新的 base。向专用模拟器推送工具时确保 /data/local/tmp/clock 为本轮工具。四秒时钟采样与四秒回采并行开始，一秒后在模拟器中执行一次 ALSA 播放。两次采集完成后再切换文件名。以下为额外步骤，回采与播放沿用上文。不要归档认证文件。

```sh
"$bin/aarch64-linux-android33-clang" -std=c11 -D_DEFAULT_SOURCE -Wall -Wextra -Werror -O2 tool/pcm_sequence/android_clock.c -o "$work/clock"
adb -s "$DEVICE" push "$work/clock" /data/local/tmp/clock
adb -s "$DEVICE" shell chmod 700 /data/local/tmp/clock
python3 -B tool/pcm_sequence/capture_android_clock.py "$DEVICE" "$base.clock" &
clock_pid=$!
# 此处并行执行上文四秒回采和 ALSA 播放，保存 .status 和 .txt
wait "$clock_pid"
gzip -nc "$base.raw" > "$base.s16le.gz"
```

每行记录宿主发送前 Unix 微秒、来宾 CLOCK_MONOTONIC 微秒、宿主收到整行后 Unix 微秒。每次收到回答后等待约 10 ms。以首个插入样本所在的包为准，未位移时取源交界后首样本所在包。比较该包的时间戳和 hw_ptr 首次跨过源交界、后一个及后两个周期的区间。正值表示回采时间戳较迟。双声道变化和偏移须一致，包长须与原始帧数一致。

- causalUs 只要求时钟向前走。取早于游标区间的最后一次探针发送，以及不早于区间上界的首次响应接收，包围实际跨越时刻。
- offsetModelUs 额外假设一次采集内两时钟仅相差常量。每次发送和接收时间分别减去来宾读数，向两边各放宽 1 µs，再对全部区间求交。拒绝无交集、逆序或覆盖不足的记录。有交集不能证明无漂移。两种模型都为回采包时间戳保留 1 µs 取整余量。

```sh
root=tool/m6/results/2026-12-22/android-clock
for group in normal hz50 hz200; do
  python3 -B tool/pcm_sequence/android_clock.py "$root/$group-1" "$root/$group-2" "$root/$group-3" "$root/$group-4" | cmp - "$root/$group.json"
done
```

## 三段 PCM 预写与暂停撤销

按上文的 API 24 单次写入校准流程，使用独立的 sequence_wave 临时 AVD。保留校准录音 control.raw。对 sequence_wave_test.dart 加 `--dart-define=WAVE_THIRD_PCM=true`，采集单段与三段对照为 third.raw。再同时加 `--dart-define=WAVE_CANCEL_MIDDLE=true`，另存 cancel.raw。每轮分别启动采集器，使用 44100 回采请求值，不改变播放器 48000 配置。不要与 DIRECT_AUDIO_TRACK 合用。

复算[本轮归档](../m6/results/2026-12-23/android-third-wave/)时，在仓库根目录执行以下命令。外部 gRPC 环境只需用于采集，复算只需 NumPy 和 SciPy。

```sh
set -e
work=$(mktemp -d)
dest=tool/m6/results/2026-12-23/android-third-wave
for name in control third cancel; do
  gzip -dc "$dest/$name.s16le.gz" > "$work/$name.raw"
done
python3 -B tool/pcm_sequence/android_wave.py "$work/control.raw" --control
for name in third cancel; do
  python3 -B tool/pcm_sequence/android_wave.py "$work/$name.raw" --third --baseline "$work/control.raw"
done
```

两个接缝分别在 11999、12575 帧。左右各 6000 帧和 240 帧窗口、中间 576 帧与整段的匹配原点须一致，相关系数至少 0.95，左右声道起点一致。指定 --baseline 时还要求同声道两份校准样本完全相同、间隔 28800 帧，测试音频与校准内容逐样本一致，两份信号外完全静音。仅适用于增益固定、没有其他音源的隔离模拟器。

## 播放中补写第三段

沿用 API 24 专用模拟器和单次写入校准。运行 sequence_wave_test.dart 时仅传 `--dart-define=WAVE_REFILL_SLOTS=2` 或 `--dart-define=WAVE_REFILL_SLOTS=3`。各自再增加 `--dart-define=WAVE_REFILL_DELAY=true`，在取得第三段名额后延迟 40 ms 再写入。每组单独回采。不要同时启用预填撤销或原生对照。

每组先播一个完整请求，再预填 11999 和 576 帧，播放头达到 5760 帧后申请剩余 11425 帧。WAVE_REFILL 的 before 和 after 分别在申请前与封口后采样，依次为播放头、已交给 AudioTrack 的累计帧数、欠载计数。sealedUs 包含等待名额、可选首块等待、写入、封口及标记检查。WAVE_TRANSFER 仅在封口后尚未观察到第三段交给设备时记录后续首次观察，不能当作提交时刻。

复算[归档](../m6/results/2026-12-23/android-live-refill/)时沿用上一节命令，把 dest 改为 tool/m6/results/2026-12-23/android-live-refill，解压 control、two、three、delay3、delay2 五份录音。依次对后四份使用 --third 和 --baseline。delay2 仍应退出 1。exactJoinSilence 只在宽窄窗口给出相同偏移、间隙全部为零、前后内容逐样本匹配原生校准时报告静音长度，不改变失败判定。
