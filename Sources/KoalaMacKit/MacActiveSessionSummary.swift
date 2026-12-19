import Foundation
import KoalaShared

/// 当前已认证手机会话的脱敏摘要（仅含连接路径及其显示名与手机型号，不含密钥、令牌或房间号）。
public struct MacActiveSessionSummary: Equatable, Sendable {
    public let connectionPath: SessionConnectionPath
    public let connectionPathTitle: String
    public let deviceModel: String

    public init(connectionPath: SessionConnectionPath, deviceModel: String) {
        self.connectionPath = connectionPath
        self.connectionPathTitle = connectionPath.displayTitle
        self.deviceModel = deviceModel
    }
}
