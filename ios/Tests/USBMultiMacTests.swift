import XCTest
import Network
import UIKit
import KoalaShared
@testable import Koala

private final class MultiMacMockChannel: ClientSessionTransportChannel {
    let remoteDescription: String
    var onMessage: ((ProtocolMessage) -> Void)?
    var onDisconnect: ((Error?) -> Void)?
    var onReady: (() -> Void)?
    var onWaiting: ((NWError) -> Void)?

    private let lock = NSLock()
    private var storedSentMessages: [ProtocolMessage] = []
    private(set) var didClose = false

    init(remoteDescription: String) {
        self.remoteDescription = remoteDescription
    }

    var sentMessages: [ProtocolMessage] {
        lock.lock()
        defer { lock.unlock() }
        return storedSentMessages
    }

    func start() {}

    func send(_ message: ProtocolMessage, completion: ((Error?) -> Void)?) {
        lock.lock()
        storedSentMessages.append(message)
        lock.unlock()
        completion?(nil)
    }

    func close() {
        lock.lock()
        didClose = true
        lock.unlock()
    }
}

private final class MultiMacMockBridge: PhoneRelayBridging, @unchecked Sendable {
    private let lock = NSLock()
    private var storedTerminalError: Error?
    var onPhaseChange: (@Sendable (PhoneRelayBridgePhase) -> Void)?
    private(set) var stopCount = 0

    var terminalErrorSnapshot: Error? {
        lock.lock()
        defer { lock.unlock() }
        return storedTerminalError
    }

    func start(
        onBridgeFailure: @escaping @Sendable (Error) -> Void,
        completion: @escaping @Sendable (Result<UInt16, Error>) -> Void
    ) {
        completion(.success(49152))
    }

    func stop() {
        lock.lock()
        stopCount += 1
        lock.unlock()
    }
}

@MainActor
final class USBMultiMacTests: XCTestCase {
    private final class FakePasteboard: SessionPasteboard {
        var changeCount = 0
        var hasStrings = false
        var string: String?
    }

    private var suiteName = ""
    private var defaults: UserDefaults!
    private var store: SavedHostStore!
    private var createdChannels: [MultiMacMockChannel] = []

    override func setUp() async throws {
        suiteName = "KoalaTestSuite.USBMultiMac.\(UUID().uuidString)"
        defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        store = SavedHostStore(defaults: defaults)
        store.isUSBAutoListenEnabled = false
        createdChannels = []
    }

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: suiteName)
    }

    private func makeClient(
        simulator: Bool = false,
        allowLANChannels: Bool = true
    ) -> KoalaSessionClient {
        KoalaSessionClient(
            hostStore: store,
            userDefaults: defaults,
            isSimulatorEnvironment: simulator,
            directConnectTimeoutSeconds: 5,
            fastReconnectDelaySeconds: 3_600,
            backoffReconnectIntervalsSeconds: [3_600],
            relayRaceDelaySeconds: 0.02,
            usbRelayGracePeriodSeconds: 0,
            directChannelFactory: { _ in
                let channel = MultiMacMockChannel(remoteDescription: "lan-mock")
                self.createdChannels.append(channel)
                return channel
            },
            legChannelFactory: { leg, _ in
                let channel = MultiMacMockChannel(remoteDescription: "leg-mock-\(leg.rawValue)")
                self.createdChannels.append(channel)
                return channel
            },
            relayBridgeFactory: { _, _, _, _ in MultiMacMockBridge() },
            pasteboard: FakePasteboard(),
            batteryStateProvider: { .unknown },
            enableNetworkPathMonitor: false,
            audioOutput: nil
        )
    }

    private func makeCredentials(_ byte: UInt8, host: String, name: String, usbPort: UInt16 = 47801) throws -> PairingCredentials {
        try PairingCredentials(
            secretKey: Data(repeating: byte, count: 32),
            host: host,
            port: 47800,
            useTLS: false,
            serverName: name,
            usbAvailable: true,
            usbPort: usbPort,
            relayConfiguration: nil
        )
    }

    private func seed(_ credentials: PairingCredentials) {
        store.upsert(from: credentials)
    }

    private func waitUntil(
        timeout: TimeInterval = 2.0,
        condition: () -> Bool
    ) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() && Date() < deadline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertTrue(condition(), "等待条件在 \(timeout) 秒内未满足")
    }

    private func makeConfiguration() -> DisplayConfigurationPayload {
        DisplayConfigurationPayload(
            displayIdentifier: 1,
            logicalWidth: 390,
            logicalHeight: 844,
            pixelWidth: 780,
            pixelHeight: 1688,
            backingScaleFactor: 2,
            refreshRate: 60,
            orientation: .portrait,
            displaySizeTier: .standard,
            activeCodec: .hevc
        )
    }

    private func startProbe(on client: KoalaSessionClient, name: String) async throws -> MultiMacMockChannel {
        let channel = MultiMacMockChannel(remoteDescription: name)
        client.injectUSBIncomingChannelForTesting(channel, secretKey: nil)
        try await waitUntil { channel.onReady != nil || channel.didClose }
        if !channel.didClose {
            channel.onReady?()
            try await waitUntil { channel.sentMessages.contains { $0.messageType == .hello } }
        }
        return channel
    }

    private func hello(on channel: MultiMacMockChannel) throws -> HelloPayload {
        let message = try XCTUnwrap(channel.sentMessages.first { $0.messageType == .hello })
        guard case .hello(let payload) = message else {
            throw TransportError.connectionClosed
        }
        return payload
    }

    private func responseMessage(on channel: MultiMacMockChannel) throws -> ProtocolMessage {
        try XCTUnwrap(channel.sentMessages.first {
            $0.messageType == .authenticationResponseWithInitialDisplaySource ||
                $0.messageType == .authenticationResponse
        })
    }

    private func completeAutoSession(
        channel: MultiMacMockChannel,
        client: KoalaSessionClient,
        macKey: Data,
        expectedPath: SessionConnectionPath = .usb
    ) async throws {
        let helloMessage = try XCTUnwrap(channel.sentMessages.first { $0.messageType == .hello })
        let gate = ServerSessionSecurityGate(masterSecret: macKey)
        guard case .sendChallenge(let challenge) = try gate.processIncomingMessage(helloMessage) else {
            return XCTFail("应返回认证挑战")
        }
        channel.onMessage?(.authenticationChallenge(challenge))
        try await waitUntil { channel.sentMessages.contains { $0.messageType == .authenticationResponseWithInitialDisplaySource || $0.messageType == .authenticationResponse } }
        let response = try responseMessage(on: channel)
        guard case .authenticationSucceeded(let result, _) = try gate.processIncomingMessage(response) else {
            return XCTFail("Mac 应认证通过")
        }
        channel.onMessage?(.authenticationResult(result))
        try await waitUntil { client.activeConnectionPath == expectedPath }
        channel.onMessage?(.displayConfiguration(makeConfiguration()))
        try await waitUntil { client.connectionState.isConnected }
        XCTAssertEqual(client.activeConnectionPath, expectedPath)
    }

    func testKeyHintMatchesNonRecentMacAndSwitchesCurrentMac() async throws {
        let macA = try makeCredentials(0x01, host: "203.0.113.1", name: "MacBook")
        let macB = try makeCredentials(0x02, host: "203.0.113.2", name: "Mac Studio")
        seed(macB)
        try await Task.sleep(nanoseconds: 20_000_000)
        seed(macA) // A 最近连接，排在前面；真实插着的是 B。
        XCTAssertEqual(store.savedHosts.first?.id, "203.0.113.1:47800")
        let oldTimestampB = try XCTUnwrap(store.savedHosts.first { $0.id == "203.0.113.2:47800" }?.lastConnectedTimestamp)

        let client = makeClient()
        defer { client.disconnect() }

        let channel = try await startProbe(on: client, name: "usb-mac-b")
        XCTAssertEqual(try hello(on: channel).protocolVersion, ProtocolConstants.protocolVersion)
        try await completeAutoSession(channel: channel, client: client, macKey: macB.secretKey)

        XCTAssertEqual(client.activeConnectionPath, .usb)
        XCTAssertEqual(client.activeCredentialsHostIDForTesting(), "203.0.113.2:47800")
        XCTAssertEqual(store.mostRecentCredentials?.secretKey, macB.secretKey)
        XCTAssertEqual(store.savedHosts.first?.id, "203.0.113.2:47800", "认证成功后 B 应更新为最近连接的 Mac")
        let newTimestampB = try XCTUnwrap(store.savedHosts.first { $0.id == "203.0.113.2:47800" }?.lastConnectedTimestamp)
        XCTAssertGreaterThan(newTimestampB, oldTimestampB)
        XCTAssertNil(client.usbAutoSelectionNoticeForTesting)
    }

    func testActiveRelaySessionToMacAIsNotInterruptedByUSBMacBAndNotifiesOnce() async throws {
        let macA = try makeCredentials(0x11, host: "127.0.0.1", name: "MacBook", usbPort: 47801)
        let macB = try makeCredentials(0x12, host: "203.0.113.2", name: "Mac Studio", usbPort: 47802)
        // A 配了中继，B 没有；Android? 只测试中继上连着 A。
        let relayA = try PairingCredentials(
            secretKey: macA.secretKey,
            host: macA.host,
            port: macA.port,
            useTLS: false,
            serverName: macA.serverName,
            usbAvailable: true,
            usbPort: macA.usbPort,
            relayConfiguration: try RelayConfiguration(url: "wss://relay.example.com/koala-relay", token: nil)
        )
        seed(macB)
        try await Task.sleep(nanoseconds: 20_000_000)
        seed(relayA)

        let client = makeClient()
        defer { client.disconnect() }
        client.applyPairingCredentials(relayA)
        try await waitUntil { !self.createdChannels.isEmpty }
        // 完成 A 的中继会话认证。
        let activeChannel = try XCTUnwrap(createdChannels.last)
        activeChannel.onReady?()
        try await waitUntil { activeChannel.sentMessages.contains { $0.messageType == .hello } }
        try await completeAutoSession(channel: activeChannel, client: client, macKey: macA.secretKey, expectedPath: .relay)
        XCTAssertEqual(client.activeConnectionPath, .relay)

        // USB 上来的是 B：不要打断 A，放弃握手并提示一次。
        let firstProbe = try await startProbe(on: client, name: "usb-mac-b-while-relay-a")
        let helloMessage = try XCTUnwrap(firstProbe.sentMessages.first { $0.messageType == .hello })
        let gateB = ServerSessionSecurityGate(masterSecret: macB.secretKey)
        guard case .sendChallenge(let challengeB) = try gateB.processIncomingMessage(helloMessage) else {
            return XCTFail("应返回认证挑战")
        }
        firstProbe.onMessage?(.authenticationChallenge(challengeB))
        try await waitUntil { firstProbe.didClose }
        XCTAssertTrue(client.connectionState.isConnected)
        XCTAssertEqual(client.activeConnectionPath, .relay)
        XCTAssertFalse(activeChannel.didClose, "不能打断当前中继上的 Mac A")
        XCTAssertEqual(client.usbAutoSelectionNoticeForTesting, "USB 上连着「Mac Studio」，要切换请在设置里选它")
        let firstNoticeID = client.windowActionNotice?.identifier

        // 同一次插线再来一次：仍然放弃，但不重复提示。
        let secondProbe = try await startProbe(on: client, name: "usb-mac-b-again")
        let secondHello = try XCTUnwrap(secondProbe.sentMessages.first { $0.messageType == .hello })
        let gateB2 = ServerSessionSecurityGate(masterSecret: macB.secretKey)
        guard case .sendChallenge(let challengeB2) = try gateB2.processIncomingMessage(secondHello) else {
            return XCTFail("应返回认证挑战")
        }
        secondProbe.onMessage?(.authenticationChallenge(challengeB2))
        try await waitUntil { secondProbe.didClose }
        XCTAssertEqual(client.windowActionNotice?.identifier, firstNoticeID, "同一次插线不重复提示")
        XCTAssertEqual(client.activeConnectionPath, .relay)
    }

    /// After the phone fell back to the relay, the Mac's next USB tunnel comes from the same Mac. The phone moves
    /// the session to USB without asking, as DESIGN.md says (USB takes over a relay session from the same entry).
    func testActiveRelaySessionToMacAMovesToUSBWhenTheCableCarriesMacA() async throws {
        let macA = try makeCredentials(0x13, host: "127.0.0.1", name: "MacBook", usbPort: 47801)
        let relayA = try PairingCredentials(
            secretKey: macA.secretKey,
            host: macA.host,
            port: macA.port,
            useTLS: false,
            serverName: macA.serverName,
            usbAvailable: true,
            usbPort: macA.usbPort,
            relayConfiguration: try RelayConfiguration(url: "wss://relay.example.com/koala-relay", token: nil)
        )
        seed(relayA)

        let client = makeClient()
        defer { client.disconnect() }
        client.applyPairingCredentials(relayA)
        try await waitUntil { !self.createdChannels.isEmpty }
        let relayChannel = try XCTUnwrap(createdChannels.last)
        relayChannel.onReady?()
        try await waitUntil { relayChannel.sentMessages.contains { $0.messageType == .hello } }
        try await completeAutoSession(channel: relayChannel, client: client, macKey: macA.secretKey, expectedPath: .relay)

        let usbProbe = try await startProbe(on: client, name: "usb-mac-a-while-relay-a")
        try await completeAutoSession(channel: usbProbe, client: client, macKey: macA.secretKey, expectedPath: .usb)
        XCTAssertTrue(relayChannel.didClose, "同一台 Mac 的 USB 认证后应关闭中继通道")
        XCTAssertEqual(client.activeConnectionPath, .usb)
        XCTAssertNil(client.usbAutoSelectionNoticeForTesting, "同一台 Mac 不应提示切换")
    }

    func testUnpairedUSBMacWithKeyHintAbandonsWithSingleNoticeAndStopsProbing() async throws {
        let macA = try makeCredentials(0x21, host: "203.0.113.1", name: "MacBook")
        let stranger = try makeCredentials(0x99, host: "203.0.113.9", name: "陌生人 Mac")
        seed(macA)
        let client = makeClient()
        defer { client.disconnect() }

        let probe = try await startProbe(on: client, name: "usb-stranger")
        let helloMessage = try XCTUnwrap(probe.sentMessages.first { $0.messageType == .hello })
        let gate = ServerSessionSecurityGate(masterSecret: stranger.secretKey)
        guard case .sendChallenge(let challenge) = try gate.processIncomingMessage(helloMessage) else {
            return XCTFail("应返回认证挑战")
        }
        XCTAssertNotNil(challenge.keyHint)
        probe.onMessage?(.authenticationChallenge(challenge))
        try await waitUntil { probe.didClose }
        XCTAssertFalse(probe.sentMessages.contains {
            $0.messageType == .authenticationResponse || $0.messageType == .authenticationResponseWithInitialDisplaySource
        }, "没配对时不能用任何已保存密钥去试")
        XCTAssertEqual(client.usbAutoSelectionNoticeForTesting, "插着的这台 Mac 还没和这台手机配对，请在那台 Mac 上打开配对二维码扫码")
        XCTAssertTrue(client.isUSBKeySelectionAbandonedForTesting())

        // 后续重连（Mac 端每秒重试）静默关闭，不再发 hello、不再提示。
        let noticeID = client.windowActionNotice?.identifier
        let second = MultiMacMockChannel(remoteDescription: "usb-stranger-retry")
        client.injectUSBIncomingChannelForTesting(second, secretKey: nil)
        try await waitUntil { second.didClose }
        XCTAssertTrue(second.sentMessages.isEmpty)
        XCTAssertEqual(client.windowActionNotice?.identifier, noticeID)

        // 回到前台后恢复：允许再次发 hello 和提示（一次）。
        NotificationCenter.default.post(name: UIApplication.willEnterForegroundNotification, object: nil)
        try await Task.sleep(nanoseconds: 60_000_000)
        let third = MultiMacMockChannel(remoteDescription: "usb-stranger-foreground")
        client.injectUSBIncomingChannelForTesting(third, secretKey: nil)
        try await waitUntil { third.onReady != nil }
        third.onReady?()
        try await waitUntil { third.sentMessages.contains { $0.messageType == .hello } }
        let thirdHello = try XCTUnwrap(third.sentMessages.first { $0.messageType == .hello })
        let gate3 = ServerSessionSecurityGate(masterSecret: stranger.secretKey)
        guard case .sendChallenge(let challenge3) = try gate3.processIncomingMessage(thirdHello) else {
            return XCTFail("应返回认证挑战")
        }
        third.onMessage?(.authenticationChallenge(challenge3))
        try await waitUntil { third.didClose }
        XCTAssertNotEqual(client.windowActionNotice?.identifier, noticeID)
    }

    func testNoKeyHintFromProtocol7MacRotatesThroughSavedMacsOnceThenStops() async throws {
        let macA = try makeCredentials(0x31, host: "203.0.113.1", name: "MacBook")
        let macB = try makeCredentials(0x32, host: "203.0.113.2", name: "Mac Studio")
        // 只保存 A、B 两台；插着的是第三台已升级到协议 7 的未知 Mac（无 keyHint）。
        seed(macB)
        try await Task.sleep(nanoseconds: 20_000_000)
        seed(macA)
        XCTAssertEqual(store.savedHosts.count, 2)
        let client = makeClient()
        defer { client.disconnect() }

        let unknownNonce = { (index: Int) -> Data in Data(repeating: UInt8(0x40 + index), count: 32) }

        // 协议 7 旧 Mac 的挑战不带 keyHint。
        func staleChallenge(_ index: Int) -> AuthenticationChallengePayload {
            AuthenticationChallengePayload(serverNonce: unknownNonce(index), keyHint: nil)
        }

        // 第一台：A
        let ch1 = try await startProbe(on: client, name: "old-mac-1")
        XCTAssertEqual(try hello(on: ch1).protocolVersion, ProtocolConstants.protocolVersion)
        ch1.onMessage?(.authenticationChallenge(staleChallenge(1)))
        try await waitUntil { ch1.sentMessages.contains { $0.messageType == .authenticationResponseWithInitialDisplaySource || $0.messageType == .authenticationResponse } }
        XCTAssertTrue(try verifyHMAC(try responseMessage(on: ch1), key: macA.secretKey, nonce: unknownNonce(1)))
        XCTAssertFalse(try verifyHMAC(try responseMessage(on: ch1), key: macB.secretKey, nonce: unknownNonce(1)))
        ch1.onMessage?(.authenticationResult(AuthenticationResultPayload(isAuthenticated: false, serverHMAC: Data(), message: "HMAC 校验失败")))
        try await waitUntil { ch1.didClose }

        // 第二台：B
        let ch2 = try await startProbe(on: client, name: "old-mac-2")
        ch2.onMessage?(.authenticationChallenge(staleChallenge(2)))
        try await waitUntil { ch2.sentMessages.contains { $0.messageType == .authenticationResponseWithInitialDisplaySource || $0.messageType == .authenticationResponse } }
        XCTAssertTrue(try verifyHMAC(try responseMessage(on: ch2), key: macB.secretKey, nonce: unknownNonce(2)))
        ch2.onMessage?(.authenticationResult(AuthenticationResultPayload(isAuthenticated: false, serverHMAC: Data(), message: "HMAC 校验失败")))
        try await waitUntil { ch2.didClose }

        // 全部失败：提示一次「还没配对」，并停止轮换。
        XCTAssertEqual(client.usbAutoSelectionNoticeForTesting, "插着的这台 Mac 还没和这台手机配对，请在那台 Mac 上打开配对二维码扫码")
        XCTAssertTrue(client.isUSBKeySelectionAbandonedForTesting())
        let noticeID = client.windowActionNotice?.identifier

        let ch3 = MultiMacMockChannel(remoteDescription: "old-mac-3-stopped")
        client.injectUSBIncomingChannelForTesting(ch3, secretKey: nil)
        try await waitUntil { ch3.didClose }
        XCTAssertTrue(ch3.sentMessages.isEmpty, "停止轮换后不再连接也不再提示")
        XCTAssertEqual(client.windowActionNotice?.identifier, noticeID)
    }

    /// A Mac that rejects the automatic probe's hello because of the version: the next probe uses the Mac's
    /// version, read from the reason code from protocol 9 and from the text before. A code whose version cannot
    /// be read is unknown, so the next probe keeps the phone's version even though the text names one.
    func testUSBProbeVersionRejectionUsesTheCodeAndTheTextOnlyWithoutACode() async throws {
        let current = ProtocolConstants.protocolVersion
        let older = current - 1
        var codeOnly = AuthenticationResultPayload(
            isAuthenticated: false,
            reason: ProtocolReason(.protocolVersionMismatch, String(current), String(older))
        )
        codeOnly.message = ""
        let textOnly = AuthenticationResultPayload(
            isAuthenticated: false,
            message: "协议版本不匹配：客户端 v\(current)，服务端 v\(older)"
        )
        var unreadableCode = textOnly
        unreadableCode.reason = ProtocolReason(
            rawCode: ProtocolReasonCode.protocolVersionMismatch.rawValue,
            arguments: [String(current), "v\(older)"]
        )
        let cases: [(name: String, rejection: AuthenticationResultPayload, nextHelloVersion: UInt16)] = [
            ("code only", codeOnly, older),
            ("Mac before protocol 9", textOnly, older),
            ("unreadable version in the code", unreadableCode, current),
        ]
        for (index, testCase) in cases.enumerated() {
            let mac = try makeCredentials(UInt8(0x51 + index), host: "203.0.113.\(index + 1)", name: "Mac \(index)")
            seed(mac)
            let client = makeClient()
            defer { client.disconnect() }

            let first = try await startProbe(on: client, name: "probe-\(index)")
            XCTAssertEqual(try hello(on: first).protocolVersion, current, testCase.name)
            first.onMessage?(.authenticationResult(testCase.rejection))
            try await waitUntil { first.didClose }

            let next = try await startProbe(on: client, name: "probe-\(index)-next")
            XCTAssertEqual(try hello(on: next).protocolVersion, testCase.nextHelloVersion, testCase.name)
        }
    }

    func testSingleSavedMacWithoutKeyHintStillUsesItsKey() async throws {
        let macA = try makeCredentials(0x41, host: "127.0.0.1", name: "OnlyMac")
        seed(macA)
        let client = makeClient()
        defer { client.disconnect() }

        let channel = try await startProbe(on: client, name: "single-mac-usb")
        XCTAssertEqual(try hello(on: channel).protocolVersion, ProtocolConstants.protocolVersion)
        let nonce = Data(repeating: 0x55, count: 32)
        channel.onMessage?(.authenticationChallenge(AuthenticationChallengePayload(serverNonce: nonce, keyHint: nil)))
        try await waitUntil { channel.sentMessages.contains { $0.messageType == .authenticationResponseWithInitialDisplaySource || $0.messageType == .authenticationResponse } }
        XCTAssertTrue(try verifyHMAC(try responseMessage(on: channel), key: macA.secretKey, nonce: nonce))
        channel.onMessage?(.authenticationResult(AuthenticationResultPayload(isAuthenticated: false, serverHMAC: Data(), message: "HMAC 校验失败")))
        try await waitUntil { channel.didClose }
        XCTAssertTrue(client.isUSBKeySelectionAbandonedForTesting(), "单台 Mac 无 hint 认证失败后同样停止重试，直到回前台或重新插线")
    }

    func testMacSwitcherRowsForOneAndTwoHosts() throws {
        XCTAssertFalse(MacSwitcherPresentation.shouldShowSection(hostCount: 0))
        XCTAssertFalse(MacSwitcherPresentation.shouldShowSection(hostCount: 1))
        XCTAssertTrue(MacSwitcherPresentation.shouldShowSection(hostCount: 2))

        let now = Date(timeIntervalSince1970: 1_000_000)
        let macA = try makeCredentials(0x51, host: "203.0.113.1", name: "MacBook")
        let macB = try makeCredentials(0x52, host: "203.0.113.2", name: "Mac Studio")
        let hostA = SavedMacHost(
            id: "203.0.113.1:47800", displayName: "MacBook", host: macA.host, port: 47800,
            useTLS: false, secretKeyHex: macA.secretKey.map { String(format: "%02x", $0) }.joined(),
            lastConnectedTimestamp: now.timeIntervalSince1970 - 120, usbAvailable: true
        )
        let hostB = SavedMacHost(
            id: "203.0.113.2:47800", displayName: "Mac Studio", host: macB.host, port: 47800,
            useTLS: false, secretKeyHex: macB.secretKey.map { String(format: "%02x", $0) }.joined(),
            lastConnectedTimestamp: now.timeIntervalSince1970 - 7_200, usbAvailable: true
        )

        let oneRow = MacSwitcherPresentation.rows(
            hosts: [hostA], currentHostID: hostA.id, activeConnectionPath: .usb,
            isConnected: true, switchingHostID: nil, now: now
        )
        XCTAssertEqual(oneRow.count, 1)
        XCTAssertEqual(oneRow[0].detail, "USB")
        XCTAssertTrue(oneRow[0].isCurrent)
        XCTAssertEqual(oneRow[0].accessibilityIdentifier, "macSwitcher_203.0.113.1:47800")

        let rows = MacSwitcherPresentation.rows(
            hosts: [hostA, hostB], currentHostID: hostA.id, activeConnectionPath: .relay,
            isConnected: true, switchingHostID: hostB.id, now: now
        )
        XCTAssertEqual(rows.count, 2)
        XCTAssertEqual(rows[0].title, "MacBook")
        XCTAssertEqual(rows[0].detail, "中继")
        XCTAssertTrue(rows[0].isCurrent)
        XCTAssertEqual(rows[0].accessibilityLabel, "MacBook，当前，中继")
        XCTAssertEqual(rows[1].title, "Mac Studio")
        XCTAssertEqual(rows[1].detail, "上次连接 · 2 小时前")
        XCTAssertFalse(rows[1].isCurrent)
        XCTAssertTrue(rows[1].isSwitching)
        XCTAssertEqual(rows[1].accessibilityLabel, "Mac Studio，正在切换")
        XCTAssertEqual(rows[1].accessibilityIdentifier, "macSwitcher_203.0.113.2:47800")

        XCTAssertEqual(
            MacSwitcherPresentation.currentHostID(activeCredentials: macB, lastActiveHostID: hostA.id),
            "203.0.113.2:47800"
        )
        XCTAssertEqual(
            MacSwitcherPresentation.currentHostID(activeCredentials: nil, lastActiveHostID: hostA.id),
            hostA.id
        )
    }

    func testSwitchToSavedMacDisconnectsCurrentSessionThenConnectsSelectedMac() async throws {
        let macA = try makeCredentials(0x61, host: "192.0.2.10", name: "MacBook", usbPort: 47801)
        let macB = try makeCredentials(0x62, host: "192.0.2.20", name: "Mac Studio", usbPort: 47802)
        seed(macB)
        try await Task.sleep(nanoseconds: 20_000_000)
        seed(macA)
        let client = makeClient(simulator: true)
        defer { client.disconnect() }
        client.applyPairingCredentials(macA)
        try await waitUntil { !self.createdChannels.isEmpty }
        let channelA = try XCTUnwrap(createdChannels.last)
        channelA.onReady?()
        try await waitUntil { channelA.sentMessages.contains { $0.messageType == .hello } }
        try await completeAutoSession(channel: channelA, client: client, macKey: macA.secretKey, expectedPath: .lan)
        XCTAssertEqual(client.activeCredentialsHostIDForTesting(), macA.host + ":47800")

        let channelCountBeforeSwitch = createdChannels.count
        client.switchToSavedMac(id: macB.host + ":47800")
        XCTAssertTrue(channelA.didClose, "切换前必须先正常断开当前 Mac 会话，让 Mac 归还拉到手机屏的窗口")
        try await waitUntil { self.createdChannels.count > channelCountBeforeSwitch }
        let channelB = try XCTUnwrap(createdChannels.last)
        XCTAssertFalse(channelB === channelA)
        XCTAssertEqual(client.activeCredentialsHostIDForTesting(), macB.host + ":47800")
        XCTAssertEqual(client.switchingMacHostID, macB.host + ":47800", "切换进行中该行应显示进行中状态")
        XCTAssertEqual(client.connectionState, .connecting("\(macB.host):47800"))

        channelB.onReady?()
        try await waitUntil { channelB.sentMessages.contains { $0.messageType == .hello } }
        try await completeAutoSession(channel: channelB, client: client, macKey: macB.secretKey, expectedPath: .lan)
        XCTAssertNil(client.switchingMacHostID, "连接成功后清除进行中状态")
    }

    func testTwoLoopbackMacsSelectsCorrectOneByKeyHint() async throws {
        let studio = try makeCredentials(0x71, host: "127.0.0.1", name: "Mac Studio", usbPort: 47801)
        let macBook = try makeCredentials(0x72, host: "127.0.0.1", name: "MacBook Pro", usbPort: 47801)
        seed(macBook)
        try await Task.sleep(nanoseconds: 20_000_000)
        seed(studio)
        XCTAssertEqual(store.savedHosts.count, 2, "两台同 host:port 回环 Mac 必须共存")
        let studioID = SavedHostStore.hostIdentifier(for: studio)
        let bookID = SavedHostStore.hostIdentifier(for: macBook)
        XCTAssertNotEqual(studioID, bookID)
        XCTAssertEqual(Set(store.savedHosts.map(\.id)), [studioID, bookID])

        let client = makeClient()
        defer { client.disconnect() }
        let channel = try await startProbe(on: client, name: "usb-loopback-book")
        try await completeAutoSession(channel: channel, client: client, macKey: macBook.secretKey)
        XCTAssertEqual(client.activeCredentialsHostIDForTesting(), bookID)
        XCTAssertEqual(store.savedHosts.first?.id, bookID)
        XCTAssertEqual(setOfIDs(store.savedHosts.map(\.id)), Set([studioID, bookID]), "连接另一台后两台仍共存")

        let rows = MacSwitcherPresentation.rows(
            hosts: store.savedHosts,
            currentHostID: MacSwitcherPresentation.currentHostID(
                activeCredentials: store.mostRecentCredentials,
                lastActiveHostID: store.lastActiveHostID
            ),
            activeConnectionPath: .usb,
            isConnected: true,
            switchingHostID: nil
        )
        XCTAssertEqual(rows.count, 2)
        XCTAssertEqual(rows.first(where: { $0.title == "MacBook Pro" })?.isCurrent, true)
        XCTAssertEqual(rows.first(where: { $0.title == "Mac Studio" })?.isCurrent, false)
        XCTAssertEqual(rows.first(where: { $0.title == "Mac Studio" })?.detail.hasPrefix("上次连接 · "), true)
    }

    private func setOfIDs(_ ids: [String]) -> Set<String> { Set(ids) }

    func testUSBKeyHintNoticeUsesReadableFallbackWhenUSBMacHasNoName() async throws {
        let active = try makeCredentials(0x81, host: "127.0.0.1", name: "MacBook")
        let relayActive = try PairingCredentials(
            secretKey: active.secretKey, host: active.host, port: active.port, useTLS: false,
            serverName: active.serverName, usbAvailable: false,
            relayConfiguration: try RelayConfiguration(url: "wss://relay.example.com/koala-relay", token: nil)
        )
        let nameless = try makeCredentials(0x82, host: "127.0.0.1", name: "")
        seed(nameless)
        try await Task.sleep(nanoseconds: 20_000_000)
        seed(relayActive)
        let client = makeClient()
        defer { client.disconnect() }
        client.applyPairingCredentials(relayActive)
        try await waitUntil { !self.createdChannels.isEmpty }
        let activeChannel = try XCTUnwrap(createdChannels.last)
        activeChannel.onReady?()
        try await waitUntil { activeChannel.sentMessages.contains { $0.messageType == .hello } }
        try await completeAutoSession(channel: activeChannel, client: client, macKey: active.secretKey, expectedPath: .relay)

        let probe = try await startProbe(on: client, name: "usb-nameless")
        let helloMessage = try XCTUnwrap(probe.sentMessages.first { $0.messageType == .hello })
        let gate = ServerSessionSecurityGate(masterSecret: nameless.secretKey)
        guard case .sendChallenge(let challenge) = try gate.processIncomingMessage(helloMessage) else {
            return XCTFail("应返回认证挑战")
        }
        probe.onMessage?(.authenticationChallenge(challenge))
        try await waitUntil { probe.didClose }
        let notice = try XCTUnwrap(client.usbAutoSelectionNoticeForTesting)
        XCTAssertEqual(notice, "USB 上连着「Mac（USB）」，要切换请在设置里选它")
        XCTAssertFalse(notice.contains("loopback-"))
        XCTAssertFalse(notice.contains("127.0.0.1"))
    }

    // MARK: - Helpers

    private func verifyHMAC(_ message: ProtocolMessage, key: Data, nonce: Data) throws -> Bool {
        switch message {
        case .authenticationResponseWithInitialDisplaySource(let payload):
            return try PairingCrypto.verifyClientHMAC(
                payload.clientHMAC,
                masterSecret: key,
                serverNonce: nonce,
                clientNonce: payload.clientNonce,
                helloProtocolVersion: ProtocolConstants.protocolVersion,
                initialDisplaySource: payload.initialTarget
            )
        case .authenticationResponse(let payload):
            return try PairingCrypto.verifyClientHMAC(
                payload.clientHMAC,
                masterSecret: key,
                serverNonce: nonce,
                clientNonce: payload.clientNonce
            )
        default:
            return false
        }
    }
}
