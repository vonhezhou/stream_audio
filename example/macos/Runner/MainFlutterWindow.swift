import Cocoa
import FlutterMacOS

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

    super.awakeFromNib()
  }
}
