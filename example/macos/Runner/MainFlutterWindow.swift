import Cocoa
import FlutterMacOS
#if DEBUG || SEQUENCE_FINE_TIMING
import AVFoundation
import CoreAudio
#endif

class MainFlutterWindow: NSWindow {
  #if SHORT_SEQUENCE_TIMING || SEQUENCE_DELIVERY_TIMING
  // 仅记录主窗口同步编码的区间，不读取状态内容，也不改变 AppKit 的保存流程。
  override func encodeRestorableState(with coder: NSCoder) {
    let start = Int64(Date().timeIntervalSince1970 * 1000000)
    super.encodeRestorableState(with: coder)
    let end = Int64(Date().timeIntervalSince1970 * 1000000)
    // 在后续主队列任务中统一输出，避免同步日志写入延长编码回调。
    DispatchQueue.main.async {
      let resumed = Int64(Date().timeIntervalSince1970 * 1000000)
      let line = "WINDOW_ENCODE \(start) \(end) \(resumed)\n"
      FileHandle.standardError.write(Data(line.utf8))
    }
  }
  #endif

  override func awakeFromNib() {
    let flutterViewController = FlutterViewController()
    let windowFrame = self.frame
    self.contentViewController = flutterViewController
    self.setFrame(windowFrame, display: true)

    RegisterGeneratedPlugins(registry: flutterViewController)

    #if SEQUENCE_FINE_TIMING
    // 仅在静音诊断构建中提前查询输出节点，不启动引擎或排入音频。
    let probe = FlutterMethodChannel(name: "dev.streamaudio/output-probe",
      binaryMessenger: flutterViewController.engine.binaryMessenger)
    probe.setMethodCallHandler { call, result in
      guard call.method == "outputFormat" else { result(FlutterMethodNotImplemented); return }
      let engine = AVAudioEngine()
      result(engine.outputNode.outputFormat(forBus: 0).sampleRate)
    }
    #endif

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
    routeChannel.setMethodCallHandler { [weak flutterViewController] call, result in
      switch call.method {
      case "routeChanged":
        // 仅 DEBUG 宿主定位当前唯一 PCM 引擎，避免给生产插件增加注入接口。
        func field(_ object: Any, _ name: String) -> Any? {
          Mirror(reflecting: object).children.first { $0.label == name }?.value
        }
        guard let plugin = flutterViewController?.valuePublished(byPlugin: "StreamAudioDarwinPlugin"),
          let players = field(plugin, "players") as? [Int64: NSObject] else {
          result(FlutterError(code: "routeCapture", message: "Missing players", details: nil)); return
        }
        // 解码连接不持有设备引擎，不能用总连接数判断物理输出数。
        let outputs = players.values.compactMap { field($0, "output") as? AnyObject }
          .filter { field($0, "engine") != nil }
        guard outputs.count == 1, let output = outputs.first,
          let queue = field(output, "queue") as? DispatchQueue else {
          result(FlutterError(code: "routeCapture", message: "Expected a single PCM output", details: nil)); return
        }
        queue.async {
          guard let engine = field(output, "engine") as? AVAudioEngine else {
            DispatchQueue.main.async { result(FlutterError(code: "routeCapture", message: "Missing engine", details: nil)) }
            return
          }
          for _ in 0..<2 {
            NotificationCenter.default.post(name: .AVAudioEngineConfigurationChange, object: engine)
          }
          // 通知处理也排在该串行队列中，在两次回调之后检查原生清理。
          queue.async {
            let released = !engine.isRunning && field(output, "closed") as? Bool == true
              && (field(output, "observers") as? [NSObjectProtocol])?.isEmpty == true
              && (field(output, "ring") as? [UInt8])?.isEmpty == true
            DispatchQueue.main.async {
              if released { result(nil) }
              else { result(FlutterError(code: "routeCleanup", message: "PCM output still active", details: nil)) }
            }
          }
        }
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
    #if SHORT_SEQUENCE_TIMING
    // 仅对诊断进程的主窗口做对照，不改用户默认值。
    if let mode = ProcessInfo.processInfo.environment["SEQUENCE_WINDOW"] {
      switch mode {
      case "default": break
      case "noSnapshot": disableSnapshotRestoration()
      case "noRestore": isRestorable = false
      default: fatalError("Unknown SEQUENCE_WINDOW")
      }
      let line = "WINDOW_MODE \(mode) \(isRestorable)\n"
      FileHandle.standardError.write(Data(line.utf8))
    }
    #endif
  }
}
