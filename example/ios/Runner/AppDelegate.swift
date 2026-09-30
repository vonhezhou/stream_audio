import Flutter
import UIKit
#if DEBUG || PERF_HARNESS
import AVFoundation
#endif

@main
@objc class AppDelegate: FlutterAppDelegate, FlutterImplicitEngineDelegate {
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
    channel.setMethodCallHandler { call, result in
      let name: Notification.Name
      var info: [AnyHashable: Any] = [:]
      switch call.method {
      case "interruptionBegan", "interruptionEnded":
        name = AVAudioSession.interruptionNotification
        info[AVAudioSessionInterruptionTypeKey] = call.method == "interruptionBegan"
          ? AVAudioSession.InterruptionType.began.rawValue : AVAudioSession.InterruptionType.ended.rawValue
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
