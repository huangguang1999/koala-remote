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
        message(
            for: error,
            isTLS: isTLS,
            duringAuthentication: duringAuthentication,
            hasReachedReady: hasReachedReady,
            wasAuthenticated: wasAuthenticated
        ).chineseText
    }

    /// What `format` says about `error`, as a value. `describe` words another error that is inserted as a detail
    /// (by default its own description); the iPhone app passes a function that words it in the phone's language.
    public static func message(
        for error: Error,
        isTLS: Bool = false,
        duringAuthentication: Bool = false,
        hasReachedReady: Bool = false,
        wasAuthenticated: Bool = false,
        describe: (Error) -> String = rawErrorText
    ) -> ConnectionFailureMessage {
        if let relayError = error as? RelayConnectionError {
            return .relay(relayError)
        }
        if let relayConfigError = error as? RelayConfigurationError {
            return .invalidRelayConfiguration(relayConfigError)
        }
        if let securityError = error as? PairingSecurityError {
            return securityErrorMessage(securityError, describe: describe)
        }
        if let transportError = error as? TransportError {
            return transportErrorMessage(
                transportError,
                isTLS: isTLS,
                duringAuthentication: duringAuthentication,
                hasReachedReady: hasReachedReady,
                wasAuthenticated: wasAuthenticated
            )
        }
        if let nwError = error as? NWError {
            return nwErrorMessage(
                nwError,
                isTLS: isTLS,
                duringAuthentication: duringAuthentication,
                hasReachedReady: hasReachedReady,
                wasAuthenticated: wasAuthenticated,
                describe: describe
            )
        }

        let nsError = error as NSError
        if nsError.domain == NSPOSIXErrorDomain,
           let posixCode = POSIXErrorCode(rawValue: Int32(nsError.code)) {
            return posixErrorMessage(
                posixCode,
                detail: describe(error),
                isTLS: isTLS,
                duringAuthentication: duringAuthentication,
                hasReachedReady: hasReachedReady,
                wasAuthenticated: wasAuthenticated
            )
        }
        if nsError.domain == NSOSStatusErrorDomain && (-9899 ... -9800).contains(nsError.code) {
            return .keyMismatch
        }

        return .unknownNetworkError(detail: describe(error))
    }

    /// 格式化 USB 本地监听器错误：不带「连接失败：」前缀，始终以中文说明为主，英文原文最多附在末尾括号中。
    public static func formatUSBListenerError(_ error: Error, port: UInt16) -> String {
        usbListenerMessage(for: error, port: port).chineseText
    }

    /// What `formatUSBListenerError` says about `error`, as a value; `describe` as in `message(for:)`.
    public static func usbListenerMessage(
        for error: Error,
        port: UInt16,
        describe: (Error) -> String = rawErrorText
    ) -> ConnectionFailureMessage {
        if isAddressInUse(error) {
            return .usbPortInUse(port: port)
        }
        switch extractPOSIXErrorCode(error) {
        case .EACCES?, .EPERM?:
            return .usbPortPermissionDenied(port: port)
        case .EADDRNOTAVAIL?:
            return .usbLoopbackUnavailable(port: port)
        default:
            return .usbListenerFailed(detail: describe(error))
        }
    }

    public static func isAddressInUse(_ error: Error) -> Bool {
        extractPOSIXErrorCode(error) == .EADDRINUSE
    }

    /// Whether the text of an `authenticationResult` rejection reports a protocol version mismatch. A Mac before
    /// protocol 9 sends only this text; from protocol 9 the reason code says it.
    public static func isProtocolVersionRejection(serverMessage: String) -> Bool {
        serverMessage.contains("协议版本")
    }

    /// The Mac's protocol version when `result` rejects the phone's `hello` because of the version, so the phone
    /// can connect again with that version; nil when the rejection has another reason or the version cannot be
    /// read.
    ///
    /// From protocol 9 the rejection carries `ProtocolReasonCode.protocolVersionMismatch`, whose second argument
    /// is the Mac's version. When a reason is present only the reason counts: an argument that is not a version
    /// gives nil, never a version read from the text. A Mac before protocol 9 sends only the Chinese text
    /// "协议版本不匹配：客户端 vN，服务端 vM", which is read as before.
    public static func serverProtocolVersion(ofVersionRejection result: AuthenticationResultPayload) -> UInt16? {
        guard !result.isAuthenticated else { return nil }
        if let reason = result.reason {
            guard reason.code == .protocolVersionMismatch else { return nil }
            return UInt16(reason.arguments[1])
        }
        let message = result.message
        guard message.contains("协议版本不匹配"),
              let markerRange = message.range(of: "服务端 v") else { return nil }
        return UInt16(message[markerRange.upperBound...].prefix { $0.isNumber })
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

    private static func securityErrorMessage(
        _ error: PairingSecurityError,
        describe: (Error) -> String
    ) -> ConnectionFailureMessage {
        switch error {
        case .invalidPairingString(let problem):
            return .invalidPairingString(problem)
        case .keyTooShort(let count):
            return .pairingKeyTooShort(byteCount: count)
        case .authenticationFailed, .serverAuthenticationFailed:
            return .keyMismatch
        case .protocolVersionMismatch(let clientVersion, let serverVersion):
            return .protocolVersionMismatch(phoneVersion: clientVersion, macVersion: serverVersion)
        default:
            return .pairingFailure(detail: describe(error))
        }
    }

    private static func transportErrorMessage(
        _ error: TransportError,
        isTLS: Bool,
        duringAuthentication: Bool,
        hasReachedReady: Bool,
        wasAuthenticated: Bool
    ) -> ConnectionFailureMessage {
        switch error {
        case .connectionTimedOut:
            return .timedOut
        case .connectionClosed:
            // 只有连接曾经 ready 且完成认证后，才可能显示「Mac 端结束了连接」。
            if hasReachedReady && wasAuthenticated {
                return .closedByMac
            }
            if !hasReachedReady {
                return .timedOut
            }
            if isTLS && duringAuthentication {
                return .keyMismatch
            }
            return .closedBeforeAuthentication
        case .invalidPort(let port):
            return .invalidPort(port)
        case .missingSecretForTLS:
            return .keyMismatch
        case .connectionFailed(let detail):
            return .connectionSetupFailed(detail: detail)
        case .socketWriteFailed(let detail):
            return .sendFailed(detail: detail)
        }
    }

    private static func nwErrorMessage(
        _ error: NWError,
        isTLS: Bool,
        duringAuthentication: Bool,
        hasReachedReady: Bool,
        wasAuthenticated: Bool,
        describe: (Error) -> String
    ) -> ConnectionFailureMessage {
        switch error {
        case .posix(let code):
            return posixErrorMessage(
                code,
                detail: describe(error),
                isTLS: isTLS,
                duringAuthentication: duringAuthentication,
                hasReachedReady: hasReachedReady,
                wasAuthenticated: wasAuthenticated
            )
        case .dns:
            return .hostNotResolved
        case .tls:
            return .keyMismatch
        default:
            return .unknownNetworkError(detail: describe(error))
        }
    }

    private static func posixErrorMessage(
        _ code: POSIXErrorCode,
        detail: String,
        isTLS: Bool,
        duringAuthentication: Bool,
        hasReachedReady: Bool,
        wasAuthenticated: Bool
    ) -> ConnectionFailureMessage {
        switch code {
        case .ECONNREFUSED:
            return .connectionRefused
        case .ETIMEDOUT:
            return .timedOut
        case .ENETUNREACH, .EHOSTUNREACH, .ENETDOWN, .EHOSTDOWN, .EADDRNOTAVAIL, .ENETRESET:
            return .networkUnreachable
        case .EADDRINUSE:
            return .localPortInUse(detail: detail)
        case .ECONNRESET:
            if isTLS && duringAuthentication {
                return .keyMismatch
            }
            if hasReachedReady && wasAuthenticated {
                return .closedByMac
            }
            return .resetByPeer(detail: detail)
        default:
            return .networkFailure(detail: detail)
        }
    }

    /// An error's own description, or its debug form when it has none.
    public static func rawErrorText(_ error: Error) -> String {
        let localized = error.localizedDescription.trimmingCharacters(in: .whitespacesAndNewlines)
        if !localized.isEmpty {
            return localized
        }
        return String(describing: error)
    }
}
