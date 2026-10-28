import Cocoa
import FlutterMacOS
#if DEBUG
import CoreAudio
#endif

class MainFlutterWindow: NSWindow {
  override func awakeFromNib() {
    let flutterViewController = FlutterViewController()
    let windowFrame = self.frame
    self.contentViewController = flutterViewController
    self.setFrame(windowFrame, display: true)

    RegisterGeneratedPlugins(registry: flutterViewController)

    #if DEBUG || PERF_HARNESS
    // Example diagnostics only; omitted from ordinary Release builds.
    let resources = FlutterMethodChannel(name: "dev.streamaudio/example-reliability",
      binaryMessenger: flutterViewController.engine.binaryMessenger)
    resources.setMethodCallHandler { call, result in
      guard call.method == "resources" else { result(FlutterMethodNotImplemented); return }
      var usage = rusage()
      guard getrusage(RUSAGE_SELF, &usage) == 0 else {
        result(FlutterError(code: "resources", message: "getrusage failed", details: nil)); return
      }
      let cpuUs = (Int64(usage.ru_utime.tv_sec) + Int64(usage.ru_stime.tv_sec)) * 1_000_000
        + Int64(usage.ru_utime.tv_usec) + Int64(usage.ru_stime.tv_usec)
      result(["processCpuUs": cpuUs])
    }
    #endif

    #if DEBUG
    // 仅测试宿主记录默认输出变化，生产插件继续使用 external 策略。
    let routeChannel = FlutterMethodChannel(name: "dev.streamaudio/example-route",
      binaryMessenger: flutterViewController.engine.binaryMessenger)
    var routeEvents: [[String: Any]] = []
    var listener: AudioObjectPropertyListenerBlock?
    var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice,
      mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    func output() -> [String: Any] {
      var device = AudioDeviceID(0)
      var size = UInt32(MemoryLayout<AudioDeviceID>.size)
      let status = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &device)
      var rate = Float64(0)
      var rateAddress = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyNominalSampleRate,
        mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
      size = UInt32(MemoryLayout<Float64>.size)
      let rateStatus = AudioObjectGetPropertyData(device, &rateAddress, 0, nil, &size, &rate)
      var name: CFString = "" as CFString
      var nameAddress = AudioObjectPropertyAddress(mSelector: kAudioObjectPropertyName,
        mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
      size = UInt32(MemoryLayout<CFString>.size)
      let nameStatus = AudioObjectGetPropertyData(device, &nameAddress, 0, nil, &size, &name)
      return ["deviceId": device, "name": name as String, "sampleRate": rate,
        "status": status, "rateStatus": rateStatus, "nameStatus": nameStatus]
    }
    var previous: [String: Any] = [:]
    routeChannel.setMethodCallHandler { call, result in
      switch call.method {
      case "begin":
        if let existing = listener {
          AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, .main, existing)
          listener = nil
        }
        routeEvents.removeAll()
        previous = output()
        let block: AudioObjectPropertyListenerBlock = { _, _ in
          let current = output()
          let entry: [String: Any] = ["uptimeMs": Int64(ProcessInfo.processInfo.systemUptime * 1000),
            "previous": previous, "current": current, "injected": false]
          if routeEvents.count == 128 { routeEvents.removeFirst() }
          routeEvents.append(entry)
          previous = current
        }
        let status = AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, .main, block)
        guard status == noErr else {
          result(FlutterError(code: "routeCapture", message: "CoreAudio listener: \(status)", details: nil)); return
        }
        listener = block
        result(["os": ProcessInfo.processInfo.operatingSystemVersionString, "output": previous])
      case "events": result(routeEvents)
      case "clock": result(Int64(ProcessInfo.processInfo.systemUptime * 1000))
      case "end":
        if let existing = listener {
          let status = AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, .main, existing)
          guard status == noErr else {
            result(FlutterError(code: "routeCapture", message: "Remove CoreAudio listener: \(status)", details: nil)); return
          }
          listener = nil
        }
        result(nil)
      default: result(FlutterMethodNotImplemented)
      }
    }
    #endif

    super.awakeFromNib()
  }
}
