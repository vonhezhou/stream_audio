import Foundation

struct StreamFailure: Error { let code: String; let message: String }
struct EncodedFormat: Equatable { let rate: Int; let channels: Int; let samples: Int; var aacIndex: Int = -1 }
struct EncodedPacket { let bytes: Data; let format: EncodedFormat }

