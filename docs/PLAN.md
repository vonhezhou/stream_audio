# 开发计划

更新：2026-12-19。Windows 和 Linux 已完成本轮 [NUC 桌面稳定性回归](VALIDATION.md#nuc-桌面稳定性回归)。活动清单按 P1 → P2 → P3 执行，同级按列出顺序推进。
M0–M5 已通过当前功能矩阵，M6 已阶段收尾，M7、M8 已按当前支持矩阵验收，M9 已按已验证范围收尾；**M10 未完成**。
完成记录见 [STATUS](STATUS.md)，原始结果、失败与覆盖边界见 [VALIDATION](VALIDATION.md)，实现取舍见 [决策记录](decisions/)。
移出清单不代表未验证场景已经通过；真实来电、最低 OS 等边界继续在下方跟踪。

## P1 — 完成 M10 路由处理与接入验收

缺少设备时暂缓真实切换与设备专项，继续可独立执行的自动回归和兼容性工作。真实耳机最后处理。

- [x] Android / iOS / macOS 原生 PCM 四状态路由注入 [12 项通过](VALIDATION.md#m10-原生路由注入)。
  覆盖单次失败、暂停写入解除、缓冲清空及同一 player 异格式重开。硬件输出格式变化仍需单独验证。
- [ ] 检查路由引起的采样率、声道和输出引擎变化，补齐失效检测与新流输出重建／恢复缺口。
  当前 macOS 真实结果仅覆盖两端均 48kHz；保持 external 会话策略，不自动重放旧缓冲。
- [ ] 按独立通知通道补齐代表性真实切换接入证据，并记录设备、OS、原始通知、失败与恢复结果。
  核对 Android `AudioRouting`、iOS `AVAudioSession.routeChangeNotification`、Apple `AVAudioEngineConfigurationChange`
  及 macOS CoreAudio 默认输出监听的已有证据与缺口；macOS 默认输出接入已通过，不重复其已验收矩阵。
  每个未验收通道选一种代表性真实切换；通知注入、构建通过或其他通道通过均不能替代。

验收：路由失效可诊断，无死锁、重复终态或旧流污染，恢复后可重新开流播放；各通道覆盖与缺口明确留档。
真实物理切换仅用于接入验收；已验收且接入实现未变时，仅在相关 bug 后针对性复测。
新增通道或改变接入实现按新的接入验收处理。物理切换不纳入常规测试、PR 或发布流程，
不要求穷举设备、方向或重复四状态硬件矩阵。日常运行注入、处理契约与 API 边界回归。
工具与命令见 [M10 路由验证](../tool/m10/README.md)。

## P2 — 问题追踪与兼容性覆盖

- [ ] 排查 Redmi 长播约第 13 分钟 PSS 突增的原因。固定 Flutter 版本和设备后台负载复测，使用[可选内存采样](../tool/m6/README.md#android-内存明细)采集突增前后的私有页与共享页明细。

以下保留为独立追踪，不阻塞已收尾里程碑；未完成前不扩大支持或验收声明。

- [ ] 跟踪 Android M4 曾出现的一次 AAC mono 完成超时，保留原始失败和后续未复现记录；再次出现时收集诊断并定位，不宣称已修复。
- [ ] 找回或重新采集 MiMo 原始 MP3 样本及 chunk 到达时序，确认格式和触发条件；样本不得包含凭据。
  成熟解析器和既有断供夹具回归已完成，不能据此宣称复现或修复原始问题，也不预判为 MPEG-2.5 / free-format。
- [x] [旧版 Android 与 Apple 接入](VALIDATION.md#旧版-android-与-apple-接入)：API 24、28 模拟器短 EOF、断供恢复，CocoaPods 双端本地路径，MPEG-2.5 8 kHz 样本。
- [ ] 补充最低版本实机、iOS 15 / macOS 12 运行环境及 iOS 真机完整格式矩阵。
- [ ] 按设备条件补充有线耳机、蓝牙连接／断开与通话路由兼容性；真实来电接听／拒接、可能的进程挂起单独留档。
  不要求所有来源各自重跑四状态矩阵；辅助 App、Siri、显示器切换结果不代表上述硬件场景已通过。

- [x] 修复 Apple 逐块播放回调引起的长播内存增长，保留流尾播放确认，完成 [macOS 小时级复测](VALIDATION.md#apple-长播回收复测)。

## P3 — 延后优化与扩展

以下按需求和测量证据启动，不作为 M10 前置条件。

- [x] 完成 [Apple 解析分配对照](VALIDATION.md#apple-解析分配对照)，覆盖 ADTS、MP3、MPEG-2.5。仅统计解析进程分配，未推断端到端收益。
- [x] iOS、Android、Windows、macOS 已完成 AAC 小时级 Release 采样。保留 Android Debug 长播和 Profile 归因，不扩大为全平台无泄漏保证。
- [x] 桌面端完成[小块写入归因和 Windows 轮询优化](VALIDATION.md#桌面-cpu-专项)。Linux 仅在上游已持有多片时建议合并，未改变逐片确认。
- [ ] 仅在端到端热点证据支持时进一步优化批处理或传输，并完成对应压力验收。
  M8 FFI 音频载荷迁移及限定对照已经完成，不重复列为待办，不预设零拷贝或整体 CPU 收益。
- [ ] Windows：补充物理设备播放、拔插及音频会话断开的真实接入验证。默认输出已用两个 VB-CABLE 端点验证，见 [Windows 记录](VALIDATION.md#windows-parity)。
- [ ] Windows：扩展不同系统版本与硬件的兼容性验证。NUC 已完成 MP3、Opus 长流和反复开流验证。
- [x] Linux：完成[调频与轮询对照](VALIDATION.md#linux-轮询与调频对照)，按设备余量合并轮询并复测小时级长播。
- [x] Linux：完成[内存映射与大页对照](VALIDATION.md#linux-长播内存归因)、[背压写入优化](VALIDATION.md#linux-背压写入优化)和长播复测。
- [ ] Linux：若再次出现 RSS 阶跃，核对新增大页和主堆采样，原异常轮缺少对应记录。补充物理设备切换与其他发行版验证。
  Ubuntu 24.04 容器已通过 PulseAudio 和 PipeWire 的六种输入回录及默认输出切换。

项目采用 [MIT 许可证](../LICENSE)。正式发布前确认包名、维护者与发布身份，按[发布流程](../README.md#维护者发布流程)执行预演。

## 已移出活动清单的完成范围

| 范围 | 收尾依据与保留边界 |
| --- | --- |
| M0–M5 | workspace、公共契约、三平台 PCM / MP3 / AAC、可靠性与 release 矩阵完成；偶发超时与硬件覆盖转入 P2。 |
| M6 | 分帧优化、三平台 48 组 Profile 对照及 Swift 分配归因完成；更多测量延后至 P3，不宣称整体 CPU 收益。 |
| M7 | Apple AudioFileStream、Android Media3、libopus / libogg / opusfile 接入与当前矩阵验收完成；MiMo 原始样本留在 P2。 |
| M8 | FFI 音频载荷、所有权与销毁竞争、三平台回归和限定性能对照完成；控制和事件仍使用 channel。 |
| M9 | Android 焦点 8/8、iOS 真机系统竞争 4/4、Siri 恢复 4/4，以及两端处理契约注入通过；真实来电保留边界。 |
| M10 已完成部分 | macOS 默认输出四状态双向真实切换 8/8、Dart 四状态路由契约、macOS 默认输出观察器 API 边界测试；其余仍按 P1 推进。 |

M10 真实证据见 [macOS 输出切换报告](../tool/m10/results/2026-10-28/macos-output-switch.json)，包含修复前失败；不能代替其他通知通道或硬件兼容性验收。
