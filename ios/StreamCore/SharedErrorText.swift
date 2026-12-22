import Foundation
import KoalaShared

// The phone's words for the errors KoalaShared describes. KoalaShared writes them in Simplified Chinese
// because the Mac's logs and `koala-mac` print the same texts; the phone looks each one up by its type and
// arguments. Each key is KoalaShared's Simplified Chinese text with its arguments as `%@`, so a phone set to
// Simplified Chinese shows exactly what KoalaShared writes (`SimplifiedChineseTextTests` compares them).

extension ConnectionErrorFormatter {
    /// `format` in the phone's language.
    static func localizedText(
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
            wasAuthenticated: wasAuthenticated,
            describe: localizedDetail
        ).localizedText
    }

    /// `formatUSBListenerError` in the phone's language.
    static func localizedUSBListenerText(_ error: Error, port: UInt16) -> String {
        usbListenerMessage(for: error, port: port, describe: localizedDetail).localizedText
    }

    /// Another error inserted as a detail: KoalaShared's errors in the phone's language, any other error in the
    /// words the system gives it.
    static func localizedDetail(_ error: Error) -> String {
        switch error {
        case let error as PairingSecurityError: return error.localizedText
        case let error as BinaryCodecError: return error.localizedText
        case let error as RelayConnectionError: return error.localizedText
        case let error as RelayConfigurationError: return error.localizedText
        default: return rawErrorText(error)
        }
    }
}

extension ConnectionFailureMessage {
    var localizedText: String {
        switch self {
        case .relay(let error): return error.localizedText
        case .invalidRelayConfiguration(let error): return String(localized: "中继配置无效：\(error.localizedText)")
        case .invalidPairingString(let problem): return String(localized: "配对串格式错误：\(problem.localizedText)")
        case .pairingKeyTooShort(let count):
            return String(localized: "配对串格式错误：配对密钥长度不足（\(String(count)) 字节，最少需要 16 字节）")
        case .invalidPort(let port): return String(localized: "配对串格式错误：端口号无效（\(String(port))）")
        case .keyMismatch: return String(localized: "TLS 或认证失败：配对密钥不匹配，请重新扫码")
        case .protocolVersionMismatch(let phoneVersion, let macVersion):
            return String(localized: "协议版本不匹配：手机 v\(String(phoneVersion))，Mac v\(String(macVersion))")
        case .pairingFailure(let detail): return String(localized: "配对或认证发生异常（\(detail)）")
        case .timedOut: return String(localized: "连接超时：不在同一网络，或者防火墙拦住了")
        case .closedByMac: return String(localized: "连接已关闭：Mac 端结束了连接")
        case .closedBeforeAuthentication: return String(localized: "认证未完成，连接已中断，请确认 Mac 服务正常或重新扫码")
        case .connectionSetupFailed(let detail): return String(localized: "连接失败：底层网络建立异常（\(detail)）")
        case .sendFailed(let detail): return String(localized: "连接中断：数据发送失败（\(detail)）")
        case .hostNotResolved: return String(localized: "网络不可达：不在同一网络，或者防火墙拦住了（无法解析主机地址）")
        case .networkUnreachable: return String(localized: "网络不可达：不在同一网络，或者防火墙拦住了")
        case .connectionRefused: return String(localized: "连接被拒绝：Mac 服务没运行或端口不对")
        case .localPortInUse(let detail): return String(localized: "本地端口被占用，请稍后重试或重启 App（\(detail)）")
        case .resetByPeer(let detail): return String(localized: "连接被对端中断，请确认 Mac 服务状态后重试（\(detail)）")
        case .networkFailure(let detail): return String(localized: "连接失败：网络通信异常（\(detail)）")
        case .unknownNetworkError(let detail): return String(localized: "连接失败：发生未知网络错误（\(detail)）")
        case .usbPortInUse(let port): return String(localized: "USB 端口 \(String(port)) 被占用，请稍后重试或重启 App")
        case .usbPortPermissionDenied(let port):
            return String(localized: "没有权限监听 USB 端口 \(String(port))，请检查网络权限或重启 App")
        case .usbLoopbackUnavailable(let port):
            return String(localized: "本机回环地址暂不可用，无法监听 USB 端口 \(String(port))，请稍后重试")
        case .usbListenerFailed(let detail): return String(localized: "USB 监听启动异常，请稍后重试或重启 App（\(detail)）")
        }
    }
}

extension RelayConnectionError {
    /// `userFacingMessage` in the phone's language.
    var localizedText: String {
        switch self {
        case .macOffline: return String(localized: "Mac 不在线：中继上没有这台 Mac")
        case .unauthorizedToken: return String(localized: "中继令牌错误")
        case .invalidRoomIdentifier: return String(localized: "中继请求无效：房间号格式不正确")
        case .roomLimitExceeded: return String(localized: "中继繁忙：当前房间的连接数已达上限，请稍后重试")
        case .payloadOrBacklogTooLarge: return String(localized: "中继连接已断开：单条消息或转发积压超过上限")
        case .dataBeforePaired: return String(localized: "中继协议错误：配对完成前发送了数据（1008）")
        case .unexpectedHTTPStatus(let statusCode): return String(localized: "连不上中继服务器（HTTP \(String(statusCode))）")
        case .unexpectedCloseCode(let closeCode): return String(localized: "中继连接已断开（代码 \(String(closeCode))）")
        case .unreachable: return String(localized: "连不上中继服务器")
        case .notConfigured: return String(localized: "未配置中继服务器：请先在 Mac 端配置中继并同步配对信息")
        }
    }
}

extension RelayConfigurationError {
    /// `errorDescription` in the phone's language.
    var localizedText: String {
        switch self {
        case .emptyURL:
            return String(localized: "中继地址不能为空")
        case .invalidURL:
            return String(localized: "中继地址格式无效，请填写合法的 wss:// 地址（明文 ws:// 仅限本机回环地址 127.0.0.1、::1、localhost）")
        case .unsupportedScheme(let scheme):
            if scheme.lowercased() == "ws" {
                return String(localized: "中继地址协议不受支持（ws）：明文 ws:// 仅允许连接本机回环地址（127.0.0.1、::1、localhost），其他主机必须使用 wss://，否则中继令牌和连接元数据会以明文传输")
            }
            return String(localized: "中继地址协议不受支持（\(scheme)）：请使用 wss://（明文 ws:// 仅限本机回环地址 127.0.0.1、::1、localhost）")
        case .missingHost:
            return String(localized: "中继地址缺少主机名")
        case .unexpectedQueryOrFragment:
            return String(localized: "中继基础地址不应包含查询参数或 # 片段")
        case .fileReadFailed(let path):
            return String(localized: "无法读取中继配置文件：\(path)")
        case .invalidJSONFormat(let problem):
            return String(localized: "中继配置文件 JSON 格式无效：\(problem.localizedText)")
        }
    }
}

extension RelayJSONProblem {
    var localizedText: String {
        switch self {
        case .missingField(let field): return String(localized: "缺少字段 \(field)")
        case .typeMismatch(let path):
            return String(localized: "字段类型不匹配（\(path.isEmpty ? String(localized: "根对象") : path)）")
        case .valueMissing(let path):
            return String(localized: "字段值为空（\(path.isEmpty ? String(localized: "根对象") : path)）")
        case .notAJSONObject: return String(localized: "不是合法的 JSON 对象")
        case .unparsable: return String(localized: "解析失败")
        }
    }
}

extension PairingStringProblem {
    var localizedText: String {
        switch self {
        case .empty: return String(localized: "输入为空")
        case .unparsableURI: return String(localized: "URI 解析失败")
        case .wrongPath: return String(localized: "配对串路径无效（应以 koala://pair 开头）")
        case .missingParameters: return String(localized: "缺少配对参数")
        case .missingKey: return String(localized: "缺少有效 key 参数")
        case .invalidPort(let value): return String(localized: "port 参数无效（\(value)）")
        case .invalidUSB(let value): return String(localized: "usb 参数无效（\(value)）")
        case .invalidUSBPort(let value): return String(localized: "usb_port 参数无效（\(value)）")
        case .invalidRelay: return String(localized: "relay 参数无效")
        case .neitherPairingStringNorKey: return String(localized: "既不是 koala:// 配对串，也不是合法十六进制密钥")
        case .savedKeyCorrupted: return String(localized: "保存的密钥格式损坏")
        }
    }
}

extension PairingSecurityError {
    /// `errorDescription` in the phone's language.
    var localizedText: String {
        switch self {
        case .keyTooShort(let count):
            return String(localized: "配对密钥长度不足：\(String(count)) 字节（最少需要 16 字节 / 128 位）")
        case .randomGenerationFailed(let status):
            return String(localized: "安全随机数生成失败（OSStatus=\(String(status))）")
        case .fileOperationFailed(let detail):
            return String(localized: "密钥文件读写失败：\(detail)")
        case .invalidPairingString(let problem):
            return String(localized: "配对串格式无效：\(problem.localizedText)")
        case .protocolVersionMismatch, .unauthenticatedMessageRejected:
            return protocolReason?.localizedText ?? ConnectionErrorFormatter.rawErrorText(self)
        case .authenticationFailed:
            return String(localized: "HMAC 挑战应答认证失败")
        case .serverAuthenticationFailed:
            return String(localized: "服务端双向认证校验失败")
        case .invalidSessionNonce:
            return String(localized: "会话随机数无效，无法派生解锁会话密钥")
        case .unlockEncryptionFailed(let detail):
            return String(localized: "解锁密码加密失败：\(detail)")
        case .unlockDecryptionFailed:
            return String(localized: "解锁请求密文校验失败")
        }
    }
}

extension BinaryCodecError {
    /// `errorDescription` in the phone's language.
    var localizedText: String {
        switch self {
        case .truncatedData(let needed, let remaining):
            return String(localized: "二进制消息长度不足：需要 \(String(needed)) 字节，剩余 \(String(remaining)) 字节")
        case .invalidUTF8String:
            return String(localized: "二进制消息包含非法 UTF-8 字符串")
        case .invalidEnumRawValue(let typeName, let rawValue):
            return String(localized: "枚举 \(typeName) 遇到未知原始值 \(String(rawValue))")
        case .invalidFrameMagic(let magic):
            return String(localized: "协议帧魔数错误：0x\(String(format: "%04X", magic))")
        case .payloadTooLarge(let length):
            return String(localized: "协议帧负载过大：\(String(length)) 字节")
        case .negativeOrInvalidLength(let length):
            return String(localized: "非法长度字段：\(String(length))")
        case .invalidValue(let field):
            return String(localized: "协议字段值无效：\(field)")
        case .trailingBytes(let remaining):
            return String(localized: "协议帧解析后存在多余尾部字节：\(String(remaining))")
        }
    }
}

extension USBSelectionNotice {
    var localizedText: String {
        switch self {
        case .unpaired:
            return String(localized: "插着的这台 Mac 还没和这台手机配对，请在那台 Mac 上打开配对二维码扫码")
        case .usbMacDiffers(let displayName):
            return String(localized: "USB 上连着「\(displayName)」，要切换请在设置里选它")
        }
    }
}
