# 0007 — M6 分帧器批量复制

日期：2026-09-30。基线：M5 `85bdcdf`。M6 第一轮优化，完整端到端性能验收尚未完成。

## 测量与选择

先单独测量现有 MP3/ADTS 原生分帧器，再对同一输入、同一编译配置比较。
Swift `-O` 基线在17–8192字节切块下约67–95 MiB/s；代码审查发现 append 和
packet 提取都逐字节执行取模和复制，Swift 还先生成 map 数组再构造 Data。
因此先优化分帧器，无需引入新的跨语言传输、lease 或 buffer pool。
这证明了局部优化机会，尚不能认定它是实际播放的主要 CPU 热点。

变更：环形缓冲写入和 packet 输出最多做两段连续复制；单字节 append 保留直接赋值。
Swift 在目标 Data 上直接写入，移除显式临时数组；Kotlin 使用 ByteArray.copyInto。
第一次测量发现通用批量复制路径令单字节输入下降约6–8%，补单字节路径后重新测量。

容量、背压、parser/codec 共用预算、原生队列串行化、终态和公共 API 不变。
输入仍复制进有界 ring，packet 仍持有独立内存；不会把 ring 的借用指针交给异步 codec。
Darwin unsafe buffer 指针全部限定在同步闭包内，不保存到对象或跨线程。

## 复制与调用盘点

| 层 | 现有行为 | 本轮变化 |
| --- | --- | --- |
| Dart write / writePackets | 同步复制输入，调用者可立即复用 | 无 |
| MethodChannel | 每次非空 write 一次调用；批量 AAC 一批一次 | 无 |
| StandardMethodCodec / 平台消息 | 编码、跨语言传输；实际分配取决于引擎 | 未测量/未改变 |
| MP3/ADTS append | 写入固定容量 ring，复制一次输入 | 逐字节循环改为最多两段复制 |
| 分帧输出 | 每帧独立 packet，保留至 codec 接受 | Swift 移除 map 临时数组；仍复制 packet |
| codec / PCM 输出 | 继续既有原生解码/调度；PCM 不回 Dart | 无 |

表格是源码盘点，不是分配分析器统计；不宣称整个链路的精确复制次数或零复制。
raw AAC packets、PCM 输入不经过本轮优化路径。

## 验证方法与范围

四个原创 fixture：mono/stereo × MP3/ADTS；每组1、17、511、8192字节切块。
Swift 和 JVM 分别比较同工具链前后中位数、包数、轻量 checksum；每组7次测量。
实际 packet 全字节验证另由 fixture 回归及74组 CRC/环绕测试承担。
环绕测试使用31–67字节容量，持续200帧，交错小块和跨尾写入，检查输入限额、
零/负 limit、输出保留至 ring 多次覆盖和 clear 后仍一致，以及输入立即复用。
Swift 另覆盖非零 startIndex 的 Data 切片。

运行入口与参数见 [tool/m6](../../tool/m6/README.md)，数值和回归结果见
[VALIDATION](../VALIDATION.md)。宿主 JVM 结果不代表 Android ART；微基准吞吐不代表播放功耗。

## 剩余 M6 工作

建立 Profile 下的平台消息调用、实际分配、CPU、首播延迟、写入尾延迟和欠载基线，
避免 VM Timeline 异步元数据污染内存观察。补充 Android ART / iOS 设备性能对照，
再决定是否需要批处理或直接互操作。保持原有契约和生命周期回归。
真实耳机验收按既有用户安排留到最后；本轮不改变该边界。
