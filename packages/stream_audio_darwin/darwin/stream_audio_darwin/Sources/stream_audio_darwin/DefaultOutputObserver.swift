#if os(macOS)
import CoreAudio
import Foundation

// 仅替换 CoreAudio 边界；测试仍执行生产代码的属性选择、注册和回调判断。
protocol OutputDeviceProperties {
  func read(_ object: AudioObjectID, _ address: inout AudioObjectPropertyAddress) throws -> AudioDeviceID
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
  private let properties: OutputDeviceProperties
  private let queue: DispatchQueue
  private var listener: AudioObjectPropertyListenerBlock?
  private var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice,
    mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)

  init(queue: DispatchQueue, properties: OutputDeviceProperties = SystemOutputDeviceProperties()) {
    self.queue = queue; self.properties = properties
  }

  func start(_ changed: @escaping (Error?) -> Void) throws {
    precondition(listener == nil)
    let object = AudioObjectID(kAudioObjectSystemObject)
    let initial = try properties.read(object, &address)
    // 设备身份变化独立于采样率和引擎配置通知。
    let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
      guard let self = self, self.listener != nil else { return }
      let error: Error?
      do {
        guard try self.properties.read(object, &self.address) != initial else { return }
        error = nil
      } catch let failure { error = failure }
      self.stop()
      changed(error)
    }
    let status = properties.add(object, &address, queue, block)
    guard status == noErr else { throw NSError(domain: NSOSStatusErrorDomain, code: Int(status)) }
    listener = block
  }

  func stop() {
    guard let block = listener else { return }
    listener = nil
    _ = properties.remove(AudioObjectID(kAudioObjectSystemObject), &address, queue, block)
  }
}
#endif
