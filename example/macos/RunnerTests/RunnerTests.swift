import Cocoa
import FlutterMacOS
import XCTest
import stream_audio_darwin

class RunnerTests: XCTestCase {
  func testEngineShutdownReleasesPublishedPluginWithLivePlayers() {
    weak var releasedPlugin: StreamAudioDarwinPlugin?
    autoreleasepool {
      let engine = FlutterEngine(name: "stream_audio_lifecycle", project: nil)
      let registrar = engine.registrar(forPlugin: "StreamAudioDarwinPlugin")
      StreamAudioDarwinPlugin.register(with: registrar)
      let plugin = engine.valuePublished(byPlugin: "StreamAudioDarwinPlugin") as! StreamAudioDarwinPlugin
      releasedPlugin = plugin
      var ids: [Int64] = []
      for _ in 0..<2 {
        plugin.handle(FlutterMethodCall(methodName: "create", arguments: ["protocol": 1])) { result in
          ids.append((result as! NSNumber).int64Value)
        }
      }
      XCTAssertEqual(ids, [1, 2])
      plugin.handle(FlutterMethodCall(methodName: "dispose", arguments: ["playerId": 1])) { result in
        XCTAssertNil(result)
      }
      // One live player is intentionally left for engine teardown to reclaim.
      engine.shutDownEngine()
    }
    XCTAssertNil(releasedPlugin, "Published plugin and live player channels must not retain the engine")
  }
}
