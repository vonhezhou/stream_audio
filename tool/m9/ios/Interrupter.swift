import AVFoundation
import UIKit

// 独立进程真实占用音频会话；不向被测 App 注入 NotificationCenter 通知。
@main
final class Interrupter: UIResponder, UIApplicationDelegate {
  private var player: AVAudioPlayer?
  private var delayMs = 0
  private var holdMs = 2000
  private var prepared = false
  private var scheduled = false
  private let status = UILabel()

  func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions options: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    do {
      delayMs = try argument("--delay-ms", defaultValue: 0, range: 0...60000)
      holdMs = try argument("--hold-ms", defaultValue: 2000, range: 100...30000)
      marker("STARTED", ["delayMs": delayMs, "holdMs": holdMs])
      prepared = true
    } catch { failed(error) }
    return true
  }

  func application(
    _ application: UIApplication,
    configurationForConnecting session: UISceneSession,
    options: UIScene.ConnectionOptions
  ) -> UISceneConfiguration {
    let configuration = UISceneConfiguration(name: "M9", sessionRole: session.role)
    configuration.delegateClass = InterrupterScene.self
    return configuration
  }

  func makeWindow(in scene: UIWindowScene) -> UIWindow {
    let controller = UIViewController()
    controller.view.backgroundColor = .systemBackground
    status.frame = controller.view.bounds.insetBy(dx: 24, dy: 120)
    status.autoresizingMask = [.flexibleWidth, .flexibleHeight]
    status.numberOfLines = 0
    status.textAlignment = .center
    controller.view.addSubview(status)
    let window = UIWindow(windowScene: scene)
    window.rootViewController = controller
    window.makeKeyAndVisible()
    return window
  }

  func becameActive() {
    guard prepared, !scheduled else { return }
    scheduled = true
    // 先等窗口成为前台，再激活会话，避免后台抢占被系统拒绝。
    DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(delayMs)) {
      self.acquire()
    }
  }

  private func argument(_ name: String, defaultValue: Int, range: ClosedRange<Int>) throws -> Int {
    let arguments = ProcessInfo.processInfo.arguments
    guard let index = arguments.firstIndex(of: name) else { return defaultValue }
    guard index + 1 < arguments.count, let value = Int(arguments[index + 1]), range.contains(value) else {
      throw NSError(domain: "M9Interrupter", code: 1,
        userInfo: [NSLocalizedDescriptionKey: "Invalid \(name); expected \(range)"])
    }
    return value
  }

  private func acquire() {
    do {
      guard UIApplication.shared.applicationState == .active else {
        throw NSError(domain: "M9Interrupter", code: 2,
          userInfo: [NSLocalizedDescriptionKey: "Helper must acquire its session in foreground"])
      }
      let session = AVAudioSession.sharedInstance()
      try session.setCategory(.playback, mode: .default, options: [])
      marker("ACQUIRING")
      try session.setActive(true)
      let player = try AVAudioPlayer(data: tone())
      self.player = player
      player.numberOfLoops = -1
      player.volume = 0.1
      guard player.play() else {
        throw NSError(domain: "M9Interrupter", code: 3,
          userInfo: [NSLocalizedDescriptionKey: "AVAudioPlayer did not start"])
      }
      // runner 收到此标记后立即切回被测 App。辅助 App 的后台音频只维持本轮占用。
      marker("ACQUIRED", ["holdMs": holdMs])
      DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(holdMs)) {
        self.release()
      }
    } catch { failed(error) }
  }

  private func release() {
    player?.stop()
    player = nil
    do {
      try AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
      marker("RELEASED")
    } catch { failed(error) }
  }

  private func failed(_ error: Error) {
    player?.stop()
    player = nil
    try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    let error = error as NSError
    marker("ERROR", ["domain": error.domain, "code": error.code, "message": error.localizedDescription])
  }

  private func marker(_ name: String, _ fields: [String: Any] = [:]) {
    var record = fields
    record["uptimeMs"] = Int64(ProcessInfo.processInfo.systemUptime * 1000)
    record["applicationState"] = UIApplication.shared.applicationState.rawValue
    let data = try! JSONSerialization.data(withJSONObject: record, options: [.sortedKeys])
    print("M9_HELPER_\(name) \(String(decoding: data, as: UTF8.self))")
    fflush(stdout)
    status.text = "M9 audio interrupter\n\(name)\n\(fields)"
  }

  private func tone() -> Data {
    // 生成 100ms WAV 循环，避免打包外部音频资产。
    let frames = 2400
    var data = Data()
    func ascii(_ value: String) { data.append(contentsOf: value.utf8) }
    func u16(_ value: UInt16) {
      var value = value.littleEndian
      withUnsafeBytes(of: &value) { data.append(contentsOf: $0) }
    }
    func u32(_ value: UInt32) {
      var value = value.littleEndian
      withUnsafeBytes(of: &value) { data.append(contentsOf: $0) }
    }
    ascii("RIFF"); u32(UInt32(36 + frames * 2)); ascii("WAVEfmt ")
    u32(16); u16(1); u16(1); u32(24000); u32(48000); u16(2); u16(16)
    ascii("data"); u32(UInt32(frames * 2))
    for frame in 0..<frames {
      let sample = Int16(sin(Double(frame) * 2 * .pi * 440 / 24000) * 8000)
      u16(UInt16(bitPattern: sample))
    }
    return data
  }
}

// iOS 27 要求采用场景生命周期；窗口与前台回调均由场景持有。
final class InterrupterScene: UIResponder, UIWindowSceneDelegate {
  var window: UIWindow?

  func scene(_ scene: UIScene, willConnectTo session: UISceneSession,
             options connectionOptions: UIScene.ConnectionOptions) {
    guard let scene = scene as? UIWindowScene,
          let helper = UIApplication.shared.delegate as? Interrupter else { return }
    window = helper.makeWindow(in: scene)
  }

  func sceneDidBecomeActive(_ scene: UIScene) {
    (UIApplication.shared.delegate as? Interrupter)?.becameActive()
  }
}
