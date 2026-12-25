import Foundation
import KoalaShared

// Texts that only the Koala menu bar app shows. `String(localized:)` looks them up in the main bundle, which
// in the app is `mac/App/Localizable.xcstrings`. `koala-mac` has no String Catalog, so there the lookup
// returns the Chinese key unchanged. `displayTitle` and `errorDescription` stay plain Chinese strings
// because `koala-mac` and the server logs print them.

extension SessionConnectionPath {
    /// The connection path as the menu bar app names it.
    public var localizedTitle: String {
        switch self {
        case .usb:
            return "USB"
        case .lan:
            return String(localized: "局域网")
        case .relay:
            return String(localized: "中继")
        }
    }
}

/// Pages of System Settings > Privacy & Security, named as the running macOS names them, so the setup window
/// sends people to a page they can find.
public enum SystemSettingsPageName {
    /// The page for the permission `AXIsProcessTrusted` reports. macOS 27 renamed it.
    public static func accessibility(
        macOSMajorVersion: Int = ProcessInfo.processInfo.operatingSystemVersion.majorVersion
    ) -> String {
        macOSMajorVersion >= 27 ? String(localized: "设备控制和数据访问") : String(localized: "辅助功能")
    }
}

extension RelayConfigurationStoreError {
    /// The relay setup error as the menu bar app shows it. On a Mac set to Simplified Chinese it is the same
    /// text as `errorDescription`. The `detail` of `writeFailed` is already in the app's language
    /// (`RelayConfigurationFileStore` looks it up), with the system's reason inserted as it is.
    public var localizedMessage: String {
        switch self {
        case .emptyURL:
            return String(localized: "中继地址不能为空")
        case .invalidURL:
            return String(localized: "中继地址格式无效，请填写合法的 wss:// 地址（明文 ws:// 仅限本机回环地址 127.0.0.1、::1、localhost）")
        case .unsupportedScheme:
            return String(localized: "中继地址协议不受支持：请使用 wss://；明文 ws:// 仅允许连接本机回环地址（127.0.0.1、::1、localhost），其他主机必须使用 wss://，否则中继令牌和连接元数据会以明文传输")
        case .missingHost:
            return String(localized: "中继地址缺少主机名")
        case .unexpectedQueryOrFragment:
            return String(localized: "中继基础地址不应包含查询参数或 # 片段")
        case .fileReadFailed:
            return String(localized: "无法读取中继配置文件")
        case .invalidJSONFormat(let problem):
            return String(localized: "中继配置文件 JSON 格式无效：\(problem.localizedMessage)")
        case .writeFailed(let detail):
            return String(localized: "保存中继配置失败：\(detail)")
        }
    }
}

extension RelayJSONProblem {
    /// What is wrong with a relay settings file, as the menu bar app shows it.
    public var localizedMessage: String {
        switch self {
        case .missingField(let field):
            return String(localized: "缺少字段 \(field)")
        case .typeMismatch(let path):
            return String(localized: "字段类型不匹配（\(path.isEmpty ? String(localized: "根对象") : path)）")
        case .valueMissing(let path):
            return String(localized: "字段值为空（\(path.isEmpty ? String(localized: "根对象") : path)）")
        case .notAJSONObject:
            return String(localized: "不是合法的 JSON 对象")
        case .unparsable:
            return String(localized: "解析失败")
        }
    }
}

extension MacStreamServer {
    /// Why `start()` failed, as the menu bar app shows it. On a Mac set to Simplified Chinese it is the error's
    /// `localizedDescription`, which `koala-mac serve` prints. The errors `KoalaShared` words in Chinese are
    /// looked up by case; an error the system words (the key directory, a listener) keeps the system's text, and
    /// so does `PairingOutputFileError`, which the app never causes because it writes no pairing file.
    public static func localizedStartFailure(_ error: Error) -> String {
        switch error {
        case PairingSecurityError.keyTooShort(let count):
            return String(localized: "配对密钥长度不足：\(String(count)) 字节（最少需要 16 字节 / 128 位）")
        case PairingSecurityError.randomGenerationFailed(let status):
            return String(localized: "安全随机数生成失败（OSStatus=\(String(status))）")
        case PairingSecurityError.fileOperationFailed(let detail):
            return String(localized: "密钥文件读写失败：\(detail)")
        case TransportError.invalidPort(let port):
            return String(localized: "非法端口号：\(String(port))")
        case TransportError.missingSecretForTLS:
            return String(localized: "启用 TLS-PSK 时必须提供有效配对密钥")
        default:
            return error.localizedDescription
        }
    }
}
