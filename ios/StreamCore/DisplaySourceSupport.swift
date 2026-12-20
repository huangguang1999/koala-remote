import CryptoKit
import Foundation
import KoalaShared

public struct DisplaySourceNotice: Equatable, Identifiable, Sendable {
    public let id: UUID
    public let text: String

    public init(id: UUID = UUID(), text: String) {
        self.id = id
        self.text = text
    }
}

internal enum DisplaySourceScaleFormatter {
    internal static func string(from value: Double) -> String {
        guard value.isFinite, value > 0 else { return "@1x" }
        let roundedValue = (value * 100).rounded() / 100
        var text = String(format: "%.2f", locale: Locale(identifier: "en_US_POSIX"), roundedValue)
        while text.last == "0" { text.removeLast() }
        if text.last == "." { text.removeLast() }
        return "@\(text)x"
    }
}

internal enum DisplaySourceRowPresentation {
    internal static func primaryTitle(
        for display: PhysicalDisplayInfo,
        showsDisplayIdentifier: Bool = false
    ) -> String {
        let identifierSuffix = showsDisplayIdentifier ? " · #\(display.displayIdentifier)" : ""
        return String(localized: "\(display.name) · \(String(display.logicalWidth))×\(String(display.logicalHeight)) 点\(identifierSuffix)")
    }

    internal static func secondaryTitle(for display: PhysicalDisplayInfo) -> String {
        String(localized: "渲染 \(String(display.renderedPixelWidth))×\(String(display.renderedPixelHeight)) 像素")
    }
}

/// 仅驻留内存的显示源偏好和失败计数。字典键使用配对密钥的完整 SHA-256，不使用主机名。
internal struct DisplaySourceMemoryStore {
    internal struct FailureKey: Hashable {
        let macIdentifier: Data
        let displayIdentifier: UInt32
    }

    internal private(set) var preferredDisplaySourceByMac: [Data: DisplaySourceTarget] = [:]
    private var consecutiveFailureCounts: [FailureKey: Int] = [:]
    private var latestFailureReasons: [FailureKey: String] = [:]

    internal static func macIdentifier(secretKey: Data) -> Data {
        Data(SHA256.hash(data: secretKey))
    }

    internal func initialTarget(secretKey: Data) -> DisplaySourceTarget {
        preferredDisplaySourceByMac[Self.macIdentifier(secretKey: secretKey)] ?? .virtualDisplay
    }

    internal func failureCount(secretKey: Data, displayIdentifier: UInt32) -> Int {
        consecutiveFailureCounts[FailureKey(
            macIdentifier: Self.macIdentifier(secretKey: secretKey),
            displayIdentifier: displayIdentifier
        )] ?? 0
    }

    internal func latestFailureReason(secretKey: Data, displayIdentifier: UInt32) -> String? {
        latestFailureReasons[FailureKey(
            macIdentifier: Self.macIdentifier(secretKey: secretKey),
            displayIdentifier: displayIdentifier
        )]
    }

    @discardableResult
    internal mutating func recordFailure(
        secretKey: Data,
        displayIdentifier: UInt32,
        reason: String
    ) -> Int {
        let key = FailureKey(
            macIdentifier: Self.macIdentifier(secretKey: secretKey),
            displayIdentifier: displayIdentifier
        )
        let count = (consecutiveFailureCounts[key] ?? 0) + 1
        consecutiveFailureCounts[key] = count
        latestFailureReasons[key] = reason
        if count >= 2 {
            preferredDisplaySourceByMac[key.macIdentifier] = .virtualDisplay
        }
        return count
    }

    /// 只有成功确认的结果调用。失败后的虚拟屏回退不能经此入口覆盖偏好或清零失败。
    internal mutating func confirmReady(secretKey: Data, target: DisplaySourceTarget) {
        let macIdentifier = Self.macIdentifier(secretKey: secretKey)
        preferredDisplaySourceByMac[macIdentifier] = target
        if case .physicalDisplay(let displayIdentifier) = target {
            let key = FailureKey(macIdentifier: macIdentifier, displayIdentifier: displayIdentifier)
            consecutiveFailureCounts.removeValue(forKey: key)
            latestFailureReasons.removeValue(forKey: key)
        }
    }

    internal mutating func resetToVirtualAfterDisconnect(
        secretKey: Data,
        displayIdentifier: UInt32
    ) {
        let macIdentifier = Self.macIdentifier(secretKey: secretKey)
        preferredDisplaySourceByMac[macIdentifier] = .virtualDisplay
        let key = FailureKey(macIdentifier: macIdentifier, displayIdentifier: displayIdentifier)
        consecutiveFailureCounts.removeValue(forKey: key)
        latestFailureReasons.removeValue(forKey: key)
    }
}
