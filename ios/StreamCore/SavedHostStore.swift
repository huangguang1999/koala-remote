import Foundation
import Network
import Combine
import KoalaShared

public struct SavedMacHost: Codable, Identifiable, Equatable, Sendable {
    public var id: String
    public var displayName: String
    public var host: String
    public var port: UInt16
    public var useTLS: Bool
    public var secretKeyHex: String
    public var lastConnectedTimestamp: TimeInterval
    public var usbAvailable: Bool
    public var usbPort: UInt16
    /// 自部署中继配置仅驻留内存与系统 Keychain，不写入 `UserDefaults` 的 `CodingKeys`。
    public var relayConfiguration: RelayConfiguration?
    public var lastKnownMacState: LastKnownMacState?

    public init(
        id: String? = nil,
        displayName: String,
        host: String,
        port: UInt16,
        useTLS: Bool,
        secretKeyHex: String,
        lastConnectedTimestamp: TimeInterval = Date().timeIntervalSince1970,
        usbAvailable: Bool = false,
        usbPort: UInt16 = ProtocolConstants.defaultUSBDevicePort,
        relayConfiguration: RelayConfiguration? = nil,
        lastKnownMacState: LastKnownMacState? = nil
    ) {
        let resolvedID = id ?? SavedHostStore.hostIdentifier(
            host: host,
            port: port,
            secretKeyHex: secretKeyHex
        )
        self.id = resolvedID
        self.displayName = displayName
        self.host = host
        self.port = port
        self.useTLS = useTLS
        self.secretKeyHex = secretKeyHex
        self.lastConnectedTimestamp = lastConnectedTimestamp
        self.usbAvailable = usbAvailable
        self.usbPort = usbPort
        self.relayConfiguration = relayConfiguration
        self.lastKnownMacState = lastKnownMacState
    }

    private enum CodingKeys: String, CodingKey {
        case id
        case displayName
        case host
        case port
        case useTLS
        case secretKeyHex
        case lastConnectedTimestamp
        case usbAvailable
        case usbPort
        case lastKnownMacState
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try container.decode(String.self, forKey: .id)
        self.displayName = try container.decode(String.self, forKey: .displayName)
        self.host = try container.decode(String.self, forKey: .host)
        self.port = try container.decode(UInt16.self, forKey: .port)
        self.useTLS = try container.decode(Bool.self, forKey: .useTLS)
        self.secretKeyHex = try container.decodeIfPresent(String.self, forKey: .secretKeyHex) ?? ""
        self.lastConnectedTimestamp = try container.decode(TimeInterval.self, forKey: .lastConnectedTimestamp)
        self.usbAvailable = try container.decodeIfPresent(Bool.self, forKey: .usbAvailable) ?? false
        self.usbPort = try container.decodeIfPresent(UInt16.self, forKey: .usbPort) ?? ProtocolConstants.defaultUSBDevicePort
        self.lastKnownMacState = try container.decodeIfPresent(LastKnownMacState.self, forKey: .lastKnownMacState)
        self.relayConfiguration = nil
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(displayName, forKey: .displayName)
        try container.encode(host, forKey: .host)
        try container.encode(port, forKey: .port)
        try container.encode(useTLS, forKey: .useTLS)
        // 始终写入 secretKeyHex 键（已迁入 Keychain 的记录写空字符串），
        // 保持与旧版本严格解码兼容：旧版把该键当必填，省略会导致整个数组解码失败、已保存的 Mac 全部消失。
        try container.encode(secretKeyHex, forKey: .secretKeyHex)
        try container.encode(lastConnectedTimestamp, forKey: .lastConnectedTimestamp)
        try container.encode(usbAvailable, forKey: .usbAvailable)
        try container.encode(usbPort, forKey: .usbPort)
        try container.encodeIfPresent(lastKnownMacState, forKey: .lastKnownMacState)
    }

    public func toPairingCredentials() throws -> PairingCredentials {
        guard let keyData = Data(hexEncoded: secretKeyHex) else {
            throw PairingSecurityError.invalidPairingString(.savedKeyCorrupted)
        }
        return try PairingCredentials(
            secretKey: keyData,
            host: host,
            port: port,
            useTLS: useTLS,
            serverName: displayName,
            usbAvailable: usbAvailable,
            usbPort: usbPort,
            relayConfiguration: relayConfiguration
        )
    }
}

@MainActor
public final class SavedHostStore: ObservableObject {
    private let defaults: UserDefaults
    public let relayCredentialStore: RelayCredentialStore
    private let hostsKey = "Koala.SavedMacHosts.v1"
    private let lastActiveIDKey = "Koala.LastActiveHostID.v1"
    private let usbAutoListenKey = "Koala.USBAutoListen.v1"
    public let pairingSecretStore: PairingSecretStore
    /// 密钥尚未迁入 Keychain（写入或回读比对失败）而暂时仍保留在 `UserDefaults` 中的记录 id。
    private var legacyKeyHostIDs: Set<String> = []

    @Published public private(set) var savedHosts: [SavedMacHost] = []
    @Published public var lastActiveHostID: String? {
        didSet {
            defaults.set(lastActiveHostID, forKey: lastActiveIDKey)
        }
    }
    @Published public var isUSBAutoListenEnabled: Bool {
        didSet {
            defaults.set(isUSBAutoListenEnabled, forKey: usbAutoListenKey)
        }
    }

    public init(
        defaults: UserDefaults = .standard,
        relayCredentialStore: RelayCredentialStore? = nil,
        pairingSecretStore: PairingSecretStore? = nil
    ) {
        self.defaults = defaults
        if let explicitRelayStore = relayCredentialStore {
            self.relayCredentialStore = explicitRelayStore
        } else if defaults === UserDefaults.standard {
            self.relayCredentialStore = SystemRelayKeychainStore.shared
        } else {
            self.relayCredentialStore = InMemoryRelayCredentialStore()
        }
        if let explicitSecretStore = pairingSecretStore {
            self.pairingSecretStore = explicitSecretStore
        } else if defaults === UserDefaults.standard {
            self.pairingSecretStore = SystemPairingSecretStore.shared
        } else {
            self.pairingSecretStore = InMemoryPairingSecretStore.isolatedStore(for: defaults)
        }
        self.lastActiveHostID = defaults.string(forKey: lastActiveIDKey)
        if defaults.object(forKey: usbAutoListenKey) == nil {
            self.isUSBAutoListenEnabled = true
        } else {
            self.isUSBAutoListenEnabled = defaults.bool(forKey: usbAutoListenKey)
        }
        load()
    }

    public func load() {
        legacyKeyHostIDs = []
        guard let raw = defaults.data(forKey: hostsKey),
              let decoded = try? JSONDecoder().decode([SavedMacHost].self, from: raw) else {
            savedHosts = []
            return
        }
        let (idMigrated, loopbackChanged) = migrateLegacyLoopbackIdentifiers(decoded)
        let (keyMigrated, secretsChanged) = migrateLegacySecretsToKeychain(idMigrated)
        let hydrated = keyMigrated.map { host -> SavedMacHost in
            var copy = host
            if legacyKeyHostIDs.contains(host.id) {
                // 本次写入 Keychain 或读回比对失败：以记录自带的 UserDefaults 密钥为准，
                // 不采用 Keychain 里可能过期的那份。
            } else {
                // 读取优先 Keychain；Keychain 里没有时保留记录自带的密钥（如有）。
                let storedSecret = pairingSecretStore.loadSecretHex(forHostIdentifier: host.id)
                if let storedSecret, !storedSecret.isEmpty {
                    copy.secretKeyHex = storedSecret
                }
            }
            copy.relayConfiguration = relayCredentialStore.loadRelayConfiguration(forHostIdentifier: host.id)
            return copy
        }
        if loopbackChanged || secretsChanged {
            persist(keyMigrated)
        }
        savedHosts = hydrated.sorted { $0.lastConnectedTimestamp > $1.lastConnectedTimestamp }
    }

    /// 确保 `pairingSecretStore` 中 `id` 对应的密钥等于 `secretHex`：写入后读回逐字节比对。
    /// 已一致时直接返回 `true`；写入或回读比对失败返回 `false`（调用方保留原数据，下次再试）。
    private func ensureSecretInStore(_ secretHex: String, for id: String) -> Bool {
        guard !secretHex.isEmpty else { return false }
        if pairingSecretStore.loadSecretHex(forHostIdentifier: id) == secretHex {
            return true
        }
        guard pairingSecretStore.saveSecretHex(secretHex, forHostIdentifier: id) else {
            return false
        }
        return pairingSecretStore.loadSecretHex(forHostIdentifier: id) == secretHex
    }

    /// 把 `UserDefaults` 记录里残留的 `secretKeyHex` 迁入 Keychain：
    /// 写入并读回比对一致后才从内存记录（进而从 `UserDefaults`）去掉；失败时保留原样，下次加载重试。
    /// 仍停留在旧回环 id、等待 id 迁移的记录暂不处理，等 id 迁移成功时再搬。
    /// 返回处理后的记录，以及是否有记录被修改（需要写回 `UserDefaults`）。
    private func migrateLegacySecretsToKeychain(_ records: [SavedMacHost]) -> ([SavedMacHost], Bool) {
        var result: [SavedMacHost] = []
        result.reserveCapacity(records.count)
        var changed = false
        for var record in records {
            let legacyID = PairingCrypto.legacyHostIdentifier(for: record.host, port: record.port)
            let isPendingLoopbackID = PairingCredentials.isLoopbackHost(record.host) && record.id == legacyID
            if !record.secretKeyHex.isEmpty {
                if isPendingLoopbackID {
                    // 等待回环 id 迁移的记录：密钥暂留 UserDefaults，id 迁移成功时一并搬走。
                    legacyKeyHostIDs.insert(record.id)
                } else if ensureSecretInStore(record.secretKeyHex, for: record.id) {
                    record.secretKeyHex = ""
                    changed = true
                } else {
                    // 写入或比对失败：保留 UserDefaults 中的原样密钥，正常使用旧数据，下次加载重试。
                    legacyKeyHostIDs.insert(record.id)
                }
            }
            result.append(record)
        }
        return (result, changed)
    }

    /// 把旧回环 id 上的密钥搬到新 id：先写新、读回确认，再删旧。
    /// - 新 id 已有密钥时以新 id 为准（之前部分迁移的结果）；旧 id 也有一致密钥时清理旧 id。
    /// - 新 id 没有密钥时用 `legacyID` 的密钥，其次用记录自带（UserDefaults 中）的旧密钥。
    /// - 返回 `false` 表示写入或确认失败：此时不删旧数据，由调用方保留旧记录下次重试。
    private func migrateSecret(from legacyID: String, to newID: String, fallbackSecretHex: String) -> Bool {
        let existingNew = pairingSecretStore.loadSecretHex(forHostIdentifier: newID)
        let legacySecret = pairingSecretStore.loadSecretHex(forHostIdentifier: legacyID)
        if let existingNew, !existingNew.isEmpty {
            if let legacySecret, !legacySecret.isEmpty, legacySecret != existingNew {
                // 新 id 已有另一把密钥（新 id 已有记录的情况），保留新 id 的密钥。
                return true
            }
            pairingSecretStore.deleteSecret(forHostIdentifier: legacyID)
            return true
        }
        let candidate: String?
        if let legacySecret, !legacySecret.isEmpty {
            candidate = legacySecret
        } else if !fallbackSecretHex.isEmpty {
            candidate = fallbackSecretHex
        } else {
            candidate = nil
        }
        if let candidate {
            guard ensureSecretInStore(candidate, for: newID),
                  pairingSecretStore.loadSecretHex(forHostIdentifier: newID) == candidate else {
                return false
            }
        }
        pairingSecretStore.deleteSecret(forHostIdentifier: legacyID)
        return true
    }

    /// 保存记录稳定标识：非回环地址保持 `host:port`，回环地址按密钥派生 `loopback-<16位hex>`。
    public nonisolated static func hostIdentifier(host: String, port: UInt16, secretKey: Data) -> String {
        PairingCrypto.savedHostIdentifier(for: host, port: port, masterSecret: secretKey)
    }

    public nonisolated static func hostIdentifier(host: String, port: UInt16, secretKeyHex: String) -> String {
        guard PairingCredentials.isLoopbackHost(host) else {
            return "\(host):\(port)"
        }
        guard let key = Data(hexEncoded: secretKeyHex) else {
            // 密钥损坏时保留旧 id，避免迁移时把记录错配到别处；损坏记录会在连接时报错。
            return "\(host):\(port)"
        }
        return PairingCrypto.savedHostIdentifier(for: host, port: port, masterSecret: key)
    }

    /// 界面与提示中展示的 Mac 名称：有名字用名字；没有名字时非回环显示 `host:port`，
    /// 回环显示「Mac（USB）」（不把派生的 loopback-<hex> id 暴露给用户），多台无名回环 Mac 追加序号区分。
    public nonisolated static func displayName(for host: SavedMacHost, among hosts: [SavedMacHost]) -> String {
        let trimmed = host.displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            return trimmed
        }
        guard PairingCredentials.isLoopbackHost(host.host) else {
            return "\(host.host):\(host.port)"
        }
        let base = "Mac（USB）"
        let namelessLoopback = hosts.filter {
            $0.displayName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                && PairingCredentials.isLoopbackHost($0.host)
        }
        guard namelessLoopback.count > 1 else { return base }
        let index = namelessLoopback.firstIndex(where: { $0.id == host.id }) ?? 0
        return "\(base)\(index + 1)"
    }

    public nonisolated static func hostIdentifier(for credentials: PairingCredentials) -> String {
        PairingCrypto.savedHostIdentifier(
            for: credentials.host,
            port: credentials.port,
            masterSecret: credentials.secretKey
        )
    }

    /// 迁移早期版本的记录：回环地址（每台 Mac 默认配对串都是 127.0.0.1:47800）此前用 `host:port` 作 id，
    /// 配对第二台 Mac 时会覆盖第一台。此处在内存中把旧 id 换成按密钥派生的新 id：
    /// - Keychain 中继配置按新 id 保存并回读确认成功后才删旧 id；失败时保留原记录与原配置（下次启动重试）。
    /// - `lastActiveHostID` 指向旧 id 的同步改为新 id。
    /// - 若新 id 已存在（例如之前部分迁移），保留较新记录并合并中继配置，移除旧 id 记录。
    /// - 幂等：已迁移记录 id 不再是 `host:port`，再次加载不会重复迁移。
    private func migrateLegacyLoopbackIdentifiers(_ decoded: [SavedMacHost]) -> ([SavedMacHost], Bool) {
        var changed = false
        var idMapping: [String: String] = [:]
        var records: [SavedMacHost] = []
        // 新 id 对应的记录下标；保留较新记录。
        var indexByID: [String: Int] = [:]
        var legacyRelayToMerge: [(legacyID: String, newID: String)] = []

        for var record in decoded {
            let legacyID = PairingCrypto.legacyHostIdentifier(for: record.host, port: record.port)
            guard PairingCredentials.isLoopbackHost(record.host), record.id == legacyID else {
                if let existingIndex = indexByID[record.id] {
                    if record.lastConnectedTimestamp > records[existingIndex].lastConnectedTimestamp {
                        records[existingIndex] = record
                        changed = true
                    }
                } else {
                    indexByID[record.id] = records.count
                    records.append(record)
                }
                continue
            }
            let newID = Self.hostIdentifier(host: record.host, port: record.port, secretKeyHex: record.secretKeyHex)
            guard newID != legacyID else {
                // 密钥损坏：保持原样，避免把记录错配到别处。
                indexByID[record.id] = records.count
                records.append(record)
                continue
            }
            if let existingIndex = indexByID[newID] {
                // 新 id 已有记录：先把旧 id 的密钥搬到新 id（先写新、确认、再删旧）；
                // 搬迁失败时保留旧记录与旧密钥不动，下次启动重试。
                let newerLegacy = record.lastConnectedTimestamp > records[existingIndex].lastConnectedTimestamp
                var legacySecretHex = record.secretKeyHex
                if legacySecretHex.isEmpty {
                    legacySecretHex = pairingSecretStore.loadSecretHex(forHostIdentifier: legacyID) ?? ""
                }
                let survivingExisting = records[existingIndex]
                var survivorSecretHex = survivingExisting.secretKeyHex
                if survivorSecretHex.isEmpty {
                    survivorSecretHex = pairingSecretStore.loadSecretHex(forHostIdentifier: newID) ?? ""
                }
                let storedNew = pairingSecretStore.loadSecretHex(forHostIdentifier: newID) ?? ""
                let storedLegacy = pairingSecretStore.loadSecretHex(forHostIdentifier: legacyID) ?? ""
                let canonicalNewSecret: String?
                if !storedNew.isEmpty {
                    canonicalNewSecret = storedNew
                } else if newerLegacy {
                    canonicalNewSecret = !storedLegacy.isEmpty ? storedLegacy : legacySecretHex
                } else if !survivorSecretHex.isEmpty {
                    canonicalNewSecret = survivorSecretHex
                } else if !storedLegacy.isEmpty {
                    canonicalNewSecret = storedLegacy
                } else {
                    canonicalNewSecret = legacySecretHex
                }
                guard migrateSecret(
                    from: legacyID,
                    to: newID,
                    fallbackSecretHex: canonicalNewSecret ?? ""
                ) else {
                    indexByID[record.id] = records.count
                    records.append(record)
                    continue
                }
                let resolvedNewSecret = canonicalNewSecret ?? ""
                // 保留较新的一条，旧 id 的中继配置稍后合并。
                if newerLegacy {
                    record.secretKeyHex = resolvedNewSecret
                    record.id = newID
                    record.lastKnownMacState = record.lastKnownMacState ?? records[existingIndex].lastKnownMacState
                    records[existingIndex] = record
                } else {
                    records[existingIndex].secretKeyHex = resolvedNewSecret
                    if records[existingIndex].lastKnownMacState == nil {
                        records[existingIndex].lastKnownMacState = record.lastKnownMacState
                    }
                }
                legacyRelayToMerge.append((legacyID, newID))
                idMapping[legacyID] = newID
                changed = true
                continue
            }
            // 先搬密钥：先写新 id、读回确认，再删旧 id；失败则保留旧记录与旧数据，下次启动重试。
            guard migrateSecret(from: legacyID, to: newID, fallbackSecretHex: record.secretKeyHex) else {
                indexByID[record.id] = records.count
                records.append(record)
                continue
            }
            if let legacyRelay = relayCredentialStore.loadRelayConfiguration(forHostIdentifier: legacyID) {
                relayCredentialStore.saveRelayConfiguration(legacyRelay, forHostIdentifier: newID)
                guard relayCredentialStore.loadRelayConfiguration(forHostIdentifier: newID) == legacyRelay else {
                    // 写入新 id 失败：保留旧记录与旧配置，下次启动重试（密钥已在新 id，下次重试幂等）。
                    indexByID[record.id] = records.count
                    records.append(record)
                    continue
                }
                relayCredentialStore.deleteRelayConfiguration(forHostIdentifier: legacyID)
            }
            record.id = newID
            indexByID[newID] = records.count
            records.append(record)
            idMapping[legacyID] = newID
            changed = true
        }

        for pair in legacyRelayToMerge {
            if let legacyRelay = relayCredentialStore.loadRelayConfiguration(forHostIdentifier: pair.legacyID) {
                if relayCredentialStore.loadRelayConfiguration(forHostIdentifier: pair.newID) == nil {
                    relayCredentialStore.saveRelayConfiguration(legacyRelay, forHostIdentifier: pair.newID)
                    guard relayCredentialStore.loadRelayConfiguration(forHostIdentifier: pair.newID) == legacyRelay else {
                        continue
                    }
                }
                relayCredentialStore.deleteRelayConfiguration(forHostIdentifier: pair.legacyID)
            }
        }

        if let active = lastActiveHostID, let mapped = idMapping[active] {
            lastActiveHostID = mapped
        }
        return (records, changed)
    }

    public func upsert(from credentials: PairingCredentials) {
        let hostID = Self.hostIdentifier(for: credentials)
        let existingHost = savedHosts.first { $0.id == hostID }
        let resolvedRelayConfiguration: RelayConfiguration?
        if let incomingRelay = credentials.relayConfiguration {
            resolvedRelayConfiguration = incomingRelay
        } else if let existingHost = existingHost,
                  existingHost.secretKeyHex.caseInsensitiveCompare(credentials.secretKeyHex) == .orderedSame {
            resolvedRelayConfiguration = existingHost.relayConfiguration
                ?? relayCredentialStore.loadRelayConfiguration(forHostIdentifier: hostID)
        } else {
            resolvedRelayConfiguration = nil
        }

        if let resolvedRelay = resolvedRelayConfiguration {
            relayCredentialStore.saveRelayConfiguration(resolvedRelay, forHostIdentifier: hostID)
        } else {
            relayCredentialStore.deleteRelayConfiguration(forHostIdentifier: hostID)
        }

        let preservedMacState: LastKnownMacState?
        if let existingHost,
           existingHost.secretKeyHex.caseInsensitiveCompare(credentials.secretKeyHex) == .orderedSame {
            preservedMacState = existingHost.lastKnownMacState
        } else {
            preservedMacState = nil
        }
        let record = SavedMacHost(
            id: hostID,
            displayName: credentials.serverName,
            host: credentials.host,
            port: credentials.port,
            useTLS: credentials.useTLS,
            secretKeyHex: credentials.secretKeyHex,
            lastConnectedTimestamp: Date().timeIntervalSince1970,
            usbAvailable: credentials.usbAvailable,
            usbPort: credentials.usbPort,
            relayConfiguration: resolvedRelayConfiguration,
            lastKnownMacState: preservedMacState
        )
        if ensureSecretInStore(credentials.secretKeyHex, for: hostID) {
            legacyKeyHostIDs.remove(hostID)
        } else {
            // Keychain 写入或比对失败：密钥随记录暂存 UserDefaults，保证配对不丢，下次加载重试迁移。
            legacyKeyHostIDs.insert(hostID)
        }
        savedHosts.removeAll { $0.id == hostID }
        savedHosts.insert(record, at: 0)
        lastActiveHostID = hostID
        persist()
    }

    /// 收到 Mac 已认证后推送的 `relayConfiguration`（`0x70`）时，自动同步到当前 Mac 的 Keychain 记录。
    public func updateRelayConfiguration(
        _ configuration: RelayConfiguration,
        forHostID hostID: String? = nil,
        matchingSecretKey secretKey: Data? = nil
    ) {
        let secretHex = secretKey?.map { String(format: "%02x", $0) }.joined()
        var didUpdateAny = false
        for index in savedHosts.indices {
            let matchesID = (hostID != nil && savedHosts[index].id == hostID)
            let matchesSecret: Bool = {
                guard let secretHex = secretHex else { return false }
                return savedHosts[index].secretKeyHex.caseInsensitiveCompare(secretHex) == .orderedSame
            }()
            if matchesID || matchesSecret {
                savedHosts[index].relayConfiguration = configuration
                relayCredentialStore.saveRelayConfiguration(
                    configuration,
                    forHostIdentifier: savedHosts[index].id
                )
                didUpdateAny = true
            }
        }
        if !didUpdateAny, let hostID = hostID, !hostID.isEmpty {
            relayCredentialStore.saveRelayConfiguration(configuration, forHostIdentifier: hostID)
        }
    }

    func lastKnownMacState(for credentials: PairingCredentials) -> LastKnownMacState? {
        let hostID = Self.hostIdentifier(for: credentials)
        return savedHosts.first(where: {
            $0.id == hostID && $0.secretKeyHex.caseInsensitiveCompare(credentials.secretKeyHex) == .orderedSame
        })?.lastKnownMacState
    }

    func recordLastKnownMacState(
        reason: SessionEndingReason,
        at timestamp: TimeInterval = Date().timeIntervalSince1970,
        for credentials: PairingCredentials
    ) -> LastKnownMacState {
        if lastKnownMacStateRecordMatches(credentials) == nil {
            upsert(from: credentials)
        }
        let state = LastKnownMacState(reason: reason, timestamp: timestamp)
        let hostID = Self.hostIdentifier(for: credentials)
        if let index = savedHosts.firstIndex(where: { $0.id == hostID }) {
            savedHosts[index].lastKnownMacState = state
            persist()
        }
        return state
    }

    func clearLastKnownMacState(for credentials: PairingCredentials) {
        guard let index = lastKnownMacStateRecordMatches(credentials) else { return }
        savedHosts[index].lastKnownMacState = nil
        persist()
    }

    private func lastKnownMacStateRecordMatches(_ credentials: PairingCredentials) -> Int? {
        let hostID = Self.hostIdentifier(for: credentials)
        return savedHosts.firstIndex(where: {
            $0.id == hostID && $0.secretKeyHex.caseInsensitiveCompare(credentials.secretKeyHex) == .orderedSame
        })
    }

    public func remove(id: String) {
        relayCredentialStore.deleteRelayConfiguration(forHostIdentifier: id)
        pairingSecretStore.deleteSecret(forHostIdentifier: id)
        legacyKeyHostIDs.remove(id)
        savedHosts.removeAll { $0.id == id }
        if lastActiveHostID == id {
            lastActiveHostID = savedHosts.first?.id
        }
        persist()
    }

    public var mostRecentCredentials: PairingCredentials? {
        if let activeID = lastActiveHostID,
           let match = savedHosts.first(where: { $0.id == activeID }),
           let creds = try? match.toPairingCredentials() {
            return creds
        }
        return savedHosts.first.flatMap { try? $0.toPairingCredentials() }
    }

    private func persist() {
        persist(savedHosts)
    }

    /// 写入 `UserDefaults` 的记录副本：已迁入 Keychain 的密钥不写入 `UserDefaults`，只保留
    /// 迁移失败而暂时留在旧位置的密钥（`legacyKeyHostIDs`），保证任何迁移失败都不丢配对。
    private func persist(_ hosts: [SavedMacHost]) {
        let payload = hosts.map { host -> SavedMacHost in
            guard !legacyKeyHostIDs.contains(host.id) else { return host }
            var copy = host
            copy.secretKeyHex = ""
            return copy
        }
        if let encoded = try? JSONEncoder().encode(payload) {
            defaults.set(encoded, forKey: hostsKey)
        }
    }
}

public struct DiscoveredBonjourHost: Identifiable, Equatable, Sendable {
    public var id: String
    public var serviceName: String
    public var endpoint: NWEndpoint
}

@MainActor
public final class BonjourHostBrowser: ObservableObject {
    @Published public private(set) var discoveredHosts: [DiscoveredBonjourHost] = []
    private var browser: NWBrowser?

    public init() {}

    public func startBrowsing() {
        stopBrowsing()
        let descriptor = NWBrowser.Descriptor.bonjour(
            type: ProtocolConstants.bonjourServiceType,
            domain: ProtocolConstants.bonjourServiceDomain
        )
        let params = NWParameters.tcp
        params.includePeerToPeer = true
        let newBrowser = NWBrowser(for: descriptor, using: params)
        newBrowser.browseResultsChangedHandler = { [weak self] results, _ in
            var items: [DiscoveredBonjourHost] = []
            for result in results {
                if case .service(let name, _, _, _) = result.endpoint {
                    items.append(
                        DiscoveredBonjourHost(
                            id: name,
                            serviceName: name,
                            endpoint: result.endpoint
                        )
                    )
                }
            }
            Task { @MainActor [weak self] in
                self?.discoveredHosts = items.sorted { $0.serviceName < $1.serviceName }
            }
        }
        newBrowser.start(queue: .main)
        self.browser = newBrowser
    }

    public func stopBrowsing() {
        browser?.cancel()
        browser = nil
    }
}
