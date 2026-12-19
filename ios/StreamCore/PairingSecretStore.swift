import Foundation
import Security

/// 保存记录配对密钥（`secretKeyHex`）的持久化抽象。
/// 生产环境写入系统 Keychain，单元测试可注入独立的内存实现或模拟失败的实现。
public protocol PairingSecretStore: AnyObject, Sendable {
    /// 读取指定保存记录 id 的密钥（十六进制字符串）；不存在或读取失败返回 `nil`。
    func loadSecretHex(forHostIdentifier hostIdentifier: String) -> String?
    /// 写入或更新指定保存记录 id 的密钥；返回 `true` 表示 Keychain 调用成功。
    /// 调用方仍需读回比对，确认写入内容一致后才可移除其它位置的旧副本。
    @discardableResult
    func saveSecretHex(_ secretKeyHex: String, forHostIdentifier hostIdentifier: String) -> Bool
    /// 删除指定保存记录 id 的密钥。
    func deleteSecret(forHostIdentifier hostIdentifier: String)
}

/// 配对密钥 Keychain service 名称派生规则。
public enum PairingSecretServiceNaming {
    public static let fallbackServiceName = "koala.pairing-secrets.v1"
    public static let serviceSuffix = "pairing-secrets.v1"

    public static func serviceName(bundleIdentifier: String?) -> String {
        guard let bundleIdentifier = bundleIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines),
              !bundleIdentifier.isEmpty else {
            return fallbackServiceName
        }
        return "\(bundleIdentifier).\(serviceSuffix)"
    }
}

/// 基于系统 Keychain (`kSecClassGenericPassword`) 的配对密钥存储。
/// `service` 为 `<bundle id>.pairing-secrets.v1`（取不到 bundle id 时用 `koala.pairing-secrets.v1`），
/// `account` 为保存记录 id；可访问性与 `SystemRelayKeychainStore` 一致，使用
/// `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`。
public final class SystemPairingSecretStore: PairingSecretStore, @unchecked Sendable {
    public static let shared = SystemPairingSecretStore()

    public let serviceName: String
    private let lock = NSLock()

    public init(serviceName: String = PairingSecretServiceNaming.serviceName(bundleIdentifier: Bundle.main.bundleIdentifier)) {
        self.serviceName = serviceName
    }

    public func loadSecretHex(forHostIdentifier hostIdentifier: String) -> String? {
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
        return String(data: rawData, encoding: .utf8)
    }

    @discardableResult
    public func saveSecretHex(_ secretKeyHex: String, forHostIdentifier hostIdentifier: String) -> Bool {
        guard !hostIdentifier.isEmpty,
              let encodedData = secretKeyHex.data(using: .utf8) else {
            return false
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
            return SecItemAdd(addQuery as CFDictionary, nil) == errSecSuccess
        }
        return updateStatus == errSecSuccess
    }

    public func deleteSecret(forHostIdentifier hostIdentifier: String) {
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
}

/// 隔离的内存版配对密钥存储，供单元测试使用。
public final class InMemoryPairingSecretStore: PairingSecretStore, @unchecked Sendable {
    private final class WeakDefaultsReference {
        weak var defaults: UserDefaults?
        let store: InMemoryPairingSecretStore

        init(defaults: UserDefaults, store: InMemoryPairingSecretStore) {
            self.defaults = defaults
            self.store = store
        }
    }

    private static let registryLock = NSLock()
    nonisolated(unsafe) private static var registry: [WeakDefaultsReference] = []

    private let lock = NSLock()
    private var storageByHostIdentifier: [String: String] = [:]

    public init() {}

    /// 供注入的非标准 `UserDefaults`（测试 suite）使用的默认内存存储：
    /// 同一个 `UserDefaults` 实例上重新创建 `SavedHostStore` 时复用同一份内存数据，
    /// 模拟 Keychain 与 `UserDefaults` 分离但跨启动保留的语义；不同实例互不共享。
    public static func isolatedStore(for defaults: UserDefaults) -> InMemoryPairingSecretStore {
        registryLock.lock()
        defer { registryLock.unlock() }
        registry.removeAll { $0.defaults == nil }
        if let existing = registry.first(where: { $0.defaults === defaults }) {
            return existing.store
        }
        let store = InMemoryPairingSecretStore()
        registry.append(WeakDefaultsReference(defaults: defaults, store: store))
        return store
    }

    public func loadSecretHex(forHostIdentifier hostIdentifier: String) -> String? {
        guard !hostIdentifier.isEmpty else { return nil }
        lock.lock()
        defer { lock.unlock() }
        return storageByHostIdentifier[hostIdentifier]
    }

    @discardableResult
    public func saveSecretHex(_ secretKeyHex: String, forHostIdentifier hostIdentifier: String) -> Bool {
        guard !hostIdentifier.isEmpty else { return false }
        lock.lock()
        defer { lock.unlock() }
        storageByHostIdentifier[hostIdentifier] = secretKeyHex
        return true
    }

    public func deleteSecret(forHostIdentifier hostIdentifier: String) {
        guard !hostIdentifier.isEmpty else { return }
        lock.lock()
        defer { lock.unlock() }
        storageByHostIdentifier.removeValue(forKey: hostIdentifier)
    }
}
