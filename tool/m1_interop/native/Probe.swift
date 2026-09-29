import Foundation

@objc public class StreamAudioProbe: NSObject {
    @objc public func checksum(_ bytes: Data) -> Int64 {
        bytes.reduce(Int64(0)) { $0 + Int64($1) }
    }
}
