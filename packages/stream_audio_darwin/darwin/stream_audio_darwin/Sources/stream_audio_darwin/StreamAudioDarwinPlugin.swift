#if os(iOS)
import Flutter
#elseif os(macOS)
import FlutterMacOS
#endif
import Foundation

/// Owns per-engine player handles. Playback is deliberately unavailable in M1.
public class StreamAudioDarwinPlugin: NSObject, FlutterPlugin {
  private weak var messenger: FlutterBinaryMessenger?
  private var nextID: Int64 = 1
  private var players: [Int64: PlayerEvents] = [:]

  private init(messenger: FlutterBinaryMessenger) {
    self.messenger = messenger
  }

  public static func register(with registrar: FlutterPluginRegistrar) {
    #if os(iOS)
    let messenger = registrar.messenger()
    #else
    let messenger = registrar.messenger
    #endif
    let instance = StreamAudioDarwinPlugin(messenger: messenger)
    let channel = FlutterMethodChannel(name: "dev.streamaudio/control", binaryMessenger: messenger)
    registrar.addMethodCallDelegate(instance, channel: channel)
    // iOS only delivers detachFromEngine to a published plugin.
    registrar.publish(instance)
  }

  public func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    let args = call.arguments as? [String: Any] ?? [:]
    if call.method == "create" {
      guard (args["protocol"] as? NSNumber)?.intValue == 1, let messenger = messenger else {
        result(FlutterError(code: "protocol", message: "Unsupported protocol or detached engine", details: nil))
        return
      }
      let id = nextID
      nextID += 1
      players[id] = PlayerEvents(id: id, messenger: messenger)
      result(id)
      return
    }
    guard let id = (args["playerId"] as? NSNumber)?.int64Value else {
      result(FlutterError(code: "invalidInput", message: "Missing playerId", details: nil))
      return
    }
    if call.method == "dispose" {
      players.removeValue(forKey: id)?.close()
      result(nil)
      return
    }
    guard players[id] != nil else {
      result(FlutterError(code: "disposed", message: "Unknown or disposed player", details: nil))
      return
    }
    switch call.method {
    case "open":
      result(FlutterError(code: "unsupportedFormat", message: "M1 provides lifecycle only; PCM arrives in M2", details: nil))
    case "stop":
      result(nil)
    case "write", "writePackets", "pause", "resume", "endInput":
      result(FlutterError(code: "inputClosed", message: "No active stream", details: nil))
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  #if os(iOS)
  public func detachFromEngine(for registrar: FlutterPluginRegistrar) {
    close()
    messenger = nil
  }
  #endif

  private func close() {
    for player in players.values { player.close() }
    players.removeAll()
  }

  // macOS FlutterPlugin has no detach callback in the current SDK. Engine
  // teardown releases the published plugin; deinit owns the same cleanup.
  deinit { close() }
}

private final class PlayerEvents: NSObject, FlutterStreamHandler {
  private let id: Int64
  private let channel: FlutterEventChannel
  private var sink: FlutterEventSink?

  init(id: Int64, messenger: FlutterBinaryMessenger) {
    self.id = id
    channel = FlutterEventChannel(name: "dev.streamaudio/events/\(id)", binaryMessenger: messenger)
    super.init()
    channel.setStreamHandler(self)
  }

  func onListen(withArguments arguments: Any?, eventSink events: @escaping FlutterEventSink) -> FlutterError? {
    sink = events
    events(["type": "ready", "playerId": id])
    return nil
  }
  func onCancel(withArguments arguments: Any?) -> FlutterError? {
    sink = nil
    return nil
  }
  func close() {
    // Explicit disposal cancels Dart's subscription after the control reply;
    // no spurious backendDisconnected event is sent during normal disposal.
    sink = nil
    channel.setStreamHandler(nil)
  }
}
