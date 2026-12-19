#if os(iOS)
import Flutter
#elseif os(macOS)
import FlutterMacOS
#endif
import Foundation
#if !COCOAPODS && canImport(StreamAudioOpus)
import StreamAudioOpus
#endif

/// Owns per-engine handles and generation-scoped PCM output.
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
    if call.method == "capabilities" {
      guard (args["protocol"] as? NSNumber)?.intValue == 1, messenger != nil else {
        result(FlutterError(code: "protocol", message: "Unsupported protocol or detached engine", details: nil)); return
      }
      do { result(try NativeAudioCapabilities.message()) }
      catch { result(FlutterError(code: "nativeFailure", message: "Codec enumeration failed: \(error)", details: nil)) }
      return
    }
    if call.method == "create" {
      guard (args["protocol"] as? NSNumber)?.intValue == 1, let messenger = messenger else {
        result(FlutterError(code: "protocol", message: "Unsupported protocol or detached engine", details: nil))
        return
      }
      let id = nextID
      nextID += 1
      let owner = (args["nativeData"] as? Bool) == true ? sa_data_owner_create() : 0
      if (args["nativeData"] as? Bool) == true && owner == 0 {
        result(FlutterError(code: "nativeFailure", message: "Native data owner allocation failed", details: nil)); return
      }
      players[id] = PlayerEvents(id: id, messenger: messenger, dataOwner: owner)
      if owner > 0 { result(["playerId": id, "dataOwner": owner]) } else { result(id) }
      return
    }
    guard let id = (args["playerId"] as? NSNumber)?.int64Value else {
      result(FlutterError(code: "invalidInput", message: "Missing playerId", details: nil))
      return
    }
    if call.method == "dispose" {
      if let player = players.removeValue(forKey: id) { player.close { result(nil) } }
      else { result(nil) }
      return
    }
    guard let player = players[id] else {
      result(FlutterError(code: "disposed", message: "Unknown or disposed player", details: nil))
      return
    }
    guard let generation = (args["generation"] as? NSNumber)?.int64Value, generation > 0 else {
      result(FlutterError(code: "invalidInput", message: "Missing generation", details: nil)); return
    }
    if call.method == "open" {
      guard let config = args["config"] as? [String: Any] else {
        result(FlutterError(code: "invalidInput", message: "Missing config", details: nil)); return
      }
      let compressed = ["mp3", "adts", "aacPackets", "opusPackets", "oggOpus"].contains((config["input"] as? [String: Any])?["kind"] as? String ?? "")
      if let code = compressed ? CompressedOutput.validate(config) : PcmOutput.validate(config) {
        result(FlutterError(code: code, message: "Unsupported or invalid stream config", details: nil)); return
      }
      player.output?.close()
      player.generation = generation
      let emit: ([String: Any]) -> Void = { [weak player] data in player?.emit(data) }
      let output: NativeOutput = compressed ? CompressedOutput(generation: generation, config: config, event: emit) : PcmOutput(generation: generation, config: config, event: emit)
      player.output = output
      output.open(result)
    } else if call.method == "stop" {
      guard generation == player.generation else { result(nil); return }
      let output = player.output; player.output = nil
      if let output = output { output.close { result(nil) } } else { result(nil) }
    } else {
      guard generation == player.generation, let output = player.output else {
        result(FlutterError(code: "inputClosed", message: "No matching stream", details: nil)); return
      }
      if call.method == "writeNative" {
        let token = (args["token"] as? NSNumber)?.int64Value ?? 0
        var size: Int32 = 0
        guard let bytes = sa_data_take(player.dataOwner, token, &size) else {
          result(FlutterError(code: "invalidInput", message: "Missing native payload", details: nil)); return
        }
        defer { sa_data_free(bytes) }
        if let raw = args["lengths"] {
          guard let lengths = raw as? [Int], !lengths.isEmpty, lengths.count <= 1024 else {
            result(FlutterError(code: "invalidInput", message: "Invalid packet lengths", details: nil)); return
          }
          var offset = 0
          for length in lengths {
            guard length > 0, length <= Int(size) - offset else {
              result(FlutterError(code: "invalidInput", message: "Invalid packet length", details: nil)); return
            }
            offset += length
          }
          guard offset == Int(size) else {
            result(FlutterError(code: "invalidInput", message: "Packet length mismatch", details: nil)); return
          }
          offset = 0
          let packets = lengths.map { length -> Data in
            let packet = Data(bytes: bytes.advanced(by: offset), count: length)
            offset += length
            return packet
          }
          output.writePackets(packets, result: result)
        } else {
          output.call("write", bytes: Data(bytes: bytes, count: Int(size)), result: result)
        }
      } else if call.method == "writePackets" {
        output.writePackets((args["packets"] as? [FlutterStandardTypedData])?.map { $0.data }, result: result)
      } else { output.call(call.method, bytes: (args["bytes"] as? FlutterStandardTypedData)?.data, result: result) }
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
  let dataOwner: Int64
  var output: NativeOutput?
  var generation: Int64 = 0
  func emit(_ data: [String: Any]) {
    guard (data["generation"] as? Int64) == generation else { return }
    var data = data; data["playerId"] = id; sink?(data)
  }
  private let id: Int64
  private let channel: FlutterEventChannel
  private var sink: FlutterEventSink?

  init(id: Int64, messenger: FlutterBinaryMessenger, dataOwner: Int64) {
    self.id = id
    self.dataOwner = dataOwner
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
  func close(_ done: (() -> Void)? = nil) {
    if dataOwner > 0 { sa_data_owner_destroy(dataOwner) }
    let old = output; output = nil
    if let old = old { old.close(done) } else { done?() }
    sink = nil
    channel.setStreamHandler(nil)
  }
}
