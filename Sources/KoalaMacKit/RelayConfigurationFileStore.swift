import Foundation
import Darwin
import KoalaShared

/// 中继配置文件加载状态。
public enum RelayConfigurationLoadState: Equatable, Sendable {
    case notConfigured
    case loaded(RelayConfiguration)
    case invalid(String)
}

/// 中继配置文件读写错误（所有错误文本均已严格脱敏，绝不包含令牌或原始输入明文）。
public enum RelayConfigurationStoreError: Error, Equatable, LocalizedError, Sendable {
    case emptyURL
    case invalidURL
    case unsupportedScheme
    case missingHost
    case unexpectedQueryOrFragment
    case fileReadFailed
    case invalidJSONFormat(RelayJSONProblem)
    case writeFailed(String)

    public var errorDescription: String? {
        switch self {
        case .emptyURL:
            return "中继地址不能为空"
        case .invalidURL:
            return "中继地址格式无效，请填写合法的 wss:// 地址（明文 ws:// 仅限本机回环地址 127.0.0.1、::1、localhost）"
        case .unsupportedScheme:
            return "中继地址协议不受支持：请使用 wss://；明文 ws:// 仅允许连接本机回环地址（127.0.0.1、::1、localhost），其他主机必须使用 wss://，否则中继令牌和连接元数据会以明文传输"
        case .missingHost:
            return "中继地址缺少主机名"
        case .unexpectedQueryOrFragment:
            return "中继基础地址不应包含查询参数或 # 片段"
        case .fileReadFailed:
            return "无法读取中继配置文件"
        case .invalidJSONFormat(let problem):
            return "中继配置文件 JSON 格式无效：\(problem.chineseText)"
        case .writeFailed(let detail):
            return "保存中继配置失败：\(detail)"
        }
    }

    public static func sanitize(_ error: Error) -> RelayConfigurationStoreError {
        if let storeError = error as? RelayConfigurationStoreError {
            return storeError
        }
        if let configError = error as? RelayConfigurationError {
            switch configError {
            case .emptyURL:
                return .emptyURL
            case .invalidURL:
                return .invalidURL
            case .unsupportedScheme:
                return .unsupportedScheme
            case .missingHost:
                return .missingHost
            case .unexpectedQueryOrFragment:
                return .unexpectedQueryOrFragment
            case .fileReadFailed:
                return .fileReadFailed
            case .invalidJSONFormat(let problem):
                return .invalidJSONFormat(problem)
            }
        }
        return .invalidJSONFormat(.unparsable)
    }
}

/// 管理 `~/.config/koala/relay.json` 的校验、脱敏读取与安全原子写入（目录权限 0700，文件权限 0600）。
public struct RelayConfigurationFileStore: Sendable {
    public let fileURL: URL

    public static func defaultFileURL(
        homeDirectoryURL: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> URL {
        homeDirectoryURL
            .appendingPathComponent(".config", isDirectory: true)
            .appendingPathComponent("koala", isDirectory: true)
            .appendingPathComponent("relay.json", isDirectory: false)
    }

    public init(fileURL: URL = RelayConfigurationFileStore.defaultFileURL()) {
        self.fileURL = fileURL
    }

    /// 读取当前中继配置文件状态（文件不存在返回 `.notConfigured`，损坏或非法返回 `.invalid`）。
    public func loadState() -> RelayConfigurationLoadState {
        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            return .notConfigured
        }
        do {
            let configuration = try RelayConfiguration.loadFromJSONFile(at: fileURL)
            return .loaded(configuration)
        } catch {
            let sanitized = RelayConfigurationStoreError.sanitize(error)
            return .invalid(sanitized.errorDescription ?? "中继配置无效")
        }
    }

    /// 从用户选定的外部 JSON 文件加载并校验中继配置（供表单「从文件导入…」使用）。
    public func loadExternalConfiguration(at sourceURL: URL) throws -> RelayConfiguration {
        do {
            return try RelayConfiguration.loadFromJSONFile(at: sourceURL)
        } catch {
            throw RelayConfigurationStoreError.sanitize(error)
        }
    }

    /// 校验并保存中继地址与令牌。当 `keepExistingTokenWhenEmpty` 为 `true` 且 `tokenInput` 为空/纯空白时，保留已保存的原令牌。
    @discardableResult
    public func save(
        url: String,
        tokenInput: String?,
        keepExistingTokenWhenEmpty: Bool = true
    ) throws -> RelayConfiguration {
        let trimmedToken = tokenInput?.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveToken: String?
        if let trimmedToken, !trimmedToken.isEmpty {
            effectiveToken = trimmedToken
        } else if keepExistingTokenWhenEmpty,
                  case .loaded(let existing) = loadState() {
            effectiveToken = existing.token
        } else {
            effectiveToken = nil
        }

        let validated: RelayConfiguration
        do {
            validated = try RelayConfiguration(url: url, token: effectiveToken)
        } catch {
            throw RelayConfigurationStoreError.sanitize(error)
        }

        try saveConfiguration(validated)
        return validated
    }

    /// 将已校验的 `RelayConfiguration` 以目录 0700、文件 0600 权限原子写入目标文件。
    public func saveConfiguration(_ configuration: RelayConfiguration) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        let encodedData: Data
        do {
            var json = try encoder.encode(configuration)
            json.append(0x0A) // trailing newline
            encodedData = json
        } catch {
            throw RelayConfigurationStoreError.writeFailed(String(localized: "编码失败"))
        }

        let directoryURL = fileURL.deletingLastPathComponent()
        let fileManager = FileManager.default
        if !fileManager.fileExists(atPath: directoryURL.path) {
            do {
                try fileManager.createDirectory(
                    at: directoryURL,
                    withIntermediateDirectories: true,
                    attributes: [.posixPermissions: 0o700]
                )
            } catch {
                throw RelayConfigurationStoreError.writeFailed(String(localized: "无法创建配置目录"))
            }
        }
        guard chmod(directoryURL.path, mode_t(0o700)) == 0 else {
            let reason = String(cString: strerror(errno))
            throw RelayConfigurationStoreError.writeFailed(String(localized: "无法设置配置目录权限（\(reason)）"))
        }

        let tempFileURL = directoryURL.appendingPathComponent(
            ".\(fileURL.lastPathComponent).tmp.\(UUID().uuidString)",
            isDirectory: false
        )
        let tempPath = tempFileURL.path
        let fd = open(tempPath, O_WRONLY | O_CREAT | O_EXCL, S_IRUSR | S_IWUSR)
        guard fd >= 0 else {
            let reason = String(cString: strerror(errno))
            throw RelayConfigurationStoreError.writeFailed(String(localized: "无法创建临时文件（\(reason)）"))
        }

        var shouldUnlinkTemp = true
        defer {
            if shouldUnlinkTemp {
                _ = unlink(tempPath)
            }
        }

        do {
            guard fchmod(fd, S_IRUSR | S_IWUSR) == 0 else {
                let reason = String(cString: strerror(errno))
                close(fd)
                throw RelayConfigurationStoreError.writeFailed(String(localized: "无法设置文件权限（\(reason)）"))
            }

            try encodedData.withUnsafeBytes { rawBuffer in
                guard let baseAddress = rawBuffer.baseAddress else { return }
                var totalWritten = 0
                while totalWritten < rawBuffer.count {
                    let pointer = baseAddress.advanced(by: totalWritten)
                    let written = Darwin.write(fd, pointer, rawBuffer.count - totalWritten)
                    if written < 0 {
                        if errno == EINTR { continue }
                        let reason = String(cString: strerror(errno))
                        throw RelayConfigurationStoreError.writeFailed(String(localized: "写入失败（\(reason)）"))
                    }
                    if written == 0 {
                        throw RelayConfigurationStoreError.writeFailed(String(localized: "写入提前中断"))
                    }
                    totalWritten += written
                }
            }

            _ = fsync(fd)
            guard close(fd) == 0 else {
                let reason = String(cString: strerror(errno))
                throw RelayConfigurationStoreError.writeFailed(String(localized: "关闭临时文件失败（\(reason)）"))
            }
        } catch {
            _ = close(fd)
            throw error
        }

        guard rename(tempPath, fileURL.path) == 0 else {
            let reason = String(cString: strerror(errno))
            throw RelayConfigurationStoreError.writeFailed(String(localized: "原子替换失败（\(reason)）"))
        }
        shouldUnlinkTemp = false
        _ = chmod(fileURL.path, S_IRUSR | S_IWUSR)
    }
}
