import CoreAudio
import Foundation

private final class WeakObserver {
  weak var value: DefaultOutputObserver?
  init(_ value: DefaultOutputObserver?) { self.value = value }
}

@main struct DefaultOutputObserverCheck {
  // 可选的系统契约检查，只读当前默认输出，不改变系统路由或音量。
  static func checkSystem(_ queue: DispatchQueue) throws {
    let system = SystemOutputDeviceProperties()
    var key = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice,
      mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    let device = try system.read(AudioObjectID(kAudioObjectSystemObject), &key)
    precondition(device != kAudioObjectUnknown)
    for (selector, scope) in [(kAudioDevicePropertyNominalSampleRate, kAudioObjectPropertyScopeGlobal),
                              (kAudioDevicePropertyStreamConfiguration, kAudioDevicePropertyScopeOutput)] {
      key = AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
      let baseline = try system.readFormat(device, &key)
      let listener: AudioObjectPropertyListenerBlock = { _, _ in }
      let added = system.add(device, &key, queue, listener)
      precondition(added == noErr)
      let removed = system.remove(device, &key, queue, listener)
      precondition(removed == noErr)
      do {
        _ = try system.readFormat(AudioObjectID(kAudioObjectUnknown), &key)
        preconditionFailure("未知设备不能读出有效格式")
      } catch {
        precondition((error as NSError).domain == NSOSStatusErrorDomain)
      }
      print("PASS: system format", baseline, "subscribe, remove and reject unknown device")
    }
  }

  static func checkPlay(_ observer: DefaultOutputObserver, matches: Bool = true) throws {
    let actual = try observer.matchesForControl(freezing: false)
    precondition(actual == matches)
  }

  static func main() throws {
    let queue = DispatchQueue(label: "route-check")
    try queue.sync {
      if CommandLine.arguments.contains("--system") { try checkSystem(queue) }
      var list = AudioBufferList(mNumberBuffers: 1,
        mBuffers: AudioBuffer(mNumberChannels: 2, mDataByteSize: 0, mData: nil))
      try withUnsafeBytes(of: &list) { bytes in
        let value = try SystemOutputDeviceProperties.channelCounts(bytes)
        precondition(value == .channels([2]))
        for length in [0, bytes.count - 1] {
          do {
            _ = try SystemOutputDeviceProperties.channelCounts(UnsafeRawBufferPointer(rebasing: bytes.prefix(length)))
            preconditionFailure("不能按完整列表读取截断的输出配置")
          } catch {
            precondition((error as NSError).code == Int(kAudioHardwareBadPropertySizeError))
          }
        }
      }
      print("PASS: truncated output configuration rejected before reading channels")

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

      for failRead in [false, true] {
        let race = FakeProperties()
        race.duringAdd = {
          race.device = 20
          race.readFailure = failRead
        }
        let opening = DefaultOutputObserver(queue: queue, properties: race)
        var rejected = false
        do {
          try opening.start { _ in preconditionFailure("注册失败后不得交付通知") }
        } catch {
          rejected = true
          if failRead { precondition((error as NSError).code == -1) }
          else { precondition(error is DefaultOutputObserver.ChangedDuringStart) }
        }
        race.duringAdd = nil
        guard rejected && race.removes == 1 else {
          print("FAIL: missed device change or read failure during listener registration")
          exit(1)
        }
        race.notify()
        opening.stop()
        precondition(race.removes == 1)
      }
      print("PASS: registration race and failed recheck both remove the listener")

      for selector in [kAudioDevicePropertyNominalSampleRate, kAudioDevicePropertyStreamConfiguration] {
        let format = FakeProperties()
        format.sampleRate = 48000
        format.channels = [2]
        let monitored = DefaultOutputObserver(queue: queue, properties: format)
        var invalidated = 0
        try monitored.start { error in precondition(error == nil); invalidated += 1 }
        guard let event = format.formatCallbacks[selector] else {
          print("FAIL: missing same-device format subscription")
          exit(1)
        }
        format.notify(event)
        precondition(invalidated == 0)
        if selector == kAudioDevicePropertyNominalSampleRate { format.sampleRate = 44100 }
        else { format.channels = [1] }
        format.notify(event)
        format.notify(event)
        precondition(invalidated == 1 && format.removes == 1 && format.formatRemoves == 2)
        try monitored.start { _ in preconditionFailure("重开后应使用新格式") }
        format.notify(event)
        format.notify(format.formatCallbacks[selector])
        monitored.stop()
        precondition(format.formatRemoves == 4 && format.removes == 2)
      }
      print("PASS: same-device rate or channel change, duplicate notification and reopen")

      let partial = FakeProperties()
      partial.channels = [2]
      partial.sampleRate = 48000
      partial.failSelector = kAudioDevicePropertyStreamConfiguration
      let supported = DefaultOutputObserver(queue: queue, properties: partial)
      var partialChanges = 0
      try supported.start { _ in partialChanges += 1 }
      partial.sampleRate = 44100
      partial.notify(partial.formatCallbacks[kAudioDevicePropertyNominalSampleRate])
      precondition(partialChanges == 1 && partial.formatRemoves == 1 && partial.removes == 1)
      print("PASS: unavailable channel listener preserves rate and default listeners")

      // 驱动可读但拒绝订阅时，复用其他通知检查格式，不凭空假设会收到专属通知。
      let fallback = FakeProperties()
      fallback.sampleRate = 48000
      fallback.channels = [2]
      fallback.failSelector = kAudioDevicePropertyStreamConfiguration
      let fallbackObserver = DefaultOutputObserver(queue: queue, properties: fallback)
      var fallbackChanges = 0
      try fallbackObserver.start { error in precondition(error == nil); fallbackChanges += 1 }
      fallback.channels = nil
      fallback.notify()
      precondition(fallbackChanges == 0)
      fallback.channels = [1, 1]
      fallback.notify(fallback.formatCallbacks[kAudioDevicePropertyNominalSampleRate])
      fallback.notify()
      guard fallbackChanges == 1 && fallback.formatRemoves == 1 && fallback.removes == 1 else {
        print("FAIL: missed readable channel layout change after rejected subscription")
        exit(1)
      }
      try fallbackObserver.start { _ in preconditionFailure("新基线不应失效") }
      fallback.notify()
      fallbackObserver.stop()
      precondition(fallback.formatRemoves == 2 && fallback.removes == 2)
      print("PASS: rejected channel subscription still rechecks layout and reopens")

      let unmonitored = FakeProperties()
      unmonitored.sampleRate = 48000
      unmonitored.failSelector = kAudioDevicePropertyNominalSampleRate
      unmonitored.duringAdd = { unmonitored.sampleRate = 44100 }
      let verifyRate = DefaultOutputObserver(queue: queue, properties: unmonitored)
      do {
        try verifyRate.start { _ in preconditionFailure("注册期间不能交付事件") }
        print("FAIL: missed rate change while rate subscription was rejected")
        exit(1)
      } catch is DefaultOutputObserver.ChangedDuringStart {}
      unmonitored.duringAdd = nil
      precondition(unmonitored.removes == 1 && unmonitored.formatRemoves == 0)
      print("PASS: rate change before rejected subscription rolls back default listener")

      let silent = FakeProperties()
      silent.sampleRate = 48000
      silent.channels = [2]
      silent.failSelector = kAudioDevicePropertyNominalSampleRate
      let beforePlay = DefaultOutputObserver(queue: queue, properties: silent)
      try beforePlay.start { _ in preconditionFailure("Unexpected notification") }
      silent.sampleRate = nil
      try checkPlay(beforePlay)
      silent.sampleRate = 44100
      try checkPlay(beforePlay, matches: false)
      beforePlay.stop()
      silent.notify()
      precondition(silent.removes == 1 && silent.formatRemoves == 1)
      silent.failSelector = nil
      try beforePlay.start { _ in preconditionFailure("Unexpected invalidation") }
      silent.readFailure = true
      do {
        try checkPlay(beforePlay)
        preconditionFailure("Missing default device read error")
      } catch { precondition((error as NSError).code == -1) }
      beforePlay.stop()
      print("PASS: before play detect silent rate change and propagate default device read failure")

      let continuous = FakeProperties()
      continuous.sampleRate = 48000
      continuous.channels = [2]
      continuous.failSelector = kAudioDevicePropertyNominalSampleRate
      let monitor = DefaultOutputObserver(queue: queue, properties: continuous)
      var changes = 0
      try monitor.start { error in precondition(error == nil); changes += 1 }
      try checkPlay(monitor)
      continuous.formatReads.removeAll()
      continuous.readFailure = true
      for tick in 0...999 { monitor.checkWhilePlaying(nowMs: Int64(tick)) }
      precondition(continuous.formatReads.isEmpty)
      continuous.sampleRate = nil
      monitor.checkWhilePlaying(nowMs: 1000)
      monitor.checkWhilePlaying(nowMs: 6000)
      monitor.checkWhilePlaying(nowMs: 6001)
      let rate = kAudioDevicePropertyNominalSampleRate
      precondition(changes == 0 && continuous.formatReads == [rate, rate])
      continuous.readFailure = false
      continuous.sampleRate = 48000
      try checkPlay(monitor)
      monitor.checkWhilePlaying(nowMs: 12000)
      continuous.formatReads.removeAll()
      continuous.sampleRate = 44100
      monitor.checkWhilePlaying(nowMs: 12999)
      precondition(continuous.formatReads.isEmpty)
      monitor.checkWhilePlaying(nowMs: 13000)
      monitor.checkWhilePlaying(nowMs: 14000)
      continuous.notify()
      precondition(changes == 1 && continuous.formatReads == [rate])
      continuous.failSelector = nil
      try monitor.start { _ in preconditionFailure("Unexpected polling after reopen") }
      continuous.formatReads.removeAll()
      continuous.channels = [1]
      monitor.checkWhilePlaying(nowMs: 15000)
      monitor.checkWhilePlaying(nowMs: 16000)
      precondition(continuous.formatReads.isEmpty)
      try checkPlay(monitor, matches: false)
      monitor.stop()
      print("PASS: playing checks only unobserved formats once per second, resets after resume and reopen")

      // 开流时格式暂不可读，恢复可读只建立基线，之后的变化才失效。
      for refuse in [false, true] {
        let late = FakeProperties()
        late.channels = [2]
        if refuse { late.failSelector = rate }
        let recovering = DefaultOutputObserver(queue: queue, properties: late)
        var invalidations = 0
        try recovering.start { error in precondition(error == nil); invalidations += 1 }
        try checkPlay(recovering)
        recovering.checkWhilePlaying(nowMs: 0)
        late.formatReads.removeAll()
        late.sampleRate = 48000
        recovering.checkWhilePlaying(nowMs: 999)
        precondition(late.formatReads.isEmpty)
        recovering.checkWhilePlaying(nowMs: 1000)
        guard invalidations == 0 && late.formatReads.first == rate else {
          print("FAIL: initially unreadable rate never rechecked")
          exit(1)
        }
        precondition((late.formatCallbacks[rate] == nil) == refuse)
        late.formatReads.removeAll()
        late.sampleRate = 44100
        if !refuse {
          recovering.checkWhilePlaying(nowMs: 2000)
          precondition(late.formatReads.isEmpty)
          late.notify(late.formatCallbacks[rate])
        } else {
          recovering.checkWhilePlaying(nowMs: 2000)
        }
        late.notify()
        precondition(invalidations == 1 && late.removes == 1 && late.formatRemoves == (refuse ? 1 : 2))
      }
      print("PASS: initial rate read recovers with a listener or polling")

      let unsupported = FakeProperties()
      unsupported.channels = [2]
      unsupported.unsupportedSelector = rate
      let limited = DefaultOutputObserver(queue: queue, properties: unsupported)
      try limited.start { _ in preconditionFailure("Unsupported rate should not invalidate the device") }
      unsupported.formatReads.removeAll()
      try checkPlay(limited)
      precondition(unsupported.formatReads == [kAudioDevicePropertyStreamConfiguration])
      unsupported.formatReads.removeAll()
      limited.checkWhilePlaying(nowMs: 0)
      limited.checkWhilePlaying(nowMs: 1000)
      precondition(unsupported.formatReads.isEmpty)
      try checkPlay(limited)
      precondition(unsupported.formatReads == [kAudioDevicePropertyStreamConfiguration])
      limited.stop()
      precondition(unsupported.formatRemoves == 1)
      print("PASS: unsupported format is not polled")

      let delayed = FakeProperties()
      delayed.sampleRate = 48000
      let layout = DefaultOutputObserver(queue: queue, properties: delayed)
      var layoutChanges = 0
      try layout.start { error in precondition(error == nil); layoutChanges += 1 }
      delayed.channels = [2]
      delayed.duringFormatAdd = { delayed.channels = [1, 1] }
      try checkPlay(layout, matches: false)
      layout.stop()
      delayed.duringFormatAdd = nil
      precondition(layoutChanges == 0 && delayed.formatRemoves == 2 && delayed.removes == 1)
      print("PASS: layout change during recovered subscription invalidates before play")

      let lostFormat = FakeProperties()
      lostFormat.channels = [1, 1]
      let lostObserver = DefaultOutputObserver(queue: queue, properties: lostFormat)
      var errors = 0
      try lostObserver.start { error in
        precondition((error as NSError?)?.code == -2)
        errors += 1
      }
      let lostCallback = lostFormat.formatCallbacks[kAudioDevicePropertyStreamConfiguration]!
      lostFormat.channels = nil
      lostFormat.notify(lostCallback)
      lostFormat.notify(lostCallback)
      precondition(errors == 1 && lostFormat.formatRemoves == 1 && lostFormat.removes == 1)
      print("PASS: unreadable format fails once and detaches both listeners")

      let racing = FakeProperties()
      racing.channels = [2]
      racing.duringFormatAdd = { racing.channels = [1] }
      let openingFormat = DefaultOutputObserver(queue: queue, properties: racing)
      do {
        try openingFormat.start { _ in preconditionFailure("注册期间不应异步失效") }
        preconditionFailure("未发现注册期间的声道变化")
      } catch is DefaultOutputObserver.ChangedDuringStart {}
      racing.duringFormatAdd = nil
      precondition(racing.formatRemoves == 1 && racing.removes == 1)
      print("PASS: channel change during registration rolls back both listeners")

      let restart = FakeProperties()
      let reused = DefaultOutputObserver(queue: queue, properties: restart)
      try reused.start { _ in preconditionFailure("旧监听不能在重开后触发") }
      let old = restart.callback!
      reused.stop()
      restart.device = 30
      var reopened = 0
      try reused.start { _ in reopened += 1 }
      restart.notify(old)
      precondition(restart.removes == 1)
      restart.device = 40
      restart.notify()
      precondition(reopened == 1 && restart.removes == 2)
      print("PASS: old callback cannot stop a new listener")

      for change in ["device", "rate", "layout", "read"] {
        let device = FakeProperties()
        device.sampleRate = 48000
        device.channels = [2]
        let output = DefaultOutputObserver(queue: queue, properties: device)
        try output.start { _ in preconditionFailure("旧通知不能影响重开") }
        let queued = device.formatCallbacks[rate]!
        let stable = try output.matchesForControl(freezing: false)
        precondition(stable)
        switch change {
        case "device": device.device = 20
        case "rate": device.sampleRate = 44100
        case "layout": device.channels = [1, 1]
        default: device.readFailure = true
        }
        do {
          let matched = try output.matchesForControl(freezing: false)
          precondition(!matched && change != "read")
        } catch {
          precondition(change == "read" && (error as NSError).code == -1)
        }
        output.stop()
        device.readFailure = false
        try output.start { _ in preconditionFailure("迟到通知不能关闭新输出") }
        device.readFailure = true
        device.notify(queued)
        output.stop()
        precondition(device.removes == 2 && device.formatRemoves == 4)
      }
      print("PASS: explicit resume checks device, rate, layout and read failure before queued notifications")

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

      for selector in [kAudioDevicePropertyNominalSampleRate, kAudioDevicePropertyStreamConfiguration] {
        let device = FakeProperties()
        device.failSelector = selector
        let freezing = DefaultOutputObserver(queue: queue, properties: device)
        try freezing.start { _ in preconditionFailure("临时不可读不应触发播放失效") }
        // 始终不提供的格式没有基线，不能阻止冻结。
        let initial = try freezing.matchesForControl(freezing: true)
        precondition(initial)
        device.sampleRate = 48000
        device.channels = [2]
        try checkPlay(freezing)
        if selector == kAudioDevicePropertyNominalSampleRate { device.sampleRate = nil }
        else { device.channels = nil }
        try checkPlay(freezing)
        do {
          let matched = try freezing.matchesForControl(freezing: true)
          print("FAIL: unreadable known format accepted during freeze", selector, matched)
          exit(1)
        } catch {
          precondition((error as NSError).code == -2)
        }
        freezing.stop()
        precondition(device.removes == 1 && device.formatRemoves == 1)
      }
      print("PASS: freeze must verify known rate and layout after subscription rejection")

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
