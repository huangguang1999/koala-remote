import Foundation

struct USBListenerStartRequest {
    let port: UInt16
    let secretKey: Data
    let preserveConnectionError: Bool
}
