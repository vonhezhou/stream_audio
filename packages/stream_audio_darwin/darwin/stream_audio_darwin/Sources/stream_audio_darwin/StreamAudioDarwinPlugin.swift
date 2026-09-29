#if os(iOS)
import Flutter
#elseif os(macOS)
import FlutterMacOS
#endif
import Foundation

/// Registration scaffold. Playback and transport are implemented in later milestones.
public class StreamAudioDarwinPlugin: NSObject, FlutterPlugin {
  public static func register(with registrar: FlutterPluginRegistrar) {
    // No channel or audio resources until a playback implementation exists.
  }
}
