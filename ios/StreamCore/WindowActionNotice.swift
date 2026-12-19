import Foundation

/// One message to show briefly on the phone; the identifier makes a repeated message show again.
public struct WindowActionNotice: Equatable, Sendable {
    public let identifier = UUID()
    public let text: String
}
