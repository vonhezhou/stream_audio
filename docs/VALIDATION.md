# 验证策略

## 当前阶段

M0 只检查依赖、格式、静态分析和工程结构，不写镜像实现的占位测试。
原生构建能验证注册与打包，不能证明播放正确。后续真实功能必须有对应测试。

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
