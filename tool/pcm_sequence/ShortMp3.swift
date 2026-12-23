import Foundation

// 仅供独立文件探针。nil 表示调用方无法保证文件边界。
final class ShortMp3 {
  static let inputLimit = 16 * 1024
  static let pcmLimit = 32 * 1024
  private enum State { case collecting, bypass, finished, cancelled }
  private var state: State
  private var input: Data?
  private var held = Data()
  private(set) var peak = 0
  private(set) var trimmed = false
  var collecting: Bool { state == .collecting }

  init(file: Data?) {
    if let file, (1...Self.inputLimit).contains(file.count) {
      input = file
      state = .collecting
    } else {
      state = .bypass
    }
  }

  func push(_ data: Data, rate: Int, channels: Int) -> [Data] {
    if state == .bypass { return [data] }
    guard collecting else { return [] }
    guard rate == 24000, channels == 1, data.count.isMultiple(of: 2),
          data.count <= Self.pcmLimit - held.count else {
      state = .bypass
      input = nil
      defer { held = Data() }
      return held.isEmpty ? [data] : [held, data]
    }
    held.append(data)
    peak = max(peak, held.count)
    return []
  }

  func cancel() {
    state = .cancelled
    held = Data()
    input = nil
  }

  // 仅在解码器耗尽后提交。缺失或矛盾的证据一律保留整段。
  func finish(packets: [Data], observations: [String: Any]) -> Data? {
    defer {
      state = .finished
      held = Data()
      input = nil
    }
    guard collecting, !held.isEmpty else { return nil }
    guard let input, let first = observations["first"] as? NSDictionary,
          let end = observations["end"] as? NSDictionary, first == end,
          end["leading"] as? UInt32 == 0, end["trailing"] as? UInt32 == 0,
          let table = end["table"] as? [String: Any],
          let valid = table["valid"] as? Int64, valid > 0,
          let leading = table["leading"] as? Int32, leading > 0,
          let trailing = table["trailing"] as? Int32, trailing > 0,
          let offset = end["offset"] as? Int64, offset == 0 || offset == 192,
          let bytes = end["bytes"] as? Int64, bytes == input.count - 192, bytes > 0,
          let count = end["count"] as? Int64, count > 0 else { return held }

    // 只接受已验证的两种头包处理方式。先约束计数，再参与帧数运算。
    let prefix = offset == 0 ? 1 : 0
    guard count == packets.count - prefix, packets.count == held.count / 1152,
          held.count.isMultiple(of: 1152), prefix == 0 || packets.first?.count == 192,
          valid == count * 576 - Int64(leading) - Int64(trailing) else { return held }
    var cursor = input.startIndex + Int(offset)
    for packet in packets {
      guard !packet.isEmpty, input[cursor...].starts(with: packet) else { return held }
      cursor += packet.count
    }
    guard cursor == input.endIndex else { return held }
    let start = (prefix * 576 + Int(leading)) * 2
    trimmed = true
    // 共享输出按零下标取字节，避免交付带偏移的 Data 切片。
    held.removeLast(Int(trailing) * 2)
    held.removeSubrange(0..<start)
    return held
  }
}
