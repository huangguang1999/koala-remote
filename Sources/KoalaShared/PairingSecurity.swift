import Foundation
import CryptoKit
import Security
import Darwin
#if canImport(CoreImage)
import CoreImage
#endif

public enum PairingSecurityError: Error, Equatable, LocalizedError {
    case keyTooShort(byteCount: Int)
    case randomGenerationFailed(OSStatus)
    case fileOperationFailed(String)
    case invalidPairingString(PairingStringProblem)
    case protocolVersionMismatch(clientVersion: UInt16, serverVersion: UInt16)
    case unauthenticatedMessageRejected(ProtocolMessageType)
    case authenticationFailed
    case serverAuthenticationFailed
    case invalidSessionNonce
    case unlockEncryptionFailed(String)
    case unlockDecryptionFailed

    public var errorDescription: String? {
        switch self {
        case .keyTooShort(let count):
            return "配对密钥长度不足：\(count) 字节（最少需要 16 字节 / 128 位）"
        case .randomGenerationFailed(let status):
            return "安全随机数生成失败（OSStatus=\(status)）"
        case .fileOperationFailed(let detail):
            return "密钥文件读写失败：\(detail)"
        case .invalidPairingString(let problem):
            return "配对串格式无效：\(problem.chineseText)"
        case .protocolVersionMismatch, .unauthenticatedMessageRejected:
            return protocolReason?.chineseText
        case .authenticationFailed:
            return "HMAC 挑战应答认证失败"
        case .serverAuthenticationFailed:
            return "服务端双向认证校验失败"
        case .invalidSessionNonce:
            return "会话随机数无效，无法派生解锁会话密钥"
        case .unlockEncryptionFailed(let detail):
            return "解锁密码加密失败：\(detail)"
        case .unlockDecryptionFailed:
            return "解锁请求密文校验失败"
        }
    }

    /// The reason the Mac sends in `authenticationResult` when it rejects a connection for this error, or nil
    /// when it sends only the text.
    public var protocolReason: ProtocolReason? {
        switch self {
        case .protocolVersionMismatch(let clientVersion, let serverVersion):
            return ProtocolReason(.protocolVersionMismatch, String(clientVersion), String(serverVersion))
        case .unauthenticatedMessageRejected(let messageType):
            return ProtocolReason(.unexpectedMessage, String(format: "%02X", messageType.rawValue))
        default:
            return nil
        }
    }
}

public enum SecureZeroing {
    /// Overwrites an in-memory byte array with zeroes using `memset_s`, which the compiler may not elide.
    public static func wipe(_ bytes: inout [UInt8]) {
        guard !bytes.isEmpty else { return }
        let count = bytes.count
        bytes.withUnsafeMutableBytes { rawBuffer in
            guard let baseAddress = rawBuffer.baseAddress else { return }
            _ = Darwin.memset_s(baseAddress, count, 0, count)
        }
        bytes.removeAll(keepingCapacity: false)
    }

    /// Overwrites an in-memory `Data` buffer with zeroes using `memset_s`.
    public static func wipe(_ data: inout Data) {
        guard !data.isEmpty else { return }
        let count = data.count
        data.withUnsafeMutableBytes { rawBuffer in
            guard let baseAddress = rawBuffer.baseAddress else { return }
            _ = Darwin.memset_s(baseAddress, count, 0, count)
        }
        data.removeAll(keepingCapacity: false)
    }
}

public enum PairingConnectionAction: Equatable, Sendable {
    case listenUSB(port: UInt16)
    case directConnect
}

public struct PairingCredentials: Equatable, Sendable, Codable, CustomStringConvertible, CustomDebugStringConvertible {
    public static let minimumKeyByteCount = 16 // 128 bits
    public static let defaultKeyByteCount = 32 // 256 bits
    public static let pskIdentity = "Koala-v1"

    public var secretKey: Data
    public var host: String
    public var port: UInt16
    public var useTLS: Bool
    public var serverName: String
    /// Whether the Mac server advertised USB (`usbmuxd`) transport in the pairing URI (`usb=1`).
    public var usbAvailable: Bool
    /// Device-side loopback port listened to by the iPhone for USB tunnels (default 47801).
    public var usbPort: UInt16
    /// Optional self-hosted WebSocket relay configuration (`url` + optional `token`).
    public var relayConfiguration: RelayConfiguration?

    public init(
        secretKey: Data,
        host: String,
        port: UInt16 = ProtocolConstants.defaultServerPort,
        useTLS: Bool = false,
        serverName: String = "Mac",
        usbAvailable: Bool = false,
        usbPort: UInt16 = ProtocolConstants.defaultUSBDevicePort,
        relayConfiguration: RelayConfiguration? = nil
    ) throws {
        guard secretKey.count >= Self.minimumKeyByteCount else {
            throw PairingSecurityError.keyTooShort(byteCount: secretKey.count)
        }
        self.secretKey = secretKey
        self.host = host
        self.port = port
        self.useTLS = useTLS
        self.serverName = serverName
        self.usbAvailable = usbAvailable
        self.usbPort = usbPort
        self.relayConfiguration = relayConfiguration
    }

    public var description: String {
        let relayDesc = relayConfiguration?.description ?? "nil"
        return "PairingCredentials(host: \(host), port: \(port), useTLS: \(useTLS), serverName: \(serverName), usbAvailable: \(usbAvailable), usbPort: \(usbPort), relay: \(relayDesc))"
    }

    public var debugDescription: String {
        description
    }

    private enum CodingKeys: String, CodingKey {
        case secretKey
        case host
        case port
        case useTLS
        case serverName
        case usbAvailable
        case usbPort
        case relayConfiguration
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let secretKey = try container.decode(Data.self, forKey: .secretKey)
        let host = try container.decode(String.self, forKey: .host)
        let port = try container.decode(UInt16.self, forKey: .port)
        let useTLS = try container.decode(Bool.self, forKey: .useTLS)
        let serverName = try container.decode(String.self, forKey: .serverName)
        let usbAvailable = try container.decodeIfPresent(Bool.self, forKey: .usbAvailable) ?? false
        let usbPort = try container.decodeIfPresent(UInt16.self, forKey: .usbPort) ?? ProtocolConstants.defaultUSBDevicePort
        let relayConfiguration = try container.decodeIfPresent(RelayConfiguration.self, forKey: .relayConfiguration)
        try self.init(
            secretKey: secretKey,
            host: host,
            port: port,
            useTLS: useTLS,
            serverName: serverName,
            usbAvailable: usbAvailable,
            usbPort: usbPort,
            relayConfiguration: relayConfiguration
        )
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(secretKey, forKey: .secretKey)
        try container.encode(host, forKey: .host)
        try container.encode(port, forKey: .port)
        try container.encode(useTLS, forKey: .useTLS)
        try container.encode(serverName, forKey: .serverName)
        try container.encode(usbAvailable, forKey: .usbAvailable)
        try container.encode(usbPort, forKey: .usbPort)
        try container.encodeIfPresent(relayConfiguration, forKey: .relayConfiguration)
    }

    public var secretKeyHex: String {
        secretKey.map { String(format: "%02x", $0) }.joined()
    }

    public var isLoopbackHost: Bool {
        Self.isLoopbackHost(host)
    }

    /// Determines whether applying these credentials should enter USB auto-listening or perform a direct TCP/TLS connection.
    /// - Note: On real iOS devices, loopback hosts (`127.0.0.1`, `::1`, `localhost`) cannot reach the Mac directly so they
    ///   route straight into USB auto-listening, whereas non-loopback hosts (e.g. `serve --lan --usb`) attempt direct TCP/TLS
    ///   first and automatically fall back to USB listening if the direct connection fails or times out.
    ///   On the iOS Simulator, loopback addresses reach the host Mac directly, so direct connection is preserved.
    public func resolveConnectionAction(isSimulator: Bool) -> PairingConnectionAction {
        if isSimulator {
            return .directConnect
        }
        if isLoopbackHost {
            return .listenUSB(port: usbPort)
        }
        return .directConnect
    }

    /// Returns true for loopback hosts (`localhost`, `127.0.0.0/8`, `::1`, `[::1]`, `::ffff:127.x.y.z`).
    public static func isLoopbackHost(_ rawHost: String) -> Bool {
        var normalized = rawHost.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if normalized.hasPrefix("[") && normalized.hasSuffix("]") && normalized.count >= 2 {
            normalized = String(normalized.dropFirst().dropLast())
        }
        while normalized.hasSuffix(".") {
            normalized.removeLast()
        }
        guard !normalized.isEmpty else { return false }

        if normalized == "localhost" || normalized == "localhost.localdomain" || normalized.hasSuffix(".localhost") {
            return true
        }

        var ipv4 = in_addr()
        if inet_pton(AF_INET, normalized, &ipv4) == 1 {
            let hostOrder = UInt32(bigEndian: ipv4.s_addr)
            return (hostOrder >> 24) == 127
        }

        let ipv6Candidate = normalized.split(separator: "%", maxSplits: 1).first.map(String.init) ?? normalized
        var ipv6 = in6_addr()
        if inet_pton(AF_INET6, ipv6Candidate, &ipv6) == 1 {
            let bytes: [UInt8] = withUnsafeBytes(of: &ipv6) { Array($0) }
            guard bytes.count == 16 else { return false }
            let isIPv6Loopback = bytes[0..<15].allSatisfy({ $0 == 0 }) && bytes[15] == 1
            if isIPv6Loopback {
                return true
            }
            let isIPv4Mapped = bytes[0..<10].allSatisfy({ $0 == 0 }) && bytes[10] == 0xFF && bytes[11] == 0xFF
            if isIPv4Mapped && bytes[12] == 127 {
                return true
            }
        }

        return false
    }

    /// Parses `"host:port"`, `"[::1]:47800"`, `"::1"`, or bare `"host"` safely without mis-splitting IPv6 addresses.
    public static func parseHostAndPort(
        _ input: String,
        defaultPort: UInt16 = ProtocolConstants.defaultServerPort
    ) -> (host: String, port: UInt16) {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return ("127.0.0.1", defaultPort)
        }
        if trimmed.hasPrefix("[") {
            if let closeBracket = trimmed.firstIndex(of: "]") {
                let host = String(trimmed[trimmed.index(after: trimmed.startIndex)..<closeBracket])
                let remainder = trimmed[trimmed.index(after: closeBracket)...]
                if remainder.hasPrefix(":"),
                   let port = UInt16(remainder.dropFirst()) {
                    return (host.isEmpty ? "127.0.0.1" : host, port)
                }
                return (host.isEmpty ? "127.0.0.1" : host, defaultPort)
            }
        }
        let colonCount = trimmed.reduce(0) { $0 + ($1 == ":" ? 1 : 0) }
        if colonCount == 1,
           let colonIdx = trimmed.lastIndex(of: ":"),
           let port = UInt16(trimmed[trimmed.index(after: colonIdx)...]) {
            let host = String(trimmed[..<colonIdx])
            return (host.isEmpty ? "127.0.0.1" : host, port)
        }
        return (trimmed, defaultPort)
    }

    public func toPairingURIString() -> String {
        var components = URLComponents()
        components.scheme = "koala"
        components.host = "pair"
        var queryItems = [
            URLQueryItem(name: "v", value: String(ProtocolConstants.protocolVersion)),
            URLQueryItem(name: "host", value: host),
            URLQueryItem(name: "port", value: String(port)),
            URLQueryItem(name: "tls", value: useTLS ? "1" : "0"),
            URLQueryItem(name: "key", value: secretKeyHex),
            URLQueryItem(name: "name", value: serverName)
        ]
        if usbAvailable {
            queryItems.append(URLQueryItem(name: "usb", value: "1"))
            if usbPort != ProtocolConstants.defaultUSBDevicePort {
                queryItems.append(URLQueryItem(name: "usb_port", value: String(usbPort)))
            }
        }
        if let relay = relayConfiguration {
            queryItems.append(URLQueryItem(name: "relay", value: relay.url))
            if let token = relay.token, !token.isEmpty {
                queryItems.append(URLQueryItem(name: "relay_token", value: token))
            }
        }
        components.queryItems = queryItems
        let usbSuffix = usbAvailable
            ? (usbPort == ProtocolConstants.defaultUSBDevicePort ? "&usb=1" : "&usb=1&usb_port=\(usbPort)")
            : ""
        return components.string ?? "koala://pair?host=\(host)&port=\(port)&tls=\(useTLS ? 1 : 0)&key=\(secretKeyHex)\(usbSuffix)"
    }

    public static func parse(
        pairingString: String,
        fallbackHost: String = "127.0.0.1",
        fallbackPort: UInt16 = ProtocolConstants.defaultServerPort,
        fallbackTLS: Bool = false
    ) throws -> PairingCredentials {
        let trimmed = pairingString.trimmingCharacters(inSpaceAndNewlines: true)
        guard !trimmed.isEmpty else {
            throw PairingSecurityError.invalidPairingString(.empty)
        }

        if trimmed.lowercased().hasPrefix("koala://") {
            guard let components = URLComponents(string: trimmed) else {
                throw PairingSecurityError.invalidPairingString(.unparsableURI)
            }
            guard components.host?.lowercased() == "pair" else {
                throw PairingSecurityError.invalidPairingString(.wrongPath)
            }
            guard let items = components.queryItems, !items.isEmpty else {
                throw PairingSecurityError.invalidPairingString(.missingParameters)
            }
            var map: [String: String] = [:]
            for item in items {
                if let value = item.value {
                    map[item.name.lowercased()] = value
                }
            }
            guard let keyHex = map["key"], let keyData = Data(hexEncoded: keyHex) else {
                throw PairingSecurityError.invalidPairingString(.missingKey)
            }
            let host = (map["host"]?.isEmpty == false) ? map["host"]! : fallbackHost
            let port: UInt16
            if let portRaw = map["port"], !portRaw.isEmpty {
                guard let parsedPort = UInt16(portRaw), parsedPort > 0 else {
                    throw PairingSecurityError.invalidPairingString(.invalidPort(portRaw))
                }
                port = parsedPort
            } else {
                port = fallbackPort
            }
            let useTLS: Bool
            if let tlsValue = map["tls"] {
                useTLS = (tlsValue == "1" || tlsValue.lowercased() == "true")
            } else {
                useTLS = fallbackTLS
            }
            var usbAvailable = false
            var usbPort = ProtocolConstants.defaultUSBDevicePort
            if let usbValue = map["usb"]?.lowercased(), !usbValue.isEmpty {
                if usbValue == "1" || usbValue == "true" {
                    usbAvailable = true
                } else if usbValue == "0" || usbValue == "false" {
                    usbAvailable = false
                } else if let parsedPort = UInt16(usbValue), parsedPort > 0 {
                    usbAvailable = true
                    usbPort = parsedPort
                } else {
                    throw PairingSecurityError.invalidPairingString(.invalidUSB(usbValue))
                }
            }
            if let usbPortRaw = map["usb_port"], !usbPortRaw.isEmpty {
                guard let parsedUSBPort = UInt16(usbPortRaw), parsedUSBPort > 0 else {
                    throw PairingSecurityError.invalidPairingString(.invalidUSBPort(usbPortRaw))
                }
                usbPort = parsedUSBPort
            }
            var relayConfiguration: RelayConfiguration?
            if let rawRelayURL = map["relay"] {
                do {
                    relayConfiguration = try RelayConfiguration(url: rawRelayURL, token: map["relay_token"])
                } catch {
                    throw PairingSecurityError.invalidPairingString(.invalidRelay)
                }
            }
            let serverName = map["name"] ?? host
            return try PairingCredentials(
                secretKey: keyData,
                host: host,
                port: port,
                useTLS: useTLS,
                serverName: serverName,
                usbAvailable: usbAvailable,
                usbPort: usbPort,
                relayConfiguration: relayConfiguration
            )
        }

        // Bare hex key fallback
        guard let keyData = Data(hexEncoded: trimmed) else {
            throw PairingSecurityError.invalidPairingString(.neitherPairingStringNorKey)
        }
        return try PairingCredentials(
            secretKey: keyData,
            host: fallbackHost,
            port: fallbackPort,
            useTLS: fallbackTLS,
            serverName: fallbackHost
        )
    }
}

public enum PairingCrypto {
    private static let hmacDerivationInfo = Data("Koala-HMAC-Auth-v1".utf8)
    private static let tlsPSKDerivationInfo = Data("Koala-TLS-PSK-v1".utf8)
    public static let relayRoomSalt = Data("koala-relay-room-v1".utf8)
    public static let relayRoomInfo = Data("room".utf8)
    public static let unlockKeyDerivationInfo = Data("koala-unlock-v1".utf8)
    private static let unlockAADPrefix = Data("koala-unlock-v1:".utf8)
    private static let clientTranscriptPrefix = Data("Koala-Client-HMAC-v1:".utf8)
    private static let clientDisplaySourceTranscriptPrefix = Data("Koala-Client-HMAC-DisplaySource-v7:".utf8)
    private static let serverTranscriptPrefix = Data("Koala-Server-HMAC-v1:".utf8)
    public static let keyHintDerivationInfo = Data("Koala-KeyHint-v1".utf8)
    private static let keyHintTranscriptPrefix = Data("Koala-KeyHint-v1:".utf8)

    /// 从主密钥经 HKDF 独立派生 keyHint 密钥（不复用认证密钥），并按
    /// `HMAC-SHA256(hintKey, "Koala-KeyHint-v1:" || serverNonce)` 截取前 8 字节。
    /// 每次握手 serverNonce 都不同，所以 keyHint 只是当次握手的匹配线索，不是固定标识，也不能反推主密钥。
    public static func computeKeyHint(masterSecret: Data, serverNonce: Data) throws -> Data {
        guard masterSecret.count >= PairingCredentials.minimumKeyByteCount else {
            throw PairingSecurityError.keyTooShort(byteCount: masterSecret.count)
        }
        let hintKey = HKDF<SHA256>.deriveKey(
            inputKeyMaterial: SymmetricKey(data: masterSecret),
            info: keyHintDerivationInfo,
            outputByteCount: 32
        )
        var transcript = Data()
        transcript.append(keyHintTranscriptPrefix)
        transcript.append(serverNonce)
        let mac = HMAC<SHA256>.authenticationCode(for: transcript, using: hintKey)
        return Data(mac.prefix(ProtocolConstants.keyHintByteCount))
    }

    public static let savedHostIdentifierInfo = Data("Koala-HostID-v1".utf8)
    private static let savedHostIdentifierTranscript = Data("Koala-HostID-v1:".utf8)

    /// 保存记录的稳定标识：非回环地址沿用 `host:port`；回环地址（每台 Mac 默认配对串都是 `127.0.0.1:47800`）
    /// 改用与密钥绑定但不泄露密钥的 `loopback-<16位hex>`，由独立 HKDF 子密钥对固定串做 HMAC 取前 8 字节。
    /// 不复用认证密钥或 keyHint，也不直接包含密钥字节。
    public static func savedHostIdentifier(for host: String, port: UInt16, masterSecret: Data) -> String {
        guard PairingCredentials.isLoopbackHost(host),
              masterSecret.count >= PairingCredentials.minimumKeyByteCount else {
            return "\(host):\(port)"
        }
        let idKey = HKDF<SHA256>.deriveKey(
            inputKeyMaterial: SymmetricKey(data: masterSecret),
            info: savedHostIdentifierInfo,
            outputByteCount: 32
        )
        let mac = HMAC<SHA256>.authenticationCode(for: savedHostIdentifierTranscript, using: idKey)
        let hex = mac.prefix(ProtocolConstants.keyHintByteCount).map { String(format: "%02x", $0) }.joined()
        return "loopback-\(hex)"
    }

    /// 回环地址保存记录迁移前的旧 id（`host:port`）。
    public static func legacyHostIdentifier(for host: String, port: UInt16) -> String {
        "\(host):\(port)"
    }

    public static func generateRandomBytes(count: Int) throws -> Data {
        var bytes = [UInt8](repeating: 0, count: count)
        let status = SecRandomCopyBytes(kSecRandomDefault, count, &bytes)
        guard status == errSecSuccess else {
            throw PairingSecurityError.randomGenerationFailed(status)
        }
        return Data(bytes)
    }

    public static func deriveAuthenticationKey(from masterSecret: Data) throws -> SymmetricKey {
        guard masterSecret.count >= PairingCredentials.minimumKeyByteCount else {
            throw PairingSecurityError.keyTooShort(byteCount: masterSecret.count)
        }
        return HKDF<SHA256>.deriveKey(
            inputKeyMaterial: SymmetricKey(data: masterSecret),
            info: hmacDerivationInfo,
            outputByteCount: 32
        )
    }

    public static func deriveTLSPreSharedKey(from masterSecret: Data) throws -> Data {
        guard masterSecret.count >= PairingCredentials.minimumKeyByteCount else {
            throw PairingSecurityError.keyTooShort(byteCount: masterSecret.count)
        }
        let derived = HKDF<SHA256>.deriveKey(
            inputKeyMaterial: SymmetricKey(data: masterSecret),
            info: tlsPSKDerivationInfo,
            outputByteCount: 32
        )
        return derived.withUnsafeBytes { Data($0) }
    }

    /// 推导跨网 WebSocket 中继的 64 位小写十六进制房间号：`HKDF-SHA256(secretKey, salt="koala-relay-room-v1", info="room", len=32)`。
    public static func deriveRelayRoomIdentifier(from masterSecret: Data) throws -> String {
        guard masterSecret.count >= PairingCredentials.minimumKeyByteCount else {
            throw PairingSecurityError.keyTooShort(byteCount: masterSecret.count)
        }
        let derived = HKDF<SHA256>.deriveKey(
            inputKeyMaterial: SymmetricKey(data: masterSecret),
            salt: relayRoomSalt,
            info: relayRoomInfo,
            outputByteCount: 32
        )
        return derived.withUnsafeBytes { rawBuffer in
            rawBuffer.map { String(format: "%02x", $0) }.joined()
        }
    }

    /// 仅供日志脱敏展示房间号前缀（最多前 8 位十六进制字符）。
    public static func redactedRelayRoomPrefix(_ roomIdentifier: String) -> String {
        String(roomIdentifier.prefix(8))
    }

    public static func computeClientHMAC(
        masterSecret: Data,
        serverNonce: Data,
        clientNonce: Data
    ) throws -> Data {
        let authKey = try deriveAuthenticationKey(from: masterSecret)
        var transcript = Data()
        transcript.append(clientTranscriptPrefix)
        transcript.append(serverNonce)
        transcript.append(clientNonce)
        let mac = HMAC<SHA256>.authenticationCode(for: transcript, using: authKey)
        return Data(mac)
    }

    public static func verifyClientHMAC(
        _ candidateHMAC: Data,
        masterSecret: Data,
        serverNonce: Data,
        clientNonce: Data
    ) throws -> Bool {
        guard serverNonce.count >= 16, clientNonce.count >= 16, candidateHMAC.count == 32 else {
            return false
        }
        let authKey = try deriveAuthenticationKey(from: masterSecret)
        var transcript = Data()
        transcript.append(clientTranscriptPrefix)
        transcript.append(serverNonce)
        transcript.append(clientNonce)
        return HMAC<SHA256>.isValidAuthenticationCode(candidateHMAC, authenticating: transcript, using: authKey)
    }

    /// 按 hello 实际使用的协议版本构造响应；旧版本继续使用 v1 输入。
    /// `installationIdentifier` is appended only when `protocolVersion` is 11 or later: a Mac that answered a
    /// `hello` of that version with a challenge runs protocol 11 or later and can decode it.
    public static func makeClientAuthenticationResponse(
        masterSecret: Data,
        protocolVersion: UInt16,
        serverNonce: Data,
        clientNonce: Data,
        initialDisplaySource: DisplaySourceTarget = .virtualDisplay,
        installationIdentifier: Data? = nil
    ) throws -> ProtocolMessage {
        if protocolVersion >= ProtocolConstants.displaySourceMinimumProtocolVersion {
            let hmac = try computeClientHMAC(
                masterSecret: masterSecret,
                serverNonce: serverNonce,
                clientNonce: clientNonce,
                helloProtocolVersion: protocolVersion,
                initialDisplaySource: initialDisplaySource
            )
            let sentIdentifier = protocolVersion >= ProtocolConstants.sessionTakeoverMinimumProtocolVersion
                ? installationIdentifier
                : nil
            return .authenticationResponseWithInitialDisplaySource(
                AuthenticationResponseWithInitialDisplaySourcePayload(
                    clientNonce: clientNonce,
                    clientHMAC: hmac,
                    initialTarget: initialDisplaySource,
                    installationIdentifier: sentIdentifier
                )
            )
        }
        let hmac = try computeClientHMAC(
            masterSecret: masterSecret,
            serverNonce: serverNonce,
            clientNonce: clientNonce
        )
        return .authenticationResponse(
            AuthenticationResponsePayload(clientNonce: clientNonce, clientHMAC: hmac)
        )
    }

    public static func computeClientHMAC(
        masterSecret: Data,
        serverNonce: Data,
        clientNonce: Data,
        helloProtocolVersion: UInt16,
        initialDisplaySource: DisplaySourceTarget
    ) throws -> Data {
        let authKey = try deriveAuthenticationKey(from: masterSecret)
        let transcript = makeClientDisplaySourceTranscript(
            serverNonce: serverNonce,
            clientNonce: clientNonce,
            helloProtocolVersion: helloProtocolVersion,
            initialDisplaySource: initialDisplaySource
        )
        return Data(HMAC<SHA256>.authenticationCode(for: transcript, using: authKey))
    }

    public static func verifyClientHMAC(
        _ candidateHMAC: Data,
        masterSecret: Data,
        serverNonce: Data,
        clientNonce: Data,
        helloProtocolVersion: UInt16,
        initialDisplaySource: DisplaySourceTarget
    ) throws -> Bool {
        guard serverNonce.count >= 16, clientNonce.count >= 16, candidateHMAC.count == 32 else {
            return false
        }
        let authKey = try deriveAuthenticationKey(from: masterSecret)
        let transcript = makeClientDisplaySourceTranscript(
            serverNonce: serverNonce,
            clientNonce: clientNonce,
            helloProtocolVersion: helloProtocolVersion,
            initialDisplaySource: initialDisplaySource
        )
        return HMAC<SHA256>.isValidAuthenticationCode(candidateHMAC, authenticating: transcript, using: authKey)
    }

    private static func makeClientDisplaySourceTranscript(
        serverNonce: Data,
        clientNonce: Data,
        helloProtocolVersion: UInt16,
        initialDisplaySource: DisplaySourceTarget
    ) -> Data {
        var encoder = BinaryEncoder()
        encoder.writeData(serverNonce)
        encoder.writeData(clientNonce)
        encoder.writeUInt16(helloProtocolVersion)
        initialDisplaySource.encode(into: &encoder)
        var transcript = Data()
        transcript.append(clientDisplaySourceTranscriptPrefix)
        transcript.append(encoder.data)
        return transcript
    }

    public static func computeServerHMAC(
        masterSecret: Data,
        serverNonce: Data,
        clientNonce: Data
    ) throws -> Data {
        let authKey = try deriveAuthenticationKey(from: masterSecret)
        var transcript = Data()
        transcript.append(serverTranscriptPrefix)
        transcript.append(serverNonce)
        transcript.append(clientNonce)
        let mac = HMAC<SHA256>.authenticationCode(for: transcript, using: authKey)
        return Data(mac)
    }

    public static func verifyServerHMAC(
        _ candidateHMAC: Data,
        masterSecret: Data,
        serverNonce: Data,
        clientNonce: Data
    ) throws -> Bool {
        guard serverNonce.count >= 16, clientNonce.count >= 16, candidateHMAC.count == 32 else {
            return false
        }
        let authKey = try deriveAuthenticationKey(from: masterSecret)
        var transcript = Data()
        transcript.append(serverTranscriptPrefix)
        transcript.append(serverNonce)
        transcript.append(clientNonce)
        return HMAC<SHA256>.isValidAuthenticationCode(candidateHMAC, authenticating: transcript, using: authKey)
    }

    public static func unlockAuthenticatedData(for messageType: ProtocolMessageType = .unlockMacRequest) -> Data {
        var aad = Data(capacity: unlockAADPrefix.count + 1)
        aad.append(unlockAADPrefix)
        aad.append(messageType.rawValue)
        return aad
    }

    /// Derives the 32-byte AES-256-GCM session key for remote unlock:
    /// `HKDF-SHA256(masterSecret, salt = serverNonce || clientNonce, info = "koala-unlock-v1")`.
    public static func deriveUnlockSessionKey(
        masterSecret: Data,
        serverNonce: Data,
        clientNonce: Data
    ) throws -> SymmetricKey {
        guard masterSecret.count >= PairingCredentials.minimumKeyByteCount else {
            throw PairingSecurityError.keyTooShort(byteCount: masterSecret.count)
        }
        guard serverNonce.count >= 16, clientNonce.count >= 16 else {
            throw PairingSecurityError.invalidSessionNonce
        }
        var salt = Data(capacity: serverNonce.count + clientNonce.count)
        salt.append(serverNonce)
        salt.append(clientNonce)
        return HKDF<SHA256>.deriveKey(
            inputKeyMaterial: SymmetricKey(data: masterSecret),
            salt: salt,
            info: unlockKeyDerivationInfo,
            outputByteCount: 32
        )
    }

    public static func encryptUnlockPasswordBytes(
        _ passwordBytes: [UInt8],
        masterSecret: Data,
        serverNonce: Data,
        clientNonce: Data,
        messageType: ProtocolMessageType = .unlockMacRequest
    ) throws -> Data {
        let key = try deriveUnlockSessionKey(
            masterSecret: masterSecret,
            serverNonce: serverNonce,
            clientNonce: clientNonce
        )
        let aad = unlockAuthenticatedData(for: messageType)
        do {
            let sealed = try AES.GCM.seal(passwordBytes, using: key, authenticating: aad)
            guard let combined = sealed.combined else {
                throw PairingSecurityError.unlockEncryptionFailed("AES-GCM 未返回合并密文")
            }
            return combined
        } catch let error as PairingSecurityError {
            throw error
        } catch {
            throw PairingSecurityError.unlockEncryptionFailed(error.localizedDescription)
        }
    }

    public static func encryptUnlockPassword(
        _ password: String,
        masterSecret: Data,
        serverNonce: Data,
        clientNonce: Data,
        messageType: ProtocolMessageType = .unlockMacRequest
    ) throws -> Data {
        var bytes = Array(password.utf8)
        defer { SecureZeroing.wipe(&bytes) }
        return try encryptUnlockPasswordBytes(
            bytes,
            masterSecret: masterSecret,
            serverNonce: serverNonce,
            clientNonce: clientNonce,
            messageType: messageType
        )
    }

    /// Decrypts AES-GCM unlock ciphertext into a mutable UTF-8 byte array; the caller must wipe the returned array via `SecureZeroing.wipe(&bytes)`.
    public static func decryptUnlockPasswordBytes(
        _ sealedBoxData: Data,
        masterSecret: Data,
        serverNonce: Data,
        clientNonce: Data,
        messageType: ProtocolMessageType = .unlockMacRequest
    ) throws -> [UInt8] {
        let key = try deriveUnlockSessionKey(
            masterSecret: masterSecret,
            serverNonce: serverNonce,
            clientNonce: clientNonce
        )
        let aad = unlockAuthenticatedData(for: messageType)
        do {
            let box = try AES.GCM.SealedBox(combined: sealedBoxData)
            var plaintextData = try AES.GCM.open(box, using: key, authenticating: aad)
            defer { SecureZeroing.wipe(&plaintextData) }
            return Array(plaintextData)
        } catch {
            throw PairingSecurityError.unlockDecryptionFailed
        }
    }
}

public struct PairingKeyStore {
    public let directoryURL: URL
    public let keyFileURL: URL

    /// 默认密钥目录：`~/Library/Application Support/Koala/`。
    public static func defaultDirectoryURL(
        applicationSupportDirectory: URL? = nil
    ) -> URL {
        let baseAppSupport = applicationSupportDirectory
            ?? FileManager.default.urls(
                for: .applicationSupportDirectory,
                in: .userDomainMask
            ).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        return baseAppSupport.appendingPathComponent("Koala", isDirectory: true)
    }

    public init(directoryURL: URL? = nil) {
        if let customDirectory = directoryURL {
            self.directoryURL = customDirectory
        } else {
            self.directoryURL = Self.defaultDirectoryURL()
        }
        self.keyFileURL = self.directoryURL.appendingPathComponent("pairing.key", isDirectory: false)
    }

    public func loadOrCreateSecretKey() throws -> Data {
        let fileManager = FileManager.default
        if !fileManager.fileExists(atPath: directoryURL.path) {
            try fileManager.createDirectory(
                at: directoryURL,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
        }
        _ = chmod(directoryURL.path, 0o700)

        if fileManager.fileExists(atPath: keyFileURL.path) {
            _ = chmod(keyFileURL.path, 0o600)
            let rawContent = try Data(contentsOf: keyFileURL)
            if let text = String(data: rawContent, encoding: .utf8) {
                let trimmed = text.trimmingCharacters(inSpaceAndNewlines: true)
                if let decodedHex = Data(hexEncoded: trimmed),
                   decodedHex.count >= PairingCredentials.minimumKeyByteCount {
                    return decodedHex
                }
            }
            if rawContent.count >= PairingCredentials.minimumKeyByteCount {
                return rawContent
            }
            throw PairingSecurityError.keyTooShort(byteCount: rawContent.count)
        }

        let secret = try PairingCrypto.generateRandomBytes(count: PairingCredentials.defaultKeyByteCount)
        try writeSecretAtomicallyWith0600(secret)
        return secret
    }

    private func writeSecretAtomicallyWith0600(_ secret: Data) throws {
        let hexLine = secret.map { String(format: "%02x", $0) }.joined() + "\n"
        let encoded = Data(hexLine.utf8)
        let path = keyFileURL.path
        let fd = open(path, O_WRONLY | O_CREAT | O_TRUNC, S_IRUSR | S_IWUSR)
        guard fd >= 0 else {
            let message = String(cString: strerror(errno))
            throw PairingSecurityError.fileOperationFailed("open(\(path)): \(message)")
        }
        defer { close(fd) }
        guard fchmod(fd, S_IRUSR | S_IWUSR) == 0 else {
            let message = String(cString: strerror(errno))
            throw PairingSecurityError.fileOperationFailed("fchmod(\(path)): \(message)")
        }
        let written = encoded.withUnsafeBytes { buffer -> Int in
            guard let base = buffer.baseAddress else { return 0 }
            return Darwin.write(fd, base, buffer.count)
        }
        guard written == encoded.count else {
            throw PairingSecurityError.fileOperationFailed("写入字节数不完整：\(written)/\(encoded.count)")
        }
    }
}

public final class ServerSessionSecurityGate {
    public struct AuthenticatedSessionNonces: Equatable, Sendable {
        public let serverNonce: Data
        public let clientNonce: Data

        public init(serverNonce: Data, clientNonce: Data) {
            self.serverNonce = serverNonce
            self.clientNonce = clientNonce
        }
    }

    public enum State: Equatable {
        case awaitingHello
        case awaitingAuthenticationResponse(hello: HelloPayload, serverNonce: Data)
        case authenticated(hello: HelloPayload, serverNonce: Data, clientNonce: Data)
        case terminated
    }

    private let masterSecret: Data
    public private(set) var state: State = .awaitingHello
    public private(set) var authenticatedInitialDisplaySource: DisplaySourceTarget?
    /// The installation identifier a phone on protocol 11 or later sent with its authentication response; nil
    /// for an older phone, a phone that sent none, or before authentication succeeds.
    public private(set) var authenticatedInstallationIdentifier: Data?
    private let peerProtocolVersionLock = NSLock()
    private var recordedPeerProtocolVersion: UInt16?

    /// The protocol version the peer announced in its `hello`, kept after authentication fails; nil before a
    /// `hello` arrived. The Mac reads it from any queue to decide what a message to this peer may contain.
    public var peerProtocolVersion: UInt16? {
        peerProtocolVersionLock.lock()
        defer { peerProtocolVersionLock.unlock() }
        return recordedPeerProtocolVersion
    }

    public init(masterSecret: Data) {
        self.masterSecret = masterSecret
    }

    public var isAuthenticated: Bool {
        if case .authenticated = state {
            return true
        }
        return false
    }

    public var authenticatedHello: HelloPayload? {
        if case .authenticated(let hello, _, _) = state {
            return hello
        }
        return nil
    }

    public var authenticatedNonces: AuthenticatedSessionNonces? {
        if case .authenticated(_, let serverNonce, let clientNonce) = state {
            return AuthenticatedSessionNonces(serverNonce: serverNonce, clientNonce: clientNonce)
        }
        return nil
    }

    public enum GateDecision: Equatable {
        case sendChallenge(AuthenticationChallengePayload)
        case authenticationSucceeded(AuthenticationResultPayload, HelloPayload)
        case authenticationRejected(AuthenticationResultPayload)
        case allowAuthenticatedMessage(ProtocolMessage)
    }

    public func processIncomingMessage(_ message: ProtocolMessage) throws -> GateDecision {
        switch state {
        case .awaitingHello:
            guard case .hello(let hello) = message else {
                state = .terminated
                throw PairingSecurityError.unauthenticatedMessageRejected(message.messageType)
            }
            peerProtocolVersionLock.lock()
            recordedPeerProtocolVersion = hello.protocolVersion
            peerProtocolVersionLock.unlock()
            guard hello.protocolVersion >= ProtocolConstants.minimumSupportedProtocolVersion,
                  hello.protocolVersion <= ProtocolConstants.protocolVersion else {
                state = .terminated
                throw PairingSecurityError.protocolVersionMismatch(
                    clientVersion: hello.protocolVersion,
                    serverVersion: ProtocolConstants.protocolVersion
                )
            }
            let serverNonce = try PairingCrypto.generateRandomBytes(count: 32)
            state = .awaitingAuthenticationResponse(hello: hello, serverNonce: serverNonce)
            // 只对协议 8+ 的手机附带 keyHint；旧版手机解码 challenge 后会检查尾部字节，多出的 12 字节会让它断开。
            let keyHint: Data? = hello.protocolVersion >= ProtocolConstants.keyHintMinimumProtocolVersion
                ? try PairingCrypto.computeKeyHint(masterSecret: masterSecret, serverNonce: serverNonce)
                : nil
            return .sendChallenge(AuthenticationChallengePayload(serverNonce: serverNonce, keyHint: keyHint))

        case .awaitingAuthenticationResponse(let hello, let serverNonce):
            let clientNonce: Data
            let clientHMAC: Data
            let initialDisplaySource: DisplaySourceTarget
            var installationIdentifier: Data?
            let isValid: Bool
            if hello.protocolVersion >= ProtocolConstants.displaySourceMinimumProtocolVersion {
                guard case .authenticationResponseWithInitialDisplaySource(let response) = message else {
                    state = .terminated
                    throw PairingSecurityError.unauthenticatedMessageRejected(message.messageType)
                }
                clientNonce = response.clientNonce
                clientHMAC = response.clientHMAC
                initialDisplaySource = response.initialTarget
                if hello.protocolVersion >= ProtocolConstants.sessionTakeoverMinimumProtocolVersion {
                    installationIdentifier = response.installationIdentifier
                }
                isValid = try PairingCrypto.verifyClientHMAC(
                    clientHMAC,
                    masterSecret: masterSecret,
                    serverNonce: serverNonce,
                    clientNonce: clientNonce,
                    helloProtocolVersion: hello.protocolVersion,
                    initialDisplaySource: initialDisplaySource
                )
            } else {
                guard case .authenticationResponse(let response) = message else {
                    state = .terminated
                    throw PairingSecurityError.unauthenticatedMessageRejected(message.messageType)
                }
                clientNonce = response.clientNonce
                clientHMAC = response.clientHMAC
                initialDisplaySource = .virtualDisplay
                isValid = try PairingCrypto.verifyClientHMAC(
                    clientHMAC,
                    masterSecret: masterSecret,
                    serverNonce: serverNonce,
                    clientNonce: clientNonce
                )
            }
            if isValid {
                let serverHMAC = try PairingCrypto.computeServerHMAC(
                    masterSecret: masterSecret,
                    serverNonce: serverNonce,
                    clientNonce: clientNonce
                )
                state = .authenticated(hello: hello, serverNonce: serverNonce, clientNonce: clientNonce)
                authenticatedInitialDisplaySource = initialDisplaySource
                authenticatedInstallationIdentifier = installationIdentifier
                let result = AuthenticationResultPayload(
                    isAuthenticated: true,
                    serverHMAC: serverHMAC,
                    message: "OK"
                )
                return .authenticationSucceeded(result, hello)
            } else {
                state = .terminated
                let result = AuthenticationResultPayload(
                    isAuthenticated: false,
                    reason: ProtocolReason(.authenticationFailed)
                )
                return .authenticationRejected(result)
            }

        case .authenticated(let hello, _, _):
            if message.messageType.isDisplaySourceProtocolMessage,
               hello.protocolVersion < ProtocolConstants.displaySourceMinimumProtocolVersion ||
                message.messageType == .authenticationResponseWithInitialDisplaySource {
                state = .terminated
                throw PairingSecurityError.unauthenticatedMessageRejected(message.messageType)
            }
            switch message {
            case .hello, .authenticationChallenge, .authenticationResponse, .authenticationResult:
                state = .terminated
                throw PairingSecurityError.unauthenticatedMessageRejected(message.messageType)
            default:
                return .allowAuthenticatedMessage(message)
            }

        case .terminated:
            throw PairingSecurityError.unauthenticatedMessageRejected(message.messageType)
        }
    }
}

public enum TerminalQRCodeRenderer {
    public static func renderUTF8QRCode(for content: String) -> String {
        #if canImport(CoreImage)
        guard let filter = CIFilter(name: "CIQRCodeGenerator") else {
            return "[QR 生成不可用]"
        }
        filter.setValue(Data(content.utf8), forKey: "inputMessage")
        filter.setValue("M", forKey: "inputCorrectionLevel")
        guard let outputImage = filter.outputImage else {
            return "[QR 生成失败]"
        }

        let extent = outputImage.extent.integral
        let width = Int(extent.width)
        let height = Int(extent.height)
        guard width > 0 && height > 0 && width <= 256 && height <= 256 else {
            return "[QR 尺寸异常]"
        }

        var pixels = [UInt8](repeating: 255, count: width * height * 4)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let context = CIContext(options: [.useSoftwareRenderer: true])
        context.render(
            outputImage,
            toBitmap: &pixels,
            rowBytes: width * 4,
            bounds: extent,
            format: .RGBA8,
            colorSpace: colorSpace
        )

        // CIQRCodeGenerator already includes a 1-module quiet zone; add 1 more white module border.
        let border = 1
        let paddedWidth = width + border * 2
        let paddedHeight = height + border * 2

        func isWhiteModule(x: Int, y: Int) -> Bool {
            let srcX = x - border
            let srcY = y - border
            guard srcX >= 0, srcX < width, srcY >= 0, srcY < height else {
                return true
            }
            let idx = (srcY * width + srcX) * 4
            return pixels[idx] > 128
        }

        // Render white as full block and dark as space so dark-mode and light-mode terminals
        // both preserve a crisp bright quiet zone around the QR modules.
        var lines: [String] = []
        var row = 0
        while row < paddedHeight {
            var line = ""
            line.reserveCapacity(paddedWidth)
            for col in 0..<paddedWidth {
                let topWhite = isWhiteModule(x: col, y: row)
                let bottomWhite = (row + 1 < paddedHeight) ? isWhiteModule(x: col, y: row + 1) : true
                switch (topWhite, bottomWhite) {
                case (true, true):
                    line.append("█")
                case (true, false):
                    line.append("▀")
                case (false, true):
                    line.append("▄")
                case (false, false):
                    line.append(" ")
                }
            }
            lines.append(line)
            row += 2
        }
        return lines.joined(separator: "\n")
        #else
        return "[当前平台不支持 CoreImage QR 渲染]"
        #endif
    }
}

extension String {
    func trimmingCharacters(inSpaceAndNewlines _: Bool) -> String {
        trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

public extension Data {
    init?(hexEncoded hexString: String) {
        let cleaned = hexString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard cleaned.count % 2 == 0, !cleaned.isEmpty else {
            return nil
        }
        var bytes: [UInt8] = []
        bytes.reserveCapacity(cleaned.count / 2)
        var index = cleaned.startIndex
        while index < cleaned.endIndex {
            let nextIndex = cleaned.index(index, offsetBy: 2)
            guard let byte = UInt8(cleaned[index..<nextIndex], radix: 16) else {
                return nil
            }
            bytes.append(byte)
            index = nextIndex
        }
        self.init(bytes)
    }
}
