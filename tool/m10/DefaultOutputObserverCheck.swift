import CoreAudio
import Foundation

private final class WeakObserver {
  weak var value: DefaultOutputObserver?
  init(_ value: DefaultOutputObserver?) { self.value = value }
}

private final class FakeProperties: OutputDeviceProperties {
  var device: AudioDeviceID = 10
  var readFailure = false
  var addStatus: OSStatus = noErr
  var callback: AudioObjectPropertyListenerBlock?
  var queue: DispatchQueue?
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
    if readFailure { throw NSError(domain: NSOSStatusErrorDomain, code: -1) }
    return device
  }
  func add(_ object: AudioObjectID, _ address: inout AudioObjectPropertyAddress,
           _ queue: DispatchQueue, _ listener: @escaping AudioObjectPropertyListenerBlock) -> OSStatus {
    check(object, address)
    adds += 1; self.queue = queue
    if addStatus == noErr { callback = listener }
    return addStatus
  }
  func remove(_ object: AudioObjectID, _ address: inout AudioObjectPropertyAddress,
              _ queue: DispatchQueue, _ listener: @escaping AudioObjectPropertyListenerBlock) -> OSStatus {
    check(object, address)
    precondition(queue === self.queue, "撤销必须使用注册队列")
    removes += 1
    // 故意保留 block，模拟撤销前已入队、稍后才执行的回调。
    return noErr
  }
  func notify() {
    precondition(callback != nil, "生产代码未注册 CoreAudio 监听")
    var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice,
      mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    callback!(1, &address)
  }
}

@main struct DefaultOutputObserverCheck {
  static func main() throws {
    let queue = DispatchQueue(label: "route-check")
    try queue.sync {
      let properties = FakeProperties()
      var changed = 0
      var failures = 0
      let observer = DefaultOutputObserver(queue: queue, properties: properties)
      try observer.start { error in
        if error == nil { changed += 1 } else { failures += 1 }
      }
      precondition(properties.adds == 1)
      properties.notify()
      precondition(changed == 0 && failures == 0, "同一设备的冗余通知不应结束流")
      // 不发送任何 AVAudioEngineConfigurationChange，也不模拟采样率改变。
      // 两个48kHz设备之间只有ID变化时，仍必须识别路由改变。
      properties.device = 20
      properties.notify()
      properties.notify()
      observer.stop()
      precondition(changed == 1 && failures == 0 && properties.removes == 1)
      print("PASS: default-output subscription; device-only change; duplicate/late callback")

      let stoppedProperties = FakeProperties()
      var stoppedCallbacks = 0
      var stopped: DefaultOutputObserver? = DefaultOutputObserver(queue: queue, properties: stoppedProperties)
      let released = WeakObserver(stopped)
      try stopped!.start { _ in stoppedCallbacks += 1 }
      stopped!.stop(); stopped!.stop()
      stoppedProperties.device = 30
      stoppedProperties.notify()
      precondition(stoppedCallbacks == 0 && stoppedProperties.removes == 1)
      stopped = nil
      precondition(released.value == nil, "系统持有回调时也不能形成引用环")
      stoppedProperties.notify()
      print("PASS: explicit shutdown; idempotent removal; observer release")

      let unreadable = FakeProperties()
      let failed = DefaultOutputObserver(queue: queue, properties: unreadable)
      var readErrors = 0
      try failed.start { error in precondition(error != nil); readErrors += 1 }
      unreadable.readFailure = true
      unreadable.notify(); unreadable.notify()
      precondition(readErrors == 1 && unreadable.removes == 1)
      print("PASS: callback read failure is reported once")

      for initialReadFailure in [true, false] {
        let broken = FakeProperties()
        broken.readFailure = initialReadFailure
        broken.addStatus = -1
        let failing = DefaultOutputObserver(queue: queue, properties: broken)
        do {
          try failing.start { _ in preconditionFailure("未成功注册不能交付回调") }
          preconditionFailure("初始化或注册失败必须抛出")
        } catch {
          precondition((error as NSError).code == -1)
        }
        failing.stop()
        precondition(broken.adds == (initialReadFailure ? 0 : 1) && broken.removes == 0)
      }
      print("PASS: initial read and listener registration failures")
    }
  }
}
