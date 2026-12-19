import Foundation
import KoalaShared

/// Latest remote unlock result returned by the Mac server (or local preflight rejection).
public struct UnlockMacFeedback: Equatable, Sendable {
    public let identifier: UUID
    public let status: UnlockMacStatus
    public let message: String

    public init(identifier: UUID = UUID(), status: UnlockMacStatus, message: String) {
        self.identifier = identifier
        self.status = status
        self.message = message
    }
}
