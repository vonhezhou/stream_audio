import 'dart:typed_data';

abstract interface class PcmOutput {
  void submit(Uint8List bytes);
  int collect();
  void pause(bool paused);
  void close();
}

/// 设备可按实际播放进度归还块内帧，短队列无需等待整块播放完成。
abstract interface class PcmPartialCredit implements PcmOutput {}

/// Optional paused cursor relative to bytes already returned by the device.
/// Used only for destructive withdrawal. It never releases buffer capacity.
abstract interface class PcmFreezeCursor {
  int frozenPrefixBytes(int returnedBytes);
}

/// 转换器暂存的源帧仍占用容量。仅在没有任何设备回执可等、
/// 必须继续输入才能产出时返回 true。所需前瞻必须小于解码容量。
abstract interface class PcmLookahead implements PcmOutput {
  bool get needsInput;

  /// 仍有源帧需要后继输入或 EOF 才能产出。此时设备可能还有可播数据。
  bool get hasPendingTail;

  /// 最后一个源帧提交后调用一次。普通请求边界和暂停不排空。
  void finish();
}

/// 仅用于同一工作线程内比较冻结前后输出端点和目标格式。
abstract interface class PcmRoute {
  Object? get routeIdentity;
}

/// 仅在同一工作线程内交接有限的滤波器上下文，不持有设备或旧输出。
abstract interface class PcmPhaseOutput implements PcmFreezeCursor {
  (Uint8List, int)? savePhase();
  void restore((Uint8List, int) state);
}
