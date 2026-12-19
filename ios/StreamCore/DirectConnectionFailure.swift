import Foundation

/// Captures the most recent direct-connection or pairing error so it stays visible (with Retry) even after
/// automatically falling back to USB auto-listening.
public struct DirectConnectionFailure: Equatable, Sendable {
    public let message: String
    public let canRetry: Bool

    public init(message: String, canRetry: Bool) {
        self.message = message
        self.canRetry = canRetry
    }
}
