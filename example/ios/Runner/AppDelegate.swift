import Flutter
import UIKit
#if DEBUG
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
