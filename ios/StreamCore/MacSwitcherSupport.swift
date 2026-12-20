import Foundation
import KoalaShared

/// 「Koala 设置 → Mac」切换分组中一行的展示模型（不依赖 SwiftUI，便于单测）。
public struct MacSwitcherRowModel: Equatable, Sendable, Identifiable {
    public let id: String
    public let title: String
    public let detail: String
    public let isCurrent: Bool
    public let isSwitching: Bool
    public let accessibilityLabel: String
    public let accessibilityIdentifier: String

    public init(
        id: String,
        title: String,
        detail: String,
        isCurrent: Bool,
        isSwitching: Bool,
        accessibilityLabel: String,
        accessibilityIdentifier: String
    ) {
        self.id = id
        self.title = title
        self.detail = detail
        self.isCurrent = isCurrent
        self.isSwitching = isSwitching
        self.accessibilityLabel = accessibilityLabel
        self.accessibilityIdentifier = accessibilityIdentifier
    }
}

public enum MacSwitcherPresentation {
    /// 只在保存了 2 台及以上 Mac 时显示切换分组；只有一台时设置界面完全不变。
    public static func shouldShowSection(hostCount: Int) -> Bool {
        hostCount >= 2
    }

    public static func currentHostID(
        activeCredentials: PairingCredentials?,
        lastActiveHostID: String?
    ) -> String? {
        if let active = activeCredentials {
            return SavedHostStore.hostIdentifier(for: active)
        }
        return lastActiveHostID
    }

    public static func rows(
        hosts: [SavedMacHost],
        currentHostID: String?,
        activeConnectionPath: SessionConnectionPath?,
        isConnected: Bool,
        switchingHostID: String?,
        now: Date = Date()
    ) -> [MacSwitcherRowModel] {
        hosts.map { host in
            let title = SavedHostStore.displayName(for: host, among: hosts)
            let isCurrent = host.id == currentHostID
            let detail: String
            if isCurrent {
                if isConnected {
                    detail = activeConnectionPath?.localizedTitle ?? String(localized: "已连接")
                } else {
                    detail = String(localized: "未连接")
                }
            } else {
                let timestamp = Date(timeIntervalSince1970: host.lastConnectedTimestamp)
                detail = String(localized: "上次连接 · \(ConnectionDiagnosticsTextBuilder.relativeFailureTime(since: timestamp, now: now))")
            }
            let isSwitching = host.id == switchingHostID
            let label = isSwitching
                ? String(localized: "\(title)，正在切换")
                : (isCurrent ? String(localized: "\(title)，当前，\(detail)") : String(localized: "\(title)，\(detail)"))
            return MacSwitcherRowModel(
                id: host.id,
                title: title,
                detail: detail,
                isCurrent: isCurrent,
                isSwitching: isSwitching,
                accessibilityLabel: label,
                accessibilityIdentifier: "macSwitcher_\(host.id)"
            )
        }
    }
}
