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

extension RelayConfigurationStoreError {
    /// The relay setup error as the menu bar app shows it. On a Mac set to Simplified Chinese it is the same
    /// text as `errorDescription`. The `detail` of `invalidJSONFormat` and `writeFailed` is inserted as it is.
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
        case .invalidJSONFormat(let safeDetail):
            return String(localized: "中继配置文件 JSON 格式无效：\(safeDetail)")
        case .writeFailed(let detail):
            return String(localized: "保存中继配置失败：\(detail)")
        }
    }
}
