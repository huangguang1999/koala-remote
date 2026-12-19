import Foundation

/// 日志与诊断文本的统一脱敏工具（纯函数，不保存状态）。
///
/// 覆盖的敏感内容：
/// - 调用方显式传入的已知敏感值（如中继令牌、主密钥、剪贴板正文等）；
/// - `koala://pair?...` 配对串的查询部分（其中包含 `key`、`relay_token`、`relay`）；
/// - `Authorization: Bearer <令牌>`；
/// - URL 查询参数与 JSON 字段中的 `token`、`relay_token`、`key`、`room` 等值；
/// - 64 位及以上的连续十六进制串（配对主密钥、派生房间号、哈希等）。
///
/// 不会改动的普通日志内容：时间戳、端口号、窗口编号、短十六进制前缀（如房间号前 8 位）、
/// UUID 与普通数字。
public enum LogRedaction {
    /// 与 `MacRelayBridge` 现有日志脱敏一致的默认占位写法。
    public static let defaultPlaceholder = "[已脱敏]"

    private static let pairingURIPattern = try! NSRegularExpression(
        pattern: #"koala://pair\?[^\s"'<>]+"#,
        options: [.caseInsensitive]
    )

    private static let bearerPattern = try! NSRegularExpression(
        pattern: #"\bBearer[ \t]+[^\s"',;]+"#,
        options: [.caseInsensitive]
    )

    private static let queryParameterPattern = try! NSRegularExpression(
        pattern: #"(?<![A-Za-z0-9_-])((?:relay_|auth_|access_|refresh_|id_)?token|api_key|apikey|secret_key|private_key|session_key|pairing_key|relayToken|accessToken|apiKey|secretKey|pairingKey|secret|password|passwd|key|room)=([^&\s"'<>),\];]+)"#,
        options: [.caseInsensitive]
    )

    private static let jsonSecretFieldPattern = try! NSRegularExpression(
        pattern: #"("(?:relay_|auth_|access_|refresh_|id_)?token"|"api_key"|"apikey"|"secret_key"|"private_key"|"session_key"|"pairing_key"|"relayToken"|"accessToken"|"apiKey"|"secretKey"|"pairingKey"|"secret"|"password"|"passwd"|"key"|"room")(\s*:\s*)"[^"]*""#,
        options: [.caseInsensitive]
    )

    private static let longHexPattern = try! NSRegularExpression(
        pattern: #"(?<![0-9A-Fa-f])[0-9A-Fa-f]{64,}(?![0-9A-Fa-f])"#,
        options: []
    )

    /// 对一段文本做脱敏。
    /// - Parameters:
    ///   - text: 原始文本。
    ///   - placeholder: 替换占位符，默认 `[已脱敏]`；诊断导出使用 `[已隐藏]`。
    ///   - sensitiveValues: 调用方已知的敏感值，按字面量替换（最长优先）。
    ///   - expandSensitiveValueVariants: 为 `true` 时额外替换每个敏感值的小写、大写与 URL 百分号编码形式（与旧诊断遮蔽行为一致）。
    ///   - roomIdentifier: 可选的完整中继房间号；提供后会按字面量替换。
    ///   - roomReplacement: 完整房间号的替换文本（如仅保留前 8 位前缀）；为 `nil` 时使用 `placeholder`。
    public static func redact(
        _ text: String,
        placeholder: String = defaultPlaceholder,
        sensitiveValues: [String] = [],
        expandSensitiveValueVariants: Bool = false,
        roomIdentifier: String? = nil,
        roomReplacement: String? = nil
    ) -> String {
        guard !text.isEmpty else { return text }
        var result = text

        let values = sensitiveValuesToReplace(
            sensitiveValues,
            expandVariants: expandSensitiveValueVariants
        )
        for value in values where !value.isEmpty {
            result = result.replacingOccurrences(of: value, with: placeholder)
        }

        if let roomIdentifier, !roomIdentifier.isEmpty {
            result = result.replacingOccurrences(
                of: roomIdentifier,
                with: roomReplacement ?? placeholder,
                options: [.caseInsensitive]
            )
        }

        result = replaceMatches(in: result, regex: pairingURIPattern) { _, _ in
            "koala://pair?\(placeholder)"
        }

        result = replaceMatches(in: result, regex: bearerPattern) { _, _ in
            "Bearer \(placeholder)"
        }

        result = replaceMatches(in: result, regex: jsonSecretFieldPattern) { text, match in
            let field = text.substring(with: match.range(at: 1))
            let separator = text.substring(with: match.range(at: 2))
            return "\(field)\(separator)\"\(placeholder)\""
        }

        result = replaceMatches(in: result, regex: queryParameterPattern) { text, match in
            let key = text.substring(with: match.range(at: 1))
            let valueReplacement: String
            if key.lowercased() == "room", let roomReplacement {
                valueReplacement = roomReplacement
            } else {
                valueReplacement = placeholder
            }
            return "\(key)=\(valueReplacement)"
        }

        result = replaceMatches(in: result, regex: longHexPattern) { _, _ in
            placeholder
        }

        return result
    }

    private static func sensitiveValuesToReplace(
        _ sensitiveValues: [String],
        expandVariants: Bool
    ) -> [String] {
        guard expandVariants else {
            return Array(Set(sensitiveValues.filter { !$0.isEmpty }))
                .sorted { $0.count > $1.count }
        }
        var expanded = Set<String>()
        for value in sensitiveValues where !value.isEmpty {
            expanded.insert(value)
            expanded.insert(value.lowercased())
            expanded.insert(value.uppercased())
            if let encoded = value.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) {
                expanded.insert(encoded)
            }
        }
        return expanded.sorted { $0.count > $1.count }
    }

    private static func replaceMatches(
        in text: String,
        regex: NSRegularExpression,
        replacement: (NSString, NSTextCheckingResult) -> String
    ) -> String {
        let nsText = text as NSString
        let matches = regex.matches(
            in: text,
            options: [],
            range: NSRange(location: 0, length: nsText.length)
        )
        guard !matches.isEmpty else { return text }
        let result = NSMutableString(string: text)
        for match in matches.reversed() {
            result.replaceCharacters(in: match.range, with: replacement(nsText, match))
        }
        return result as String
    }
}
