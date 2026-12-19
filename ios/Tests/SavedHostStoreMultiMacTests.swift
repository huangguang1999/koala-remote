import XCTest
import KoalaShared
@testable import Koala

private final class FailingRelayCredentialStore: RelayCredentialStore, @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String: RelayConfiguration]
    var failSaveForHostIdentifiers: Set<String> = []

    init(storage: [String: RelayConfiguration] = [:]) {
        self.storage = storage
    }

    func loadRelayConfiguration(forHostIdentifier hostIdentifier: String) -> RelayConfiguration? {
        lock.lock()
        defer { lock.unlock() }
        return storage[hostIdentifier]
    }

    func saveRelayConfiguration(_ configuration: RelayConfiguration?, forHostIdentifier hostIdentifier: String) {
        lock.lock()
        defer { lock.unlock() }
        if failSaveForHostIdentifiers.contains(hostIdentifier) { return }
        if let configuration {
            storage[hostIdentifier] = configuration
        } else {
            storage.removeValue(forKey: hostIdentifier)
        }
    }

    func deleteRelayConfiguration(forHostIdentifier hostIdentifier: String) {
        lock.lock()
        defer { lock.unlock() }
        storage.removeValue(forKey: hostIdentifier)
    }

    func contains(_ hostIdentifier: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return storage[hostIdentifier] != nil
    }
}

@MainActor
final class SavedHostStoreMultiMacTests: XCTestCase {
    private func makeLoopbackCredentials(
        secretByte: UInt8,
        name: String,
        relay: RelayConfiguration? = nil,
        usbPort: UInt16 = 47801
    ) throws -> PairingCredentials {
        try PairingCredentials(
            secretKey: Data(repeating: secretByte, count: 32),
            host: "127.0.0.1",
            port: 47800,
            useTLS: false,
            serverName: name,
            usbAvailable: true,
            usbPort: usbPort,
            relayConfiguration: relay
        )
    }

    private func makeRelay() throws -> RelayConfiguration {
        try RelayConfiguration(url: "wss://relay.example.com/koala-relay", token: nil)
    }

    func testTwoLoopbackMacsWithDifferentKeysCoexistAndMigrateFromLegacyID() async throws {
        let suiteName = "KoalaTestSuite.MultiMacStore.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let relayStore = InMemoryRelayCredentialStore()
        let relay = try makeRelay()
        let studio = try makeLoopbackCredentials(secretByte: 0x0A, name: "Mac Studio")
        let macBook = try makeLoopbackCredentials(secretByte: 0x0B, name: "MacBook Pro")

        // 模拟旧版本：Studio 记录 id 为旧的 127.0.0.1:47800，并带中继配置与 lastKnownMacState。
        let legacyID = "127.0.0.1:47800"
        let legacyState = LastKnownMacState(reason: .systemSleep, timestamp: 1234)
        let legacyHost = SavedMacHost(
            id: legacyID,
            displayName: studio.serverName,
            host: studio.host,
            port: studio.port,
            useTLS: false,
            secretKeyHex: studio.secretKeyHex,
            lastConnectedTimestamp: 1000,
            usbAvailable: true,
            usbPort: studio.usbPort,
            lastKnownMacState: legacyState
        )
        defaults.set(try JSONEncoder().encode([legacyHost]), forKey: "Koala.SavedMacHosts.v1")
        defaults.set(legacyID, forKey: "Koala.LastActiveHostID.v1")
        relayStore.saveRelayConfiguration(relay, forHostIdentifier: legacyID)

        let store = SavedHostStore(defaults: defaults, relayCredentialStore: relayStore)
        let migratedStudio = try XCTUnwrap(store.savedHosts.first)
        let expectedStudioID = SavedHostStore.hostIdentifier(for: studio)
        XCTAssertTrue(expectedStudioID.hasPrefix("loopback-"))
        XCTAssertEqual(expectedStudioID.count, "loopback-".count + 16)
        XCTAssertEqual(migratedStudio.id, expectedStudioID, "旧 id 应迁移为按密钥派生的新 id")
        XCTAssertEqual(migratedStudio.relayConfiguration, relay, "迁移后中继配置应保留")
        XCTAssertEqual(migratedStudio.lastKnownMacState, legacyState, "迁移后 lastKnownMacState 应保留")
        XCTAssertEqual(store.lastActiveHostID, expectedStudioID, "lastActiveHostID 应同步改为新 id")
        XCTAssertNil(relayStore.loadRelayConfiguration(forHostIdentifier: legacyID), "旧 id 中继配置应在确认新 id 后删除")
        XCTAssertEqual(relayStore.loadRelayConfiguration(forHostIdentifier: expectedStudioID), relay)

        // 现在配对第二台回环 Mac：两台共存，不互相覆盖。
        try await Task.sleep(nanoseconds: 20_000_000)
        store.upsert(from: macBook)
        XCTAssertEqual(store.savedHosts.count, 2)
        XCTAssertEqual(Set(store.savedHosts.map(\.id)).count, 2)
        let expectedBookID = SavedHostStore.hostIdentifier(for: macBook)
        XCTAssertNotEqual(expectedBookID, expectedStudioID)
        XCTAssertEqual(store.mostRecentCredentials?.secretKey, macBook.secretKey)
        let stillStudio = try XCTUnwrap(store.savedHosts.first { $0.id == expectedStudioID })
        XCTAssertEqual(stillStudio.displayName, "Mac Studio")
        XCTAssertEqual(stillStudio.relayConfiguration, relay)

        // 切换列表显示两台，当前是刚配对的 MacBook。
        let rows = MacSwitcherPresentation.rows(
            hosts: store.savedHosts,
            currentHostID: MacSwitcherPresentation.currentHostID(
                activeCredentials: try store.mostRecentCredentials,
                lastActiveHostID: store.lastActiveHostID
            ),
            activeConnectionPath: .usb,
            isConnected: false,
            switchingHostID: nil,
            now: Date()
        )
        XCTAssertEqual(rows.count, 2)
        XCTAssertEqual(rows.map(\.title), ["MacBook Pro", "Mac Studio"])
        XCTAssertTrue(rows[0].isCurrent)
        XCTAssertFalse(rows[1].isCurrent)
        XCTAssertTrue(rows[1].detail.hasPrefix("上次连接 · "))

        // 同一把密钥重新配对：原地更新，不新增重复记录。
        var renewed = studio
        renewed.serverName = "Studio 改名"
        store.upsert(from: renewed)
        XCTAssertEqual(store.savedHosts.count, 2)
        XCTAssertEqual(store.savedHosts.first?.id, expectedStudioID)
        XCTAssertEqual(store.savedHosts.first?.displayName, "Studio 改名")
        XCTAssertEqual(store.savedHosts.first?.relayConfiguration, relay, "同密钥重配对保留中继配置")
    }

    func testMigrationIsIdempotentAndNonLoopbackIDUnchanged() throws {
        let suiteName = "KoalaTestSuite.MultiMacMigrationIdempotent.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let relayStore = InMemoryRelayCredentialStore()
        let relay = try makeRelay()
        let studio = try makeLoopbackCredentials(secretByte: 0x1A, name: "Studio")
        let legacyID = "127.0.0.1:47800"
        let legacyHost = SavedMacHost(
            id: legacyID, displayName: "Studio", host: "127.0.0.1", port: 47800,
            useTLS: false, secretKeyHex: studio.secretKeyHex, lastConnectedTimestamp: 100,
            usbAvailable: true, usbPort: studio.usbPort
        )
        let lanCredentials = try PairingCredentials(
            secretKey: Data(repeating: 0x1B, count: 32),
            host: "198.51.100.50", port: 47800, useTLS: true, serverName: "LAN Mac"
        )
        let lanHost = SavedMacHost(
            id: "198.51.100.50:47800", displayName: "LAN Mac", host: "198.51.100.50", port: 47800,
            useTLS: true, secretKeyHex: lanCredentials.secretKeyHex, lastConnectedTimestamp: 200,
            usbAvailable: false, usbPort: 47801
        )
        defaults.set(try JSONEncoder().encode([legacyHost, lanHost]), forKey: "Koala.SavedMacHosts.v1")
        relayStore.saveRelayConfiguration(relay, forHostIdentifier: legacyID)

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let first = SavedHostStore(defaults: defaults, relayCredentialStore: relayStore)
        let firstSnapshot = try encoder.encode(first.savedHosts.map { host -> [String: String] in
            ["id": host.id, "displayName": host.displayName, "host": host.host, "key": host.secretKeyHex]
        })
        let second = SavedHostStore(defaults: defaults, relayCredentialStore: relayStore)
        let secondSnapshot = try encoder.encode(second.savedHosts.map { host -> [String: String] in
            ["id": host.id, "displayName": host.displayName, "host": host.host, "key": host.secretKeyHex]
        })
        XCTAssertEqual(firstSnapshot, secondSnapshot, "迁移第二次加载结果必须完全一致")
        XCTAssertEqual(second.savedHosts.count, 2)
        XCTAssertEqual(relayStore.loadRelayConfiguration(forHostIdentifier: SavedHostStore.hostIdentifier(for: studio)), relay)
        XCTAssertNil(relayStore.loadRelayConfiguration(forHostIdentifier: legacyID))

        let lanRecord = try XCTUnwrap(second.savedHosts.first { $0.host == "198.51.100.50" })
        XCTAssertEqual(lanRecord.id, "198.51.100.50:47800", "非回环地址 id 保持 host:port")
        XCTAssertEqual(SavedHostStore.hostIdentifier(for: lanCredentials), "198.51.100.50:47800")
        XCTAssertEqual(SavedHostStore.hostIdentifier(for: studio), SavedHostStore.hostIdentifier(for: studio))
        XCTAssertNotEqual(SavedHostStore.hostIdentifier(for: studio), legacyID)
        XCTAssertNotEqual(SavedHostStore.hostIdentifier(for: studio), SavedHostStore.hostIdentifier(for: lanCredentials))
        // 不同密钥得到不同 id；同一密钥不同端口仍绑定密钥。
        let otherKey = try makeLoopbackCredentials(secretByte: 0x1C, name: "Other")
        XCTAssertNotEqual(SavedHostStore.hostIdentifier(for: studio), SavedHostStore.hostIdentifier(for: otherKey))
        // id 字符串不含原始密钥十六进制片段（按 8 位分组抽查）。
        let keyHex = studio.secretKeyHex.lowercased()
        for offset in stride(from: 0, to: keyHex.count - 8, by: 8) {
            let start = keyHex.index(keyHex.startIndex, offsetBy: offset)
            let chunk = String(keyHex[start..<keyHex.index(start, offsetBy: 8)])
            XCTAssertFalse(SavedHostStore.hostIdentifier(for: studio).contains(chunk))
        }
    }

    func testMigrationFailureKeepsLegacyRecordAndRetriesNextLaunch() throws {
        let suiteName = "KoalaTestSuite.MultiMacMigrationFailure.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let relay = try makeRelay()
        let studio = try makeLoopbackCredentials(secretByte: 0x2A, name: "Studio")
        let legacyID = "127.0.0.1:47800"
        let expectedID = SavedHostStore.hostIdentifier(for: studio)
        let legacyHost = SavedMacHost(
            id: legacyID, displayName: "Studio", host: "127.0.0.1", port: 47800,
            useTLS: false, secretKeyHex: studio.secretKeyHex, lastConnectedTimestamp: 100,
            usbAvailable: true, usbPort: studio.usbPort
        )
        defaults.set(try JSONEncoder().encode([legacyHost]), forKey: "Koala.SavedMacHosts.v1")
        defaults.set(legacyID, forKey: "Koala.LastActiveHostID.v1")

        let failingStore = FailingRelayCredentialStore(storage: [legacyID: relay])
        failingStore.failSaveForHostIdentifiers = [expectedID]
        let store = SavedHostStore(defaults: defaults, relayCredentialStore: failingStore)
        XCTAssertEqual(store.savedHosts.count, 1)
        XCTAssertEqual(store.savedHosts.first?.id, legacyID, "新 id 写入失败时保留旧记录")
        XCTAssertEqual(store.lastActiveHostID, legacyID)
        XCTAssertTrue(failingStore.contains(legacyID), "旧 id 中继配置不能删除")
        XCTAssertFalse(failingStore.contains(expectedID))

        // 下次启动恢复正常：迁移成功。
        let healthy = InMemoryRelayCredentialStore()
        healthy.saveRelayConfiguration(relay, forHostIdentifier: legacyID)
        let retried = SavedHostStore(defaults: defaults, relayCredentialStore: healthy)
        XCTAssertEqual(retried.savedHosts.first?.id, expectedID)
        XCTAssertEqual(retried.savedHosts.first?.relayConfiguration, relay)
        XCTAssertEqual(retried.lastActiveHostID, expectedID)
        XCTAssertNil(healthy.loadRelayConfiguration(forHostIdentifier: legacyID))
    }

    func testNamelessDisplayFallbackNeverExposesLoopbackID() throws {
        let studio = try makeLoopbackCredentials(secretByte: 0x4A, name: "")
        let book = try makeLoopbackCredentials(secretByte: 0x4B, name: "  ")
        let lan = try PairingCredentials(
            secretKey: Data(repeating: 0x4C, count: 32),
            host: "198.51.100.60", port: 47800, useTLS: true, serverName: ""
        )
        let hostA = SavedMacHost(
            id: SavedHostStore.hostIdentifier(for: studio), displayName: "", host: "127.0.0.1", port: 47800,
            useTLS: false, secretKeyHex: studio.secretKeyHex, lastConnectedTimestamp: 300, usbAvailable: true
        )
        let hostB = SavedMacHost(
            id: SavedHostStore.hostIdentifier(for: book), displayName: "  ", host: "127.0.0.1", port: 47800,
            useTLS: false, secretKeyHex: book.secretKeyHex, lastConnectedTimestamp: 200, usbAvailable: true
        )
        let hostLAN = SavedMacHost(
            id: "198.51.100.60:47800", displayName: "", host: "198.51.100.60", port: 47800,
            useTLS: true, secretKeyHex: lan.secretKeyHex, lastConnectedTimestamp: 100
        )

        let rows = MacSwitcherPresentation.rows(
            hosts: [hostA, hostB, hostLAN], currentHostID: hostA.id, activeConnectionPath: .usb,
            isConnected: true, switchingHostID: nil
        )
        XCTAssertEqual(rows.map(\.title), ["Mac（USB）1", "Mac（USB）2", "198.51.100.60:47800"])
        for row in rows {
            XCTAssertFalse(row.title.contains("loopback-"))
            XCTAssertFalse(row.accessibilityLabel.contains("loopback-"))
            XCTAssertFalse(row.accessibilityIdentifier.contains("loopback-") && row.accessibilityIdentifier != "macSwitcher_\(row.id)")
            XCTAssertTrue(row.accessibilityIdentifier.hasPrefix("macSwitcher_"))
        }

        // 只有一台无名回环 Mac 时不加序号。
        XCTAssertEqual(SavedHostStore.displayName(for: hostA, among: [hostA]), "Mac（USB）")
        // 有名字的回环 Mac 保持原名。
        var named = hostA
        named.displayName = "Mac Studio"
        XCTAssertEqual(SavedHostStore.displayName(for: named, among: [named, hostB]), "Mac Studio")
    }

    func testSameLoopbackKeyRepairedInPlaceAndRelayLookupsUseDerivedID() throws {
        let suiteName = "KoalaTestSuite.MultiMacLookups.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let relayStore = InMemoryRelayCredentialStore()
        let studio = try makeLoopbackCredentials(secretByte: 0x3A, name: "Studio")
        let book = try makeLoopbackCredentials(secretByte: 0x3B, name: "MacBook")
        let store = SavedHostStore(defaults: defaults, relayCredentialStore: relayStore)
        store.upsert(from: studio)
        store.upsert(from: studio)
        XCTAssertEqual(store.savedHosts.count, 1, "同一把回环密钥重配对不能新增重复记录")

        store.upsert(from: book)
        let studioID = SavedHostStore.hostIdentifier(for: studio)
        let bookID = SavedHostStore.hostIdentifier(for: book)
        let configuration = try makeRelay()
        store.updateRelayConfiguration(configuration, forHostID: studioID, matchingSecretKey: studio.secretKey)
        XCTAssertEqual(relayStore.loadRelayConfiguration(forHostIdentifier: studioID), configuration)
        XCTAssertNil(relayStore.loadRelayConfiguration(forHostIdentifier: bookID))

        let state = store.recordLastKnownMacState(reason: .systemSleep, at: 777, for: studio)
        XCTAssertEqual(store.lastKnownMacState(for: studio), state)
        XCTAssertNil(store.lastKnownMacState(for: book))
        store.clearLastKnownMacState(for: studio)
        XCTAssertNil(store.lastKnownMacState(for: studio))

        store.remove(id: studioID)
        XCTAssertEqual(store.savedHosts.map(\.id), [bookID])
    }
}
