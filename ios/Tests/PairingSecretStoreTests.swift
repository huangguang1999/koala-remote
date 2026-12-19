import XCTest
import KoalaShared
@testable import Koala

/// 可编程失败的内存配对密钥存储：模拟 Keychain 写入失败、回读失败或回读内容不一致。
private final class ControllablePairingSecretStore: PairingSecretStore, @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String: String] = [:]
    var failSaveForHostIdentifiers: Set<String> = []
    var failLoadForHostIdentifiers: Set<String> = []
    var corruptSaveForHostIdentifiers: Set<String> = []
    private(set) var saveCallCount = 0
    private(set) var deleteCallCount = 0
    private(set) var saveOrder: [String] = []
    private(set) var deleteOrder: [String] = []

    init(storage: [String: String] = [:]) {
        self.storage = storage
    }

    func loadSecretHex(forHostIdentifier hostIdentifier: String) -> String? {
        lock.lock()
        defer { lock.unlock() }
        if failLoadForHostIdentifiers.contains(hostIdentifier) { return nil }
        return storage[hostIdentifier]
    }

    @discardableResult
    func saveSecretHex(_ secretKeyHex: String, forHostIdentifier hostIdentifier: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        saveCallCount += 1
        saveOrder.append(hostIdentifier)
        if failSaveForHostIdentifiers.contains(hostIdentifier) { return false }
        if corruptSaveForHostIdentifiers.contains(hostIdentifier) {
            storage[hostIdentifier] = secretKeyHex.uppercased() == secretKeyHex
                ? secretKeyHex.lowercased()
                : secretKeyHex.uppercased()
            return true
        }
        storage[hostIdentifier] = secretKeyHex
        return true
    }

    func deleteSecret(forHostIdentifier hostIdentifier: String) {
        lock.lock()
        defer { lock.unlock() }
        deleteCallCount += 1
        deleteOrder.append(hostIdentifier)
        storage.removeValue(forKey: hostIdentifier)
    }

    func contains(_ hostIdentifier: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return storage[hostIdentifier] != nil
    }

    func secret(for hostIdentifier: String) -> String? {
        lock.lock()
        defer { lock.unlock() }
        return storage[hostIdentifier]
    }
}

@MainActor
final class PairingSecretStoreTests: XCTestCase {
    private let hostsKey = "Koala.SavedMacHosts.v1"

    private func makeDefaults() throws -> (suiteName: String, defaults: UserDefaults) {
        let suiteName = "KoalaTestSuite.PairingSecrets.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        return (suiteName, defaults)
    }

    private func makeCredentials(
        secretByte: UInt8 = 0x5A,
        host: String = "192.0.2.10",
        name: String = "Studio",
        relay: RelayConfiguration? = nil
    ) throws -> PairingCredentials {
        try PairingCredentials(
            secretKey: Data(repeating: secretByte, count: 32),
            host: host,
            port: 47800,
            useTLS: true,
            serverName: name,
            usbAvailable: false,
            usbPort: 47801,
            relayConfiguration: relay
        )
    }

    private func makeRelay() throws -> RelayConfiguration {
        try RelayConfiguration(url: "wss://relay.example.com/koala-relay", token: "relay-token-for-tests")
    }

    private func rawPersistedRecords(_ defaults: UserDefaults) throws -> [[String: Any]] {
        let data = try XCTUnwrap(defaults.data(forKey: hostsKey))
        return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [[String: Any]])
    }

    private func persistedContainsAnySecret(_ defaults: UserDefaults, secrets: [String]) -> Bool {
        guard let data = defaults.data(forKey: hostsKey) else { return false }
        let text = String(decoding: data, as: UTF8.self)
        return secrets.contains { text.localizedCaseInsensitiveContains($0) }
    }

    // MARK: - Service naming

    func testServiceNameDerivationUsesBundleIdentifierOrFallback() {
        XCTAssertEqual(
            PairingSecretServiceNaming.serviceName(bundleIdentifier: "com.example.koala"),
            "com.example.koala.pairing-secrets.v1"
        )
        XCTAssertEqual(
            PairingSecretServiceNaming.serviceName(bundleIdentifier: nil),
            "koala.pairing-secrets.v1"
        )
        XCTAssertEqual(
            PairingSecretServiceNaming.serviceName(bundleIdentifier: "   "),
            "koala.pairing-secrets.v1"
        )
        let store = SystemPairingSecretStore(serviceName: "com.example.koala.pairing-secrets.v1")
        XCTAssertEqual(store.serviceName, "com.example.koala.pairing-secrets.v1")
        XCTAssertEqual(SystemPairingSecretStore.shared.serviceName, SystemPairingSecretStore.shared.serviceName)
        XCTAssertTrue(SystemPairingSecretStore.shared.serviceName.hasSuffix(".pairing-secrets.v1") || SystemPairingSecretStore.shared.serviceName == "koala.pairing-secrets.v1")
    }

    // MARK: - Fresh writes never touch UserDefaults

    func testUpsertStoresSecretOnlyInKeychainAndRemoveDeletesIt() throws {
        let (suiteName, defaults) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let secretStore = InMemoryPairingSecretStore()
        let store = SavedHostStore(defaults: defaults, pairingSecretStore: secretStore)
        let credentials = try makeCredentials()
        let hostID = SavedHostStore.hostIdentifier(for: credentials)

        store.upsert(from: credentials)
        XCTAssertEqual(secretStore.loadSecretHex(forHostIdentifier: hostID), credentials.secretKeyHex)
        XCTAssertFalse(persistedContainsAnySecret(defaults, secrets: [credentials.secretKeyHex]), "新保存记录不得把密钥写入 UserDefaults")
        let raw = try rawPersistedRecords(defaults)
        XCTAssertEqual(raw.count, 1)
        XCTAssertEqual(raw.first?["secretKeyHex"] as? String, "", "UserDefaults 记录保留 secretKeyHex 键但为空字符串，兼容旧版严格解码")
        XCTAssertEqual(store.mostRecentCredentials?.secretKey, credentials.secretKey)

        store.remove(id: hostID)
        XCTAssertNil(secretStore.loadSecretHex(forHostIdentifier: hostID), "删除 Mac 时同时删除其 Keychain 项")
        XCTAssertTrue(store.savedHosts.isEmpty)
        XCTAssertFalse(persistedContainsAnySecret(defaults, secrets: [credentials.secretKeyHex]))
    }

    func testReloadReadsSecretFromKeychainAndIsolatesByDefaults() throws {
        let (suiteName, defaults) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let secretStore = InMemoryPairingSecretStore()
        let store = SavedHostStore(defaults: defaults, pairingSecretStore: secretStore)
        let credentials = try makeCredentials()
        store.upsert(from: credentials)
        let hostID = SavedHostStore.hostIdentifier(for: credentials)

        // 不同 UserDefaults 实例使用不同的默认内存存储。
        let (otherSuite, otherDefaults) = try makeDefaults()
        defer { otherDefaults.removePersistentDomain(forName: otherSuite) }
        let otherDefaultStore = InMemoryPairingSecretStore.isolatedStore(for: otherDefaults)
        XCTAssertNotNil(otherDefaultStore)
        XCTAssertNil(otherDefaultStore.loadSecretHex(forHostIdentifier: hostID))

        let reloaded = SavedHostStore(defaults: defaults, pairingSecretStore: secretStore)
        XCTAssertEqual(reloaded.mostRecentCredentials?.secretKey, credentials.secretKey)
        XCTAssertEqual(reloaded.savedHosts.first?.secretKeyHex, credentials.secretKeyHex)
        XCTAssertFalse(persistedContainsAnySecret(defaults, secrets: [credentials.secretKeyHex]))
    }

    // MARK: - Legacy UserDefaults migration

    func testLegacySecretMigratesToKeychainAndIsRemovedFromUserDefaultsAfterReadBack() throws {
        let (suiteName, defaults) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let credentials = try makeCredentials()
        let hostID = "192.0.2.10:47800"
        let relay = try makeRelay()
        let legacyRecord: [String: Any] = [
            "id": hostID,
            "displayName": credentials.serverName,
            "host": credentials.host,
            "port": credentials.port,
            "useTLS": true,
            "secretKeyHex": credentials.secretKeyHex,
            "lastConnectedTimestamp": 1234.0
        ]
        defaults.set(try JSONSerialization.data(withJSONObject: [legacyRecord]), forKey: hostsKey)
        let relayStore = InMemoryRelayCredentialStore()
        relayStore.saveRelayConfiguration(relay, forHostIdentifier: hostID)
        let secretStore = ControllablePairingSecretStore()

        let store = SavedHostStore(defaults: defaults, relayCredentialStore: relayStore, pairingSecretStore: secretStore)
        XCTAssertEqual(secretStore.secret(for: hostID), credentials.secretKeyHex, "先写入 Keychain")
        XCTAssertEqual(store.mostRecentCredentials?.secretKey, credentials.secretKey)
        XCTAssertEqual(store.mostRecentCredentials?.relayConfiguration, relay)
        XCTAssertFalse(persistedContainsAnySecret(defaults, secrets: [credentials.secretKeyHex]), "读回比对一致后才从 UserDefaults 去掉")
        XCTAssertEqual(try rawPersistedRecords(defaults).first?["secretKeyHex"] as? String, "")
        // 先写后删的顺序。
        XCTAssertEqual(secretStore.saveOrder.first, hostID)
        XCTAssertEqual(store.savedHosts.first?.secretKeyHex, credentials.secretKeyHex)

        // 可重复执行：再次加载结果一致，不重复写入。
        let savesBefore = secretStore.saveCallCount
        let reloaded = SavedHostStore(defaults: defaults, relayCredentialStore: relayStore, pairingSecretStore: secretStore)
        XCTAssertEqual(reloaded.mostRecentCredentials, store.mostRecentCredentials)
        XCTAssertEqual(secretStore.saveCallCount, savesBefore, "幂等：已迁入 Keychain 的记录不再重写")
    }

    func testLegacySecretMigrationFailureKeepsUserDefaultsAndRetriesNextLaunch() throws {
        let (suiteName, defaults) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let credentials = try makeCredentials()
        let hostID = "192.0.2.10:47800"
        let legacyRecord: [String: Any] = [
            "id": hostID,
            "displayName": credentials.serverName,
            "host": credentials.host,
            "port": credentials.port,
            "useTLS": true,
            "secretKeyHex": credentials.secretKeyHex,
            "lastConnectedTimestamp": 1234.0
        ]
        defaults.set(try JSONSerialization.data(withJSONObject: [legacyRecord]), forKey: hostsKey)

        // 1. 写入失败：UserDefaults 原样保留，记录仍可用旧数据。
        let failingSave = ControllablePairingSecretStore()
        failingSave.failSaveForHostIdentifiers = [hostID]
        let failedStore = SavedHostStore(defaults: defaults, pairingSecretStore: failingSave)
        XCTAssertFalse(failingSave.contains(hostID))
        XCTAssertTrue(persistedContainsAnySecret(defaults, secrets: [credentials.secretKeyHex]), "写入失败时保留 UserDefaults 原样")
        XCTAssertEqual(failedStore.mostRecentCredentials?.secretKey, credentials.secretKey)
        XCTAssertEqual(failedStore.savedHosts.first?.secretKeyHex, credentials.secretKeyHex)

        // 2. 写入后回读比对不一致（密钥内容不同）：同样保留 UserDefaults。
        let corruptStore = ControllablePairingSecretStore()
        corruptStore.corruptSaveForHostIdentifiers = [hostID]
        let mismatchStore = SavedHostStore(defaults: defaults, pairingSecretStore: corruptStore)
        XCTAssertNotEqual(corruptStore.secret(for: hostID), credentials.secretKeyHex)
        XCTAssertTrue(persistedContainsAnySecret(defaults, secrets: [credentials.secretKeyHex]), "比对失败时保留 UserDefaults 原样")
        XCTAssertEqual(mismatchStore.mostRecentCredentials?.secretKey, credentials.secretKey)

        // 3. 回读始终失败（load 返回 nil）：视为比对失败，保留 UserDefaults。
        let unreadable = ControllablePairingSecretStore()
        unreadable.failLoadForHostIdentifiers = [hostID]
        let unreadableStore = SavedHostStore(defaults: defaults, pairingSecretStore: unreadable)
        XCTAssertTrue(persistedContainsAnySecret(defaults, secrets: [credentials.secretKeyHex]))
        XCTAssertEqual(unreadableStore.mostRecentCredentials?.secretKey, credentials.secretKey)

        // 4. 下次启动恢复正常：迁移成功，UserDefaults 不再有密钥。
        let healthy = ControllablePairingSecretStore()
        let retried = SavedHostStore(defaults: defaults, pairingSecretStore: healthy)
        XCTAssertEqual(healthy.secret(for: hostID), credentials.secretKeyHex)
        XCTAssertEqual(retried.mostRecentCredentials?.secretKey, credentials.secretKey)
        XCTAssertFalse(persistedContainsAnySecret(defaults, secrets: [credentials.secretKeyHex]))
        XCTAssertEqual(try rawPersistedRecords(defaults).first?["secretKeyHex"] as? String, "")
    }

    func testKeychainTakesPriorityOverLegacyUserDefaultsValueOnRead() throws {
        let (suiteName, defaults) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let credentials = try makeCredentials()
        let hostID = "192.0.2.10:47800"
        let legacyRecord: [String: Any] = [
            "id": hostID,
            "displayName": credentials.serverName,
            "host": credentials.host,
            "port": credentials.port,
            "useTLS": true,
            "secretKeyHex": credentials.secretKeyHex,
            "lastConnectedTimestamp": 1234.0
        ]
        defaults.set(try JSONSerialization.data(withJSONObject: [legacyRecord]), forKey: hostsKey)
        let secretStore = ControllablePairingSecretStore(storage: [hostID: credentials.secretKeyHex])
        let store = SavedHostStore(defaults: defaults, pairingSecretStore: secretStore)
        XCTAssertEqual(store.mostRecentCredentials?.secretKey, credentials.secretKey)
        XCTAssertFalse(persistedContainsAnySecret(defaults, secrets: [credentials.secretKeyHex]))
    }

    // MARK: - Combined migration with T44 loopback identifier migration

    func testLegacyLoopbackIDAndUserDefaultsSecretMigrateTogetherInOrder() throws {
        let (suiteName, defaults) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let loopback = try PairingCredentials(
            secretKey: Data(repeating: 0x2A, count: 32),
            host: "127.0.0.1",
            port: 47800,
            useTLS: false,
            serverName: "Studio",
            usbAvailable: true,
            usbPort: 47801
        )
        let legacyID = "127.0.0.1:47800"
        let newID = SavedHostStore.hostIdentifier(for: loopback)
        XCTAssertTrue(newID.hasPrefix("loopback-"))
        let relay = try makeRelay()
        let legacyRecord: [String: Any] = [
            "id": legacyID,
            "displayName": "Studio",
            "host": "127.0.0.1",
            "port": 47800,
            "useTLS": false,
            "secretKeyHex": loopback.secretKeyHex,
            "lastConnectedTimestamp": 1000.0,
            "usbAvailable": true,
            "usbPort": 47801
        ]
        defaults.set(try JSONSerialization.data(withJSONObject: [legacyRecord]), forKey: hostsKey)
        defaults.set(legacyID, forKey: "Koala.LastActiveHostID.v1")
        let relayStore = InMemoryRelayCredentialStore()
        relayStore.saveRelayConfiguration(relay, forHostIdentifier: legacyID)
        let secretStore = ControllablePairingSecretStore()

        let store = SavedHostStore(defaults: defaults, relayCredentialStore: relayStore, pairingSecretStore: secretStore)
        XCTAssertEqual(store.savedHosts.map(\.id), [newID], "旧回环 id 应迁移为新 id")
        XCTAssertEqual(store.lastActiveHostID, newID)
        XCTAssertEqual(secretStore.secret(for: newID), loopback.secretKeyHex, "密钥应搬到新 id")
        XCTAssertFalse(secretStore.contains(legacyID), "旧 id 的密钥在确认新 id 后删除")
        XCTAssertFalse(secretStore.saveOrder.isEmpty)
        XCTAssertFalse(secretStore.deleteOrder.isEmpty)
        // 顺序：先写新 id，读回确认，再删旧 id。
        XCTAssertEqual(secretStore.saveOrder.first, newID)
        XCTAssertEqual(secretStore.deleteOrder.first, legacyID)
        XCTAssertEqual(secretStore.saveCallCount, 1, "密钥只写一次，不重复写")
        XCTAssertEqual(store.mostRecentCredentials?.secretKey, loopback.secretKey)
        XCTAssertEqual(store.mostRecentCredentials?.relayConfiguration, relay)
        XCTAssertEqual(relayStore.loadRelayConfiguration(forHostIdentifier: newID), relay)
        XCTAssertNil(relayStore.loadRelayConfiguration(forHostIdentifier: legacyID))
        XCTAssertFalse(persistedContainsAnySecret(defaults, secrets: [loopback.secretKeyHex]), "旧 UserDefaults 密钥也应去掉")
        let raw = try rawPersistedRecords(defaults)
        XCTAssertEqual(raw.count, 1)
        XCTAssertEqual(raw.first?["id"] as? String, newID)
        XCTAssertEqual(raw.first?["secretKeyHex"] as? String, "")

        // 幂等：再次加载完全一致。
        let reloaded = SavedHostStore(defaults: defaults, relayCredentialStore: relayStore, pairingSecretStore: secretStore)
        XCTAssertEqual(reloaded.mostRecentCredentials, store.mostRecentCredentials)
        XCTAssertEqual(reloaded.savedHosts.map(\.id), [newID])
        XCTAssertEqual(secretStore.secret(for: newID), loopback.secretKeyHex)
    }

    func testLegacyLoopbackIDMigrationKeepsLegacyRecordWhenSecretMoveFailsAndRetries() throws {
        let (suiteName, defaults) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let loopback = try PairingCredentials(
            secretKey: Data(repeating: 0x2B, count: 32),
            host: "127.0.0.1",
            port: 47800,
            useTLS: false,
            serverName: "Studio",
            usbAvailable: true,
            usbPort: 47801
        )
        let legacyID = "127.0.0.1:47800"
        let newID = SavedHostStore.hostIdentifier(for: loopback)
        let relay = try makeRelay()
        let legacyRecord: [String: Any] = [
            "id": legacyID,
            "displayName": "Studio",
            "host": "127.0.0.1",
            "port": 47800,
            "useTLS": false,
            "secretKeyHex": loopback.secretKeyHex,
            "lastConnectedTimestamp": 1000.0,
            "usbAvailable": true,
            "usbPort": 47801
        ]
        defaults.set(try JSONSerialization.data(withJSONObject: [legacyRecord]), forKey: hostsKey)
        defaults.set(legacyID, forKey: "Koala.LastActiveHostID.v1")
        let relayStore = InMemoryRelayCredentialStore()
        relayStore.saveRelayConfiguration(relay, forHostIdentifier: legacyID)

        let failing = ControllablePairingSecretStore()
        failing.failSaveForHostIdentifiers = [newID]
        let store = SavedHostStore(defaults: defaults, relayCredentialStore: relayStore, pairingSecretStore: failing)
        XCTAssertEqual(store.savedHosts.map(\.id), [legacyID], "密钥搬迁失败时保留旧记录")
        XCTAssertEqual(store.lastActiveHostID, legacyID)
        XCTAssertTrue(persistedContainsAnySecret(defaults, secrets: [loopback.secretKeyHex]), "旧 UserDefaults 密钥原样保留")
        XCTAssertEqual(store.mostRecentCredentials?.secretKey, loopback.secretKey, "仍能用旧数据正常工作")
        XCTAssertEqual(relayStore.loadRelayConfiguration(forHostIdentifier: legacyID), relay, "旧 id 中继配置不能删除")

        // 下次启动恢复正常：密钥和中继配置都迁到新 id。
        let healthy = ControllablePairingSecretStore()
        let retried = SavedHostStore(defaults: defaults, relayCredentialStore: relayStore, pairingSecretStore: healthy)
        XCTAssertEqual(retried.savedHosts.map(\.id), [newID])
        XCTAssertEqual(retried.lastActiveHostID, newID)
        XCTAssertEqual(healthy.secret(for: newID), loopback.secretKeyHex)
        XCTAssertFalse(healthy.contains(legacyID))
        XCTAssertEqual(retried.mostRecentCredentials?.secretKey, loopback.secretKey)
        XCTAssertEqual(retried.mostRecentCredentials?.relayConfiguration, relay)
        XCTAssertNil(relayStore.loadRelayConfiguration(forHostIdentifier: legacyID))
        XCTAssertFalse(persistedContainsAnySecret(defaults, secrets: [loopback.secretKeyHex]))
    }

    func testAlreadyMigratedLoopbackRecordWithSecretInKeychainOnlyLoadsWithoutUserDefaultsSecret() throws {
        let (suiteName, defaults) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let loopback = try PairingCredentials(
            secretKey: Data(repeating: 0x3C, count: 32),
            host: "127.0.0.1",
            port: 47800,
            useTLS: false,
            serverName: "Studio",
            usbAvailable: true,
            usbPort: 47801
        )
        let newID = SavedHostStore.hostIdentifier(for: loopback)
        let secretStore = InMemoryPairingSecretStore()
        secretStore.saveSecretHex(loopback.secretKeyHex, forHostIdentifier: newID)
        let keylessRecord: [String: Any] = [
            "id": newID,
            "displayName": "Studio",
            "host": "127.0.0.1",
            "port": 47800,
            "useTLS": false,
            "lastConnectedTimestamp": 2000.0,
            "usbAvailable": true,
            "usbPort": 47801
        ]
        defaults.set(try JSONSerialization.data(withJSONObject: [keylessRecord]), forKey: hostsKey)

        let store = SavedHostStore(defaults: defaults, pairingSecretStore: secretStore)
        XCTAssertEqual(store.savedHosts.first?.secretKeyHex, loopback.secretKeyHex)
        XCTAssertEqual(store.mostRecentCredentials?.secretKey, loopback.secretKey)
    }

    func testMergedLegacyLoopbackRecordMovesSecretToExistingNewRecordAndDeletesOld() throws {
        let (suiteName, defaults) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let loopback = try PairingCredentials(
            secretKey: Data(repeating: 0x4D, count: 32),
            host: "127.0.0.1",
            port: 47800,
            useTLS: false,
            serverName: "Studio",
            usbAvailable: true,
            usbPort: 47801
        )
        let legacyID = "127.0.0.1:47800"
        let newID = SavedHostStore.hostIdentifier(for: loopback)
        let secretStore = ControllablePairingSecretStore(storage: [legacyID: loopback.secretKeyHex])
        let freshRecord: [String: Any] = [
            "id": newID,
            "displayName": "Studio",
            "host": "127.0.0.1",
            "port": 47800,
            "useTLS": false,
            "lastConnectedTimestamp": 3000.0,
            "usbAvailable": true,
            "usbPort": 47801
        ]
        let legacyRecord: [String: Any] = [
            "id": legacyID,
            "displayName": "Studio Old",
            "host": "127.0.0.1",
            "port": 47800,
            "useTLS": false,
            "secretKeyHex": loopback.secretKeyHex,
            "lastConnectedTimestamp": 1000.0,
            "usbAvailable": true,
            "usbPort": 47801
        ]
        defaults.set(try JSONSerialization.data(withJSONObject: [freshRecord, legacyRecord]), forKey: hostsKey)

        let store = SavedHostStore(defaults: defaults, pairingSecretStore: secretStore)
        XCTAssertEqual(store.savedHosts.map(\.id), [newID], "合并后只保留新 id 记录")
        XCTAssertEqual(store.mostRecentCredentials?.secretKey, loopback.secretKey)
        XCTAssertEqual(secretStore.secret(for: newID), loopback.secretKeyHex)
        XCTAssertFalse(secretStore.contains(legacyID), "旧 id 密钥在确认新 id 后删除")
        XCTAssertFalse(persistedContainsAnySecret(defaults, secrets: [loopback.secretKeyHex]))
    }

    // MARK: - Upsert failure fallback

    func testUpsertFallsBackToUserDefaultsWhenKeychainWriteFailsAndMigratesLater() throws {
        let (suiteName, defaults) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let credentials = try makeCredentials()
        let hostID = SavedHostStore.hostIdentifier(for: credentials)
        let failing = ControllablePairingSecretStore()
        failing.failSaveForHostIdentifiers = [hostID]
        let store = SavedHostStore(defaults: defaults, pairingSecretStore: failing)
        store.upsert(from: credentials)
        XCTAssertTrue(persistedContainsAnySecret(defaults, secrets: [credentials.secretKeyHex]), "Keychain 失败时配对不能丢")
        XCTAssertEqual(store.mostRecentCredentials?.secretKey, credentials.secretKey)

        // 下次启动 Keychain 恢复：从 UserDefaults 迁入并清理。
        let healthy = ControllablePairingSecretStore()
        let reloaded = SavedHostStore(defaults: defaults, pairingSecretStore: healthy)
        XCTAssertEqual(healthy.secret(for: hostID), credentials.secretKeyHex)
        XCTAssertEqual(reloaded.mostRecentCredentials?.secretKey, credentials.secretKey)
        XCTAssertFalse(persistedContainsAnySecret(defaults, secrets: [credentials.secretKeyHex]))
    }

    // MARK: - Downgrade compatibility

    /// 旧版本 SavedMacHost 的严格编码格式：`secretKeyHex` 为必填键，缺键会导致整个数组解码失败。
    private struct LegacyStrictSavedMacHost: Decodable {
        let id: String
        let displayName: String
        let host: String
        let port: UInt16
        let useTLS: Bool
        let secretKeyHex: String
        let lastConnectedTimestamp: TimeInterval

        private enum CodingKeys: String, CodingKey {
            case id, displayName, host, port, useTLS, secretKeyHex, lastConnectedTimestamp
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            self.id = try container.decode(String.self, forKey: .id)
            self.displayName = try container.decode(String.self, forKey: .displayName)
            self.host = try container.decode(String.self, forKey: .host)
            self.port = try container.decode(UInt16.self, forKey: .port)
            self.useTLS = try container.decode(Bool.self, forKey: .useTLS)
            self.secretKeyHex = try container.decode(String.self, forKey: .secretKeyHex)
            self.lastConnectedTimestamp = try container.decode(TimeInterval.self, forKey: .lastConnectedTimestamp)
        }
    }

    func testPersistedJSONStillDecodesWithLegacyStrictDecoderRequiringSecretKeyHex() throws {
        let (suiteName, defaults) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let secretStore = InMemoryPairingSecretStore()
        let store = SavedHostStore(defaults: defaults, pairingSecretStore: secretStore)
        let lan = try makeCredentials()
        let loopback = try PairingCredentials(
            secretKey: Data(repeating: 0x6B, count: 32),
            host: "127.0.0.1",
            port: 47800,
            useTLS: false,
            serverName: "USB Mac",
            usbAvailable: true,
            usbPort: 47801
        )
        store.upsert(from: lan)
        store.upsert(from: loopback)

        // 两种记录都只把密钥存进 Keychain，UserDefaults 里 secretKeyHex 为空字符串。
        let rawBefore = try rawPersistedRecords(defaults)
        XCTAssertEqual(rawBefore.count, 2)
        for record in rawBefore {
            XCTAssertTrue(record.keys.contains("secretKeyHex"), "新版写出的记录必须包含 secretKeyHex 键")
            XCTAssertEqual(record["secretKeyHex"] as? String, "")
            XCTAssertEqual(record["id"] is String, true)
            XCTAssertEqual(record["host"] is String, true)
            XCTAssertEqual(record["port"] != nil, true)
            XCTAssertEqual(record["useTLS"] != nil, true)
        }

        var keysSeen = Set<String>()
        for record in rawBefore {
            for key in record.keys { keysSeen.insert(key) }
        }
        XCTAssertTrue(keysSeen.isSuperset(of: [
            "id", "displayName", "host", "port", "useTLS", "secretKeyHex", "lastConnectedTimestamp"
        ]))

        // 旧版严格解码（secretKeyHex 必填）必须能成功解码新版写出的整个数组。
        let persistedData = try XCTUnwrap(defaults.data(forKey: hostsKey))
        let legacyDecoded = try JSONDecoder().decode([LegacyStrictSavedMacHost].self, from: persistedData)
        XCTAssertEqual(legacyDecoded.count, 2)
        XCTAssertEqual(Set(legacyDecoded.map(\.id)), Set(store.savedHosts.map(\.id)))
        XCTAssertTrue(legacyDecoded.allSatisfy { $0.secretKeyHex.isEmpty }, "旧版读到的密钥为空字符串，不会暴露密钥，也不会解码失败")

        // 迁移过 UserDefaults 密钥的记录同样保留空字符串键。
        let loopbackID = SavedHostStore.hostIdentifier(for: loopback)
        let legacyRecord: [String: Any] = [
            "id": loopbackID,
            "displayName": "USB Mac",
            "host": "127.0.0.1",
            "port": 47800,
            "useTLS": false,
            "secretKeyHex": loopback.secretKeyHex,
            "lastConnectedTimestamp": 500.0
        ]
        defaults.set(try JSONSerialization.data(withJSONObject: [legacyRecord]), forKey: hostsKey)
        _ = SavedHostStore(defaults: defaults, pairingSecretStore: InMemoryPairingSecretStore())
        let migratedData = try XCTUnwrap(defaults.data(forKey: hostsKey))
        let migratedLegacyDecoded = try JSONDecoder().decode([LegacyStrictSavedMacHost].self, from: migratedData)
        XCTAssertEqual(migratedLegacyDecoded.count, 1)
        XCTAssertEqual(migratedLegacyDecoded.first?.id, loopbackID)
        XCTAssertEqual(migratedLegacyDecoded.first?.secretKeyHex, "")
    }

    // MARK: - Failed migration prefers UserDefaults copy over stale Keychain value

    func testWhenKeychainWriteFailsLoadUsesUserDefaultsSecretNotStaleKeychainValue() throws {
        let (suiteName, defaults) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let staleKey = String(repeating: "11", count: 32)
        let newCredentials = try makeCredentials(secretByte: 0x7C, host: "mac.example.net")
        let hostID = "mac.example.net:47800"
        XCTAssertEqual(SavedHostStore.hostIdentifier(for: newCredentials), hostID)

        // Keychain 里已有同一 id 的旧密钥（例如上次部分写入的过期值），UserDefaults 里是新密钥。
        let secretStore = ControllablePairingSecretStore(storage: [hostID: staleKey])
        secretStore.failSaveForHostIdentifiers = [hostID]
        let legacyRecord: [String: Any] = [
            "id": hostID,
            "displayName": newCredentials.serverName,
            "host": newCredentials.host,
            "port": newCredentials.port,
            "useTLS": true,
            "secretKeyHex": newCredentials.secretKeyHex,
            "lastConnectedTimestamp": 1234.0
        ]
        defaults.set(try JSONSerialization.data(withJSONObject: [legacyRecord]), forKey: hostsKey)

        let store = SavedHostStore(defaults: defaults, pairingSecretStore: secretStore)
        XCTAssertEqual(secretStore.secret(for: hostID), staleKey, "写入失败后 Keychain 里仍是旧值")
        XCTAssertEqual(store.savedHosts.first?.secretKeyHex, newCredentials.secretKeyHex, "加载应使用 UserDefaults 的新密钥")
        XCTAssertEqual(store.mostRecentCredentials?.secretKey, newCredentials.secretKey)
        XCTAssertTrue(persistedContainsAnySecret(defaults, secrets: [newCredentials.secretKeyHex]), "UserDefaults 新密钥原样保留")
        XCTAssertFalse(persistedContainsAnySecret(defaults, secrets: [staleKey]))

        // 下次启动 Keychain 恢复：新密钥覆盖旧值，UserDefaults 清空为 ""。
        secretStore.failSaveForHostIdentifiers = []
        let reloaded = SavedHostStore(defaults: defaults, pairingSecretStore: secretStore)
        XCTAssertEqual(reloaded.savedHosts.first?.secretKeyHex, newCredentials.secretKeyHex)
        XCTAssertEqual(secretStore.secret(for: hostID), newCredentials.secretKeyHex)
        XCTAssertEqual(try rawPersistedRecords(defaults).first?["secretKeyHex"] as? String, "")
    }
}
