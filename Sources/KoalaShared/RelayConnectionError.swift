import Foundation

/// 中继握手、配对等待与转发阶段的标准化错误，支持映射为面向用户的中文提示。
public enum RelayConnectionError: Error, Equatable, LocalizedError, Sendable {
    /// WebSocket close code 4404：手机连入后 10 秒内无 Mac 待命。
    case macOffline
    /// HTTP 401：访问令牌缺失或错误。
    case unauthorizedToken
    /// HTTP 400：房间号格式无效。
    case invalidRoomIdentifier
    /// WebSocket close code 4429：房间的待命或进行中配对数超限（含 Mac 待命被挤掉 `standby_replaced`）。
    case roomLimitExceeded
    /// WebSocket close code 4413：单条消息超过 1 MiB、单方向积压超过 8 MiB 或写超时。
    case payloadOrBacklogTooLarge
    /// WebSocket close code 1008：配对完成前发送了二进制消息（`data_before_paired`）等协议违规。
    case dataBeforePaired
    /// 其他非 101 的 HTTP 状态码。
    case unexpectedHTTPStatus(Int)
    /// 其他异常 WebSocket close code。
    case unexpectedCloseCode(Int)
    /// 中继服务器不可达（DNS、TCP、TLS 或握手超时）。
    case unreachable(String?)
    /// 强制走中继但当前未配置中继地址。
    case notConfigured

    public static func fromWebSocketCloseCode(_ code: Int) -> RelayConnectionError? {
        switch code {
        case 1000, 1001:
            return nil
        case 1008:
            return .dataBeforePaired
        case 4404:
            return .macOffline
        case 4429:
            return .roomLimitExceeded
        case 4413:
            return .payloadOrBacklogTooLarge
        default:
            guard code > 0 else { return nil }
            return .unexpectedCloseCode(code)
        }
    }

    public static func fromHTTPStatusCode(_ statusCode: Int) -> RelayConnectionError {
        switch statusCode {
        case 401:
            return .unauthorizedToken
        case 400:
            return .invalidRoomIdentifier
        default:
            return .unexpectedHTTPStatus(statusCode)
        }
    }

    /// 收到 `4404` 或 `4429` 时必须退避重连；令牌、房间号或协议错误属于确定性配置问题，不自动重试。
    public var requiresReconnectBackoff: Bool {
        switch self {
        case .macOffline, .roomLimitExceeded:
            return true
        default:
            return false
        }
    }

    /// 面向 iOS 用户展示的中文说明（不含任何敏感参数）。
    public var userFacingMessage: String {
        switch self {
        case .macOffline:
            return "Mac 不在线：中继上没有这台 Mac"
        case .unauthorizedToken:
            return "中继令牌错误"
        case .invalidRoomIdentifier:
            return "中继请求无效：房间号格式不正确"
        case .roomLimitExceeded:
            return "中继繁忙：当前房间的连接数已达上限，请稍后重试"
        case .payloadOrBacklogTooLarge:
            return "中继连接已断开：单条消息或转发积压超过上限"
        case .dataBeforePaired:
            return "中继协议错误：配对完成前发送了数据（1008）"
        case .unexpectedHTTPStatus(let statusCode):
            return "连不上中继服务器（HTTP \(statusCode)）"
        case .unexpectedCloseCode(let closeCode):
            return "中继连接已断开（代码 \(closeCode)）"
        case .unreachable:
            return "连不上中继服务器"
        case .notConfigured:
            return "未配置中继服务器：请先在 Mac 端配置中继并同步配对信息"
        }
    }

    /// 面向 Mac 端 `[Relay] 中继不可达：原因` 日志的简洁中文原因（不含令牌与完整房间号）。
    public var macLogReason: String {
        switch self {
        case .unauthorizedToken:
            return "中继令牌错误（HTTP 401）"
        case .invalidRoomIdentifier:
            return "房间号格式被拒绝（HTTP 400）"
        case .roomLimitExceeded:
            return "房间待命或配对连接数已达上限（4429）"
        case .payloadOrBacklogTooLarge:
            return "单条消息或单向积压超限（4413）"
        case .dataBeforePaired:
            return "配对完成前发送了二进制数据（1008）"
        case .macOffline:
            return "对端未就绪（4404）"
        case .unexpectedHTTPStatus(let code):
            return "HTTP 状态异常（\(code)）"
        case .unexpectedCloseCode(let code):
            return "WebSocket 关闭代码 \(code)"
        case .unreachable(let detail):
            if let detail = detail?.trimmingCharacters(in: .whitespacesAndNewlines), !detail.isEmpty {
                return detail
            }
            return "网络不可达或握手超时"
        case .notConfigured:
            return "未提供中继配置"
        }
    }

    public var errorDescription: String? {
        userFacingMessage
    }
}
