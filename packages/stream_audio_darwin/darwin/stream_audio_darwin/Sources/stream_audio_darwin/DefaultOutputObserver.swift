#if os(macOS)
import CoreAudio
#if SEQUENCE_FINE_TIMING && SEQUENCE_NODE_CLOCK
import AVFoundation
#endif
import Foundation

enum OutputPropertyValue: Equatable {
  case rate(Double)
  case channels([UInt32])
}

// 仅替换 CoreAudio 边界；测试仍执行生产代码的属性选择、注册和回调判断。
protocol OutputDeviceProperties {
  func read(_ object: AudioObjectID, _ address: inout AudioObjectPropertyAddress) throws -> AudioDeviceID
  func readFormat(_ object: AudioObjectID, _ address: inout AudioObjectPropertyAddress) throws -> OutputPropertyValue
  func add(_ object: AudioObjectID, _ address: inout AudioObjectPropertyAddress,
           _ queue: DispatchQueue, _ listener: @escaping AudioObjectPropertyListenerBlock) -> OSStatus
  func remove(_ object: AudioObjectID, _ address: inout AudioObjectPropertyAddress,
              _ queue: DispatchQueue, _ listener: @escaping AudioObjectPropertyListenerBlock) -> OSStatus
}

struct SystemOutputDeviceProperties: OutputDeviceProperties {
  func read(_ object: AudioObjectID, _ address: inout AudioObjectPropertyAddress) throws -> AudioDeviceID {
    var device = AudioDeviceID(0)
    var size = UInt32(MemoryLayout<AudioDeviceID>.size)
    let status = AudioObjectGetPropertyData(object, &address, 0, nil, &size, &device)
    guard status == noErr else { throw NSError(domain: NSOSStatusErrorDomain, code: Int(status)) }
    return device
  }
  func readFormat(_ object: AudioObjectID, _ address: inout AudioObjectPropertyAddress) throws -> OutputPropertyValue {
    if address.mSelector == kAudioDevicePropertyNominalSampleRate {
      var rate = Float64(0)
      var size = UInt32(MemoryLayout<Float64>.size)
      let status = AudioObjectGetPropertyData(object, &address, 0, nil, &size, &rate)
      guard status == noErr else { throw NSError(domain: NSOSStatusErrorDomain, code: Int(status)) }
      guard size == MemoryLayout<Float64>.size, rate.isFinite else { throw Self.badSize }
      return .rate(rate)
    }
    // 按驱动返回的实际字节数校验变长列表，再读取每条输出流。
    var size: UInt32 = 0
    let query = AudioObjectGetPropertyDataSize(object, &address, 0, nil, &size)
    guard query == noErr else { throw NSError(domain: NSOSStatusErrorDomain, code: Int(query)) }
    let capacity = Int(size)
    guard capacity > 0 else { throw Self.badSize }
    let storage = UnsafeMutableRawPointer.allocate(byteCount: capacity, alignment: MemoryLayout<AudioBufferList>.alignment)
    defer { storage.deallocate() }
    let status = AudioObjectGetPropertyData(object, &address, 0, nil, &size, storage)
    guard status == noErr else { throw NSError(domain: NSOSStatusErrorDomain, code: Int(status)) }
    guard Int(size) <= capacity else { throw Self.badSize }
    return try Self.channelCounts(UnsafeRawBufferPointer(start: storage, count: Int(size)))
  }

  private static var badSize: NSError {
    NSError(domain: NSOSStatusErrorDomain, code: Int(kAudioHardwareBadPropertySizeError))
  }

  static func channelCounts(_ bytes: UnsafeRawBufferPointer) throws -> OutputPropertyValue {
    let stride = MemoryLayout<AudioBuffer>.stride
    let header = MemoryLayout<AudioBufferList>.size - stride
    guard bytes.count >= header else { throw badSize }
    let count = Int(bytes.load(as: UInt32.self))
    guard count <= (bytes.count - header) / stride else { throw badSize }
    return .channels((0..<count).map { index in
      bytes.load(fromByteOffset: header + index * stride, as: AudioBuffer.self).mNumberChannels
    })
  }

  func add(_ object: AudioObjectID, _ address: inout AudioObjectPropertyAddress,
           _ queue: DispatchQueue, _ listener: @escaping AudioObjectPropertyListenerBlock) -> OSStatus {
    AudioObjectAddPropertyListenerBlock(object, &address, queue, listener)
  }
  func remove(_ object: AudioObjectID, _ address: inout AudioObjectPropertyAddress,
              _ queue: DispatchQueue, _ listener: @escaping AudioObjectPropertyListenerBlock) -> OSStatus {
    AudioObjectRemovePropertyListenerBlock(object, &address, queue, listener)
  }
}

// start、stop 和回调均由输出的串行控制队列执行。
final class DefaultOutputObserver {
  #if SEQUENCE_FINE_TIMING && SEQUENCE_NODE_CLOCK
  // 设备超载可能在 I/O 线程同步通知。诊断专用队列只记录主机时钟，注销后统一写日志。
  private final class OverloadTrace {
    let queue = DispatchQueue(label: "dev.streamaudio.probe.overload")
    var ticks = [UInt64](repeating: 0, count: 128)
    var count = 0
    var address = AudioObjectPropertyAddress(mSelector: kAudioDeviceProcessorOverload,
      mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    var block: AudioObjectPropertyListenerBlock?
    let device: AudioDeviceID

    init(_ device: AudioDeviceID) { self.device = device }

    func start(_ properties: OutputDeviceProperties) {
      let callback: AudioObjectPropertyListenerBlock = { [weak self] n, keys in
        guard let self = self else { return }
        for i in 0..<Int(n) where keys[i].mSelector == kAudioDeviceProcessorOverload {
          if self.count < self.ticks.count { self.ticks[self.count] = mach_absolute_time() }
          self.count += 1
        }
      }
      let status = properties.add(device, &address, queue, callback)
      if status == noErr { block = callback }
      writeSequenceTiming("PCM_OVERLOAD_START \(status)\n")
    }

    func stop(_ properties: OutputDeviceProperties) {
      guard let callback = block else { return }
      block = nil
      let status = properties.remove(device, &address, queue, callback)
      queue.sync {
        let times = ticks.prefix(count).map { String(Int64(AVAudioTime.seconds(forHostTime: $0) * 1000000)) }
        writeSequenceTiming("PCM_OVERLOAD_END \(status) \(count) \(times.joined(separator: " "))\n")
      }
    }
  }
  private var overload: OverloadTrace?
  #endif
  struct ChangedDuringStart: Error {}
  private var checkUnsubscribed: (() -> Void)?
  private var nextCheckMs: Int64?
  private var registration = 0
  private var originalDevice = AudioDeviceID(kAudioObjectUnknown)
  private let properties: OutputDeviceProperties
  private let queue: DispatchQueue
  private var listener: AudioObjectPropertyListenerBlock?
  private var formats: [(AudioDeviceID, AudioObjectPropertyAddress, baseline: OutputPropertyValue?, subscribed: Bool)] = []
  private var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice,
    mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)

  init(queue: DispatchQueue, properties: OutputDeviceProperties = SystemOutputDeviceProperties()) {
    self.queue = queue; self.properties = properties
  }

  private func matches(onlyUnsubscribed: Bool = false, freezing: Bool = false) throws -> Bool {
    if !onlyUnsubscribed {
      guard try properties.read(AudioObjectID(kAudioObjectSystemObject), &address) == originalDevice else { return false }
    }
    for index in formats.indices {
      let (object, property, baseline, subscribed) = formats[index]
      if onlyUnsubscribed && subscribed { continue }
      var key = property
      do {
        let value = try properties.readFormat(object, &key)
        if let baseline = baseline {
          guard value == baseline else { return false }
        } else if let block = listener {
          // 首次可读时才有可比的基线。补订阅也要覆盖读取与注册之间的变化。
          let attached = properties.add(object, &key, queue, block) == noErr
          formats[index] = (object, property, value, attached)
          guard try properties.readFormat(object, &key) == value else { return false }
        }
      } catch {
        // 普通播放可等下次补查。冻结后旧输出即将关闭，已有基线必须在本次复核成功。
        if formats[index].subscribed || (freezing && formats[index].baseline != nil) { throw error }
      }
    }
    if formats.allSatisfy({ $0.subscribed }) { checkUnsubscribed = nil }
    return true
  }

  func start(_ changed: @escaping (Error?) -> Void) throws {
    precondition(listener == nil)
    let object = AudioObjectID(kAudioObjectSystemObject)
    let initial = try properties.read(object, &address)
    originalDevice = initial
    // 部分驱动不提供某一格式属性。逐项订阅，保留默认设备和引擎通知兜底。
    var baselines: [(AudioObjectPropertyAddress, OutputPropertyValue?)] = []
    if initial != kAudioObjectUnknown {
      for (selector, scope) in [(kAudioDevicePropertyNominalSampleRate, kAudioObjectPropertyScopeGlobal),
                                (kAudioDevicePropertyStreamConfiguration, kAudioDevicePropertyScopeOutput)] {
        var key = AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
        do {
          let value = try properties.readFormat(initial, &key)
          baselines.append((key, value))
        } catch {
          // 明确不支持的属性不轮询。其余读取错误可能只出现在设备初始化时。
          let failure = error as NSError
          if failure.domain == NSOSStatusErrorDomain &&
             failure.code == Int(kAudioHardwareUnknownPropertyError) { continue }
          baselines.append((key, nil))
        }
      }
    }
    registration += 1
    let current = registration
    // 设备身份变化独立于采样率和引擎配置通知。
    let check: (Bool) -> Void = { [weak self] onlyUnsubscribed in
      guard let self = self, self.listener != nil, self.registration == current else { return }
      let error: Error?
      do {
        guard try !self.matches(onlyUnsubscribed: onlyUnsubscribed) else { return }
        error = nil
      } catch let failure { error = failure }
      self.stop()
      changed(error)
    }
    let block: AudioObjectPropertyListenerBlock = { _, _ in check(false) }
    let status = properties.add(object, &address, queue, block)
    guard status == noErr else { throw NSError(domain: NSOSStatusErrorDomain, code: Int(status)) }
    listener = block
    #if SEQUENCE_FINE_TIMING && SEQUENCE_NODE_CLOCK
    if ProcessInfo.processInfo.environment["SEQUENCE_OVERLOAD"] == "1" {
      overload = OverloadTrace(initial)
      overload?.start(properties)
    }
    #endif
    for (property, baseline) in baselines {
      var key = property
      let subscribed = baseline != nil && properties.add(initial, &key, queue, block) == noErr
      formats.append((initial, property, baseline, subscribed))
      if !subscribed { checkUnsubscribed = { check(true) } }
    }
    // 第一次读取与监听生效之间的变化可能没有通知。失败时先撤销，避免泄漏监听。
    do {
      guard try matches() else { throw ChangedDuringStart() }
    } catch {
      stop()
      throw error
    }
  }

  // 首播、恢复、段末确认和冻结可能排在设备通知之前，即使订阅完整也要复读。
  func matchesForControl(freezing: Bool) throws -> Bool {
    guard listener != nil else { return false }
    if !freezing { nextCheckMs = nil }
    return try matches(freezing: freezing)
  }

  // 复用播放泵的单调时钟。只查暂不可读或订阅失败的属性，队列停顿后不补跑。
  func checkWhilePlaying(nowMs: Int64) {
    guard let check = checkUnsubscribed else { return }
    let deadline = nextCheckMs
    if let due = deadline, nowMs < due { return }
    nextCheckMs = nowMs + 1000
    if deadline != nil { check() }
  }

  func stop() {
    guard let block = listener else { return }
    listener = nil
    #if SEQUENCE_FINE_TIMING && SEQUENCE_NODE_CLOCK
    overload?.stop(properties)
    overload = nil
    #endif
    checkUnsubscribed = nil
    nextCheckMs = nil
    for (object, property, _, subscribed) in formats where subscribed {
      var key = property
      _ = properties.remove(object, &key, queue, block)
    }
    formats.removeAll()
    _ = properties.remove(AudioObjectID(kAudioObjectSystemObject), &address, queue, block)
  }
}
#endif
