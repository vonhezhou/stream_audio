// 独立于 Flutter 与插件，只比较系统播放器回调的资源变化。输入全静音。
import AVFoundation
import Foundation

final class Probe {
  let queue = DispatchQueue(label: "streamaudio.probe")
  let engine = AVAudioEngine()
  let node = AVAudioPlayerNode()
  let format = AVAudioFormat(standardFormatWithSampleRate: 24000, channels: 1)!
  let mode: AVAudioPlayerNodeCompletionCallbackType
  let count = 4200
  var submitted = 0
  var returned = 0

  init(_ name: String) {
    switch name {
    case "played": mode = .dataPlayedBack
    case "rendered": mode = .dataRendered
    default: fatalError("Expected played or rendered")
    }
  }

  func start() {
    queue.async {
      self.engine.attach(self.node)
      self.engine.connect(self.node, to: self.engine.mainMixerNode, format: self.format)
      do { try self.engine.start() } catch { fatalError("\(error)") }
      self.feed()
      self.node.play()
    }
  }

  func feed() {
    while submitted < count && submitted - returned < 35 {
      let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 344)!
      buffer.frameLength = 344
      buffer.floatChannelData![0].update(repeating: 0, count: 344)
      submitted += 1
      node.scheduleBuffer(buffer, completionCallbackType: mode) { [weak self] _ in
        guard let self = self else { return }
        self.queue.async {
          self.returned += 1
          if self.returned == self.count {
            self.node.stop()
            self.engine.stop()
            print("completed", self.returned)
            DispatchQueue.main.asyncAfter(deadline: .now() + 8) { exit(0) }
          } else {
            self.feed()
          }
        }
      }
    }
  }
}

let probe = Probe(CommandLine.arguments[1])
probe.start()
dispatchMain()
