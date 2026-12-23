import Foundation

// 以小窗口强制单包交付，逐字节核对大窗口的合并结果，包括 EOF 尾帧。
@main
final class BatchProbe {
  let names = ["tone.mp3", "tone.aac", "tone_stereo.mp3", "tone_stereo.aac", "tone_mpeg25.mp3",
               "opus_mono.ogg", "opus_stereo.ogg"]
  var decoder: CompressedOutput!

  static func main() {
    let probe = BatchProbe()
    DispatchQueue.main.asyncAfter(deadline: .now() + 10) { fatalError("Batch probe timed out") }
    // build_sequence_soak 的 12 ms 单声道静音夹具，只有一个有效解码块。
    let short = Data(base64Encoded: "T2dnUwACAAAAAAAAAACc7cGoAAAAAHaxzhMBE09wdXNIZWFkAQE4AYC7AAAAAABPZ2dTAAAAAAAAAAAAAJztwagBAAAAfL7/BAE+T3B1c1RhZ3MNAAAATGF2ZjYzLjE2LjEwMAEAAAAdAAAAZW5jb2Rlcj1MYXZjNjMuMjQuMTAwIGxpYm9wdXNPZ2dTAAR4AwAAAAAAAJztwagCAAAAjTv4IQED+P/+")!
    probe.decode(short, "oggOpus", 500000) { pcm, blocks in
      precondition(blocks == [1152] && pcm == Data(count: 1152))
      print("PASS single block", pcm.count, "bytes")
      probe.run(0)
    }
    dispatchMain()
  }

  func run(_ index: Int) {
    if index == names.count { exit(0) }
    let name = names[index]
    let root = CommandLine.arguments.dropFirst().first ?? "example/assets/audio"
    let file = URL(fileURLWithPath: root).appendingPathComponent(name)
    let bytes = try! Data(contentsOf: file)
    let kind = name.hasSuffix(".ogg") ? "oggOpus" : (name.hasSuffix(".mp3") ? "mp3" : "adts")
    decode(bytes, kind, kind == "oggOpus" ? 20000 : 40000) { [self] original, single in
      decode(bytes, kind, 500000) { [self] merged, blocks in
        precondition(!original.isEmpty && original == merged && single.first == blocks.first, name)
        precondition(name == "tone_mpeg25.mp3" ? blocks == single : blocks.count < single.count, name)
        if kind == "oggOpus" {
          let stride = name.contains("stereo") ? 4 : 2
          precondition(original.count == 14400 * stride)
          precondition(blocks.allSatisfy { $0 % stride == 0 && $0 <= 4800 * stride })
        }
        print("PASS", name, original.count, "bytes", single.count, "->", blocks.count)
        run(index + 1)
      }
    }
  }

  func decode(_ bytes: Data, _ kind: String, _ us: Int, done: @escaping (Data, [Int]) -> Void) {
    let limits = ["inputCapacityBytes": 262144, "maxWriteBytes": 65536,
                  "decodedCapacityUs": us, "maxPacketsPerWrite": 64]
    let config: [String: Any] = ["input": ["kind": kind], "buffers": limits, "decodeOnly": true]
    var pcm = Data()
    var blocks = [Int]()
    func check(_ error: Any?) { if let error = error { fatalError("\(error)") } }
    decoder = CompressedOutput(generation: 1, config: config) { [self] event in
      if event["state"] as? String == "failed" { fatalError("\(event)") }
      if let length = event["length"] as? Int {
        precondition((1...65536).contains(length))
        pcm.append(decoder.readDecoded(Int64(pcm.count), length)!)
        if blocks.isEmpty {
          precondition(decoder.readDecoded(-1, 1) == nil)
          precondition(decoder.readDecoded(0, 0) == nil)
          precondition(decoder.readDecoded(Int64(length - 1), 2) == nil)
          precondition(decoder.readDecoded(2, length - 2) == pcm.dropFirst(2))
        } else if blocks.count == 1 {
          // 第二块到达后仍须按原偏移读到首块末尾及第二块开头。
          let split = blocks[0]
          precondition(decoder.readDecoded(Int64(split - 2), 4) == pcm.subdata(in: split-2..<split+2))
        }
        blocks.append(length)
        let delay = kind == "oggOpus" ? 0.003 : 0
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [self] in
          decoder.call("acceptDecoded", bytes: nil, result: check)
        }
      } else if event["state"] as? String == "completed" {
        if blocks.count == 1 {
          precondition(decoder.readDecoded(0, pcm.count) == pcm)
          precondition(decoder.readDecoded(64, 128) == pcm.subdata(in: 64..<192))
          precondition(decoder.probeRingBytes == 0, "Full recovery ring allocated: \(decoder.probeRingBytes)")
        }
        decoder = nil
        done(pcm, blocks)
      }
    }
    decoder.open { [self] error in
      check(error)
      decoder.call("write", bytes: bytes) { [self] error in
        check(error)
        decoder.call("endInput", bytes: nil, result: check)
      }
    }
  }
}
