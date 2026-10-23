import Flutter
import UIKit
#if DEBUG || PERF_HARNESS
import AVFoundation
#endif

@main
@objc class AppDelegate: FlutterAppDelegate, FlutterImplicitEngineDelegate {
  #if DEBUG
  private var interruptionObserver: NSObjectProtocol?
  private var interruptionEvents: [[String: Any]] = []
  private var interruptionIdleTimer: Bool?
  #endif

  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }

  func didInitializeImplicitFlutterEngine(_ engineBridge: FlutterImplicitEngineBridge) {
    GeneratedPluginRegistrant.register(with: engineBridge.pluginRegistry)
    #if DEBUG || PERF_HARNESS
    let resources = FlutterMethodChannel(name: "dev.streamaudio/example-reliability",
      binaryMessenger: engineBridge.applicationRegistrar.messenger())
    var previousIdleTimerDisabled: Bool?
    resources.setMethodCallHandler { call, result in
      if call.method == "preparePerformance" {
        do {
          // The example host owns AVAudioSession; production plugin policy stays external.
          try AVAudioSession.sharedInstance().setCategory(.playback, mode: .default)
          try AVAudioSession.sharedInstance().setActive(true)
          if previousIdleTimerDisabled == nil {
            previousIdleTimerDisabled = UIApplication.shared.isIdleTimerDisabled
          }
          UIApplication.shared.isIdleTimerDisabled = true
          result(nil)
        } catch { result(FlutterError(code: "audioSession", message: "\(error)", details: nil)) }
        return
      }
      if call.method == "finishPerformance" {
        if let previous = previousIdleTimerDisabled {
          UIApplication.shared.isIdleTimerDisabled = previous
          previousIdleTimerDisabled = nil
        }
        result(nil)
        return
      }
      guard call.method == "resources" else { result(FlutterMethodNotImplemented); return }
      var usage = rusage()
      guard getrusage(RUSAGE_SELF, &usage) == 0 else {
        result(FlutterError(code: "resources", message: "getrusage failed", details: nil)); return
      }
      result(["processCpuUs": (Int64(usage.ru_utime.tv_sec) + Int64(usage.ru_stime.tv_sec)) * 1_000_000
        + Int64(usage.ru_utime.tv_usec) + Int64(usage.ru_stime.tv_usec)])
    }
    #endif
    #if DEBUG
    // Example-only notification injection. This channel is absent from release.
    let channel = FlutterMethodChannel(name: "dev.streamaudio/example-notifications",
      binaryMessenger: engineBridge.applicationRegistrar.messenger())
    channel.setMethodCallHandler { [weak self] call, result in
      guard let self = self else { result(FlutterError(code: "disposed", message: nil, details: nil)); return }
      switch call.method {
      case "beginInterruptionCapture":
        if let observer = self.interruptionObserver { NotificationCenter.default.removeObserver(observer) }
        self.interruptionEvents.removeAll()
        if self.interruptionIdleTimer == nil { self.interruptionIdleTimer = UIApplication.shared.isIdleTimerDisabled }
        UIApplication.shared.isIdleTimerDisabled = true
        // 宿主持有独立观察者，流失败后仍能记录中断结束通知。
        self.interruptionObserver = NotificationCenter.default.addObserver(
          forName: AVAudioSession.interruptionNotification, object: nil, queue: .main
        ) { [weak self] notification in
          guard let self = self else { return }
          var entry: [String: Any] = [
            "uptimeMs": Int64(ProcessInfo.processInfo.systemUptime * 1000),
            "applicationState": UIApplication.shared.applicationState.rawValue
          ]
          for (key, field) in [(AVAudioSessionInterruptionTypeKey, "type"),
            (AVAudioSessionInterruptionOptionKey, "options"),
            (AVAudioSessionInterruptionWasSuspendedKey, "wasSuspended")] {
            if let value = notification.userInfo?[key] as? NSNumber { entry[field] = value }
          }
          entry["injected"] = notification.userInfo?["streamAudioInjected"] as? Bool ?? false
          if self.interruptionEvents.count == 128 { self.interruptionEvents.removeFirst() }
          self.interruptionEvents.append(entry)
        }
        result(["os": UIDevice.current.systemVersion, "model": UIDevice.current.model])
        return
      case "interruptionEvents": result(self.interruptionEvents); return
      case "interruptionClock":
        result(Int64(ProcessInfo.processInfo.systemUptime * 1000)); return
      case "activateInterruptionSession":
        do {
          try AVAudioSession.sharedInstance().setCategory(.playback, mode: .default)
          try AVAudioSession.sharedInstance().setActive(true)
          result(nil)
        } catch { result(FlutterError(code: "audioSession", message: "\(error)", details: nil)) }
        return
      case "endInterruptionCapture":
        if let observer = self.interruptionObserver { NotificationCenter.default.removeObserver(observer) }
        self.interruptionObserver = nil
        if let previous = self.interruptionIdleTimer { UIApplication.shared.isIdleTimerDisabled = previous }
        self.interruptionIdleTimer = nil
        do {
          try AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
          result(nil)
        } catch { result(FlutterError(code: "audioSession", message: "\(error)", details: nil)) }
        return
      default: break
      }
      let name: Notification.Name
      var info: [AnyHashable: Any] = ["streamAudioInjected": true]
      switch call.method {
      case "interruptionBegan", "interruptionEnded":
        name = AVAudioSession.interruptionNotification
        info[AVAudioSessionInterruptionTypeKey] = call.method == "interruptionBegan"
          ? AVAudioSession.InterruptionType.began.rawValue : AVAudioSession.InterruptionType.ended.rawValue
        if call.method == "interruptionEnded" {
          info[AVAudioSessionInterruptionOptionKey] = (call.arguments as? [String: Any])?["options"] as? Int ?? 0
        }
      case "routeChanged":
        name = AVAudioSession.routeChangeNotification
        info[AVAudioSessionRouteChangeReasonKey] = AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue
      case "servicesLost": name = AVAudioSession.mediaServicesWereLostNotification
      case "servicesReset": name = AVAudioSession.mediaServicesWereResetNotification
      default: result(FlutterMethodNotImplemented); return
      }
      NotificationCenter.default.post(name: name, object: AVAudioSession.sharedInstance(), userInfo: info)
      result(nil)
    }
    #endif
  }
}
