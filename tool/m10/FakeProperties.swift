import CoreAudio
import Foundation

final class FakeProperties: OutputDeviceProperties {
  var device: AudioDeviceID = 10
  var readFailure = false
  var addStatus: OSStatus = noErr
  var callback: AudioObjectPropertyListenerBlock?
  var queue: DispatchQueue?
  var duringAdd: (() -> Void)?
  var duringRead: (() -> Void)?
  var sampleRate: Double?
  var channels: [UInt32]?
  var formatCallbacks: [UInt32: AudioObjectPropertyListenerBlock] = [:]
  var unsupportedSelector: UInt32?
  var failSelector: UInt32?
  var duringFormatAdd: (() -> Void)?
  var recordFormatReads = true
  var formatReads: [UInt32] = []
  var formatRemoves = 0
  var adds = 0
  var removes = 0

  private func check(_ object: AudioObjectID, _ address: AudioObjectPropertyAddress) {
    precondition(object == AudioObjectID(kAudioObjectSystemObject), "必须监听系统对象")
    precondition(address.mSelector == kAudioHardwarePropertyDefaultOutputDevice,
      "必须独立订阅默认输出设备，不能只依赖引擎配置或采样率变化")
    precondition(address.mScope == kAudioObjectPropertyScopeGlobal)
    precondition(address.mElement == kAudioObjectPropertyElementMain)
  }
  func read(_ object: AudioObjectID, _ address: inout AudioObjectPropertyAddress) throws -> AudioDeviceID {
    check(object, address)
    duringRead?()
    if readFailure { throw NSError(domain: NSOSStatusErrorDomain, code: -1) }
    return device
  }
  func readFormat(_ object: AudioObjectID, _ address: inout AudioObjectPropertyAddress) throws -> OutputPropertyValue {
    if recordFormatReads { formatReads.append(address.mSelector) }
    if address.mSelector == unsupportedSelector {
      throw NSError(domain: NSOSStatusErrorDomain, code: Int(kAudioHardwareUnknownPropertyError))
    }
    precondition(object == device && address.mElement == kAudioObjectPropertyElementMain)
    if address.mSelector == kAudioDevicePropertyNominalSampleRate {
      precondition(address.mScope == kAudioObjectPropertyScopeGlobal)
      if let rate = sampleRate { return .rate(rate) }
    } else {
      precondition(address.mSelector == kAudioDevicePropertyStreamConfiguration)
      precondition(address.mScope == kAudioDevicePropertyScopeOutput)
      if let counts = channels { return .channels(counts) }
    }
    throw NSError(domain: NSOSStatusErrorDomain, code: -2)
  }
  func add(_ object: AudioObjectID, _ address: inout AudioObjectPropertyAddress,
           _ queue: DispatchQueue, _ listener: @escaping AudioObjectPropertyListenerBlock) -> OSStatus {
    if object != kAudioObjectSystemObject {
      precondition(object == device && queue === self.queue)
      if address.mSelector == failSelector { return -1 }
      formatCallbacks[address.mSelector] = listener
      duringFormatAdd?()
      return noErr
    }
    check(object, address)
    adds += 1; self.queue = queue
    if addStatus == noErr { duringAdd?(); callback = listener }
    return addStatus
  }
  func remove(_ object: AudioObjectID, _ address: inout AudioObjectPropertyAddress,
              _ queue: DispatchQueue, _ listener: @escaping AudioObjectPropertyListenerBlock) -> OSStatus {
    if object != kAudioObjectSystemObject {
      let removed = formatCallbacks.removeValue(forKey: address.mSelector)
      precondition(queue === self.queue && removed != nil)
      formatRemoves += 1
      return noErr
    }
    check(object, address)
    precondition(queue === self.queue, "撤销必须使用注册队列")
    removes += 1
    // 故意保留 block，模拟撤销前已入队、稍后才执行的回调。
    return noErr
  }
  func notify(_ saved: AudioObjectPropertyListenerBlock? = nil) {
    precondition(callback != nil, "生产代码未注册 CoreAudio 监听")
    var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice,
      mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    (saved ?? callback!)(1, &address)
  }
}
