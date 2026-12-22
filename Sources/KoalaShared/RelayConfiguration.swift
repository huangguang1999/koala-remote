import Foundation

/// 会话建立所走的实际传输路径，用于 Mac 日志标记与 iOS 顶栏/连接页/设置面板展示。
public enum SessionConnectionPath: String, Codable, Equatable, Sendable, CaseIterable {
    case usb
    case lan
    case relay

    public var displayTitle: String {
        switch self {
        case .usb:
            return "USB"
        case .lan:
            return "局域网"
        case .relay:
            return "中继"
        }
    }
}

/// 中继连接角色，对应 `/v1/mac` 与 `/v1/phone`。
public enum RelayEndpointRole: String, Sendable {
    case mac
    case phone
}

/// 中继配置文件或地址校验错误（绝不包含任何令牌明文）。
public enum RelayConfigurationError: Error, Equatable, LocalizedError, Sendable {
    case emptyURL
    case invalidURL(String)
    case unsupportedScheme(String)
    case missingHost
    case unexpectedQueryOrFragment
    case fileReadFailed(String)
    case invalidJSONFormat(RelayJSONProblem)

    public var errorDescription: String? {
        switch self {
        case .emptyURL:
            return "中继地址不能为空"
        case .invalidURL:
            return "中继地址格式无效，请填写合法的 wss:// 地址（明文 ws:// 仅限本机回环地址 127.0.0.1、::1、localhost）"
        case .unsupportedScheme(let scheme):
            if scheme.lowercased() == "ws" {
                return "中继地址协议不受支持（ws）：明文 ws:// 仅允许连接本机回环地址（127.0.0.1、::1、localhost），其他主机必须使用 wss://，否则中继令牌和连接元数据会以明文传输"
            }
            return "中继地址协议不受支持（\(scheme)）：请使用 wss://（明文 ws:// 仅限本机回环地址 127.0.0.1、::1、localhost）"
        case .missingHost:
            return "中继地址缺少主机名"
        case .unexpectedQueryOrFragment:
            return "中继基础地址不应包含查询参数或 # 片段"
        case .fileReadFailed(let path):
            return "无法读取中继配置文件：\(path)"
        case .invalidJSONFormat(let problem):
            return "中继配置文件 JSON 格式无效：\(problem.chineseText)"
        }
    }
}

/// What is wrong with the content of a relay settings file. `chineseText` is the Simplified Chinese text that
/// `koala-mac` prints; the menu bar app and the iPhone app word each case in their own language.
public enum RelayJSONProblem: Equatable, Sendable {
    /// A required field is missing.
    case missingField(String)
    /// The field at this path, or the root object when the path is empty, has the wrong type.
    case typeMismatch(fieldPath: String)
    /// The field at this path, or the root object when the path is empty, has no value.
    case valueMissing(fieldPath: String)
    case notAJSONObject
    case unparsable

    public var chineseText: String {
        switch self {
        case .missingField(let field): return "缺少字段 \(field)"
        case .typeMismatch(let path): return "字段类型不匹配（\(path.isEmpty ? "根对象" : path)）"
        case .valueMissing(let path): return "字段值为空（\(path.isEmpty ? "根对象" : path)）"
        case .notAJSONObject: return "不是合法的 JSON 对象"
        case .unparsable: return "解析失败"
        }
    }
}

/// 自部署 WebSocket 中继配置（基础地址 + 可选访问令牌）。
/// `description` 与 `debugDescription` 已脱敏，任何字符串插值均不会输出令牌内容。
public struct RelayConfiguration: Equatable, Sendable, Codable, CustomStringConvertible, CustomDebugStringConvertible {
    public var url: String
    public var token: String?

    public init(url: String, token: String? = nil) throws {
        self.url = try Self.normalizeAndValidateBaseURL(url)
        let trimmedToken = token?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.token = (trimmedToken?.isEmpty == false) ? trimmedToken : nil
    }

    private enum CodingKeys: String, CodingKey {
        case url
        case token
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let rawURL = try container.decode(String.self, forKey: .url)
        let rawToken = try container.decodeIfPresent(String.self, forKey: .token)
        try self.init(url: rawURL, token: rawToken)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(url, forKey: .url)
        try container.encodeIfPresent(token, forKey: .token)
    }

    public var description: String {
        "RelayConfiguration(url: \(url), hasToken: \(token != nil))"
    }

    public var debugDescription: String {
        description
    }

    /// 提取中继主机名（不含路径、查询参数与令牌），供日志与设置页安全展示。
    public var hostName: String {
        guard let components = URLComponents(string: url),
              let host = components.host,
              !host.isEmpty else {
            return url
        }
        if let port = components.port {
            return "\(host):\(port)"
        }
        return host
    }

    /// 构造 `<baseURL>/v1/<mac|phone>?room=<64位十六进制房间号>`。
    public func endpointURL(role: RelayEndpointRole, roomIdentifier: String) throws -> URL {
        guard var components = URLComponents(string: url) else {
            throw RelayConfigurationError.invalidURL(url)
        }
        var basePath = components.path
        while basePath.count > 1 && basePath.hasSuffix("/") {
            basePath.removeLast()
        }
        if basePath == "/" {
            basePath = ""
        }
        components.path = "\(basePath)/v1/\(role.rawValue)"
        components.queryItems = [
            URLQueryItem(name: "room", value: roomIdentifier)
        ]
        guard let builtURL = components.url else {
            throw RelayConfigurationError.invalidURL(url)
        }
        return builtURL
    }

    public var authorizationHeaderValue: String? {
        guard let token = token, !token.isEmpty else { return nil }
        return "Bearer \(token)"
    }

    /// 从 JSON 文件读取 `{"url": "...", "token": "..."}`，任何报错信息均不回显文件内容或令牌。
    public static func loadFromJSONFile(at fileURL: URL) throws -> RelayConfiguration {
        let data: Data
        do {
            data = try Data(contentsOf: fileURL)
        } catch {
            throw RelayConfigurationError.fileReadFailed(fileURL.path)
        }
        do {
            return try JSONDecoder().decode(RelayConfiguration.self, from: data)
        } catch let configError as RelayConfigurationError {
            throw configError
        } catch let decodingError as DecodingError {
            switch decodingError {
            case .keyNotFound(let key, _):
                throw RelayConfigurationError.invalidJSONFormat(.missingField(key.stringValue))
            case .typeMismatch(_, let context):
                let field = context.codingPath.map(\.stringValue).joined(separator: ".")
                throw RelayConfigurationError.invalidJSONFormat(.typeMismatch(fieldPath: field))
            case .valueNotFound(_, let context):
                let field = context.codingPath.map(\.stringValue).joined(separator: ".")
                throw RelayConfigurationError.invalidJSONFormat(.valueMissing(fieldPath: field))
            case .dataCorrupted:
                throw RelayConfigurationError.invalidJSONFormat(.notAJSONObject)
            @unknown default:
                throw RelayConfigurationError.invalidJSONFormat(.unparsable)
            }
        } catch {
            throw RelayConfigurationError.invalidJSONFormat(.unparsable)
        }
    }

    /// 明文 `ws://` 只允许连接本机回环地址：主机名（忽略大小写、去掉 IPv6 方括号与末尾的点）必须是
    /// `127.0.0.1`、`::1` 或 `localhost` 之一。`127.0.0.2`、`*.localhost` 等其他回环变体也要求 `wss://`。
    public static func isLoopbackWebSocketHost(_ rawHost: String) -> Bool {
        var normalized = rawHost.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if normalized.hasPrefix("[") && normalized.hasSuffix("]") && normalized.count >= 2 {
            normalized = String(normalized.dropFirst().dropLast())
        }
        while normalized.hasSuffix(".") {
            normalized.removeLast()
        }
        return normalized == "127.0.0.1" || normalized == "::1" || normalized == "localhost"
    }

    public static func normalizeAndValidateBaseURL(_ rawURL: String) throws -> String {
        let trimmed = rawURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw RelayConfigurationError.emptyURL
        }
        guard var components = URLComponents(string: trimmed) else {
            throw RelayConfigurationError.invalidURL(trimmed)
        }
        guard let rawScheme = components.scheme?.lowercased(), !rawScheme.isEmpty else {
            throw RelayConfigurationError.invalidURL(trimmed)
        }
        guard rawScheme == "wss" || rawScheme == "ws" else {
            throw RelayConfigurationError.unsupportedScheme(rawScheme)
        }
        guard let host = components.host, !host.isEmpty else {
            throw RelayConfigurationError.missingHost
        }
        if rawScheme == "ws" && !isLoopbackWebSocketHost(host) {
            // 明文 ws:// 仅允许本机回环地址；其他主机必须 wss://，避免中继令牌与元数据明文传输。
            throw RelayConfigurationError.unsupportedScheme(rawScheme)
        }
        if (components.query != nil && components.query?.isEmpty == false) || components.fragment != nil {
            throw RelayConfigurationError.unexpectedQueryOrFragment
        }
        components.scheme = rawScheme
        components.user = nil
        components.password = nil
        var cleanPath = components.path
        while cleanPath.count > 1 && cleanPath.hasSuffix("/") {
            cleanPath.removeLast()
        }
        if cleanPath == "/" {
            cleanPath = ""
        }
        components.path = cleanPath
        guard let normalized = components.string else {
            throw RelayConfigurationError.invalidURL(trimmed)
        }
        return normalized
    }
}
