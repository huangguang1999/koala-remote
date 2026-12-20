import Foundation
import KoalaShared

/// 某台 Mac 最近一次明确告知手机的结束状态；随 SavedMacHost 持久化，重新认证成功后清除。
public struct LastKnownMacState: Codable, Equatable, Sendable {
    public let reason: SessionEndingReason
    public let timestamp: TimeInterval

    public init(reason: SessionEndingReason, timestamp: TimeInterval = Date().timeIntervalSince1970) {
        self.reason = reason
        self.timestamp = timestamp
    }

    public var date: Date {
        Date(timeIntervalSince1970: timestamp)
    }

    public var displayText: String {
        switch reason {
        case .systemSleep:
            return String(localized: "Mac 已睡眠（\(timeText)）：唤醒后会自动重连")
        case .serviceStopping:
            return String(localized: "Mac 上的 Koala 服务已停止（\(timeText)）：重新运行 serve 后会自动重连")
        case .systemPowerOff:
            return String(localized: "Mac 已关机或注销（\(timeText)）")
        case .screenCapturePermissionMissing:
            return String(localized: "Mac 缺少屏幕录制权限：在系统设置的隐私与安全性里允许后重新运行 serve")
        }
    }

    private var timeText: String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.dateFormat = "HH:mm"
        return formatter.string(from: date)
    }
}
