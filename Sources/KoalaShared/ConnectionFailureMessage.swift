import Foundation

/// What `ConnectionErrorFormatter` says about a connection error, as a value: each case is one text and its
/// arguments.
///
/// KoalaShared words it in Simplified Chinese (`chineseText`), which `ConnectionErrorFormatter.format` returns
/// and the Mac's logs and `koala-mac` print, so it never follows the system language. The iPhone app words the
/// same case in the phone's language (`ios/StreamCore/SharedErrorText.swift`). A `detail` describes another
/// error, in the words of the function `ConnectionErrorFormatter.message(for:describe:...)` was given, and is
/// inserted as it is.
public enum ConnectionFailureMessage: Equatable, Sendable {
    /// `RelayConnectionError.userFacingMessage`.
    case relay(RelayConnectionError)
    /// 中继配置无效：<`RelayConfigurationError.errorDescription`>
    case invalidRelayConfiguration(RelayConfigurationError)
    /// 配对串格式错误：<`PairingStringProblem.chineseText`>
    case invalidPairingString(PairingStringProblem)
    /// 配对串格式错误：配对密钥长度不足（N 字节，最少需要 16 字节）
    case pairingKeyTooShort(byteCount: Int)
    /// 配对串格式错误：端口号无效（N）
    case invalidPort(UInt16)
    /// TLS 或认证失败：配对密钥不匹配，请重新扫码
    case keyMismatch
    /// 协议版本不匹配：手机 vN，Mac vM
    case protocolVersionMismatch(phoneVersion: UInt16, macVersion: UInt16)
    /// 配对或认证发生异常（detail）
    case pairingFailure(detail: String)
    /// 连接超时：不在同一网络，或者防火墙拦住了
    case timedOut
    /// 连接已关闭：Mac 端结束了连接
    case closedByMac
    /// 认证未完成，连接已中断，请确认 Mac 服务正常或重新扫码
    case closedBeforeAuthentication
    /// 连接失败：底层网络建立异常（detail）
    case connectionSetupFailed(detail: String)
    /// 连接中断：数据发送失败（detail）
    case sendFailed(detail: String)
    /// 网络不可达：不在同一网络，或者防火墙拦住了（无法解析主机地址）
    case hostNotResolved
    /// 网络不可达：不在同一网络，或者防火墙拦住了
    case networkUnreachable
    /// 连接被拒绝：Mac 服务没运行或端口不对
    case connectionRefused
    /// 本地端口被占用，请稍后重试或重启 App（detail）
    case localPortInUse(detail: String)
    /// 连接被对端中断，请确认 Mac 服务状态后重试（detail）
    case resetByPeer(detail: String)
    /// 连接失败：网络通信异常（detail）
    case networkFailure(detail: String)
    /// 连接失败：发生未知网络错误（detail）
    case unknownNetworkError(detail: String)
    /// USB 端口 N 被占用，请稍后重试或重启 App
    case usbPortInUse(port: UInt16)
    /// 没有权限监听 USB 端口 N，请检查网络权限或重启 App
    case usbPortPermissionDenied(port: UInt16)
    /// 本机回环地址暂不可用，无法监听 USB 端口 N，请稍后重试
    case usbLoopbackUnavailable(port: UInt16)
    /// USB 监听启动异常，请稍后重试或重启 App（detail）
    case usbListenerFailed(detail: String)

    /// The Simplified Chinese text, as `ConnectionErrorFormatter` has always written it.
    public var chineseText: String {
        switch self {
        case .relay(let error):
            return error.userFacingMessage
        case .invalidRelayConfiguration(let error):
            return "中继配置无效：\(error.errorDescription ?? "配置解析失败")"
        case .invalidPairingString(let problem):
            return "配对串格式错误：\(problem.chineseText)"
        case .pairingKeyTooShort(let count):
            return "配对串格式错误：配对密钥长度不足（\(count) 字节，最少需要 16 字节）"
        case .invalidPort(let port):
            return "配对串格式错误：端口号无效（\(port)）"
        case .keyMismatch:
            return "TLS 或认证失败：配对密钥不匹配，请重新扫码"
        case .protocolVersionMismatch(let phoneVersion, let macVersion):
            return "协议版本不匹配：手机 v\(phoneVersion)，Mac v\(macVersion)"
        case .pairingFailure(let detail):
            return "配对或认证发生异常（\(detail)）"
        case .timedOut:
            return "连接超时：不在同一网络，或者防火墙拦住了"
        case .closedByMac:
            return "连接已关闭：Mac 端结束了连接"
        case .closedBeforeAuthentication:
            return "认证未完成，连接已中断，请确认 Mac 服务正常或重新扫码"
        case .connectionSetupFailed(let detail):
            return "连接失败：底层网络建立异常（\(detail)）"
        case .sendFailed(let detail):
            return "连接中断：数据发送失败（\(detail)）"
        case .hostNotResolved:
            return "网络不可达：不在同一网络，或者防火墙拦住了（无法解析主机地址）"
        case .networkUnreachable:
            return "网络不可达：不在同一网络，或者防火墙拦住了"
        case .connectionRefused:
            return "连接被拒绝：Mac 服务没运行或端口不对"
        case .localPortInUse(let detail):
            return "本地端口被占用，请稍后重试或重启 App（\(detail)）"
        case .resetByPeer(let detail):
            return "连接被对端中断，请确认 Mac 服务状态后重试（\(detail)）"
        case .networkFailure(let detail):
            return "连接失败：网络通信异常（\(detail)）"
        case .unknownNetworkError(let detail):
            return "连接失败：发生未知网络错误（\(detail)）"
        case .usbPortInUse(let port):
            return "USB 端口 \(port) 被占用，请稍后重试或重启 App"
        case .usbPortPermissionDenied(let port):
            return "没有权限监听 USB 端口 \(port)，请检查网络权限或重启 App"
        case .usbLoopbackUnavailable(let port):
            return "本机回环地址暂不可用，无法监听 USB 端口 \(port)，请稍后重试"
        case .usbListenerFailed(let detail):
            return "USB 监听启动异常，请稍后重试或重启 App（\(detail)）"
        }
    }
}

/// What is wrong with a pairing string or a saved key (`PairingSecurityError.invalidPairingString`).
public enum PairingStringProblem: Equatable, Sendable {
    case empty
    case unparsableURI
    case wrongPath
    case missingParameters
    case missingKey
    /// The `port` value as written.
    case invalidPort(String)
    /// The `usb` value as written.
    case invalidUSB(String)
    /// The `usb_port` value as written.
    case invalidUSBPort(String)
    case invalidRelay
    case neitherPairingStringNorKey
    /// A key the phone saved earlier cannot be read back.
    case savedKeyCorrupted

    /// The Simplified Chinese text, as `PairingCredentials.parse` has always written it.
    public var chineseText: String {
        switch self {
        case .empty: return "输入为空"
        case .unparsableURI: return "URI 解析失败"
        case .wrongPath: return "配对串路径无效（应以 koala://pair 开头）"
        case .missingParameters: return "缺少配对参数"
        case .missingKey: return "缺少有效 key 参数"
        case .invalidPort(let value): return "port 参数无效（\(value)）"
        case .invalidUSB(let value): return "usb 参数无效（\(value)）"
        case .invalidUSBPort(let value): return "usb_port 参数无效（\(value)）"
        case .invalidRelay: return "relay 参数无效"
        case .neitherPairingStringNorKey: return "既不是 koala:// 配对串，也不是合法十六进制密钥"
        case .savedKeyCorrupted: return "保存的密钥格式损坏"
        }
    }
}
