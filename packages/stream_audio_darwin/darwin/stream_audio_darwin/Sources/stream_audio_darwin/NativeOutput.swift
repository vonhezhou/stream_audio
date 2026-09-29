import Foundation
#if os(iOS)
import Flutter
#else
import FlutterMacOS
#endif
protocol NativeOutput: AnyObject {
  func open(_ result: @escaping FlutterResult)
  func call(_ method: String, bytes: Data?, result: @escaping FlutterResult)
  func writePackets(_ packets: [Data]?, result: @escaping FlutterResult)
  func close(_ done: (() -> Void)?)
}
extension NativeOutput {
  func close() { close(nil) }
  func writePackets(_ packets: [Data]?, result: @escaping FlutterResult) {
    result(FlutterError(code: "invalidInput", message: "This stream accepts byte writes", details: nil))
  }
}
