import Foundation
import Security
import KoalaShared

/// 持久化中继地址与可选令牌的存储抽象。
/// 生产环境写入系统 Keychain，单元测试可注入独立 `service` 的 Keychain 实例或内存存储。
public protocol RelayCredentialStore: AnyObject, Sendable {
    func loadRelayConfiguration(forHostIdentifier hostIdentifier: String) -> RelayConfiguration?
    func saveRelayConfiguration(_ configuration: RelayConfiguration?, forHostIdentifier hostIdentifier: String)
    func deleteRelayConfiguration(forHostIdentifier hostIdentifier: String)
}

/// 基于 iOS 系统 Keychain (`kSecClassGenericPassword`) 的中继配置存储。
/// 中继地址与访问令牌只保存在 Keychain，不写入 `UserDefaults` 或日志。
public final class SystemRelayKeychainStore: RelayCredentialStore, @unchecked Sendable {
    /// Keychain service name derived from a bundle identifier, e.g.
    /// `com.example.koala.relay-configuration.v1`. Falls back to
    /// `koala.relay-configuration.v1` when no bundle identifier is available.
    public static func serviceName(bundleIdentifier: String?) -> String {
        let prefix: String
        if let bundleIdentifier, !bundleIdentifier.isEmpty {
            prefix = bundleIdentifier
        } else {
            prefix = KoalaIdentifiers.queueLabelPrefix
        }
        return "\(prefix).relay-configuration.v1"
    }

    public static let defaultServiceName = serviceName(bundleIdentifier: Bundle.main.bundleIdentifier)
    public static let shared = SystemRelayKeychainStore(serviceName: defaultServiceName)

    public let serviceName: String
    private let lock = NSLock()

    public init(serviceName: String = SystemRelayKeychainStore.defaultServiceName) {
        self.serviceName = serviceName
    }

    public func loadRelayConfiguration(forHostIdentifier hostIdentifier: String) -> RelayConfiguration? {
        guard !hostIdentifier.isEmpty else { return nil }
        lock.lock()
        defer { lock.unlock() }

        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: serviceName,
            kSecAttrAccount as String: hostIdentifier,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]

        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        guard status == errSecSuccess,
              let rawData = item as? Data else {
            return nil
        }
        return try? JSONDecoder().decode(RelayConfiguration.self, from: rawData)
    }

    public func saveRelayConfiguration(
        _ configuration: RelayConfiguration?,
        forHostIdentifier hostIdentifier: String
    ) {
        guard !hostIdentifier.isEmpty else { return }
        guard let configuration = configuration else {
            deleteRelayConfiguration(forHostIdentifier: hostIdentifier)
            return
        }
        guard let encodedData = try? JSONEncoder().encode(configuration) else {
            return
        }

        lock.lock()
        defer { lock.unlock() }

        let searchQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: serviceName,
            kSecAttrAccount as String: hostIdentifier
        ]

        let attributesToUpdate: [String: Any] = [
            kSecValueData as String: encodedData,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        ]

        let updateStatus = SecItemUpdate(searchQuery as CFDictionary, attributesToUpdate as CFDictionary)
        if updateStatus == errSecItemNotFound {
            var addQuery = searchQuery
            addQuery[kSecValueData as String] = encodedData
            addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            _ = SecItemAdd(addQuery as CFDictionary, nil)
        }
    }

    public func deleteRelayConfiguration(forHostIdentifier hostIdentifier: String) {
        guard !hostIdentifier.isEmpty else { return }
        lock.lock()
        defer { lock.unlock() }

        let deleteQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: serviceName,
            kSecAttrAccount as String: hostIdentifier
        ]
        _ = SecItemDelete(deleteQuery as CFDictionary)
    }

    /// 清理当前 `serviceName` 下的全部条目（仅供独立 `serviceName` 的单元测试收尾清理）。
    public func deleteAllConfigurations() {
        lock.lock()
        defer { lock.unlock() }

        let deleteQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: serviceName
        ]
        _ = SecItemDelete(deleteQuery as CFDictionary)
    }
}

/// 隔离的内存版中继配置存储，供使用独立 `UserDefaults(suiteName:)` 的单元测试默认隔离。
public final class InMemoryRelayCredentialStore: RelayCredentialStore, @unchecked Sendable {
    private let lock = NSLock()
    private var storageByHostIdentifier: [String: RelayConfiguration] = [:]

    public init() {}

    public func loadRelayConfiguration(forHostIdentifier hostIdentifier: String) -> RelayConfiguration? {
        lock.lock()
        defer { lock.unlock() }
        return storageByHostIdentifier[hostIdentifier]
    }

    public func saveRelayConfiguration(
        _ configuration: RelayConfiguration?,
        forHostIdentifier hostIdentifier: String
    ) {
        lock.lock()
        defer { lock.unlock() }
        if let configuration = configuration {
            storageByHostIdentifier[hostIdentifier] = configuration
        } else {
            storageByHostIdentifier.removeValue(forKey: hostIdentifier)
        }
    }

    public func deleteRelayConfiguration(forHostIdentifier hostIdentifier: String) {
        lock.lock()
        defer { lock.unlock() }
        storageByHostIdentifier.removeValue(forKey: hostIdentifier)
    }
}
