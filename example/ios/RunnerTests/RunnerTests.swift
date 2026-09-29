import Flutter
import UIKit
import XCTest
import stream_audio_darwin

class RunnerTests: XCTestCase {
  func testDetachReleasesHandlesAndRejectsNewAllocation() {
    let engine = FlutterEngine(name: "stream_audio_lifecycle")
    XCTAssertTrue(engine.run())
    let registrar = engine.registrar(forPlugin: "StreamAudioDarwinPlugin")!
    StreamAudioDarwinPlugin.register(with: registrar)
    let plugin = engine.valuePublished(byPlugin: "StreamAudioDarwinPlugin") as! StreamAudioDarwinPlugin
    plugin.handle(FlutterMethodCall(methodName: "create", arguments: ["protocol": 1])) { result in
      XCTAssertEqual((result as! NSNumber).int64Value, 1)
    }
    plugin.detachFromEngine(for: registrar)
    plugin.handle(FlutterMethodCall(methodName: "open", arguments: ["playerId": 1])) { result in
      XCTAssertEqual((result as? FlutterError)?.code, "disposed")
    }
    plugin.handle(FlutterMethodCall(methodName: "create", arguments: ["protocol": 1])) { result in
      XCTAssertEqual((result as? FlutterError)?.code, "protocol")
    }
    engine.destroyContext()
  }
}
