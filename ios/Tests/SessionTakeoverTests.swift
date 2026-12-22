import XCTest
import Network
import UIKit
import KoalaShared
@testable import Koala

/// A channel the session client uses in place of a network connection; it records what the phone sent.
private final class TakeoverMockChannel: ClientSessionTransportChannel {
    let remoteDescription: String
    var onMessage: ((ProtocolMessage) -> Void)?
    var onDisconnect: ((Error?) -> Void)?
    var onReady: (() -> Void)?
    var onWaiting: ((NWError) -> Void)?
    let messageDeliveryQueue: DispatchQueue? = nil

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
        didClose = true
    }
}

private final class TakeoverMockRelayBridge: PhoneRelayBridging, @unchecked Sendable {
    var onPhaseChange: (@Sendable (PhoneRelayBridgePhase) -> Void)?
    let terminalErrorSnapshot: Error? = nil

    func start(
        onBridgeFailure: @escaping @Sendable (Error) -> Void,
        completion: @escaping @Sendable (Result<UInt16, Error>) -> Void
    ) {
        completion(.success(49152))
    }

    func stop() {}
}

private final class TakeoverChannelRecorder {
    var legs: [ConnectionRaceLeg] = []
    var channels: [TakeoverMockChannel] = []
}

/// Protocol 11: when the Mac reports that another device took over, the phone stops every automatic
/// reconnect (relay, LAN, USB, network recovery, return to the foreground) until the user connects again,
/// and says why. Before this the phone took the close for a dropped connection, reconnected and took the
/// session back, and two phones kept taking it from each other.
final class SessionTakeoverTests: XCTestCase {
    private var suiteNames: [String] = []

    override func tearDown() {
        for name in suiteNames {
            UserDefaults().removePersistentDomain(forName: name)
        }
        suiteNames.removeAll()
        super.tearDown()
    }

    private func makeDefaults() throws -> UserDefaults {
        let name = "KoalaTestSuite.SessionTakeover.\(UUID().uuidString)"
        suiteNames.append(name)
        return try XCTUnwrap(UserDefaults(suiteName: name))
    }

    private func makeCredentials(
        host: String,
        relay: Bool,
        usbAvailable: Bool,
        usbPort: UInt16 = ProtocolConstants.defaultUSBDevicePort
    ) throws -> PairingCredentials {
        try PairingCredentials(
            secretKey: Data(repeating: 0x3C, count: 32),
            host: host,
            port: 47800,
            useTLS: false,
            serverName: "TakeoverTestMac",
            usbAvailable: usbAvailable,
            usbPort: usbPort,
            relayConfiguration: relay
                ? try RelayConfiguration(url: "wss://relay.example.com/koala-relay", token: "made-up-relay-token")
                : nil
        )
    }

    @MainActor
    private func makeClient(defaults: UserDefaults, recorder: TakeoverChannelRecorder) -> KoalaSessionClient {
        KoalaSessionClient(
            hostStore: SavedHostStore(defaults: defaults),
            userDefaults: defaults,
            isSimulatorEnvironment: false,
            // Short delays, so that a reconnect the phone should not make shows up within the wait below.
            fastReconnectDelaySeconds: 0.01,
            relayRaceDelaySeconds: 0.01,
            usbRelayGracePeriodSeconds: 0,
            legChannelFactory: { leg, _ in
                recorder.legs.append(leg)
                let channel = TakeoverMockChannel(remoteDescription: "takeover-\(leg.rawValue)")
                recorder.channels.append(channel)
                return channel
            },
            bonjourChannelFactory: { _, _ in
                let channel = TakeoverMockChannel(remoteDescription: "takeover-bonjour")
                recorder.channels.append(channel)
                return channel
            },
            relayBridgeFactory: { _, _, _, _ in TakeoverMockRelayBridge() },
            batteryStateProvider: { .unknown },
            enableNetworkPathMonitor: false
        )
    }

    /// Answers the phone's hello as a Mac would, up to the first display configuration.
    @MainActor
    private func completeSession(
        on channel: TakeoverMockChannel,
        client: KoalaSessionClient,
        secretKey: Data,
        expectedPath: SessionConnectionPath
    ) async throws {
        channel.onReady?()
        try await waitUntil { channel.sentMessages.contains { $0.messageType == .hello } }
        let hello = try XCTUnwrap(channel.sentMessages.first { $0.messageType == .hello })
        let gate = ServerSessionSecurityGate(masterSecret: secretKey)
        guard case .sendChallenge(let challenge) = try gate.processIncomingMessage(hello) else {
            return XCTFail("expected a challenge")
        }
        channel.onMessage?(.authenticationChallenge(challenge))
        try await waitUntil {
            channel.sentMessages.contains { $0.messageType == .authenticationResponseWithInitialDisplaySource }
        }
        let response = try XCTUnwrap(
            channel.sentMessages.first { $0.messageType == .authenticationResponseWithInitialDisplaySource }
        )
        guard case .authenticationSucceeded(let result, _) = try gate.processIncomingMessage(response) else {
            return XCTFail("expected the phone to authenticate")
        }
        channel.onMessage?(.authenticationResult(result))
        try await waitUntil { client.activeConnectionPath == expectedPath }
        channel.onMessage?(.displayConfiguration(DisplayConfigurationPayload(
            displayIdentifier: 1,
            logicalWidth: 526,
            logicalHeight: 1068,
            pixelWidth: 1052,
            pixelHeight: 2136,
            backingScaleFactor: 2,
            refreshRate: 60,
            orientation: .portrait,
            displaySizeTier: .largeText,
            activeCodec: .hevc
        )))
        try await waitUntil { client.connectionState.isConnected }
    }

    /// What the Mac does to a phone on protocol 11 that another device replaced: the notice, then the close.
    @MainActor
    private func takeOver(_ channel: TakeoverMockChannel, client: KoalaSessionClient) async throws {
        channel.onMessage?(.sessionTakenOver)
        channel.onDisconnect?(nil)
        try await waitUntil { client.sessionTakeover != nil }
    }

    /// The phone's automatic reconnect paths, each of which reconnected after a dropped session before.
    @MainActor
    private func driveEveryAutomaticReconnectPath(
        client: KoalaSessionClient,
        credentials: PairingCredentials
    ) {
        NotificationCenter.default.post(name: UIApplication.willEnterForegroundNotification, object: nil)
        let wifi = KoalaSessionClient.NetworkPathSnapshot(
            status: .satisfied,
            primaryInterfaceSignature: "wifi:en0",
            hasPhysicalInterface: true,
            physicalInterfaceSignature: "wifi:en0"
        )
        let offline = KoalaSessionClient.NetworkPathSnapshot(
            status: .unsatisfied,
            primaryInterfaceSignature: "none",
            hasPhysicalInterface: false,
            physicalInterfaceSignature: "none"
        )
        let cellular = KoalaSessionClient.NetworkPathSnapshot(
            status: .satisfied,
            primaryInterfaceSignature: "cellular:pdp_ip0",
            hasPhysicalInterface: true,
            physicalInterfaceSignature: "cellular:pdp_ip0"
        )
        client.handleNetworkPathUpdate(wifi)
        client.handleNetworkPathUpdate(offline)
        client.handleNetworkPathUpdate(cellular)
        // The timer callbacks of the reconnect and of the USB grace period end in these two.
        client.connectDirect(credentials: credentials, isAutoReconnect: true)
        if credentials.relayConfiguration != nil {
            client.scheduleRelayAfterUSBGrace(credentials: credentials, isAutoReconnect: true, showConnectingState: true)
        }
        // A dropped USB session restarts the listener this way.
        client.startUSBAutoListener(preserveConnectionError: false)
    }

    @MainActor
    private func assertStaysTakenOver(
        client: KoalaSessionClient,
        recorder: TakeoverChannelRecorder,
        channelCount: Int,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws {
        // Longer than every delay of the client above, so a reconnect would have made a channel by now.
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(recorder.channels.count, channelCount, "no new connection", file: file, line: line)
        XCTAssertNotNil(client.sessionTakeover, file: file, line: line)
        XCTAssertEqual(client.connectionState, .disconnected, file: file, line: line)
        XCTAssertNil(client.reconnectTask, file: file, line: line)
        XCTAssertNil(client.usbRelayGraceTask, file: file, line: line)
        XCTAssertFalse(client.hasUSBListenerForTesting, "the Mac's USB connector finds no listener", file: file, line: line)
        XCTAssertFalse(client.isLANBackoffReconnectActive, file: file, line: line)
    }

    @MainActor
    func testTakenOverRelaySessionMakesNoConnectionOnItsOwnAndSaysWhy() async throws {
        let defaults = try makeDefaults()
        let recorder = TakeoverChannelRecorder()
        let client = makeClient(defaults: defaults, recorder: recorder)
        defer { client.disconnect() }
        let credentials = try makeCredentials(
            host: "127.0.0.1",
            relay: true,
            usbAvailable: true,
            usbPort: allocateFreeLoopbackTestPort()
        )
        client.applyPairingCredentials(credentials)
        try await waitUntil { recorder.channels.count == 1 }
        let channel = recorder.channels[0]
        try await completeSession(on: channel, client: client, secretKey: credentials.secretKey, expectedPath: .relay)
        XCTAssertTrue(client.hasUSBListenerForTesting)

        try await takeOver(channel, client: client)

        XCTAssertTrue(channel.didClose)
        XCTAssertEqual(
            client.sessionTakeoverMessage,
            "另一台设备连接了「TakeoverTestMac」，这台手机已断开，不会自动重连。点「重新连接」可以把连接切回这台手机。"
        )
        XCTAssertNil(client.lastConnectionError, "the takeover card explains it; there is no error banner")
        driveEveryAutomaticReconnectPath(client: client, credentials: credentials)
        try await assertStaysTakenOver(client: client, recorder: recorder, channelCount: 1)
    }

    @MainActor
    func testTakenOverLANSessionMakesNoConnectionOnItsOwn() async throws {
        let defaults = try makeDefaults()
        let recorder = TakeoverChannelRecorder()
        let client = makeClient(defaults: defaults, recorder: recorder)
        defer { client.disconnect() }
        let credentials = try makeCredentials(host: "192.0.2.10", relay: false, usbAvailable: false)
        client.applyPairingCredentials(credentials)
        try await waitUntil { recorder.legs == [.lan] }
        let channel = recorder.channels[0]
        try await completeSession(on: channel, client: client, secretKey: credentials.secretKey, expectedPath: .lan)

        try await takeOver(channel, client: client)

        driveEveryAutomaticReconnectPath(client: client, credentials: credentials)
        try await assertStaysTakenOver(client: client, recorder: recorder, channelCount: 1)
    }

    @MainActor
    func testTakenOverUSBSessionClosesTheMacsNextUSBConnectionWithoutAHandshake() async throws {
        let defaults = try makeDefaults()
        let recorder = TakeoverChannelRecorder()
        let client = makeClient(defaults: defaults, recorder: recorder)
        defer { client.disconnect() }
        let credentials = try makeCredentials(
            host: "127.0.0.1",
            relay: false,
            usbAvailable: true,
            usbPort: allocateFreeLoopbackTestPort()
        )
        client.applyPairingCredentials(credentials)
        let usb = TakeoverMockChannel(remoteDescription: "usb")
        client.injectUSBIncomingChannelForTesting(usb, secretKey: credentials.secretKey)
        try await completeSession(on: usb, client: client, secretKey: credentials.secretKey, expectedPath: .usb)

        try await takeOver(usb, client: client)
        driveEveryAutomaticReconnectPath(client: client, credentials: credentials)
        try await assertStaysTakenOver(client: client, recorder: recorder, channelCount: 0)

        // The Mac's USB connector retries at once; the phone closes the connection without sending a hello,
        // as it does after giving up on an unpaired Mac.
        let retry = TakeoverMockChannel(remoteDescription: "usb-retry")
        client.injectUSBIncomingChannelForTesting(retry)
        retry.onReady?()
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertTrue(retry.didClose)
        XCTAssertTrue(retry.sentMessages.isEmpty, "no hello, so no handshake that would take the session back")
        XCTAssertNotNil(client.sessionTakeover)
    }

    /// The notice and the close each queue a main-actor task; when the close runs first, the phone must still
    /// end up taken over instead of reconnecting.
    @MainActor
    func testCloseHandledBeforeTheNoticeStillStopsTheReconnect() async throws {
        // The relay session ends in the race leg's disconnect handler, the USB session in the handshake's.
        for path in [SessionConnectionPath.relay, .usb] {
            let defaults = try makeDefaults()
            let recorder = TakeoverChannelRecorder()
            let client = makeClient(defaults: defaults, recorder: recorder)
            defer { client.disconnect() }
            let credentials = try makeCredentials(
                host: "127.0.0.1",
                relay: path == .relay,
                usbAvailable: true,
                usbPort: allocateFreeLoopbackTestPort()
            )
            client.applyPairingCredentials(credentials)
            let channel: TakeoverMockChannel
            if path == .relay {
                try await waitUntil { recorder.channels.count == 1 }
                channel = recorder.channels[0]
            } else {
                channel = TakeoverMockChannel(remoteDescription: "usb")
                client.injectUSBIncomingChannelForTesting(channel, secretKey: credentials.secretKey)
            }
            try await completeSession(on: channel, client: client, secretKey: credentials.secretKey, expectedPath: path)

            client.sessionTakenOverNoticeDelayNanosecondsForTesting = 1_500_000_000
            channel.onMessage?(.sessionTakenOver)
            channel.onDisconnect?(nil)
            try await waitUntil(timeout: 1.0) { client.sessionTakeover != nil }
            try await assertStaysTakenOver(client: client, recorder: recorder, channelCount: path == .relay ? 1 : 0)
        }
    }

    @MainActor
    func testReconnectButtonClearsTheTakeoverAndTakesTheSessionBack() async throws {
        let defaults = try makeDefaults()
        let recorder = TakeoverChannelRecorder()
        let client = makeClient(defaults: defaults, recorder: recorder)
        defer { client.disconnect() }
        let credentials = try makeCredentials(
            host: "127.0.0.1",
            relay: true,
            usbAvailable: true,
            usbPort: allocateFreeLoopbackTestPort()
        )
        client.applyPairingCredentials(credentials)
        try await waitUntil { recorder.channels.count == 1 }
        try await completeSession(
            on: recorder.channels[0],
            client: client,
            secretKey: credentials.secretKey,
            expectedPath: .relay
        )
        try await takeOver(recorder.channels[0], client: client)

        client.reconnectAfterSessionTakeover()

        XCTAssertNil(client.sessionTakeover)
        XCTAssertNil(client.sessionTakeoverMessage)
        XCTAssertTrue(client.hasUSBListenerForTesting, "USB listening is back on")
        try await waitUntil { recorder.channels.count == 2 }
        try await completeSession(
            on: recorder.channels[1],
            client: client,
            secretKey: credentials.secretKey,
            expectedPath: .relay
        )
        XCTAssertTrue(client.connectionState.isConnected)
    }

    @MainActor
    func testEveryUserConnectActionClearsTheTakeover() async throws {
        let defaults = try makeDefaults()
        let recorder = TakeoverChannelRecorder()
        let client = makeClient(defaults: defaults, recorder: recorder)
        defer { client.disconnect() }
        let credentials = try makeCredentials(host: "192.0.2.10", relay: false, usbAvailable: false)

        let actions: [(String, () -> Void)] = [
            ("pairing string or chosen Mac", { client.applyPairingCredentials(credentials) }),
            ("retry button", { client.retryLastDirectConnection() }),
            ("Bonjour Mac", {
                client.connectToBonjourEndpoint(
                    .hostPort(host: "192.0.2.10", port: 47800),
                    serviceName: "TakeoverTestMac",
                    secretKey: credentials.secretKey,
                    useTLS: false
                )
            }),
            ("starting USB listening by hand", { client.clearSessionTakeover() }),
            ("disconnect", { client.disconnect() })
        ]
        for (name, action) in actions {
            let channelsBefore = recorder.channels.count
            client.applyPairingCredentials(credentials)
            try await waitUntil { recorder.channels.count == channelsBefore + 1 }
            let channel = try XCTUnwrap(recorder.channels.last)
            try await completeSession(on: channel, client: client, secretKey: credentials.secretKey, expectedPath: .lan)
            try await takeOver(channel, client: client)

            action()
            XCTAssertNil(client.sessionTakeover, name)
        }
    }

    @MainActor
    func testNoticeOnAChannelThatIsNoLongerTheSessionIsIgnored() async throws {
        let defaults = try makeDefaults()
        let recorder = TakeoverChannelRecorder()
        let client = makeClient(defaults: defaults, recorder: recorder)
        defer { client.disconnect() }
        let credentials = try makeCredentials(host: "192.0.2.10", relay: false, usbAvailable: false)
        client.applyPairingCredentials(credentials)
        try await waitUntil { recorder.channels.count == 1 }
        let old = recorder.channels[0]
        try await completeSession(on: old, client: client, secretKey: credentials.secretKey, expectedPath: .lan)
        client.applyPairingCredentials(credentials)
        try await waitUntil { recorder.channels.count == 2 }
        try await completeSession(
            on: recorder.channels[1],
            client: client,
            secretKey: credentials.secretKey,
            expectedPath: .lan
        )

        old.onMessage?(.sessionTakenOver)
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertNil(client.sessionTakeover, "only the current session can be taken over")
        XCTAssertTrue(client.connectionState.isConnected)
    }

    @MainActor
    func testAuthenticationResponseCarriesTheInstallationIdentifierKeptInSettings() async throws {
        let defaults = try makeDefaults()
        let recorder = TakeoverChannelRecorder()
        let client = makeClient(defaults: defaults, recorder: recorder)
        defer { client.disconnect() }
        let credentials = try makeCredentials(host: "192.0.2.10", relay: false, usbAvailable: false)
        client.applyPairingCredentials(credentials)
        try await waitUntil { recorder.channels.count == 1 }
        let channel = recorder.channels[0]
        try await completeSession(on: channel, client: client, secretKey: credentials.secretKey, expectedPath: .lan)

        let stored = try XCTUnwrap(defaults.string(forKey: PhoneInstallationIdentifier.defaultsKey))
        let expected = PhoneInstallationIdentifier.bytes(of: try XCTUnwrap(UUID(uuidString: stored)))
        let response = channel.sentMessages.first { $0.messageType == .authenticationResponseWithInitialDisplaySource }
        guard case .authenticationResponseWithInitialDisplaySource(let payload) = response else {
            return XCTFail("expected the protocol 11 response")
        }
        XCTAssertEqual(payload.installationIdentifier, expected)
    }

    func testInstallationIdentifierIsCreatedOnceAndKept() throws {
        let defaults = try makeDefaults()
        let first = PhoneInstallationIdentifier.loadOrCreate(in: defaults)
        XCTAssertEqual(first.count, ProtocolConstants.installationIdentifierByteCount)
        XCTAssertEqual(PhoneInstallationIdentifier.loadOrCreate(in: defaults), first, "the same on every launch")
        XCTAssertNotEqual(
            PhoneInstallationIdentifier.loadOrCreate(in: try makeDefaults()),
            first,
            "another installation gets another identifier"
        )
    }

    func testUnreadableStoredIdentifierIsKeptAndALaunchUsesItsOwn() throws {
        for unreadable: Any in ["not-a-uuid", Data([0x01, 0x02])] {
            let defaults = try makeDefaults()
            defaults.set(unreadable, forKey: PhoneInstallationIdentifier.defaultsKey)
            let launch = PhoneInstallationIdentifier.loadOrCreate(in: defaults)
            XCTAssertEqual(launch.count, ProtocolConstants.installationIdentifierByteCount)
            XCTAssertNotEqual(PhoneInstallationIdentifier.loadOrCreate(in: defaults), launch, "not stored")
            XCTAssertEqual(
                defaults.object(forKey: PhoneInstallationIdentifier.defaultsKey) as? NSObject,
                unreadable as? NSObject,
                "a failed read keeps what was saved"
            )
        }
    }

    @MainActor
    func testMessageWithoutAKnownMacName() throws {
        let defaults = try makeDefaults()
        let client = KoalaSessionClient(
            hostStore: SavedHostStore(defaults: defaults),
            userDefaults: defaults,
            isSimulatorEnvironment: true,
            enableNetworkPathMonitor: false
        )
        client.sessionTakeover = SessionTakeoverNotice(macName: nil, reconnectTarget: nil)
        XCTAssertEqual(
            client.sessionTakeoverMessage,
            "另一台设备连接了这台 Mac，这台手机已断开，不会自动重连。点「重新连接」可以把连接切回这台手机。"
        )
        client.sessionTakeover = nil
        XCTAssertNil(client.sessionTakeoverMessage)
    }

    @MainActor
    private func waitUntil(timeout: TimeInterval = 1.5, condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() && Date() < deadline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertTrue(condition(), "condition not met within \(timeout) seconds")
    }
}
