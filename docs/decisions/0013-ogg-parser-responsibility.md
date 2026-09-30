# 0013 — Ogg 额外检查层只承担资源与输入范围约束

日期：2026-09-30。替代0010的严格残尾/序号/CRC错误保证；设备验证见VALIDATION。

## 决定

保留基于libogg的分配前检查，因为opusfile没有公开的allocation budget接口：
只在输入ring限流，不能防止库持续累积跨页metadata/audio packet。
现有256KiB metadata、65536bytes audio、body/lacing预算及单逻辑流范围继续保留。
该层仍调用成熟库恢复页/包，不手写Ogg lacing、CRC或Opus语法。

移除插件自行维护的页序号递增、continuation匹配、完整EOS/残尾、EOS包完整性检查；
libogg报告失步时让它继续同步，packet hole交给库处理，opusfile的OP_HOLE继续读取。
从头解析、页版本合法性、单逻辑流选择和输出mono/stereo仍是接口/库约束。
不支持multiplex/chaining，因为没有轨道选择或跨逻辑流输出切换契约。

同时删除重复OpusHead解析和mapping-family-0限定。由opusfile解释初始化信息，
仅在输出端保留mono/stereo能力限制。新增mapping family1的mono/stereo夹具，
要求与对应family0音频的样本数和PCM hash一致；不据此宣称支持任意多声道mapping。

## 错误语义

CRC仍由libogg验证，但坏页可能被丢弃并继续播放；completed不证明输入完整。
残缺尾页、尾垃圾、没有EOS的流可能完成，缺少EOS裁剪信息时也可能保留尾部padding。
缺失/非法初始化、库无法解码、超出资源预算和不支持的流选择仍明确失败。

宿主固定夹具的观察：

- 完整、尾垃圾和family1均输出14400frames，与原PCM hash相同。
- 截断最后1byte或破坏最后页CRC后，库输出14088frames并完成。
- 去掉EOS标志但保留合法页CRC后，库输出15048frames，缺少原尾部裁剪。
- 200KB metadata通过；300KB metadata和70KB audio packet以资源错误拒绝。
- 链式第二逻辑流仍拒绝；空输入完成。

上述数字是夹具回归，不是对任意损坏输入的恢复承诺。保留ASan/UBSan、随机/单字节
切块和可取消生命周期测试；没有为重现旧错误行为再次加入平行格式检查。

规范源码仍在tool/m7/native，由vendor_ogg.py同步至两个平台包；上游库版本和源码未改。
