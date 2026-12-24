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
      #if SEQUENCE_OPEN_TIMING
      let createdUs = PlayerEvents.epochUs
      #endif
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
      var slot: Int?
      let decoder = (args["reuseDecoderEvents"] as? Bool) == true
      if decoder || (args["reusePlayerEvents"] as? Bool) == true {
        let used = Set(players.values.compactMap { decoder ? $0.decoderSlot : $0.playerSlot })
        slot = (0...used.count).first { !used.contains($0) }
      }
      players[id] = PlayerEvents(id: id, messenger: messenger, dataOwner: owner,
                                 decoderSlot: decoder ? slot : nil, playerSlot: decoder ? nil : slot)
      if let slot = slot {
        var response: [String: Any] = ["playerId": id, (decoder ? "decoderSlot" : "playerSlot"): slot]
        if owner > 0 { response["dataOwner"] = owner }
        #if SEQUENCE_OPEN_TIMING
        players[id]?.createdUs = createdUs
        players[id]?.replyUs = PlayerEvents.epochUs
        #endif
        result(response)
      } else if owner > 0 { result(["playerId": id, "dataOwner": owner]) } else { result(id) }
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
      #if SEQUENCE_OPEN_TIMING
      let openedUs = PlayerEvents.epochUs
      #endif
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
      #if SEQUENCE_OPEN_TIMING
      if let slot = player.decoderSlot {
        (output as? CompressedOutput)?.probeID = id
        output.open { value in
          // 这里只确认入队，Ogg 初始化与回执可能并行。先交付回执再输出计时。
          let reply = PlayerEvents.epochUs
          result(value)
          writeSequenceTiming("PCM_OPEN \(id) \(slot) \(player.createdUs) \(player.replyUs) \(player.listenUs) \(player.readyUs) \(openedUs) \(reply)\n")
        }
        return
      }
      #endif
      output.open(result)
    } else if call.method == "stop" {
      guard generation == player.generation else { result(nil); return }
      let output = player.output; player.output = nil
      if let output = output { output.close { result(nil) } } else { result(nil) }
    } else {
      guard generation == player.generation, let output = player.output else {
        result(FlutterError(code: "inputClosed", message: "No matching stream", details: nil)); return
      }
      if call.method == "writeDecoded" {
        guard let source = args["source"] as? NSNumber, let decoder = players[source.int64Value]?.output as? CompressedOutput,
              let offset = args["offset"] as? NSNumber, let length = args["length"] as? NSNumber,
              let data = decoder.readDecoded(offset.int64Value, length.intValue), output is PcmOutput else {
          result(FlutterError(code: "invalidInput", message: "Invalid decoder window", details: nil)); return
        }
        output.call("writeDecoded", bytes: data, result: result)
      } else if call.method == "writeNative" {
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
  #if SEQUENCE_OPEN_TIMING
  static var epochUs: Int64 { Int64(Date().timeIntervalSince1970 * 1000000) }
  var createdUs: Int64 = 0, replyUs: Int64 = 0, listenUs: Int64 = 0, readyUs: Int64 = 0
  #endif
  let dataOwner: Int64
  var output: NativeOutput?
  var generation: Int64 = 0
  func emit(_ data: [String: Any]) {
    guard (data["generation"] as? Int64) == generation else { return }
    var data = data; data["playerId"] = id
    #if SEQUENCE_DELIVERY_TIMING
    if decoderSlot == nil, let state = data["state"] as? String, let position = data["positionUs"] as? Int64 {
      let start = Int64(Date().timeIntervalSince1970 * 1000000)
      sink?(data)
      let end = Int64(Date().timeIntervalSince1970 * 1000000)
      let line = "PCM_SEND \(state) \(position) \(start) \(end)\n"
      writeSequenceTiming(line)
      return
    }
    #endif
    sink?(data)
  }
  private let id: Int64
  private let channel: FlutterEventChannel
  private var sink: FlutterEventSink?

  let decoderSlot: Int?
  let playerSlot: Int?
  init(id: Int64, messenger: FlutterBinaryMessenger, dataOwner: Int64, decoderSlot: Int?, playerSlot: Int?) {
    self.playerSlot = playerSlot
    self.decoderSlot = decoderSlot
    self.id = id
    self.dataOwner = dataOwner
    let path = decoderSlot.map { "decoder/\($0)" } ?? playerSlot.map { "player/\($0)" } ?? "events/\(id)"
    channel = FlutterEventChannel(name: "dev.streamaudio/\(path)", binaryMessenger: messenger)
    super.init()
    channel.setStreamHandler(self)
  }

  func onListen(withArguments arguments: Any?, eventSink events: @escaping FlutterEventSink) -> FlutterError? {
    #if SEQUENCE_OPEN_TIMING
    listenUs = Self.epochUs
    #endif
    sink = events
    #if SEQUENCE_OPEN_TIMING
    readyUs = Self.epochUs
    #endif
    events(["type": "ready", "playerId": id, "pcmMarkers": true, "sequenceDecoder": true,
            "maxPendingPcmBoundaries": PcmOutput.maxPendingPcmBoundaries])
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
