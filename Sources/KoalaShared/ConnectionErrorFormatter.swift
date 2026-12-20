import Foundation
import Network

/// 将底层网络、TLS、认证、USB 监听与配对串解析错误映射为面向用户的中文说明。
/// 所有面向用户的文案均以中文为主，系统英文原文仅在必要时附在末尾括号内。
public enum ConnectionErrorFormatter {
    public static func format(
        _ error: Error,
        isTLS: Bool = false,
        duringAuthentication: Bool = false,
        hasReachedReady: Bool = false,
        wasAuthenticated: Bool = false
    ) -> String {
        if let relayError = error as? RelayConnectionError {
            return relayError.userFacingMessage
        }
        if let relayConfigError = error as? RelayConfigurationError {
            return "中继配置无效：\(relayConfigError.errorDescription ?? "配置解析失败")"
        }
        if let securityError = error as? PairingSecurityError {
            return formatSecurityError(securityError)
        }
        if let transportError = error as? TransportError {
            return formatTransportError(
                transportError,
                isTLS: isTLS,
                duringAuthentication: duringAuthentication,
                hasReachedReady: hasReachedReady,
                wasAuthenticated: wasAuthenticated
            )
        }
        if let nwError = error as? NWError {
            return formatNWError(
                nwError,
                isTLS: isTLS,
                duringAuthentication: duringAuthentication,
                hasReachedReady: hasReachedReady,
                wasAuthenticated: wasAuthenticated
            )
        }

        let nsError = error as NSError
        if nsError.domain == NSPOSIXErrorDomain,
           let posixCode = POSIXErrorCode(rawValue: Int32(nsError.code)) {
            return formatPOSIXError(
                posixCode,
                rawText: rawErrorText(error),
                isTLS: isTLS,
                duringAuthentication: duringAuthentication,
                hasReachedReady: hasReachedReady,
                wasAuthenticated: wasAuthenticated
            )
        }
        if nsError.domain == NSOSStatusErrorDomain && (-9899 ... -9800).contains(nsError.code) {
            return "TLS 或认证失败：配对密钥不匹配，请重新扫码"
        }

        return "连接失败：发生未知网络错误（\(rawErrorText(error))）"
    }

    /// 格式化 USB 本地监听器错误：不带「连接失败：」前缀，始终以中文说明为主，英文原文最多附在末尾括号中。
    public static func formatUSBListenerError(_ error: Error, port: UInt16) -> String {
        if isAddressInUse(error) {
            return "USB 端口 \(port) 被占用，请稍后重试或重启 App"
        }
        if let posix = extractPOSIXErrorCode(error) {
            switch posix {
            case .EACCES, .EPERM:
                return "没有权限监听 USB 端口 \(port)，请检查网络权限或重启 App"
            case .EADDRNOTAVAIL:
                return "本机回环地址暂不可用，无法监听 USB 端口 \(port)，请稍后重试"
            default:
                return "USB 监听启动异常，请稍后重试或重启 App（\(rawErrorText(error))）"
            }
        }
        return "USB 监听启动异常，请稍后重试或重启 App（\(rawErrorText(error))）"
    }

    public static func isAddressInUse(_ error: Error) -> Bool {
        extractPOSIXErrorCode(error) == .EADDRINUSE
    }

    /// Whether the text of an `authenticationResult` rejection reports a protocol version mismatch. A Mac before
    /// protocol 9 sends only this text; from protocol 9 the reason code says it.
    public static func isProtocolVersionRejection(serverMessage: String) -> Bool {
        serverMessage.contains("协议版本")
    }

    public static func formatAuthenticationRejection(serverMessage: String) -> String {
        let trimmed = serverMessage.trimmingCharacters(in: .whitespacesAndNewlines)
        if isProtocolVersionRejection(serverMessage: trimmed) {
            return "连接失败：\(trimmed)"
        }
        return "TLS 或认证失败：配对密钥不匹配，请重新扫码"
    }

    private static func extractPOSIXErrorCode(_ error: Error) -> POSIXErrorCode? {
        if let nwError = error as? NWError {
            if case .posix(let code) = nwError {
                return code
            }
        }
        let nsError = error as NSError
        if nsError.domain == NSPOSIXErrorDomain {
            return POSIXErrorCode(rawValue: Int32(nsError.code))
        }
        return nil
    }

    private static func formatSecurityError(_ error: PairingSecurityError) -> String {
        switch error {
        case .invalidPairingString(let detail):
            return "配对串格式错误：\(detail)"
        case .keyTooShort(let count):
            return "配对串格式错误：配对密钥长度不足（\(count) 字节，最少需要 16 字节）"
        case .authenticationFailed, .serverAuthenticationFailed:
            return "TLS 或认证失败：配对密钥不匹配，请重新扫码"
        case .protocolVersionMismatch(let clientVersion, let serverVersion):
            return "协议版本不匹配：手机 v\(clientVersion)，Mac v\(serverVersion)"
        default:
            return "配对或认证发生异常（\(rawErrorText(error))）"
        }
    }

    private static func formatTransportError(
        _ error: TransportError,
        isTLS: Bool,
        duringAuthentication: Bool,
        hasReachedReady: Bool,
        wasAuthenticated: Bool
    ) -> String {
        switch error {
        case .connectionTimedOut:
            return "连接超时：不在同一网络，或者防火墙拦住了"
        case .connectionClosed:
            // 只有连接曾经 ready 且完成认证后，才可能显示「Mac 端结束了连接」。
            if hasReachedReady && wasAuthenticated {
                return "连接已关闭：Mac 端结束了连接"
            }
            if !hasReachedReady {
                return "连接超时：不在同一网络，或者防火墙拦住了"
            }
            if isTLS && duringAuthentication {
                return "TLS 或认证失败：配对密钥不匹配，请重新扫码"
            }
            return "认证未完成，连接已中断，请确认 Mac 服务正常或重新扫码"
        case .invalidPort(let port):
            return "配对串格式错误：端口号无效（\(port)）"
        case .missingSecretForTLS:
            return "TLS 或认证失败：配对密钥不匹配，请重新扫码"
        case .connectionFailed(let detail):
            return "连接失败：底层网络建立异常（\(detail)）"
        case .socketWriteFailed(let detail):
            return "连接中断：数据发送失败（\(detail)）"
        }
    }

    private static func formatNWError(
        _ error: NWError,
        isTLS: Bool,
        duringAuthentication: Bool,
        hasReachedReady: Bool,
        wasAuthenticated: Bool
    ) -> String {
        switch error {
        case .posix(let code):
            return formatPOSIXError(
                code,
                rawText: rawErrorText(error),
                isTLS: isTLS,
                duringAuthentication: duringAuthentication,
                hasReachedReady: hasReachedReady,
                wasAuthenticated: wasAuthenticated
            )
        case .dns:
            return "网络不可达：不在同一网络，或者防火墙拦住了（无法解析主机地址）"
        case .tls:
            return "TLS 或认证失败：配对密钥不匹配，请重新扫码"
        default:
            return "连接失败：发生未知网络错误（\(rawErrorText(error))）"
        }
    }

    private static func formatPOSIXError(
        _ code: POSIXErrorCode,
        rawText: String,
        isTLS: Bool,
        duringAuthentication: Bool,
        hasReachedReady: Bool,
        wasAuthenticated: Bool
    ) -> String {
        switch code {
        case .ECONNREFUSED:
            return "连接被拒绝：Mac 服务没运行或端口不对"
        case .ETIMEDOUT:
            return "连接超时：不在同一网络，或者防火墙拦住了"
        case .ENETUNREACH, .EHOSTUNREACH, .ENETDOWN, .EHOSTDOWN, .EADDRNOTAVAIL, .ENETRESET:
            return "网络不可达：不在同一网络，或者防火墙拦住了"
        case .EADDRINUSE:
            return "本地端口被占用，请稍后重试或重启 App（\(rawText)）"
        case .ECONNRESET:
            if isTLS && duringAuthentication {
                return "TLS 或认证失败：配对密钥不匹配，请重新扫码"
            }
            if hasReachedReady && wasAuthenticated {
                return "连接已关闭：Mac 端结束了连接"
            }
            return "连接被对端中断，请确认 Mac 服务状态后重试（\(rawText)）"
        default:
            return "连接失败：网络通信异常（\(rawText)）"
        }
    }

    private static func rawErrorText(_ error: Error) -> String {
        let localized = error.localizedDescription.trimmingCharacters(in: .whitespacesAndNewlines)
        if !localized.isEmpty {
            return localized
        }
        return String(describing: error)
    }
}
