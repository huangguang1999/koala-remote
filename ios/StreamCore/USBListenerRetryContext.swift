import Foundation

struct USBListenerRetryContext {
    let startUptimeNs: UInt64
    let nextBackoffNs: UInt64
}
