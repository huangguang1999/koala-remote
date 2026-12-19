import XCTest
import Combine
import CoreMedia
import CoreVideo
import Darwin
import Network
import SwiftUI
import UIKit
import VideoToolbox
import KoalaShared
@testable import Koala

private struct UncheckedSendableBox<Value>: @unchecked Sendable {
    let value: Value
}

private final class ObjectWillChangeThreadRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    private var allEmissionsOnMainThread = true

    func record() {
        lock.lock()
        count += 1
        allEmissionsOnMainThread = allEmissionsOnMainThread && Thread.isMainThread
        lock.unlock()
    }

    func snapshot() -> (count: Int, allEmissionsOnMainThread: Bool) {
        lock.lock()
        defer { lock.unlock() }
        return (count, allEmissionsOnMainThread)
    }
}

private final class RelayMockClientTransportChannel: ClientSessionTransportChannel {
    let remoteDescription: String
    var onMessage: ((ProtocolMessage) -> Void)?
    var onDisconnect: ((Error?) -> Void)?
    var onReady: (() -> Void)?
    var onWaiting: ((NWError) -> Void)?

    private let lock = NSLock()
    private var storedSentMessages: [ProtocolMessage] = []
    private(set) var didStart = false
    private(set) var didClose = false

    init(remoteDescription: String) {
        self.remoteDescription = remoteDescription
    }

    var sentMessages: [ProtocolMessage] {
        lock.lock()
        defer { lock.unlock() }
        return storedSentMessages
    }

    func start() {
        didStart = true
    }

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

private final class RelayMockPhoneBridge: PhoneRelayBridging, @unchecked Sendable {
    private let lock = NSLock()
    private var storedTerminalError: Error?
    var onPhaseChange: (@Sendable (PhoneRelayBridgePhase) -> Void)?
    private(set) var startCount = 0
    private(set) var stopCount = 0
    private(set) var isWebSocketClosed = false

    var terminalErrorSnapshot: Error? {
        lock.lock()
        defer { lock.unlock() }
        return storedTerminalError
    }

    func simulateTerminalError(_ error: Error) {
        lock.lock()
        storedTerminalError = error
        lock.unlock()
    }

    func start(
        onBridgeFailure: @escaping @Sendable (Error) -> Void,
        completion: @escaping @Sendable (Result<UInt16, Error>) -> Void
    ) {
        lock.lock()
        startCount += 1
        lock.unlock()
        completion(.success(49152))
    }

    func stop() {
        lock.lock()
        stopCount += 1
        isWebSocketClosed = true
        lock.unlock()
    }
}

private final class FakeSessionPasteboard: SessionPasteboard {
    private var storedChangeCount = 0
    private(set) var changeCountReadCount = 0
    private(set) var hasStringsReadCount = 0
    private(set) var stringReadCount = 0
    private(set) var stringWriteCount = 0
    private var storedString: String?
    private var stringsAvailable = false

    var changeCount: Int {
        changeCountReadCount += 1
        return storedChangeCount
    }

    var hasStrings: Bool {
        hasStringsReadCount += 1
        return stringsAvailable
    }

    var string: String? {
        get {
            stringReadCount += 1
            return storedString
        }
        set {
            storedString = newValue
            stringsAvailable = newValue?.isEmpty == false
            stringWriteCount += 1
            storedChangeCount += 1
        }
    }

    var stringForInspection: String? { storedString }

    func simulateExternalText(_ text: String) {
        storedString = text
        stringsAvailable = true
        storedChangeCount += 1
    }

    func simulateExternalContentWithoutStrings() {
        storedString = "不应读取的内容"
        stringsAvailable = false
        storedChangeCount += 1
    }
}

private final class FakePhoneRelayWebSocket: RelayWebSocketConnection, @unchecked Sendable {
    private let lock = NSLock()
    private var receivers: [@Sendable (Result<RelayWebSocketMessage, Error>) -> Void] = []
    private var closed = false
    private var storedCloseCount = 0

    var closeCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return storedCloseCount
    }

    func receiveMessage(completion: @escaping @Sendable (Result<RelayWebSocketMessage, Error>) -> Void) {
        lock.lock()
        if closed {
            lock.unlock()
            completion(.failure(TransportError.connectionClosed))
            return
        }
        receivers.append(completion)
        lock.unlock()
    }

    func sendBinary(_ data: Data, completion: @escaping @Sendable (Error?) -> Void) {
        completion(nil)
    }

    func sendPing(completion: @escaping @Sendable (Error?) -> Void) {
        completion(nil)
    }

    func close() {
        lock.lock()
        guard !closed else {
            lock.unlock()
            return
        }
        closed = true
        storedCloseCount += 1
        let callbacks = receivers
        receivers.removeAll()
        lock.unlock()
        for callback in callbacks {
            callback(.failure(TransportError.connectionClosed))
        }
    }

    @discardableResult
    func emitPairedControlFrame() -> Bool {
        lock.lock()
        guard !closed, !receivers.isEmpty else {
            lock.unlock()
            return false
        }
        let callback = receivers.removeFirst()
        lock.unlock()
        callback(.success(.text(#"{"type":"paired","v":1}"#)))
        return true
    }
}

private final class FakePhoneRelayWebSocketConnector: PhoneRelayWebSocketConnecting, @unchecked Sendable {
    private let lock = NSLock()
    private var storedSockets: [FakePhoneRelayWebSocket] = []

    var sockets: [FakePhoneRelayWebSocket] {
        lock.lock()
        defer { lock.unlock() }
        return storedSockets
    }

    func connect(
        url: URL,
        authorizationHeader: String?,
        handshakeTimeoutSeconds: TimeInterval,
        completion: @escaping @Sendable (Result<RelayWebSocketConnection, Error>) -> Void
    ) {
        let socket = FakePhoneRelayWebSocket()
        lock.lock()
        storedSockets.append(socket)
        lock.unlock()
        completion(.success(socket))
    }
}

private final class WeakPhoneRelayBridgeBox {
    weak var bridge: PhoneRelayBridge?
}

private final class USBGraceRecorder {
    var legs: [ConnectionRaceLeg] = []
    var channels: [RelayMockClientTransportChannel] = []
    var bridges: [RelayMockPhoneBridge] = []
}

final class RelayConnectionTests: XCTestCase {
    private func makeCredentials(
        host: String = "192.0.2.10",
        secretByte: UInt8 = 0x5A,
        relayConfiguration: RelayConfiguration? = nil,
        useTLS: Bool = true,
        usbAvailable: Bool = false,
        usbPort: UInt16 = ProtocolConstants.defaultUSBDevicePort
    ) throws -> PairingCredentials {
        try PairingCredentials(
            secretKey: Data(repeating: secretByte, count: 32),
            host: host,
            port: 47800,
            useTLS: useTLS,
            serverName: "RelayTestMac",
            usbAvailable: usbAvailable,
            usbPort: usbPort,
            relayConfiguration: relayConfiguration
        )
    }

    private func makeRelayConfiguration(token: String? = "test-relay-token") throws -> RelayConfiguration {
        try RelayConfiguration(url: "wss://relay.example.com/koala-relay", token: token)
    }

    private func allocateEphemeralClosedLoopbackPort() throws -> UInt16 {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        XCTAssertGreaterThanOrEqual(fd, 0)
        defer { Darwin.close(fd) }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = 0
        address.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        let bindResult = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        XCTAssertEqual(bindResult, 0)
        var boundAddress = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let nameResult = withUnsafeMutablePointer(to: &boundAddress) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getsockname(fd, $0, &length)
            }
        }
        XCTAssertEqual(nameResult, 0)
        return UInt16(bigEndian: boundAddress.sin_port)
    }

    private func makeLoopbackCredentials(
        usbPort: UInt16,
        includeRelay: Bool = true,
        secretByte: UInt8 = 0x5A
    ) throws -> PairingCredentials {
        try makeCredentials(
            host: "127.0.0.1",
            secretByte: secretByte,
            relayConfiguration: includeRelay ? makeRelayConfiguration() : nil,
            useTLS: false,
            usbAvailable: true,
            usbPort: usbPort
        )
    }

    private func makeNetworkSnapshot(
        status: NWPath.Status,
        primary: String = "wifi:en0",
        physical: [String] = ["wifi:en0"],
        other: [String] = []
    ) -> KoalaSessionClient.NetworkPathSnapshot {
        let physicalSignature = physical.isEmpty ? "none" : physical.sorted().joined(separator: ",")
        let otherSignature = other.isEmpty ? "none" : other.sorted().joined(separator: ",")
        return KoalaSessionClient.NetworkPathSnapshot(
            status: status,
            primaryInterfaceSignature: primary,
            hasPhysicalInterface: !physical.isEmpty,
            physicalInterfaceSignature: physicalSignature,
            otherInterfaceSignature: otherSignature
        )
    }

    @MainActor
    private func completeMockSession(
        on channel: RelayMockClientTransportChannel,
        client: KoalaSessionClient,
        secretKey: Data,
        expectedPath: SessionConnectionPath,
        startsChannel: Bool = true
    ) async throws {
        if startsChannel {
            channel.onReady?()
        }
        try await waitUntil {
            channel.sentMessages.contains { $0.messageType == .hello }
        }
        let helloMessage = try XCTUnwrap(channel.sentMessages.first { $0.messageType == .hello })
        guard case .hello(let hello) = helloMessage else {
            return XCTFail("预期收到 Hello")
        }
        let responseType: ProtocolMessageType = hello.protocolVersion >= ProtocolConstants.displaySourceMinimumProtocolVersion
            ? .authenticationResponseWithInitialDisplaySource
            : .authenticationResponse
        let gate = ServerSessionSecurityGate(masterSecret: secretKey)
        guard case .sendChallenge(let challenge) = try gate.processIncomingMessage(helloMessage) else {
            return XCTFail("预期生成认证挑战")
        }
        channel.onMessage?(.authenticationChallenge(challenge))
        try await waitUntil {
            channel.sentMessages.contains { $0.messageType == responseType }
        }
        let responseMessage = try XCTUnwrap(
            channel.sentMessages.first { $0.messageType == responseType }
        )
        guard case .authenticationSucceeded(let result, _) = try gate.processIncomingMessage(responseMessage) else {
            return XCTFail("预期认证成功")
        }
        channel.onMessage?(.authenticationResult(result))
        try await waitUntil { client.activeConnectionPath == expectedPath }
        channel.onMessage?(
            .displayConfiguration(
                DisplayConfigurationPayload(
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
                )
            )
        )
        try await waitUntil { client.connectionState.isConnected }
        XCTAssertEqual(client.activeConnectionPath, expectedPath)
    }

    @MainActor
    private func failMockChannel(_ channel: RelayMockClientTransportChannel) async throws {
        try await waitUntil { channel.onDisconnect != nil }
        channel.onDisconnect?(TransportError.connectionClosed)
    }

    @MainActor
    private func makeUSBGraceClient(
        store: SavedHostStore,
        defaults: UserDefaults,
        graceSeconds: TimeInterval,
        fastReconnectDelaySeconds: TimeInterval = KoalaSessionClient.defaultFastReconnectDelaySeconds,
        clipboardPasteTimeoutSeconds: TimeInterval = 2.0,
        forceRelay: Bool = false,
        recorder: USBGraceRecorder,
        pasteboard: SessionPasteboard = UIPasteboard.general,
        batteryStateProvider: (() -> UIDevice.BatteryState)? = { .unknown },
        audioOutput: MacAudioOutput? = nil
    ) -> KoalaSessionClient {
        KoalaSessionClient(
            hostStore: store,
            userDefaults: defaults,
            isSimulatorEnvironment: false,
            fastReconnectDelaySeconds: fastReconnectDelaySeconds,
            forceRelayMode: forceRelay,
            relayRaceDelaySeconds: 0.02,
            usbRelayGracePeriodSeconds: graceSeconds,
            clipboardPasteTimeoutSeconds: clipboardPasteTimeoutSeconds,
            legChannelFactory: { leg, _ in
                recorder.legs.append(leg)
                let channel = RelayMockClientTransportChannel(remoteDescription: "usb-grace-\(leg.rawValue)")
                recorder.channels.append(channel)
                return channel
            },
            relayBridgeFactory: { _, _, _, _ in
                let bridge = RelayMockPhoneBridge()
                recorder.bridges.append(bridge)
                return bridge
            },
            pasteboard: pasteboard,
            batteryStateProvider: batteryStateProvider,
            enableNetworkPathMonitor: false,
            audioOutput: audioOutput
        )
    }

    @MainActor
    private func makeConnectedClipboardSession(
        pasteboard: FakeSessionPasteboard,
        clipboardPasteTimeoutSeconds: TimeInterval = 2.0
    ) async throws -> (
        client: KoalaSessionClient,
        channel: RelayMockClientTransportChannel,
        defaults: UserDefaults,
        suiteName: String,
        recorder: USBGraceRecorder,
        credentials: PairingCredentials
    ) {
        let suiteName = "KoalaTestSuite.Clipboard.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        let store = SavedHostStore(defaults: defaults)
        let credentials = try makeLoopbackCredentials(usbPort: allocateEphemeralClosedLoopbackPort())
        let recorder = USBGraceRecorder()
        let client = makeUSBGraceClient(
            store: store,
            defaults: defaults,
            graceSeconds: 0,
            clipboardPasteTimeoutSeconds: clipboardPasteTimeoutSeconds,
            recorder: recorder,
            pasteboard: pasteboard
        )
        client.applyPairingCredentials(credentials)
        try await waitUntil { recorder.channels.count == 1 }
        let channel = try XCTUnwrap(recorder.channels.first)
        try await completeMockSession(
            on: channel,
            client: client,
            secretKey: credentials.secretKey,
            expectedPath: .relay
        )
        return (client, channel, defaults, suiteName, recorder, credentials)
    }

    private func clipboardMessages(
        from channel: RelayMockClientTransportChannel
    ) -> [ClipboardTextPayload] {
        channel.sentMessages.compactMap { message in
            guard case .clipboardText(let payload) = message else { return nil }
            return payload
        }
    }

    private func clipboardPasteRequests(
        from channel: RelayMockClientTransportChannel
    ) -> [ClipboardPasteRequestPayload] {
        channel.sentMessages.compactMap { message in
            guard case .clipboardPasteRequest(let payload) = message else { return nil }
            return payload
        }
    }

    private func audioStreamRequests(
        from channel: RelayMockClientTransportChannel
    ) -> [AudioStreamRequestPayload] {
        channel.sentMessages.compactMap { message in
            guard case .audioStreamRequest(let payload) = message else { return nil }
            return payload
        }
    }

    @MainActor
    private func assertLegacyMacHasNoAudio(
        client: KoalaSessionClient,
        channel: RelayMockClientTransportChannel
    ) async throws {
        XCTAssertTrue(audioStreamRequests(from: channel).isEmpty)
        let encoder = try AACAudioEncoder()
        channel.onMessage?(.audioConfiguration(encoder.configuration))
        for sequence in 1...6 {
            channel.onMessage?(.audioFrame(AudioFramePayload(
                sequenceNumber: UInt64(sequence),
                captureTimestampNanoseconds: 0,
                durationNanoseconds: 10_666_667,
                encodedData: Data([0x01])
            )))
        }
        try await Task.sleep(nanoseconds: 50_000_000)
        client.handleOneSecondTelemetryTick()
        XCTAssertEqual(client.macAudioStatistics.receivedFrameCount, 0)
    }

    private func commandVMessages(
        from channel: RelayMockClientTransportChannel
    ) -> [ProtocolMessage] {
        channel.sentMessages.filter { message in
            guard case .inputEvent(.modifiedCharacter(let character, let modifiers)) = message else {
                return false
            }
            return character == "v" && modifiers == [.command]
        }
    }

    @MainActor
    private func postWillEnterForeground() {
        NotificationCenter.default.post(name: UIApplication.willEnterForegroundNotification, object: nil)
    }

    func testConnectionRacePlannerWithoutRelayUsesOnlyLANAndIgnoresStaleRelayTimer() {
        var planner = ConnectionRacePlanner()
        let (attemptID, actions) = planner.beginAttempt(
            canAttemptLAN: true,
            hasRelayConfiguration: false,
            forceRelay: false
        )

        XCTAssertEqual(actions, [.startLeg(attemptIdentifier: attemptID, leg: .lan)])
        XCTAssertTrue(planner.handleRelayFallbackTimerFired(attemptIdentifier: attemptID).isEmpty)
        XCTAssertEqual(
            planner.handleLegAuthenticated(attemptIdentifier: attemptID, leg: .lan),
            [.promoteWinner(attemptIdentifier: attemptID, leg: .lan)]
        )
        XCTAssertEqual(planner.activeAttemptSnapshot?.winningLeg, .lan)
        XCTAssertFalse(planner.activeAttemptSnapshot?.isRelayTimerScheduled ?? true)
    }

    func testConnectionRacePlannerWaitsForRelayDelayThenWinnerCancelsLoser() {
        var planner = ConnectionRacePlanner(relayFallbackDelaySeconds: 0.3)
        let (attemptID, actions) = planner.beginAttempt(
            canAttemptLAN: true,
            hasRelayConfiguration: true,
            forceRelay: false
        )
        XCTAssertEqual(
            actions,
            [
                .startLeg(attemptIdentifier: attemptID, leg: .lan),
                .scheduleRelayFallbackTimer(attemptIdentifier: attemptID, delaySeconds: 0.3)
            ]
        )

        XCTAssertEqual(
            planner.handleRelayFallbackTimerFired(attemptIdentifier: attemptID),
            [.startLeg(attemptIdentifier: attemptID, leg: .relay)]
        )
        XCTAssertEqual(
            planner.handleLegAuthenticated(attemptIdentifier: attemptID, leg: .relay),
            [
                .cancelLeg(attemptIdentifier: attemptID, leg: .lan),
                .promoteWinner(attemptIdentifier: attemptID, leg: .relay)
            ]
        )
        XCTAssertTrue(planner.handleLegAuthenticated(attemptIdentifier: attemptID, leg: .lan).isEmpty)
        XCTAssertEqual(planner.activeAttemptSnapshot?.winningLeg, .relay)
    }

    func testConnectionRacePlannerLANWinBeforeDelayCancelsRelayTimer() {
        var planner = ConnectionRacePlanner()
        let (attemptID, _) = planner.beginAttempt(
            canAttemptLAN: true,
            hasRelayConfiguration: true,
            forceRelay: false
        )

        XCTAssertEqual(
            planner.handleLegAuthenticated(attemptIdentifier: attemptID, leg: .lan),
            [
                .cancelRelayFallbackTimer(attemptIdentifier: attemptID),
                .promoteWinner(attemptIdentifier: attemptID, leg: .lan)
            ]
        )
        XCTAssertTrue(planner.handleRelayFallbackTimerFired(attemptIdentifier: attemptID).isEmpty)
        XCTAssertFalse(planner.activeAttemptSnapshot?.startedLegs.contains(.relay) ?? false)
    }

    func testConnectionRacePlannerEarlyLANFailureStartsRelayAndPreservesRelayFailure() {
        var planner = ConnectionRacePlanner()
        let (attemptID, _) = planner.beginAttempt(
            canAttemptLAN: true,
            hasRelayConfiguration: true,
            forceRelay: false
        )
        let lanFailure = ConnectionRaceFailureRecord(leg: .lan, message: "局域网连接失败")
        XCTAssertEqual(
            planner.handleLegFailed(attemptIdentifier: attemptID, failure: lanFailure),
            [
                .cancelRelayFallbackTimer(attemptIdentifier: attemptID),
                .startLeg(attemptIdentifier: attemptID, leg: .relay)
            ]
        )

        let relayFailure = ConnectionRaceFailureRecord(
            leg: .relay,
            message: RelayConnectionError.macOffline.userFacingMessage,
            retryPolicy: .exponentialBackoff
        )
        XCTAssertEqual(
            planner.handleLegFailed(attemptIdentifier: attemptID, failure: relayFailure),
            [
                .failAttempt(
                    attemptIdentifier: attemptID,
                    leg: .relay,
                    message: RelayConnectionError.macOffline.userFacingMessage,
                    retryPolicy: .exponentialBackoff
                )
            ]
        )
        XCTAssertTrue(planner.activeAttemptSnapshot?.isTerminalFailureResolved ?? false)
    }

    func testConnectionRacePlannerForceRelaySkipsLANAndRequiresConfiguration() {
        var planner = ConnectionRacePlanner()
        let (relayAttemptID, relayActions) = planner.beginAttempt(
            canAttemptLAN: true,
            hasRelayConfiguration: true,
            forceRelay: true
        )
        XCTAssertEqual(relayActions, [.startLeg(attemptIdentifier: relayAttemptID, leg: .relay)])

        let (missingAttemptID, missingActions) = planner.beginAttempt(
            canAttemptLAN: true,
            hasRelayConfiguration: false,
            forceRelay: true
        )
        XCTAssertEqual(
            missingActions,
            [
                .failAttempt(
                    attemptIdentifier: missingAttemptID,
                    leg: .relay,
                    message: RelayConnectionError.notConfigured.userFacingMessage,
                    retryPolicy: .manualOnly
                )
            ]
        )
        XCTAssertFalse(missingActions.contains {
            if case .startLeg = $0 { return true }
            return false
        })
    }

    @MainActor
    func testSessionClientRoutingWithoutRelayAndWithForceRelay() async throws {
        let suiteName = "KoalaTestSuite.RelayRouting.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let store = SavedHostStore(defaults: defaults)
        store.isUSBAutoListenEnabled = false

        var standardLegs: [ConnectionRaceLeg] = []
        let standardClient = KoalaSessionClient(
            hostStore: store,
            userDefaults: defaults,
            isSimulatorEnvironment: false,
            relayRaceDelaySeconds: 0.02,
            legChannelFactory: { leg, _ in
                standardLegs.append(leg)
                return RelayMockClientTransportChannel(remoteDescription: "standard-\(leg.rawValue)")
            }
        )
        defer { standardClient.disconnect() }
        standardClient.applyPairingCredentials(try makeCredentials())
        try await Task.sleep(nanoseconds: 80_000_000)
        XCTAssertEqual(standardLegs, [.lan], "未配置中继时必须保持原来的单一路径")

        var forcedLegs: [ConnectionRaceLeg] = []
        let forcedClient = KoalaSessionClient(
            hostStore: store,
            userDefaults: defaults,
            isSimulatorEnvironment: false,
            forceRelayMode: true,
            relayRaceDelaySeconds: 0.02,
            legChannelFactory: { leg, _ in
                forcedLegs.append(leg)
                return RelayMockClientTransportChannel(remoteDescription: "forced-\(leg.rawValue)")
            }
        )
        defer { forcedClient.disconnect() }
        let relayCredentials = try makeCredentials(relayConfiguration: makeRelayConfiguration())
        forcedClient.applyPairingCredentials(relayCredentials)
        try await Task.sleep(nanoseconds: 80_000_000)
        XCTAssertEqual(forcedLegs, [.relay], "--force-relay 必须跳过局域网，只创建中继候选链路")

        store.upsert(from: relayCredentials)
        forcedClient.connectToBonjourEndpoint(
            .service(name: "RelayTestMac", type: "_koala._tcp", domain: "local.", interface: nil),
            serviceName: "RelayTestMac",
            secretKey: relayCredentials.secretKey,
            useTLS: true
        )
        try await Task.sleep(nanoseconds: 80_000_000)
        XCTAssertEqual(forcedLegs, [.relay, .relay], "强制中继时 Bonjour 入口也不能绕过限制直连局域网")
    }

    @MainActor
    func testSessionClientStartsRelayOnlyAfterConfiguredDelay() async throws {
        let suiteName = "KoalaTestSuite.RelayDelay.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let store = SavedHostStore(defaults: defaults)
        store.isUSBAutoListenEnabled = false

        var legs: [ConnectionRaceLeg] = []
        let client = KoalaSessionClient(
            hostStore: store,
            userDefaults: defaults,
            isSimulatorEnvironment: false,
            relayRaceDelaySeconds: 0.05,
            legChannelFactory: { leg, _ in
                legs.append(leg)
                return RelayMockClientTransportChannel(remoteDescription: leg.rawValue)
            }
        )
        defer { client.disconnect() }
        client.applyPairingCredentials(
            try makeCredentials(relayConfiguration: makeRelayConfiguration(), usbAvailable: true)
        )
        XCTAssertEqual(legs, [.lan])
        try await Task.sleep(nanoseconds: 120_000_000)
        XCTAssertEqual(legs, [.lan, .relay])
    }

    @MainActor
    func testBonjourWithSavedRelayUsesSameConnectionRace() async throws {
        let suiteName = "KoalaTestSuite.BonjourRelay.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let store = SavedHostStore(defaults: defaults)
        store.isUSBAutoListenEnabled = false
        let credentials = try makeCredentials(relayConfiguration: makeRelayConfiguration())
        store.upsert(from: credentials)

        var legs: [ConnectionRaceLeg] = []
        let client = KoalaSessionClient(
            hostStore: store,
            userDefaults: defaults,
            isSimulatorEnvironment: false,
            relayRaceDelaySeconds: 0.03,
            legChannelFactory: { leg, _ in
                legs.append(leg)
                return RelayMockClientTransportChannel(remoteDescription: "bonjour-\(leg.rawValue)")
            }
        )
        defer { client.disconnect() }
        client.connectToBonjourEndpoint(
            .service(name: "RelayTestMac", type: "_koala._tcp", domain: "local.", interface: nil),
            serviceName: "RelayTestMac",
            secretKey: credentials.secretKey,
            useTLS: true
        )

        XCTAssertEqual(legs, [.lan], "Bonjour 局域网候选必须先发起")
        XCTAssertEqual(client.connectionState, .connecting("RelayTestMac"))
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(legs, [.lan, .relay], "已保存中继配置的 Bonjour 连接也必须参加 300ms 竞速")
    }

    func testInMemoryRelayCredentialStoreRoundTripUpdateAndDelete() throws {
        let store = InMemoryRelayCredentialStore()
        let first = try makeRelayConfiguration(token: "first-test-token")
        let second = try RelayConfiguration(url: "wss://relay.example.com/other", token: nil)

        XCTAssertNil(store.loadRelayConfiguration(forHostIdentifier: "host-a"))
        store.saveRelayConfiguration(first, forHostIdentifier: "host-a")
        store.saveRelayConfiguration(second, forHostIdentifier: "host-b")
        XCTAssertEqual(store.loadRelayConfiguration(forHostIdentifier: "host-a"), first)
        XCTAssertEqual(store.loadRelayConfiguration(forHostIdentifier: "host-b"), second)

        store.saveRelayConfiguration(second, forHostIdentifier: "host-a")
        XCTAssertEqual(store.loadRelayConfiguration(forHostIdentifier: "host-a"), second)
        store.deleteRelayConfiguration(forHostIdentifier: "host-b")
        XCTAssertNil(store.loadRelayConfiguration(forHostIdentifier: "host-b"))
        store.saveRelayConfiguration(nil, forHostIdentifier: "host-a")
        XCTAssertNil(store.loadRelayConfiguration(forHostIdentifier: "host-a"))
    }

    @MainActor
    func testSavedHostStoreKeepsRelayOutOfUserDefaultsAndReloadsFromMemoryStore() throws {
        let suiteName = "KoalaTestSuite.RelayPersistence.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let relayStore = InMemoryRelayCredentialStore()
        let store = SavedHostStore(defaults: defaults, relayCredentialStore: relayStore)
        let configuration = try makeRelayConfiguration(token: "persistence-test-token")
        let credentials = try makeCredentials(relayConfiguration: configuration)
        let hostID = "\(credentials.host):\(credentials.port)"

        store.upsert(from: credentials)
        let persistedData = try XCTUnwrap(defaults.data(forKey: "Koala.SavedMacHosts.v1"))
        let persistedText = String(decoding: persistedData, as: UTF8.self)
        XCTAssertFalse(persistedText.contains("relayConfiguration"))
        XCTAssertFalse(persistedText.contains("relay.example.com"))
        XCTAssertFalse(persistedText.contains("persistence-test-token"))
        XCTAssertEqual(relayStore.loadRelayConfiguration(forHostIdentifier: hostID), configuration)

        let reloadedStore = SavedHostStore(defaults: defaults, relayCredentialStore: relayStore)
        XCTAssertEqual(reloadedStore.mostRecentCredentials, credentials)
        reloadedStore.remove(id: hostID)
        XCTAssertNil(relayStore.loadRelayConfiguration(forHostIdentifier: hostID))
    }

    @MainActor
    func testSavedHostStoreLegacyDataDecodesAndPairingWithoutRelayPreservesConfiguration() throws {
        let suiteName = "KoalaTestSuite.RelayLegacy.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let relayStore = InMemoryRelayCredentialStore()
        let credentials = try makeCredentials()
        let hostID = "\(credentials.host):\(credentials.port)"
        let legacyRecord: [String: Any] = [
            "id": hostID,
            "displayName": credentials.serverName,
            "host": credentials.host,
            "port": credentials.port,
            "useTLS": credentials.useTLS,
            "secretKeyHex": credentials.secretKeyHex,
            "lastConnectedTimestamp": 1234.0
        ]
        let legacyData = try JSONSerialization.data(withJSONObject: [legacyRecord])
        defaults.set(legacyData, forKey: "Koala.SavedMacHosts.v1")

        let store = SavedHostStore(defaults: defaults, relayCredentialStore: relayStore)
        let legacyHost = try XCTUnwrap(store.savedHosts.first)
        XCTAssertFalse(legacyHost.usbAvailable)
        XCTAssertEqual(legacyHost.usbPort, ProtocolConstants.defaultUSBDevicePort)
        XCTAssertNil(legacyHost.relayConfiguration)

        let configuration = try makeRelayConfiguration()
        store.updateRelayConfiguration(configuration, forHostID: hostID, matchingSecretKey: credentials.secretKey)
        store.upsert(from: credentials)
        XCTAssertEqual(
            store.mostRecentCredentials?.relayConfiguration,
            configuration,
            "同一 Mac 的旧配对串不含中继参数时，不得清掉已保存的中继配置"
        )

        let reloadedStore = SavedHostStore(defaults: defaults, relayCredentialStore: relayStore)
        XCTAssertEqual(reloadedStore.mostRecentCredentials?.relayConfiguration, configuration)
    }

    @MainActor
    func testInitialRelay4404UsesBackoffBut401StopsAutomaticRetry() async throws {
        let suiteName = "KoalaTestSuite.RelayRetry.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let store = SavedHostStore(defaults: defaults)
        store.isUSBAutoListenEnabled = false
        let credentials = try makeCredentials(relayConfiguration: makeRelayConfiguration())
        var channels: [RelayMockClientTransportChannel] = []
        let client = KoalaSessionClient(
            hostStore: store,
            userDefaults: defaults,
            isSimulatorEnvironment: false,
            backoffReconnectIntervalsSeconds: [30.0],
            forceRelayMode: true,
            legChannelFactory: { _, _ in
                let channel = RelayMockClientTransportChannel(remoteDescription: "relay-retry")
                channels.append(channel)
                return channel
            }
        )
        defer { client.disconnect() }

        client.applyPairingCredentials(credentials)
        let offlineChannel = try XCTUnwrap(channels.first)
        offlineChannel.onDisconnect?(RelayConnectionError.macOffline)
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertTrue(client.isLANBackoffReconnectActive)
        XCTAssertEqual(client.lastConnectionError?.message, "Mac 不在线：中继上没有这台 Mac")
        XCTAssertEqual(client.connectionDiagnosticsSnapshot.displayedFailure?.path, .relay)
        XCTAssertEqual(client.connectionDiagnosticsSnapshot.displayedFailure?.stage, .connectingRelay)
        XCTAssertEqual(
            client.connectionDiagnosticsSnapshot.displayedFailure?.reason,
            client.lastConnectionError?.message
        )
        XCTAssertEqual(channels.count, 1, "4404 必须等待退避，不能立即重试")

        client.applyPairingCredentials(credentials)
        XCTAssertEqual(channels.count, 2)
        channels[1].onDisconnect?(RelayConnectionError.unauthorizedToken)
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertFalse(client.isLANBackoffReconnectActive)
        XCTAssertEqual(client.lastConnectionError?.message, "中继令牌错误")
        XCTAssertEqual(channels.count, 2, "令牌错误不得自动重试")
    }

    func testRelayErrorChineseMessagesAndRetryPolicies() {
        XCTAssertEqual(RelayConnectionError.fromWebSocketCloseCode(4404), .macOffline)
        XCTAssertEqual(RelayConnectionError.fromWebSocketCloseCode(4429), .roomLimitExceeded)
        XCTAssertEqual(RelayConnectionError.fromWebSocketCloseCode(4413), .payloadOrBacklogTooLarge)
        XCTAssertEqual(RelayConnectionError.fromWebSocketCloseCode(1008), .dataBeforePaired)
        XCTAssertEqual(RelayConnectionError.fromHTTPStatusCode(401), .unauthorizedToken)
        XCTAssertEqual(RelayConnectionError.fromHTTPStatusCode(400), .invalidRoomIdentifier)

        XCTAssertEqual(ConnectionErrorFormatter.format(RelayConnectionError.macOffline), "Mac 不在线：中继上没有这台 Mac")
        XCTAssertEqual(ConnectionErrorFormatter.format(RelayConnectionError.unauthorizedToken), "中继令牌错误")
        XCTAssertEqual(ConnectionErrorFormatter.format(RelayConnectionError.unreachable(nil)), "连不上中继服务器")
        XCTAssertTrue(ConnectionErrorFormatter.format(RelayConnectionError.roomLimitExceeded).contains("上限"))
        XCTAssertTrue(ConnectionErrorFormatter.format(RelayConnectionError.payloadOrBacklogTooLarge).contains("上限"))
        XCTAssertEqual(ConnectionFailureRetryPolicy.fromRelayError(.macOffline), .exponentialBackoff)
        XCTAssertEqual(ConnectionFailureRetryPolicy.fromRelayError(.roomLimitExceeded), .exponentialBackoff)
        XCTAssertEqual(ConnectionFailureRetryPolicy.fromRelayError(.unauthorizedToken), .manualOnly)
        XCTAssertEqual(ConnectionFailureRetryPolicy.fromRelayError(.unreachable(nil)), .standard)
        XCTAssertTrue(RelayConnectionError.macOffline.requiresReconnectBackoff)
        XCTAssertTrue(RelayConnectionError.roomLimitExceeded.requiresReconnectBackoff)
        XCTAssertFalse(RelayConnectionError.unauthorizedToken.requiresReconnectBackoff)
        XCTAssertFalse(RelayConnectionError.invalidRoomIdentifier.requiresReconnectBackoff)
    }

    @MainActor
    func testAuthenticatedRelayConfigurationMessageUpdatesSavedHostStore() async throws {
        let suiteName = "KoalaTestSuite.RelayPush.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let store = SavedHostStore(defaults: defaults)
        store.isUSBAutoListenEnabled = false
        let credentials = try makeCredentials()
        var channels: [RelayMockClientTransportChannel] = []
        let client = KoalaSessionClient(
            hostStore: store,
            userDefaults: defaults,
            isSimulatorEnvironment: false,
            legChannelFactory: { leg, _ in
                XCTAssertEqual(leg, .lan)
                let channel = RelayMockClientTransportChannel(remoteDescription: "authenticated-lan")
                channels.append(channel)
                return channel
            }
        )
        defer { client.disconnect() }
        client.applyPairingCredentials(credentials)
        let channel = try XCTUnwrap(channels.first)

        channel.onReady?()
        try await waitUntil {
            channel.sentMessages.contains { $0.messageType == .hello }
        }
        let helloMessage = try XCTUnwrap(channel.sentMessages.first { $0.messageType == .hello })
        guard case .hello(let hello) = helloMessage else {
            return XCTFail("预期收到 Hello")
        }
        XCTAssertEqual(hello.protocolVersion, ProtocolConstants.protocolVersion)

        let gate = ServerSessionSecurityGate(masterSecret: credentials.secretKey)
        guard case .sendChallenge(let challenge) = try gate.processIncomingMessage(helloMessage) else {
            return XCTFail("预期生成认证挑战")
        }
        channel.onMessage?(.authenticationChallenge(challenge))
        try await waitUntil {
            channel.sentMessages.contains { $0.messageType == .authenticationResponseWithInitialDisplaySource }
        }
        let responseMessage = try XCTUnwrap(
            channel.sentMessages.first { $0.messageType == .authenticationResponseWithInitialDisplaySource }
        )
        guard case .authenticationSucceeded(let result, _) = try gate.processIncomingMessage(responseMessage) else {
            return XCTFail("预期认证成功")
        }
        channel.onMessage?(.authenticationResult(result))
        try await waitUntil { client.activeConnectionPath == .lan }

        let configuration = try makeRelayConfiguration(token: "pushed-test-token")
        channel.onMessage?(
            .relayConfiguration(
                RelayConfigurationPayload(url: configuration.url, token: configuration.token)
            )
        )
        try await waitUntil {
            store.mostRecentCredentials?.relayConfiguration == configuration
        }
        XCTAssertEqual(store.mostRecentCredentials?.relayConfiguration, configuration)
        XCTAssertEqual(channels.count, 1, "收到下发配置后应为下次连接保存，不应打断当前局域网会话")
        XCTAssertEqual(client.activeConnectionPath, .lan)
    }

    @MainActor
    func testLoopbackRelayWaitsForUSBGraceThenStartsOnlyRelay() async throws {
        let suiteName = "KoalaTestSuite.USBGrace.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let store = SavedHostStore(defaults: defaults)
        let usbPort = try allocateEphemeralClosedLoopbackPort()
        let credentials = try makeLoopbackCredentials(usbPort: usbPort)
        let recorder = USBGraceRecorder()
        let client = makeUSBGraceClient(store: store, defaults: defaults, graceSeconds: 0.12, recorder: recorder)
        defer { client.disconnect() }

        XCTAssertEqual(credentials.resolveConnectionAction(isSimulator: false), .listenUSB(port: usbPort))
        client.applyPairingCredentials(credentials)
        XCTAssertTrue(client.hasUSBListenerForTesting)
        XCTAssertTrue(recorder.legs.isEmpty)
        try await Task.sleep(nanoseconds: 40_000_000)
        XCTAssertTrue(recorder.legs.isEmpty, "USB 宽限期内不得创建局域网或中继候选")

        try await waitUntil { recorder.legs.count == 1 }
        XCTAssertEqual(recorder.legs, [.relay], "回环地址在宽限期后只能创建中继，不能连接手机自己的回环地址")
        XCTAssertEqual(recorder.bridges.count, 1)
        XCTAssertTrue(client.hasUSBListenerForTesting, "中继启动后 USB 监听必须保持")
    }

    @MainActor
    func testUnpluggedBatterySkipsUSBGraceAndStartsRelayImmediately() async throws {
        let suiteName = "KoalaTestSuite.UnpluggedGrace.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let store = SavedHostStore(defaults: defaults)
        let credentials = try makeLoopbackCredentials(usbPort: allocateEphemeralClosedLoopbackPort())
        let recorder = USBGraceRecorder()
        let client = makeUSBGraceClient(
            store: store,
            defaults: defaults,
            graceSeconds: 0.12,
            recorder: recorder,
            batteryStateProvider: { .unplugged }
        )
        defer { client.disconnect() }

        client.applyPairingCredentials(credentials)

        XCTAssertEqual(recorder.bridges.count, 1, "未接电源时应同步创建中继桥接，不等待 USB 宽限期")
        try await waitUntil { recorder.legs.count == 1 }
        XCTAssertEqual(recorder.legs, [.relay])
        XCTAssertEqual(recorder.channels.count, 1)
        XCTAssertTrue(client.hasUSBListenerForTesting, "直接中继仍保留 USB 监听，插线后可继续抢占")
    }

    @MainActor
    func testChargingBatteryKeepsUSBGraceBeforeStartingRelay() async throws {
        let suiteName = "KoalaTestSuite.ChargingGrace.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let store = SavedHostStore(defaults: defaults)
        let credentials = try makeLoopbackCredentials(usbPort: allocateEphemeralClosedLoopbackPort())
        let recorder = USBGraceRecorder()
        let client = makeUSBGraceClient(
            store: store,
            defaults: defaults,
            graceSeconds: 0.12,
            recorder: recorder,
            batteryStateProvider: { .charging }
        )
        defer { client.disconnect() }

        client.applyPairingCredentials(credentials)
        XCTAssertTrue(recorder.legs.isEmpty)
        try await Task.sleep(nanoseconds: 40_000_000)
        XCTAssertTrue(recorder.legs.isEmpty, "充电状态必须保留 USB 宽限期")
        try await waitUntil { recorder.legs.count == 1 }
        XCTAssertEqual(recorder.legs, [.relay])
        XCTAssertTrue(client.hasUSBListenerForTesting)
    }

    @MainActor
    func testForceRelayForegroundSkipsUSBListenerAndGrace() async throws {
        let suiteName = "KoalaTestSuite.ForceRelayForeground.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let store = SavedHostStore(defaults: defaults)
        let credentials = try makeLoopbackCredentials(usbPort: allocateEphemeralClosedLoopbackPort())
        store.upsert(from: credentials)
        let recorder = USBGraceRecorder()
        let client = makeUSBGraceClient(
            store: store,
            defaults: defaults,
            graceSeconds: 0.2,
            forceRelay: true,
            recorder: recorder
        )
        defer { client.disconnect() }
        NotificationCenter.default.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
        try await Task.sleep(nanoseconds: 20_000_000)

        let foregroundStart = Date()
        postWillEnterForeground()
        try await waitUntil { recorder.bridges.count == 1 }

        XCTAssertLessThan(Date().timeIntervalSince(foregroundStart), 0.18, "forceRelay 回前台不能经过 USB 宽限期")
        XCTAssertFalse(client.hasUSBListenerForTesting)
        try await waitUntil { recorder.legs.count == 1 }
        XCTAssertEqual(recorder.legs, [.relay])
    }

    @MainActor
    func testSatisfiedVPNOnlyPausesAutomaticRetryAndPhysicalRecoveryReconnects() async throws {
        let suiteName = "KoalaTestSuite.VPNOnlyAutomaticRetry.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let store = SavedHostStore(defaults: defaults)
        let credentials = try makeLoopbackCredentials(usbPort: allocateEphemeralClosedLoopbackPort())
        store.upsert(from: credentials)
        let recorder = USBGraceRecorder()
        let client = makeUSBGraceClient(
            store: store,
            defaults: defaults,
            graceSeconds: 0.12,
            fastReconnectDelaySeconds: 0.12,
            recorder: recorder,
            batteryStateProvider: { .unplugged }
        )
        defer { client.disconnect() }
        let wifi = makeNetworkSnapshot(status: .satisfied, other: ["other:utun5"])
        client.handleNetworkPathUpdate(wifi)
        client.applyPairingCredentials(credentials)
        try await waitUntil { recorder.channels.count == 1 }
        let firstChannel = try XCTUnwrap(recorder.channels.first)
        try await completeMockSession(
            on: firstChannel,
            client: client,
            secretKey: credentials.secretKey,
            expectedPath: .relay
        )

        firstChannel.onDisconnect?(TransportError.connectionClosed)
        try await waitUntil {
            if case .reconnecting = client.connectionState { return true }
            return false
        }
        client.handleNetworkPathUpdate(
            makeNetworkSnapshot(status: .satisfied, primary: "other:utun5", physical: [], other: ["other:utun5"])
        )

        XCTAssertTrue(client.isPhoneNetworkUnavailable)
        XCTAssertEqual(client.lastConnectionError?.message, KoalaSessionClient.phoneNetworkUnavailableMessage)
        XCTAssertEqual(client.usbListeningBannerTitle, "等待手机恢复网络")
        XCTAssertEqual(client.usbListeningBannerSubtitle, KoalaSessionClient.phoneNetworkUnavailableMessage)
        XCTAssertEqual(client.connectionDiagnosticsSnapshot.displayedFailure?.stage, .connectingRelay)
        XCTAssertTrue(client.connectionDiagnosticsSnapshot.events.contains { event in
            guard case .failed(let reason) = event.result else { return false }
            return reason == "手机网络不可用"
        })
        XCTAssertTrue(client.hasUSBListenerForTesting, "VPN-only 断网不能关闭 USB 监听")
        try await Task.sleep(nanoseconds: 250_000_000)
        XCTAssertEqual(recorder.bridges.count, 1, "自动重试必须在只有 VPN 隧道时暂停")

        client.handleNetworkPathUpdate(wifi)

        XCTAssertFalse(client.isPhoneNetworkUnavailable)
        XCTAssertNil(client.lastConnectionError)
        XCTAssertEqual(recorder.bridges.count, 2, "物理网络恢复应立即创建中继")
        try await waitUntil { recorder.legs.count == 2 }
        XCTAssertEqual(recorder.legs, [.relay, .relay])
        XCTAssertTrue(client.hasUSBListenerForTesting)
    }

    @MainActor
    func testVPNOnlyManualRetryConnectsAndFailureThenRecoversFromFailedState() async throws {
        let suiteName = "KoalaTestSuite.VPNOnlyManualRetry.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let store = SavedHostStore(defaults: defaults)
        let credentials = try makeLoopbackCredentials(usbPort: allocateEphemeralClosedLoopbackPort())
        let knownMacState = store.recordLastKnownMacState(reason: .serviceStopping, for: credentials)
        let recorder = USBGraceRecorder()
        let client = makeUSBGraceClient(
            store: store,
            defaults: defaults,
            graceSeconds: 0,
            forceRelay: true,
            recorder: recorder
        )
        defer { client.disconnect() }
        let wifiAndVPN = makeNetworkSnapshot(status: .satisfied, other: ["other:utun5"])
        let vpnOnly = makeNetworkSnapshot(
            status: .satisfied,
            primary: "other:utun5",
            physical: [],
            other: ["other:utun5"]
        )
        client.handleNetworkPathUpdate(wifiAndVPN)
        client.applyPairingCredentials(credentials)
        try await waitUntil { recorder.channels.count == 1 }
        try await failMockChannel(recorder.channels[0])
        try await waitUntil { client.lastConnectionError != nil }
        XCTAssertTrue(client.lastKnownMacState == knownMacState)

        client.handleNetworkPathUpdate(vpnOnly)
        XCTAssertTrue(client.isPhoneNetworkUnavailable)
        XCTAssertEqual(client.lastConnectionError?.message, KoalaSessionClient.phoneNetworkUnavailableMessage)
        XCTAssertNotEqual(client.lastConnectionError?.message, knownMacState.displayText)
        XCTAssertEqual(recorder.bridges.count, 1)

        client.retryLastDirectConnection()
        XCTAssertEqual(recorder.bridges.count, 2, "手动重试即使判为无网也必须真正发起中继")
        try await waitUntil { recorder.channels.count == 2 }
        client.handleNetworkPathUpdate(
            makeNetworkSnapshot(
                status: .satisfied,
                primary: "other:utun6",
                physical: [],
                other: ["other:utun6"]
            )
        )
        XCTAssertFalse(recorder.channels[1].didClose, "路径重复报无网不能取消尚未失败的手动外呼")
        try await failMockChannel(recorder.channels[1])
        try await waitUntil { client.lastConnectionError?.message == KoalaSessionClient.phoneNetworkUnavailableMessage }

        client.handleNetworkPathUpdate(wifiAndVPN)
        XCTAssertEqual(recorder.bridges.count, 3, "failed 且非退避状态下恢复物理网络也必须立即 connectDirect")
        XCTAssertFalse(client.isPhoneNetworkUnavailable)
        XCTAssertNil(client.lastConnectionError)
        try await waitUntil { recorder.legs.count == 3 }
        XCTAssertEqual(recorder.legs, [.relay, .relay, .relay])
    }

    @MainActor
    func testRequiresConnectionAllowsRelayAndSatisfiedTransitionReconnectsImmediately() async throws {
        let suiteName = "KoalaTestSuite.RequiresConnection.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let store = SavedHostStore(defaults: defaults)
        let credentials = try makeLoopbackCredentials(usbPort: allocateEphemeralClosedLoopbackPort())
        let recorder = USBGraceRecorder()
        let client = makeUSBGraceClient(
            store: store,
            defaults: defaults,
            graceSeconds: 0,
            forceRelay: true,
            recorder: recorder
        )
        defer { client.disconnect() }
        let requiresConnection = makeNetworkSnapshot(
            status: .requiresConnection,
            primary: "other:utun0",
            physical: ["cellular:pdp_ip0"],
            other: ["other:utun0"]
        )
        client.handleNetworkPathUpdate(requiresConnection)
        client.applyPairingCredentials(credentials)

        XCTAssertFalse(client.isPhoneNetworkUnavailable)
        XCTAssertEqual(recorder.bridges.count, 1, "requiresConnection 有物理接口时应允许激活按需连接")
        try await waitUntil { recorder.channels.count == 1 }
        try await failMockChannel(recorder.channels[0])
        try await waitUntil { client.lastConnectionError != nil }

        client.handleNetworkPathUpdate(
            makeNetworkSnapshot(
                status: .satisfied,
                primary: "other:utun0",
                physical: ["cellular:pdp_ip0"],
                other: ["other:utun0"]
            )
        )

        XCTAssertEqual(
            recorder.bridges.count,
            2,
            "requiresConnection 到 satisfied 即使物理签名不变也必须立即重连"
        )
        try await waitUntil { recorder.legs.count == 2 }
        XCTAssertEqual(recorder.legs, [.relay, .relay])
    }

    @MainActor
    func testPhysicalInterfaceSignatureChangeProbesConnectedRelay() async throws {
        let suiteName = "KoalaTestSuite.PhysicalInterfaceProbe.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let store = SavedHostStore(defaults: defaults)
        let credentials = try makeLoopbackCredentials(usbPort: allocateEphemeralClosedLoopbackPort())
        let recorder = USBGraceRecorder()
        let client = makeUSBGraceClient(
            store: store,
            defaults: defaults,
            graceSeconds: 0,
            forceRelay: true,
            recorder: recorder
        )
        defer { client.disconnect() }
        client.handleNetworkPathUpdate(
            makeNetworkSnapshot(status: .satisfied, other: ["other:utun5"])
        )
        client.applyPairingCredentials(credentials)
        try await waitUntil { recorder.channels.count == 1 }
        let channel = try XCTUnwrap(recorder.channels.first)
        try await completeMockSession(
            on: channel,
            client: client,
            secretKey: credentials.secretKey,
            expectedPath: .relay
        )
        let pingCountBefore = channel.sentMessages.filter { $0.messageType == .ping }.count

        client.handleNetworkPathUpdate(
            makeNetworkSnapshot(
                status: .satisfied,
                primary: "wifi:en0",
                physical: ["wifi:en0", "cellular:pdp_ip0"],
                other: ["other:utun5"]
            )
        )

        let pingCountAfter = channel.sentMessages.filter { $0.messageType == .ping }.count
        XCTAssertEqual(pingCountAfter, pingCountBefore + 1, "首选接口不变但物理接口集合变化也必须立即探测")
        XCTAssertFalse(channel.didClose)
        XCTAssertTrue(client.connectionState.isConnected)
    }

    @MainActor
    func testUSBIncomingCanAuthenticateWhilePhoneIsOffline() async throws {
        let suiteName = "KoalaTestSuite.USBWhileOffline.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let store = SavedHostStore(defaults: defaults)
        let credentials = try makeLoopbackCredentials(
            usbPort: allocateEphemeralClosedLoopbackPort(),
            includeRelay: false
        )
        let recorder = USBGraceRecorder()
        let client = makeUSBGraceClient(
            store: store,
            defaults: defaults,
            graceSeconds: 0,
            recorder: recorder
        )
        defer { client.disconnect() }
        client.applyPairingCredentials(credentials)
        client.handleNetworkPathUpdate(
            KoalaSessionClient.NetworkPathSnapshot(
                status: .satisfied,
                primaryInterfaceSignature: "wifi:en0",
                hasPhysicalInterface: true,
                physicalInterfaceSignature: "wifi:en0"
            )
        )
        client.handleNetworkPathUpdate(
            KoalaSessionClient.NetworkPathSnapshot(
                status: .unsatisfied,
                primaryInterfaceSignature: "none",
                hasPhysicalInterface: false,
                physicalInterfaceSignature: "none"
            )
        )
        XCTAssertEqual(
            client.lastConnectionError?.message,
            KoalaSessionClient.phoneNetworkUnavailableMessage
        )

        let channel = RelayMockClientTransportChannel(remoteDescription: "usb-after-offline")
        client.injectUSBIncomingChannelForTesting(channel, secretKey: credentials.secretKey)
        try await completeMockSession(
            on: channel,
            client: client,
            secretKey: credentials.secretKey,
            expectedPath: .usb
        )

        XCTAssertTrue(client.connectionState.isConnected)
        XCTAssertEqual(client.activeConnectionPath, .usb)
        XCTAssertFalse(channel.didClose)
        XCTAssertTrue(client.isPhoneNetworkUnavailable, "USB 认证不需要伪造手机网络已恢复")
    }

    @MainActor
    func testUnsatisfiedUpdatesDuringUSBAuthenticationDoNotCloseChannel() async throws {
        let suiteName = "KoalaTestSuite.USBAuthenticationOffline.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let store = SavedHostStore(defaults: defaults)
        let credentials = try makeLoopbackCredentials(
            usbPort: allocateEphemeralClosedLoopbackPort(),
            includeRelay: false
        )
        let recorder = USBGraceRecorder()
        let client = makeUSBGraceClient(
            store: store,
            defaults: defaults,
            graceSeconds: 0,
            recorder: recorder
        )
        defer { client.disconnect() }
        client.applyPairingCredentials(credentials)
        client.handleNetworkPathUpdate(
            KoalaSessionClient.NetworkPathSnapshot(
                status: .satisfied,
                primaryInterfaceSignature: "wifi:en0",
                hasPhysicalInterface: true,
                physicalInterfaceSignature: "wifi:en0"
            )
        )
        let channel = RelayMockClientTransportChannel(remoteDescription: "usb-authenticating-offline")
        client.injectUSBIncomingChannelForTesting(channel, secretKey: credentials.secretKey)
        channel.onReady?()
        try await waitUntil { channel.sentMessages.contains { $0.messageType == .hello } }

        client.handleNetworkPathUpdate(
            KoalaSessionClient.NetworkPathSnapshot(
                status: .unsatisfied,
                primaryInterfaceSignature: "none",
                hasPhysicalInterface: false,
                physicalInterfaceSignature: "none"
            )
        )
        client.handleNetworkPathUpdate(
            KoalaSessionClient.NetworkPathSnapshot(
                status: .unsatisfied,
                primaryInterfaceSignature: "none-again",
                hasPhysicalInterface: false,
                physicalInterfaceSignature: "none"
            )
        )

        XCTAssertFalse(channel.didClose, "USB 认证中的通道不能被网络路径更新关闭")
        XCTAssertNil(client.lastConnectionError)
        try await completeMockSession(
            on: channel,
            client: client,
            secretKey: credentials.secretKey,
            expectedPath: .usb,
            startsChannel: false
        )
        XCTAssertTrue(client.connectionState.isConnected)
        XCTAssertEqual(client.activeConnectionPath, .usb)
    }

    @MainActor
    func testPhoneOfflineDoesNotInterruptConnectedUSBSession() async throws {
        let suiteName = "KoalaTestSuite.USBDuringOffline.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let store = SavedHostStore(defaults: defaults)
        let credentials = try makeLoopbackCredentials(
            usbPort: allocateEphemeralClosedLoopbackPort(),
            includeRelay: false
        )
        let recorder = USBGraceRecorder()
        let client = makeUSBGraceClient(
            store: store,
            defaults: defaults,
            graceSeconds: 0,
            recorder: recorder
        )
        defer { client.disconnect() }
        client.applyPairingCredentials(credentials)
        let channel = RelayMockClientTransportChannel(remoteDescription: "usb-offline-test")
        client.injectUSBIncomingChannelForTesting(channel, secretKey: credentials.secretKey)
        try await completeMockSession(
            on: channel,
            client: client,
            secretKey: credentials.secretKey,
            expectedPath: .usb
        )
        client.handleNetworkPathUpdate(
            KoalaSessionClient.NetworkPathSnapshot(
                status: .satisfied,
                primaryInterfaceSignature: "wifi:en0",
                hasPhysicalInterface: true,
                physicalInterfaceSignature: "wifi:en0"
            )
        )

        client.handleNetworkPathUpdate(
            KoalaSessionClient.NetworkPathSnapshot(
                status: .unsatisfied,
                primaryInterfaceSignature: "none",
                hasPhysicalInterface: false,
                physicalInterfaceSignature: "none"
            )
        )

        XCTAssertTrue(client.connectionState.isConnected)
        XCTAssertEqual(client.activeConnectionPath, .usb)
        XCTAssertNil(client.lastConnectionError)
        XCTAssertFalse(channel.didClose)
    }

    @MainActor
    func testUSBAuthenticationWithinGracePreventsAnyRelayCandidate() async throws {
        let suiteName = "KoalaTestSuite.USBWinsGrace.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let store = SavedHostStore(defaults: defaults)
        let credentials = try makeLoopbackCredentials(usbPort: allocateEphemeralClosedLoopbackPort())
        let recorder = USBGraceRecorder()
        let client = makeUSBGraceClient(store: store, defaults: defaults, graceSeconds: 0.12, recorder: recorder)
        defer { client.disconnect() }
        client.applyPairingCredentials(credentials)

        let usbChannel = RelayMockClientTransportChannel(remoteDescription: "usb-within-grace")
        client.injectUSBIncomingChannelForTesting(usbChannel, secretKey: credentials.secretKey)
        try await completeMockSession(
            on: usbChannel,
            client: client,
            secretKey: credentials.secretKey,
            expectedPath: .usb
        )
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertTrue(recorder.legs.isEmpty, "USB 在宽限期内完成认证后，中继永远不能发起")
        XCTAssertTrue(recorder.bridges.isEmpty)
        XCTAssertEqual(client.activeConnectionPath, .usb)
        XCTAssertTrue(client.hasUSBListenerForTesting)
    }

    @MainActor
    func testUSBPreemptionClosesActiveRelayChannelBridgeAndWebSocket() async throws {
        let suiteName = "KoalaTestSuite.USBPreemptsActiveRelay.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let store = SavedHostStore(defaults: defaults)
        let credentials = try makeLoopbackCredentials(usbPort: allocateEphemeralClosedLoopbackPort())
        let recorder = USBGraceRecorder()
        let client = makeUSBGraceClient(store: store, defaults: defaults, graceSeconds: 0, recorder: recorder)
        defer { client.disconnect() }
        client.applyPairingCredentials(credentials)
        try await waitUntil { recorder.channels.count == 1 }
        let relayChannel = recorder.channels[0]
        let relayBridge = try XCTUnwrap(recorder.bridges.first)
        try await completeMockSession(
            on: relayChannel,
            client: client,
            secretKey: credentials.secretKey,
            expectedPath: .relay
        )

        let usbChannel = RelayMockClientTransportChannel(remoteDescription: "usb-preempt-active")
        client.injectUSBIncomingChannelForTesting(usbChannel, secretKey: credentials.secretKey)
        XCTAssertTrue(relayChannel.didClose)
        XCTAssertEqual(relayBridge.stopCount, 1)
        XCTAssertTrue(relayBridge.isWebSocketClosed)
        try await completeMockSession(
            on: usbChannel,
            client: client,
            secretKey: credentials.secretKey,
            expectedPath: .usb
        )
        XCTAssertEqual(client.activeConnectionPath, .usb)
        XCTAssertTrue(client.hasUSBListenerForTesting)
    }

    @MainActor
    func testUSBPreemptionCancelsPendingRelayCandidateAndBridge() async throws {
        let suiteName = "KoalaTestSuite.USBPreemptsPendingRelay.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let store = SavedHostStore(defaults: defaults)
        let credentials = try makeLoopbackCredentials(usbPort: allocateEphemeralClosedLoopbackPort())
        let recorder = USBGraceRecorder()
        let client = makeUSBGraceClient(store: store, defaults: defaults, graceSeconds: 0, recorder: recorder)
        defer { client.disconnect() }
        client.applyPairingCredentials(credentials)
        try await waitUntil { recorder.channels.count == 1 }
        let relayChannel = recorder.channels[0]
        let relayBridge = try XCTUnwrap(recorder.bridges.first)

        let usbChannel = RelayMockClientTransportChannel(remoteDescription: "usb-preempt-pending")
        client.injectUSBIncomingChannelForTesting(usbChannel, secretKey: credentials.secretKey)
        XCTAssertTrue(relayChannel.didClose)
        XCTAssertEqual(relayBridge.stopCount, 1)
        XCTAssertTrue(relayBridge.isWebSocketClosed)
        try await completeMockSession(
            on: usbChannel,
            client: client,
            secretKey: credentials.secretKey,
            expectedPath: .usb
        )
        XCTAssertEqual(client.activeConnectionPath, .usb)
    }

    @MainActor
    func testUSBDisconnectWaitsForGraceBeforeStartingRelayFallback() async throws {
        let suiteName = "KoalaTestSuite.USBDisconnectRelay.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let store = SavedHostStore(defaults: defaults)
        let credentials = try makeLoopbackCredentials(usbPort: allocateEphemeralClosedLoopbackPort())
        let recorder = USBGraceRecorder()
        let client = makeUSBGraceClient(store: store, defaults: defaults, graceSeconds: 0.12, recorder: recorder)
        defer { client.disconnect() }
        client.applyPairingCredentials(credentials)
        let usbChannel = RelayMockClientTransportChannel(remoteDescription: "usb-before-disconnect")
        client.injectUSBIncomingChannelForTesting(usbChannel, secretKey: credentials.secretKey)
        try await completeMockSession(
            on: usbChannel,
            client: client,
            secretKey: credentials.secretKey,
            expectedPath: .usb
        )

        usbChannel.onDisconnect?(NWError.posix(.ECONNRESET))
        XCTAssertTrue(recorder.legs.isEmpty, "USB 断开后先进入宽限期，不能立即发起中继")
        XCTAssertTrue(client.hasUSBListenerForTesting)
        try await waitUntil { recorder.legs.count == 1 }
        XCTAssertEqual(recorder.legs, [.relay])
        XCTAssertTrue(client.hasUSBListenerForTesting, "中继兜底期间仍需监听 USB 重新插入")
    }

    @MainActor
    func testLoopbackWithoutRelayNeverStartsRelayCandidate() async throws {
        let suiteName = "KoalaTestSuite.USBNoRelay.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let store = SavedHostStore(defaults: defaults)
        let usbPort = try allocateEphemeralClosedLoopbackPort()
        let credentials = try makeLoopbackCredentials(usbPort: usbPort, includeRelay: false)
        let recorder = USBGraceRecorder()
        let client = makeUSBGraceClient(store: store, defaults: defaults, graceSeconds: 0.03, recorder: recorder)
        defer { client.disconnect() }

        client.applyPairingCredentials(credentials)
        try await Task.sleep(nanoseconds: 120_000_000)
        XCTAssertTrue(recorder.legs.isEmpty)
        XCTAssertTrue(recorder.bridges.isEmpty)
        XCTAssertEqual(client.connectionState, .listeningUSB(usbPort))
        XCTAssertTrue(client.hasUSBListenerForTesting)
    }

    @MainActor
    func testForceRelayWithLoopbackCredentialsDoesNotStartUSBListener() async throws {
        let suiteName = "KoalaTestSuite.ForceRelayNoUSB.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let store = SavedHostStore(defaults: defaults)
        let credentials = try makeLoopbackCredentials(usbPort: allocateEphemeralClosedLoopbackPort())
        let recorder = USBGraceRecorder()
        let client = makeUSBGraceClient(
            store: store,
            defaults: defaults,
            graceSeconds: 0.02,
            forceRelay: true,
            recorder: recorder
        )
        defer { client.disconnect() }

        client.applyPairingCredentials(credentials)
        try await waitUntil { recorder.legs.count == 1 }
        XCTAssertEqual(recorder.legs, [.relay])
        XCTAssertFalse(client.hasUSBListenerForTesting)
        XCTAssertEqual(client.usbListenerCreationCount, 0)
    }

    @MainActor
    func testUSBPreemptionSuppressesNonHandshakeMessagesUntilAuthenticationAndResendsChangedViewport() async throws {
        let suiteName = "KoalaTestSuite.USBAuthenticationGate.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let store = SavedHostStore(defaults: defaults)
        let credentials = try makeLoopbackCredentials(usbPort: allocateEphemeralClosedLoopbackPort())
        let recorder = USBGraceRecorder()
        let client = makeUSBGraceClient(store: store, defaults: defaults, graceSeconds: 0, recorder: recorder)
        defer { client.disconnect() }
        client.applyPairingCredentials(credentials)
        try await waitUntil { recorder.channels.count == 1 }
        try await completeMockSession(
            on: recorder.channels[0],
            client: client,
            secretKey: credentials.secretKey,
            expectedPath: .relay
        )
        XCTAssertFalse(
            recorder.channels[0].sentMessages.contains { $0.messageType == .updateViewport },
            "Hello 已包含最新视口时不得重复补发"
        )

        let usbChannel = RelayMockClientTransportChannel(remoteDescription: "usb-authentication-gate")
        client.injectUSBIncomingChannelForTesting(usbChannel, secretKey: credentials.secretKey)
        usbChannel.onReady?()
        try await waitUntil {
            usbChannel.sentMessages.contains { $0.messageType == .hello }
        }
        let helloMessage = try XCTUnwrap(usbChannel.sentMessages.first { $0.messageType == .hello })
        guard case .hello(let hello) = helloMessage else {
            return XCTFail("预期 USB 通道先发送 Hello")
        }

        var changedViewport = hello.viewport
        changedViewport.availableWidthPoints += 37
        client.updateViewport(changedViewport)
        client.sendCommittedText("认证前不应发送")
        XCTAssertTrue(
            usbChannel.sentMessages.allSatisfy {
                $0.messageType != .updateViewport && $0.messageType != .inputEvent
            },
            "USB 未认证前不能发送视口或输入消息，即使界面仍显示上一个中继会话已连接"
        )

        let gate = ServerSessionSecurityGate(masterSecret: credentials.secretKey)
        guard case .sendChallenge(let challenge) = try gate.processIncomingMessage(helloMessage) else {
            return XCTFail("预期生成 USB 认证挑战")
        }
        usbChannel.onMessage?(.authenticationChallenge(challenge))
        try await waitUntil {
            usbChannel.sentMessages.contains { $0.messageType == .authenticationResponseWithInitialDisplaySource }
        }
        let responseMessage = try XCTUnwrap(
            usbChannel.sentMessages.first { $0.messageType == .authenticationResponseWithInitialDisplaySource }
        )
        guard case .authenticationSucceeded(let result, _) = try gate.processIncomingMessage(responseMessage) else {
            return XCTFail("预期 USB 认证成功")
        }
        usbChannel.onMessage?(.authenticationResult(result))
        try await waitUntil {
            usbChannel.sentMessages.contains { $0.messageType == .updateViewport }
        }

        let resentViewports = usbChannel.sentMessages.compactMap { message -> ViewportConfigurationPayload? in
            guard case .updateViewport(let viewport) = message else { return nil }
            return viewport
        }
        XCTAssertEqual(resentViewports, [changedViewport], "只补发 Hello 之后发生变化的最新视口")
        XCTAssertTrue(
            usbChannel.sentMessages.allSatisfy { $0.messageType != .inputEvent },
            "认证前被抑制的输入不应在认证后突然重放"
        )

        client.sendCommittedText("认证后发送")
        try await waitUntil {
            usbChannel.sentMessages.contains { $0.messageType == .inputEvent }
        }
        let inputTexts = usbChannel.sentMessages.compactMap { message -> String? in
            guard case .inputEvent(.unicodeText(let text)) = message else { return nil }
            return text
        }
        XCTAssertEqual(inputTexts, ["认证后发送"])
        XCTAssertEqual(client.activeConnectionPath, .usb)
    }

    @MainActor
    func testTelemetryTicksNeverReadPasteboardEvenWhenChangeCountChanges() async throws {
        let pasteboard = FakeSessionPasteboard()
        let session = try await makeConnectedClipboardSession(pasteboard: pasteboard)
        defer {
            session.client.disconnect()
            session.defaults.removePersistentDomain(forName: session.suiteName)
        }
        let initialChangeCountReads = pasteboard.changeCountReadCount

        for index in 0..<4 {
            pasteboard.simulateExternalText("T24 外部文字 \(index)")
            session.client.handleOneSecondTelemetryTick()
        }

        XCTAssertEqual(pasteboard.changeCountReadCount, initialChangeCountReads)
        XCTAssertEqual(pasteboard.hasStringsReadCount, 0)
        XCTAssertEqual(pasteboard.stringReadCount, 0)
        XCTAssertTrue(clipboardMessages(from: session.channel).isEmpty)
    }

    @MainActor
    func testForegroundClipboardChangeReadsOnceAndSendsOverAuthenticatedChannel() async throws {
        let pasteboard = FakeSessionPasteboard()
        let session = try await makeConnectedClipboardSession(pasteboard: pasteboard)
        defer {
            session.client.disconnect()
            session.defaults.removePersistentDomain(forName: session.suiteName)
        }
        pasteboard.simulateExternalText("T24 回前台文字")

        postWillEnterForeground()

        try await waitUntil { pasteboard.stringReadCount == 1 }
        XCTAssertEqual(pasteboard.hasStringsReadCount, 1)
        let messages = clipboardMessages(from: session.channel)
        XCTAssertEqual(messages.count, 1)
        XCTAssertEqual(messages.first?.text, "T24 回前台文字")
        XCTAssertEqual(session.client.activeConnectionPath, .relay)
    }

    @MainActor
    func testForegroundClipboardChangeWithoutStringsDoesNotReadOrSendContent() async throws {
        let pasteboard = FakeSessionPasteboard()
        let session = try await makeConnectedClipboardSession(pasteboard: pasteboard)
        defer {
            session.client.disconnect()
            session.defaults.removePersistentDomain(forName: session.suiteName)
        }
        pasteboard.simulateExternalContentWithoutStrings()

        postWillEnterForeground()

        try await waitUntil { pasteboard.hasStringsReadCount == 1 }
        XCTAssertEqual(pasteboard.stringReadCount, 0)
        XCTAssertTrue(clipboardMessages(from: session.channel).isEmpty)
    }

    @MainActor
    func testDiagnosticsCopyIsNotSentBackToMacOnForeground() async throws {
        let pasteboard = FakeSessionPasteboard()
        let session = try await makeConnectedClipboardSession(pasteboard: pasteboard)
        defer {
            session.client.disconnect()
            session.defaults.removePersistentDomain(forName: session.suiteName)
        }

        session.client.copyDiagnosticsToPasteboard()
        XCTAssertEqual(pasteboard.stringWriteCount, 1)
        XCTAssertEqual(pasteboard.stringReadCount, 0)
        XCTAssertTrue(pasteboard.stringForInspection?.contains("最近连接事件") == true)
        let readsBeforeForeground = pasteboard.changeCountReadCount

        postWillEnterForeground()

        try await waitUntil { pasteboard.changeCountReadCount > readsBeforeForeground }
        XCTAssertEqual(pasteboard.hasStringsReadCount, 0, "计数已同步，回前台应在读取内容前返回")
        XCTAssertEqual(pasteboard.stringReadCount, 0)
        XCTAssertTrue(clipboardMessages(from: session.channel).isEmpty)
    }

    @MainActor
    func testMacClipboardWriteIsNotEchoedBackOnForeground() async throws {
        let pasteboard = FakeSessionPasteboard()
        let session = try await makeConnectedClipboardSession(pasteboard: pasteboard)
        defer {
            session.client.disconnect()
            session.defaults.removePersistentDomain(forName: session.suiteName)
        }
        let readsBeforeMacWrite = pasteboard.changeCountReadCount

        session.channel.onMessage?(
            .clipboardText(ClipboardTextPayload(text: "T24 Mac 下发文字", changeCount: 99))
        )

        try await waitUntil {
            pasteboard.stringWriteCount == 1 &&
                pasteboard.changeCountReadCount > readsBeforeMacWrite
        }
        XCTAssertEqual(pasteboard.stringForInspection, "T24 Mac 下发文字")
        let readsBeforeForeground = pasteboard.changeCountReadCount

        postWillEnterForeground()

        try await waitUntil { pasteboard.changeCountReadCount > readsBeforeForeground }
        XCTAssertEqual(pasteboard.hasStringsReadCount, 0, "Mac 写入已同步计数，回前台不应继续读取")
        XCTAssertEqual(pasteboard.stringReadCount, 0)
        XCTAssertTrue(clipboardMessages(from: session.channel).isEmpty)
    }

    @MainActor
    func testClipboardForceSyncStillReadsAndSendsWhenCountIsUnchanged() async throws {
        let pasteboard = FakeSessionPasteboard()
        let session = try await makeConnectedClipboardSession(pasteboard: pasteboard)
        defer {
            session.client.disconnect()
            session.defaults.removePersistentDomain(forName: session.suiteName)
        }
        pasteboard.simulateExternalText("T24 显式同步")

        session.client.syncLocalClipboardToMacIfNeeded(force: false)
        session.client.syncLocalClipboardToMacIfNeeded(force: true)

        XCTAssertEqual(pasteboard.hasStringsReadCount, 2)
        XCTAssertEqual(pasteboard.stringReadCount, 2)
        let messages = clipboardMessages(from: session.channel)
        XCTAssertEqual(messages.map(\.text), ["T24 显式同步", "T24 显式同步"])
        XCTAssertEqual(messages.count, 2, "force 应在计数未再次变化时仍读取并发送")
    }

    @MainActor
    func testPasteWithoutTextAndOversizedTextNeverSendMessages() async throws {
        let pasteboard = FakeSessionPasteboard()
        let session = try await makeConnectedClipboardSession(pasteboard: pasteboard)
        defer {
            session.client.disconnect()
            session.defaults.removePersistentDomain(forName: session.suiteName)
        }
        let initialMessageCount = session.channel.sentMessages.count
        pasteboard.simulateExternalContentWithoutStrings()

        session.client.pasteClipboardToMac()

        XCTAssertEqual(session.client.windowActionNotice?.text, "手机剪贴板里没有文字")
        XCTAssertEqual(session.channel.sentMessages.count, initialMessageCount)
        XCTAssertTrue(commandVMessages(from: session.channel).isEmpty)

        let oversizedText = String(
            repeating: "x",
            count: ProtocolConstants.maximumClipboardTextByteCount + 1
        )
        pasteboard.simulateExternalText(oversizedText)
        session.client.syncLocalClipboardToMacIfNeeded(force: true)
        session.client.pasteClipboardToMac()

        XCTAssertEqual(session.client.windowActionNotice?.text, "剪贴板文字超过 2 MB，未粘贴")
        XCTAssertEqual(session.channel.sentMessages.count, initialMessageCount)
        XCTAssertTrue(clipboardMessages(from: session.channel).isEmpty)
        XCTAssertTrue(clipboardPasteRequests(from: session.channel).isEmpty)
        XCTAssertTrue(commandVMessages(from: session.channel).isEmpty)
    }

    @MainActor
    func testAtomicPasteShowsSuccessOnlyAfterResultAndShowsFailureReason() async throws {
        let pasteboard = FakeSessionPasteboard()
        let session = try await makeConnectedClipboardSession(pasteboard: pasteboard)
        defer {
            session.client.disconnect()
            session.defaults.removePersistentDomain(forName: session.suiteName)
        }
        pasteboard.simulateExternalText("中文 👨‍👩‍👧‍👦\n第二行")

        session.client.pasteClipboardToMac()
        let firstRequest = try XCTUnwrap(clipboardPasteRequests(from: session.channel).first)
        XCTAssertNotEqual(session.client.windowActionNotice?.text, "已粘贴到 Mac")
        XCTAssertTrue(commandVMessages(from: session.channel).isEmpty)
        session.channel.onMessage?(.clipboardPasteResult(ClipboardPasteResultPayload(
            sequenceNumber: firstRequest.sequenceNumber,
            succeeded: true
        )))
        try await waitUntil { session.client.windowActionNotice?.text == "已粘贴到 Mac" }
        XCTAssertTrue(commandVMessages(from: session.channel).isEmpty)

        session.client.pasteClipboardToMac()
        let requests = clipboardPasteRequests(from: session.channel)
        XCTAssertEqual(requests.count, 2)
        session.channel.onMessage?(.clipboardPasteResult(ClipboardPasteResultPayload(
            sequenceNumber: requests[1].sequenceNumber,
            succeeded: false,
            message: "Mac 剪贴板写入失败，未粘贴"
        )))
        try await waitUntil {
            session.client.windowActionNotice?.text == "Mac 剪贴板写入失败，未粘贴"
        }
        XCTAssertTrue(commandVMessages(from: session.channel).isEmpty)
        XCTAssertTrue(clipboardMessages(from: session.channel).isEmpty)
    }

    @MainActor
    func testAtomicPasteTimeoutDoesNotPasteAndLateResultIsIgnored() async throws {
        let pasteboard = FakeSessionPasteboard()
        let session = try await makeConnectedClipboardSession(
            pasteboard: pasteboard,
            clipboardPasteTimeoutSeconds: 0.1
        )
        defer {
            session.client.disconnect()
            session.defaults.removePersistentDomain(forName: session.suiteName)
        }
        pasteboard.simulateExternalText("等待超时")
        session.client.pasteClipboardToMac()
        let request = try XCTUnwrap(clipboardPasteRequests(from: session.channel).first)

        try await waitUntil { session.client.windowActionNotice?.text == "Mac 没有及时回应，未确认是否已粘贴" }
        let timeoutNotice = session.client.windowActionNotice
        session.channel.onMessage?(.clipboardPasteResult(ClipboardPasteResultPayload(
            sequenceNumber: request.sequenceNumber,
            succeeded: true
        )))
        try await Task.sleep(nanoseconds: 30_000_000)

        XCTAssertEqual(session.client.windowActionNotice, timeoutNotice)
        XCTAssertTrue(commandVMessages(from: session.channel).isEmpty)
        XCTAssertTrue(clipboardMessages(from: session.channel).isEmpty)
    }

    @MainActor
    func testHardwareKeyboardAtomicPasteRequiresExactlyCommandV() {
        typealias Coordinator = FloatingKeyboardResponderRepresentable.Coordinator
        XCTAssertTrue(Coordinator.shouldUseAtomicClipboardPaste(input: "v", modifiers: [.command]))
        XCTAssertTrue(Coordinator.shouldUseAtomicClipboardPaste(input: "V", modifiers: [.command]))
        XCTAssertFalse(Coordinator.shouldUseAtomicClipboardPaste(input: "v", modifiers: [.command, .shift]))
        XCTAssertFalse(Coordinator.shouldUseAtomicClipboardPaste(input: "v", modifiers: [.command, .option]))
        XCTAssertFalse(Coordinator.shouldUseAtomicClipboardPaste(input: "v", modifiers: [.command, .shift, .option]))
        XCTAssertFalse(Coordinator.shouldUseAtomicClipboardPaste(input: "c", modifiers: [.command]))
    }

    func testLastKnownMacStateCopyForEveryReason() throws {
        let date = try XCTUnwrap(
            Calendar.current.date(bySettingHour: 21, minute: 30, second: 0, of: Date())
        )
        let timestamp = date.timeIntervalSince1970
        XCTAssertEqual(
            LastKnownMacState(reason: .systemSleep, timestamp: timestamp).displayText,
            "Mac 已睡眠（21:30）：唤醒后会自动重连"
        )
        XCTAssertEqual(
            LastKnownMacState(reason: .serviceStopping, timestamp: timestamp).displayText,
            "Mac 上的 Koala 服务已停止（21:30）：重新运行 serve 后会自动重连"
        )
        XCTAssertEqual(
            LastKnownMacState(reason: .systemPowerOff, timestamp: timestamp).displayText,
            "Mac 已关机或注销（21:30）"
        )
        XCTAssertEqual(
            LastKnownMacState(reason: .screenCapturePermissionMissing, timestamp: timestamp).displayText,
            "Mac 缺少屏幕录制权限：在系统设置的隐私与安全性里允许后重新运行 serve"
        )
    }

    @MainActor
    func testSessionEndingStateSurvives4404BackoffAndClearsAfterAuthentication() async throws {
        let session = try await makeConnectedClipboardSession(pasteboard: FakeSessionPasteboard())
        defer {
            session.client.disconnect()
            session.defaults.removePersistentDomain(forName: session.suiteName)
        }
        session.channel.onMessage?(
            .sessionEnding(SessionEndingPayload(reason: .serviceStopping))
        )
        try await waitUntil { session.client.lastKnownMacState != nil }
        let knownState = try XCTUnwrap(session.client.lastKnownMacState)
        XCTAssertTrue(
            session.client.makeDiagnosticsText().contains(
                "最近一次已知的 Mac 状态：\(knownState.displayText)"
            )
        )
        let bridge = try XCTUnwrap(session.recorder.bridges.first)
        bridge.simulateTerminalError(RelayConnectionError.macOffline)

        session.channel.onDisconnect?(nil)

        try await waitUntil { session.client.lastConnectionError != nil }
        XCTAssertEqual(session.client.lastConnectionError?.message, knownState.displayText)
        XCTAssertTrue(session.client.isLANBackoffReconnectActive, "4404 的既有退避重试必须继续")
        XCTAssertEqual(session.client.lastKnownMacState, knownState)
        XCTAssertEqual(session.client.hostStore.lastKnownMacState(for: session.credentials), knownState)

        session.client.retryLastDirectConnection()
        try await waitUntil { session.recorder.channels.count == 2 }
        let reconnectedChannel = session.recorder.channels[1]
        try await completeMockSession(
            on: reconnectedChannel,
            client: session.client,
            secretKey: session.credentials.secretKey,
            expectedPath: .relay
        )
        XCTAssertNil(session.client.lastKnownMacState)
        XCTAssertNil(session.client.hostStore.lastKnownMacState(for: session.credentials))
    }

    @MainActor
    func testLastKnownMacStateSurvivesAppRestartAndAppearsInDiagnostics() async throws {
        let session = try await makeConnectedClipboardSession(pasteboard: FakeSessionPasteboard())
        defer { session.defaults.removePersistentDomain(forName: session.suiteName) }
        session.channel.onMessage?(
            .sessionEnding(SessionEndingPayload(reason: .systemSleep))
        )
        try await waitUntil { session.client.lastKnownMacState != nil }
        let knownState = try XCTUnwrap(session.client.lastKnownMacState)
        session.client.disconnect()

        let reloadedStore = SavedHostStore(defaults: session.defaults)
        let restartedClient = KoalaSessionClient(
            hostStore: reloadedStore,
            userDefaults: session.defaults,
            isSimulatorEnvironment: true,
            directChannelFactory: { _ in
                RelayMockClientTransportChannel(remoteDescription: "unused-after-restart")
            }
        )
        defer { restartedClient.disconnect() }
        XCTAssertEqual(restartedClient.lastKnownMacState, knownState)
        XCTAssertEqual(reloadedStore.lastKnownMacState(for: session.credentials), knownState)
        XCTAssertTrue(
            restartedClient.makeDiagnosticsText().contains(
                "最近一次已知的 Mac 状态：\(knownState.displayText)"
            )
        )
    }

    @MainActor
    func test4404WithoutKnownMacStateKeepsExistingOfflineMessage() async throws {
        let session = try await makeConnectedClipboardSession(pasteboard: FakeSessionPasteboard())
        defer {
            session.client.disconnect()
            session.defaults.removePersistentDomain(forName: session.suiteName)
        }
        let bridge = try XCTUnwrap(session.recorder.bridges.first)
        bridge.simulateTerminalError(RelayConnectionError.macOffline)

        session.channel.onDisconnect?(nil)

        try await waitUntil { session.client.lastConnectionError != nil }
        XCTAssertEqual(
            session.client.lastConnectionError?.message,
            RelayConnectionError.macOffline.userFacingMessage
        )
        XCTAssertNil(session.client.lastKnownMacState)
    }

    @MainActor
    func testKnownMacStateExplainsLANConnectionFailure() async throws {
        let suiteName = "KoalaTestSuite.KnownStateLAN.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let store = SavedHostStore(defaults: defaults)
        let credentials = try makeCredentials(host: "192.0.2.10", useTLS: false)
        store.upsert(from: credentials)
        let knownState = store.recordLastKnownMacState(
            reason: .systemSleep,
            for: credentials
        )
        let recorder = USBGraceRecorder()
        let client = makeUSBGraceClient(
            store: store,
            defaults: defaults,
            graceSeconds: 0,
            recorder: recorder,
            pasteboard: FakeSessionPasteboard()
        )
        defer { client.disconnect() }
        client.applyPairingCredentials(credentials)
        try await waitUntil { recorder.channels.count == 1 }
        let channel = recorder.channels[0]
        channel.onReady?()
        try await waitUntil { channel.sentMessages.contains { $0.messageType == .hello } }

        channel.onWaiting?(.posix(.ECONNREFUSED))

        try await waitUntil { client.lastConnectionError != nil }
        XCTAssertEqual(client.lastConnectionError?.message, knownState.displayText)
        XCTAssertEqual(client.lastKnownMacState, knownState)
    }

    @MainActor
    func testMacAudioSwitchDefaultsOnPersistsAndSendsRequests() async throws {
        let suiteName = "KoalaTestSuite.AudioSwitch.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let store = SavedHostStore(defaults: defaults)
        let credentials = try makeLoopbackCredentials(usbPort: allocateEphemeralClosedLoopbackPort())
        let recorder = USBGraceRecorder()
        let output = FakeMacAudioOutput()
        let client = makeUSBGraceClient(
            store: store,
            defaults: defaults,
            graceSeconds: 0,
            recorder: recorder,
            pasteboard: FakeSessionPasteboard(),
            audioOutput: output
        )
        defer { client.disconnect() }
        XCTAssertTrue(client.isMacAudioPlaybackEnabled)
        client.applyPairingCredentials(credentials)
        try await waitUntil { recorder.channels.count == 1 }
        let channel = recorder.channels[0]
        try await completeMockSession(
            on: channel,
            client: client,
            secretKey: credentials.secretKey,
            expectedPath: .relay
        )
        try await waitUntil { audioStreamRequests(from: channel).count == 1 }
        XCTAssertEqual(audioStreamRequests(from: channel).map(\.isEnabled), [true])

        client.isMacAudioPlaybackEnabled = false
        XCTAssertEqual(audioStreamRequests(from: channel).last?.isEnabled, false)
        XCTAssertFalse(defaults.bool(forKey: "Koala.isMacAudioPlaybackEnabled"))
        client.isMacAudioPlaybackEnabled = true
        XCTAssertEqual(audioStreamRequests(from: channel).last?.isEnabled, true)
        XCTAssertTrue(defaults.bool(forKey: "Koala.isMacAudioPlaybackEnabled"))
    }

    @MainActor
    func testMacAudioBackgroundStopsFakeOutputAndForegroundRestoresRequest() async throws {
        let suiteName = "KoalaTestSuite.AudioBackground.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let store = SavedHostStore(defaults: defaults)
        let credentials = try makeLoopbackCredentials(usbPort: allocateEphemeralClosedLoopbackPort())
        let recorder = USBGraceRecorder()
        let output = FakeMacAudioOutput()
        let client = makeUSBGraceClient(
            store: store,
            defaults: defaults,
            graceSeconds: 0,
            recorder: recorder,
            pasteboard: FakeSessionPasteboard(),
            audioOutput: output
        )
        defer { client.disconnect() }
        client.applyPairingCredentials(credentials)
        try await waitUntil { recorder.channels.count == 1 }
        let channel = recorder.channels[0]
        try await completeMockSession(
            on: channel,
            client: client,
            secretKey: credentials.secretKey,
            expectedPath: .relay
        )
        channel.onMessage?(.audioConfiguration(try AACAudioEncoder().configuration))
        try await Task.sleep(nanoseconds: 50_000_000)
        let stopCountBeforeBackground = output.stopCount

        NotificationCenter.default.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
        try await waitUntil { audioStreamRequests(from: channel).last?.isEnabled == false }
        try await waitUntil { output.stopCount > stopCountBeforeBackground }

        postWillEnterForeground()
        try await waitUntil { audioStreamRequests(from: channel).last?.isEnabled == true }
        XCTAssertTrue(client.isMacAudioPlaybackEnabled, "后台临时停止不能改变用户保存的开关")
    }

    @MainActor
    func testNetworkQueueAudioAndClipboardMessagesPublishOnlyOnMainThread() async throws {
        let suiteName = "KoalaTestSuite.NetworkQueuePublisher.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let store = SavedHostStore(defaults: defaults)
        let credentials = try makeLoopbackCredentials(usbPort: allocateEphemeralClosedLoopbackPort())
        let recorder = USBGraceRecorder()
        let pasteboard = FakeSessionPasteboard()
        pasteboard.string = "后台队列粘贴"
        let client = makeUSBGraceClient(
            store: store,
            defaults: defaults,
            graceSeconds: 0,
            recorder: recorder,
            pasteboard: pasteboard,
            audioOutput: FakeMacAudioOutput()
        )
        defer { client.disconnect() }
        client.applyPairingCredentials(credentials)
        try await waitUntil { recorder.channels.count == 1 }
        let channel = recorder.channels[0]
        try await completeMockSession(
            on: channel,
            client: client,
            secretKey: credentials.secretKey,
            expectedPath: .relay
        )
        client.pasteClipboardToMac()
        let pasteRequest = try XCTUnwrap(clipboardPasteRequests(from: channel).first)
        let configuration = try AACAudioEncoder().configuration
        let audioFrame = AudioFramePayload(
            sequenceNumber: 1,
            captureTimestampNanoseconds: 0,
            durationNanoseconds: 10_666_667,
            encodedData: Data([0x01])
        )
        let threadRecorder = ObjectWillChangeThreadRecorder()
        let cancellable = client.objectWillChange.sink { _ in
            threadRecorder.record()
        }

        let channelBox = UncheckedSendableBox(value: channel)
        DispatchQueue.global(qos: .userInitiated).async {
            let channel = channelBox.value
            channel.onMessage?(.audioConfiguration(configuration))
            channel.onMessage?(.audioFrame(audioFrame))
            channel.onMessage?(.clipboardPasteResult(ClipboardPasteResultPayload(
                sequenceNumber: pasteRequest.sequenceNumber,
                succeeded: true
            )))
        }

        try await Task.sleep(nanoseconds: 100_000_000)
        client.handleOneSecondTelemetryTick()
        try await waitUntil {
            client.macAudioStatistics.receivedFrameCount == 1 &&
                client.windowActionNotice?.text == "已粘贴到 Mac"
        }
        let threadSnapshot = threadRecorder.snapshot()
        XCTAssertGreaterThan(threadSnapshot.count, 0)
        XCTAssertTrue(threadSnapshot.allEmissionsOnMainThread)
        withExtendedLifetime(cancellable) {}
    }

    @MainActor
    func testVideoParameterSetsImmediatelyAfterAuthenticationResultAreNotDropped() async throws {
        let suiteName = "KoalaTestSuite.PreAuthenticationVideo.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let store = SavedHostStore(defaults: defaults)
        let credentials = try makeLoopbackCredentials(
            usbPort: allocateEphemeralClosedLoopbackPort(),
            includeRelay: false
        )
        let recorder = USBGraceRecorder()
        let client = makeUSBGraceClient(
            store: store,
            defaults: defaults,
            graceSeconds: 0,
            recorder: recorder
        )
        defer { client.disconnect() }
        client.applyPairingCredentials(credentials)
        let channel = RelayMockClientTransportChannel(remoteDescription: "pre-authentication-video")
        client.injectUSBIncomingChannelForTesting(channel, secretKey: credentials.secretKey)
        channel.onReady?()
        try await waitUntil { channel.sentMessages.contains { $0.messageType == .hello } }
        let helloMessage = try XCTUnwrap(channel.sentMessages.first { $0.messageType == .hello })
        let gate = ServerSessionSecurityGate(masterSecret: credentials.secretKey)
        guard case .sendChallenge(let challenge) = try gate.processIncomingMessage(helloMessage) else {
            return XCTFail("预期生成认证挑战")
        }
        channel.onMessage?(.authenticationChallenge(challenge))
        try await waitUntil {
            channel.sentMessages.contains {
                $0.messageType == .authenticationResponseWithInitialDisplaySource ||
                    $0.messageType == .authenticationResponse
            }
        }
        let responseMessage = try XCTUnwrap(channel.sentMessages.first {
            $0.messageType == .authenticationResponseWithInitialDisplaySource ||
                $0.messageType == .authenticationResponse
        })
        guard case .authenticationSucceeded(let result, _) = try gate.processIncomingMessage(responseMessage) else {
            return XCTFail("预期认证成功")
        }
        let invalidParameterSets = VideoParameterSetsPayload(
            codec: .h264,
            parameterSets: [Data([0x00]), Data([0x01])]
        )
        let channelBox = UncheckedSendableBox(value: channel)
        let deliveryGroup = DispatchGroup()
        deliveryGroup.enter()
        let deliverBeforeMainThread: () -> Void = {
            DispatchQueue.global(qos: .userInitiated).async {
                let channel = channelBox.value
                channel.onMessage?(.authenticationResult(result))
                channel.onMessage?(.videoParameterSets(invalidParameterSets))
                deliveryGroup.leave()
            }
            XCTAssertEqual(deliveryGroup.wait(timeout: .now() + 2), .success)
        }

        deliverBeforeMainThread()

        XCTAssertTrue(
            channel.sentMessages.contains { $0.messageType == .requestKeyframe },
            "主线程处理认证结果前到达的已晋升视频参数集不能静默丢弃"
        )
    }

    @MainActor
    func testOldMacUSBProtocolV7RejectionKeepsListenerAndRetriesWithV2() async throws {
        let suiteName = "KoalaTestSuite.USBFallback.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let store = SavedHostStore(defaults: defaults)
        let credentials = try makeLoopbackCredentials(
            usbPort: allocateEphemeralClosedLoopbackPort(),
            includeRelay: false
        )
        let recorder = USBGraceRecorder()
        let pasteboard = FakeSessionPasteboard()
        let client = makeUSBGraceClient(
            store: store,
            defaults: defaults,
            graceSeconds: 0,
            recorder: recorder,
            pasteboard: pasteboard
        )
        defer { client.disconnect() }
        client.applyPairingCredentials(credentials)
        let firstChannel = RelayMockClientTransportChannel(remoteDescription: "old-mac-usb-v4")
        client.injectUSBIncomingChannelForTesting(firstChannel, secretKey: credentials.secretKey)
        firstChannel.onReady?()
        try await waitUntil { firstChannel.sentMessages.contains { $0.messageType == .hello } }
        let firstHelloMessage = try XCTUnwrap(firstChannel.sentMessages.first { $0.messageType == .hello })
        guard case .hello(let firstHello) = firstHelloMessage else {
            return XCTFail("预期 USB Hello")
        }
        XCTAssertEqual(firstHello.protocolVersion, ProtocolConstants.protocolVersion)
        let rejection = PairingSecurityError.protocolVersionMismatch(
            clientVersion: ProtocolConstants.protocolVersion,
            serverVersion: 2
        ).localizedDescription

        firstChannel.onMessage?(
            .authenticationResult(
                AuthenticationResultPayload(isAuthenticated: false, serverHMAC: Data(), message: rejection)
            )
        )

        try await waitUntil { firstChannel.didClose }
        XCTAssertNil(client.lastConnectionError)
        XCTAssertTrue(client.hasUSBListenerForTesting)
        let fallbackChannel = RelayMockClientTransportChannel(remoteDescription: "old-mac-usb-v2")
        client.injectUSBIncomingChannelForTesting(fallbackChannel, secretKey: credentials.secretKey)
        fallbackChannel.onReady?()
        try await waitUntil { fallbackChannel.sentMessages.contains { $0.messageType == .hello } }
        let fallbackHelloMessage = try XCTUnwrap(
            fallbackChannel.sentMessages.first { $0.messageType == .hello }
        )
        guard case .hello(let fallbackHello) = fallbackHelloMessage else {
            return XCTFail("预期 USB 回退 Hello")
        }
        XCTAssertEqual(fallbackHello.protocolVersion, 2)
        try await completeMockSession(
            on: fallbackChannel,
            client: client,
            secretKey: credentials.secretKey,
            expectedPath: .usb,
            startsChannel: false
        )
        XCTAssertTrue(client.connectionState.isConnected)
        pasteboard.simulateExternalText("旧 Mac USB 粘贴")
        client.pasteClipboardToMac()
        XCTAssertEqual(clipboardMessages(from: fallbackChannel).map(\.text), ["旧 Mac USB 粘贴"])
        XCTAssertEqual(commandVMessages(from: fallbackChannel).count, 1)
        XCTAssertTrue(clipboardPasteRequests(from: fallbackChannel).isEmpty)
        try await assertLegacyMacHasNoAudio(client: client, channel: fallbackChannel)
    }

    @MainActor
    func testProtocolV7RejectionFromV2MacRetriesWithV2AndAuthenticates() async throws {
        let suiteName = "KoalaTestSuite.ProtocolV2Fallback.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let store = SavedHostStore(defaults: defaults)
        let credentials = try makeLoopbackCredentials(usbPort: allocateEphemeralClosedLoopbackPort())
        let recorder = USBGraceRecorder()
        let pasteboard = FakeSessionPasteboard()
        let client = makeUSBGraceClient(
            store: store,
            defaults: defaults,
            graceSeconds: 0,
            recorder: recorder,
            pasteboard: pasteboard
        )
        defer { client.disconnect() }
        client.applyPairingCredentials(credentials)
        try await waitUntil { recorder.channels.count == 1 }
        let firstChannel = recorder.channels[0]
        firstChannel.onReady?()
        try await waitUntil { firstChannel.sentMessages.contains { $0.messageType == .hello } }
        let firstHelloMessage = try XCTUnwrap(firstChannel.sentMessages.first { $0.messageType == .hello })
        guard case .hello(let firstHello) = firstHelloMessage else {
            return XCTFail("预期首个 Hello")
        }
        XCTAssertEqual(firstHello.protocolVersion, ProtocolConstants.protocolVersion)
        let rejection = PairingSecurityError.protocolVersionMismatch(
            clientVersion: ProtocolConstants.protocolVersion,
            serverVersion: 2
        ).localizedDescription

        firstChannel.onMessage?(
            .authenticationResult(
                AuthenticationResultPayload(isAuthenticated: false, serverHMAC: Data(), message: rejection)
            )
        )

        try await waitUntil { recorder.channels.count == 2 }
        let fallbackChannel = recorder.channels[1]
        fallbackChannel.onReady?()
        try await waitUntil { fallbackChannel.sentMessages.contains { $0.messageType == .hello } }
        let fallbackHelloMessage = try XCTUnwrap(
            fallbackChannel.sentMessages.first { $0.messageType == .hello }
        )
        guard case .hello(let fallbackHello) = fallbackHelloMessage else {
            return XCTFail("预期回退 Hello")
        }
        XCTAssertEqual(fallbackHello.protocolVersion, 2)
        try await completeMockSession(
            on: fallbackChannel,
            client: client,
            secretKey: credentials.secretKey,
            expectedPath: .relay,
            startsChannel: false
        )
        XCTAssertTrue(client.connectionState.isConnected)
        XCTAssertNil(client.lastConnectionError)
        pasteboard.simulateExternalText("旧 Mac 中继粘贴")
        client.pasteClipboardToMac()
        XCTAssertEqual(clipboardMessages(from: fallbackChannel).map(\.text), ["旧 Mac 中继粘贴"])
        XCTAssertEqual(commandVMessages(from: fallbackChannel).count, 1)
        XCTAssertTrue(clipboardPasteRequests(from: fallbackChannel).isEmpty)
        try await assertLegacyMacHasNoAudio(client: client, channel: fallbackChannel)
    }

    @MainActor
    func testProtocolV7RejectionFromV3MacRetriesWithV3AndUsesLegacyPaste() async throws {
        let suiteName = "KoalaTestSuite.ProtocolV3Fallback.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let store = SavedHostStore(defaults: defaults)
        let credentials = try makeLoopbackCredentials(usbPort: allocateEphemeralClosedLoopbackPort())
        let recorder = USBGraceRecorder()
        let pasteboard = FakeSessionPasteboard()
        let client = makeUSBGraceClient(
            store: store,
            defaults: defaults,
            graceSeconds: 0,
            forceRelay: true,
            recorder: recorder,
            pasteboard: pasteboard
        )
        defer { client.disconnect() }
        client.applyPairingCredentials(credentials)
        try await waitUntil { recorder.channels.count == 1 }
        recorder.channels[0].onReady?()
        try await waitUntil { recorder.channels[0].sentMessages.contains { $0.messageType == .hello } }
        let rejection = PairingSecurityError.protocolVersionMismatch(
            clientVersion: ProtocolConstants.protocolVersion,
            serverVersion: 3
        ).localizedDescription
        recorder.channels[0].onMessage?(.authenticationResult(
            AuthenticationResultPayload(isAuthenticated: false, message: rejection)
        ))

        try await waitUntil { recorder.channels.count == 2 }
        let fallbackChannel = recorder.channels[1]
        fallbackChannel.onReady?()
        try await waitUntil { fallbackChannel.sentMessages.contains { $0.messageType == .hello } }
        guard case .hello(let fallbackHello) = fallbackChannel.sentMessages.first(
            where: { $0.messageType == .hello }
        ) else {
            return XCTFail("预期协议 3 回退 Hello")
        }
        XCTAssertEqual(fallbackHello.protocolVersion, 3)
        try await completeMockSession(
            on: fallbackChannel,
            client: client,
            secretKey: credentials.secretKey,
            expectedPath: .relay,
            startsChannel: false
        )

        client.pasteClipboardToMac()
        XCTAssertTrue(commandVMessages(from: fallbackChannel).isEmpty, "旧 Mac 空剪贴板也不能发送 ⌘V")
        XCTAssertTrue(clipboardMessages(from: fallbackChannel).isEmpty)
        pasteboard.simulateExternalText("协议 3 Mac 旧粘贴")
        client.pasteClipboardToMac()
        XCTAssertEqual(clipboardMessages(from: fallbackChannel).map(\.text), ["协议 3 Mac 旧粘贴"])
        XCTAssertEqual(commandVMessages(from: fallbackChannel).count, 1)
        XCTAssertTrue(clipboardPasteRequests(from: fallbackChannel).isEmpty)
        try await assertLegacyMacHasNoAudio(client: client, channel: fallbackChannel)
    }

    @MainActor
    func testProtocolV7RejectionFromV4MacKeepsVideoAndDisablesAudio() async throws {
        let suiteName = "KoalaTestSuite.ProtocolV4AudioFallback.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let store = SavedHostStore(defaults: defaults)
        let credentials = try makeLoopbackCredentials(usbPort: allocateEphemeralClosedLoopbackPort())
        let recorder = USBGraceRecorder()
        let client = makeUSBGraceClient(
            store: store,
            defaults: defaults,
            graceSeconds: 0,
            forceRelay: true,
            recorder: recorder,
            pasteboard: FakeSessionPasteboard()
        )
        defer { client.disconnect() }
        client.applyPairingCredentials(credentials)
        try await waitUntil { recorder.channels.count == 1 }
        recorder.channels[0].onReady?()
        try await waitUntil { recorder.channels[0].sentMessages.contains { $0.messageType == .hello } }
        guard case .hello(let firstHello) = recorder.channels[0].sentMessages.first(
            where: { $0.messageType == .hello }
        ) else {
            return XCTFail("预期协议 7 Hello")
        }
        XCTAssertEqual(firstHello.protocolVersion, ProtocolConstants.protocolVersion)
        let rejection = PairingSecurityError.protocolVersionMismatch(
            clientVersion: ProtocolConstants.protocolVersion,
            serverVersion: 4
        ).localizedDescription
        recorder.channels[0].onMessage?(.authenticationResult(
            AuthenticationResultPayload(isAuthenticated: false, message: rejection)
        ))

        try await waitUntil { recorder.channels.count == 2 }
        let fallbackChannel = recorder.channels[1]
        fallbackChannel.onReady?()
        try await waitUntil { fallbackChannel.sentMessages.contains { $0.messageType == .hello } }
        guard case .hello(let fallbackHello) = fallbackChannel.sentMessages.first(
            where: { $0.messageType == .hello }
        ) else {
            return XCTFail("预期协议 4 回退 Hello")
        }
        XCTAssertEqual(fallbackHello.protocolVersion, 4)
        try await completeMockSession(
            on: fallbackChannel,
            client: client,
            secretKey: credentials.secretKey,
            expectedPath: .relay,
            startsChannel: false
        )
        XCTAssertTrue(client.connectionState.isConnected)
        try await assertLegacyMacHasNoAudio(client: client, channel: fallbackChannel)
    }

    @MainActor
    func testProtocolFallbackMemoryIsIsolatedBySecretForSameLoopbackAddress() async throws {
        let suiteName = "KoalaTestSuite.ProtocolMemoryIsolation.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let store = SavedHostStore(defaults: defaults)
        let sharedUSBPort = try allocateEphemeralClosedLoopbackPort()
        let oldMac = try makeLoopbackCredentials(usbPort: sharedUSBPort, secretByte: 0x11)
        let newMac = try makeLoopbackCredentials(usbPort: sharedUSBPort, secretByte: 0x22)
        XCTAssertEqual(oldMac.host, newMac.host)
        XCTAssertEqual(oldMac.port, newMac.port)
        let recorder = USBGraceRecorder()
        let client = makeUSBGraceClient(
            store: store,
            defaults: defaults,
            graceSeconds: 0,
            forceRelay: true,
            recorder: recorder,
            pasteboard: FakeSessionPasteboard()
        )
        defer { client.disconnect() }

        client.applyPairingCredentials(oldMac)
        try await waitUntil { recorder.channels.count == 1 }
        recorder.channels[0].onReady?()
        try await waitUntil { recorder.channels[0].sentMessages.contains { $0.messageType == .hello } }
        let rejection = PairingSecurityError.protocolVersionMismatch(
            clientVersion: ProtocolConstants.protocolVersion,
            serverVersion: 3
        ).localizedDescription
        recorder.channels[0].onMessage?(.authenticationResult(
            AuthenticationResultPayload(isAuthenticated: false, message: rejection)
        ))
        try await waitUntil { recorder.channels.count == 2 }
        recorder.channels[1].onReady?()
        try await waitUntil { recorder.channels[1].sentMessages.contains { $0.messageType == .hello } }
        guard case .hello(let oldFallbackHello) = recorder.channels[1].sentMessages.first(
            where: { $0.messageType == .hello }
        ) else {
            return XCTFail("预期旧 Mac 回退 Hello")
        }
        XCTAssertEqual(oldFallbackHello.protocolVersion, 3)

        client.connect(credentials: newMac)
        try await waitUntil { recorder.channels.count == 3 }
        recorder.channels[2].onReady?()
        try await waitUntil { recorder.channels[2].sentMessages.contains { $0.messageType == .hello } }
        guard case .hello(let newMacHello) = recorder.channels[2].sentMessages.first(
            where: { $0.messageType == .hello }
        ) else {
            return XCTFail("预期新 Mac Hello")
        }
        XCTAssertEqual(newMacHello.protocolVersion, ProtocolConstants.protocolVersion, "相同地址的新 Mac 不能继承旧 Mac 的版本上限")

        client.connect(credentials: oldMac)
        try await waitUntil { recorder.channels.count == 4 }
        recorder.channels[3].onReady?()
        try await waitUntil { recorder.channels[3].sentMessages.contains { $0.messageType == .hello } }
        guard case .hello(let rememberedOldHello) = recorder.channels[3].sentMessages.first(
            where: { $0.messageType == .hello }
        ) else {
            return XCTFail("预期旧 Mac 记忆 Hello")
        }
        XCTAssertEqual(rememberedOldHello.protocolVersion, 3)
    }

    @MainActor
    func testSessionWaitsForDecodedFrameBeforeOperationalAndRecordsConnectionDuration() async throws {
        let suiteName = "KoalaTestSuite.FirstFrameDiagnostics.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let store = SavedHostStore(defaults: defaults)
        let credentials = try makeLoopbackCredentials(usbPort: allocateEphemeralClosedLoopbackPort())
        let recorder = USBGraceRecorder()
        let client = makeUSBGraceClient(store: store, defaults: defaults, graceSeconds: 0, recorder: recorder)
        defer { client.disconnect() }
        client.applyPairingCredentials(credentials)
        try await waitUntil { recorder.channels.count == 1 }
        try await completeMockSession(
            on: recorder.channels[0],
            client: client,
            secretKey: credentials.secretKey,
            expectedPath: .relay
        )

        XCTAssertEqual(client.connectionDiagnosticsSnapshot.displayStage, .waitingForFirstFrame)
        XCTAssertNil(client.connectionDiagnosticsSnapshot.connectionDuration)
        client.markOperationalFromDecodedFrameForTesting()
        XCTAssertEqual(client.connectionDiagnosticsSnapshot.displayStage, .operational)
        XCTAssertNotNil(client.connectionDiagnosticsSnapshot.connectionDuration)

        try renderT23ScreenshotIfRequested(
            StreamSettingsSheetView(
                session: client,
                currentCanvasSize: CGSize(width: 390, height: 844),
                isLocalZoomModeActive: .constant(false)
            ),
            name: "settings-link-diagnostics.png",
            size: CGSize(width: 390, height: 1400)
        )
    }

    @MainActor
    func testSessionDiagnosticsDoNotContainSecretTokenPasswordInputOrClipboard() async throws {
        let suiteName = "KoalaTestSuite.DiagnosticsPrivacy.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let store = SavedHostStore(defaults: defaults)
        let fakeToken = String(repeating: "x", count: 24)
        let fakePassword = String(repeating: "u", count: 18)
        let fakeInput = "T23 示例输入"
        let fakeClipboard = "T23 示例剪贴板"
        let relay = try makeRelayConfiguration(token: fakeToken)
        let credentials = try PairingCredentials(
            secretKey: Data((0..<32).map { UInt8($0) }),
            host: "127.0.0.1",
            port: 47800,
            useTLS: false,
            serverName: "DiagnosticsTestMac",
            usbAvailable: true,
            usbPort: allocateEphemeralClosedLoopbackPort(),
            relayConfiguration: relay
        )
        let recorder = USBGraceRecorder()
        let pasteboard = FakeSessionPasteboard()
        let client = makeUSBGraceClient(
            store: store,
            defaults: defaults,
            graceSeconds: 0,
            recorder: recorder,
            pasteboard: pasteboard
        )
        defer { client.disconnect() }
        client.applyPairingCredentials(credentials)
        try await waitUntil { recorder.channels.count == 1 }
        let channel = recorder.channels[0]
        try await completeMockSession(
            on: channel,
            client: client,
            secretKey: credentials.secretKey,
            expectedPath: .relay
        )

        client.applyMacStatusUpdate(
            MacStatusPayload(isScreenLocked: true, isAccessibilityTrusted: true, hasPostEventAccess: true)
        )
        XCTAssertTrue(client.submitMacUnlockPassword(fakePassword))
        client.sendCommittedText(fakeInput)
        channel.onMessage?(.clipboardText(ClipboardTextPayload(text: fakeClipboard, changeCount: 99)))
        try await waitUntil { pasteboard.stringForInspection == fakeClipboard }

        let diagnostics = client.makeDiagnosticsText()
        let fullRoomIdentifier = try PairingCrypto.deriveRelayRoomIdentifier(from: credentials.secretKey)
        for sensitive in [
            credentials.secretKeyHex,
            credentials.secretKeyHex.uppercased(),
            fakeToken,
            fakePassword,
            fakeInput,
            fakeClipboard,
            fullRoomIdentifier
        ] {
            XCTAssertFalse(diagnostics.contains(sensitive), "诊断文本不应包含敏感值：\(sensitive)")
        }
        XCTAssertTrue(diagnostics.contains("中继地址：已配置"), "诊断导出只保留中继是否配置与是否 wss 的白名单摘要")
        XCTAssertFalse(diagnostics.contains("relay.example.com"), "诊断导出不应包含完整中继地址")
        XCTAssertTrue(diagnostics.contains("最近连接事件（最多 20 条）"))
    }

    @MainActor
    func testConnectionHomeShowsCurrentLANAuthenticationStage() async throws {
        let suiteName = "KoalaTestSuite.ConnectionStageUI.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let store = SavedHostStore(defaults: defaults)
        store.isUSBAutoListenEnabled = false
        let channel = RelayMockClientTransportChannel(remoteDescription: "diagnostic-lan-stage")
        let client = KoalaSessionClient(
            hostStore: store,
            userDefaults: defaults,
            isSimulatorEnvironment: true,
            directChannelFactory: { _ in channel }
        )
        defer { client.disconnect() }
        client.applyPairingCredentials(try makeCredentials(host: "192.0.2.44"))
        channel.onReady?()
        try await waitUntil {
            client.connectionDiagnosticsSnapshot.displayStage == .authenticating
        }
        XCTAssertEqual(client.connectionDiagnosticsSnapshot.displayPath, .lan)

        try renderT23ScreenshotIfRequested(
            ConnectionHomeView(session: client),
            name: "connection-stage.png",
            size: CGSize(width: 390, height: 844)
        )
    }

    @MainActor
    func testUSBPreemptionClosesRealWaitingRelayBridgeAndIgnoresLatePaired() async throws {
        let suiteName = "KoalaTestSuite.USBStopsWaitingRelay.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let store = SavedHostStore(defaults: defaults)
        let credentials = try makeLoopbackCredentials(usbPort: allocateEphemeralClosedLoopbackPort())
        let connector = FakePhoneRelayWebSocketConnector()
        let bridgeBox = WeakPhoneRelayBridgeBox()
        var channels: [RelayMockClientTransportChannel] = []
        let client = KoalaSessionClient(
            hostStore: store,
            userDefaults: defaults,
            isSimulatorEnvironment: false,
            relayRaceDelaySeconds: 0.02,
            usbRelayGracePeriodSeconds: 0,
            legChannelFactory: { _, _ in
                let channel = RelayMockClientTransportChannel(remoteDescription: "real-bridge-waiting-paired")
                channels.append(channel)
                return channel
            },
            relayBridgeFactory: { configuration, roomIdentifier, handshakeTimeout, pairedTimeout in
                let bridge = PhoneRelayBridge(
                    relayConfiguration: configuration,
                    roomIdentifier: roomIdentifier,
                    webSocketConnector: connector,
                    handshakeTimeoutSeconds: handshakeTimeout,
                    pairedWaitTimeoutSeconds: pairedTimeout
                )
                bridgeBox.bridge = bridge
                return bridge
            }
        )
        defer { client.disconnect() }
        client.applyPairingCredentials(credentials)

        try await waitUntil {
            connector.sockets.count == 1
                && bridgeBox.bridge?.stateSnapshotForTesting.hasWebSocketConnection == true
                && client.connectionDiagnosticsSnapshot.displayStage == .waitingForMac
        }
        let socket = try XCTUnwrap(connector.sockets.first)
        XCTAssertEqual(bridgeBox.bridge?.stateSnapshotForTesting.acceptedLocalConnectionCount, 0)

        let usbChannel = RelayMockClientTransportChannel(remoteDescription: "usb-preempts-waiting-relay")
        client.injectUSBIncomingChannelForTesting(usbChannel, secretKey: credentials.secretKey)
        try await waitUntil { socket.closeCount == 1 }
        XCTAssertEqual(socket.closeCount, 1, "USB 抢占必须关闭仍在等待 paired 的真实桥接 WebSocket")
        let channelCountAfterPreemption = channels.count

        XCTAssertFalse(socket.emitPairedControlFrame(), "关闭后的假 WebSocket 不应再交付 paired")
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(channels.count, channelCountAfterPreemption, "late paired 不应再创建本机候选通道")
        if let stoppedBridge = bridgeBox.bridge {
            XCTAssertFalse(stoppedBridge.stateSnapshotForTesting.didStartBidirectionalPump)
            XCTAssertEqual(stoppedBridge.stateSnapshotForTesting.acceptedLocalConnectionCount, 0)
        }
    }

    @MainActor
    func testUSBPreemptionDuring4404BackoffCancelsScheduledRelayRetry() async throws {
        let suiteName = "KoalaTestSuite.USBStops4404Backoff.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let store = SavedHostStore(defaults: defaults)
        let credentials = try makeLoopbackCredentials(usbPort: allocateEphemeralClosedLoopbackPort())
        let recorder = USBGraceRecorder()
        let client = KoalaSessionClient(
            hostStore: store,
            userDefaults: defaults,
            isSimulatorEnvironment: false,
            backoffReconnectIntervalsSeconds: [0.08],
            relayRaceDelaySeconds: 0.02,
            usbRelayGracePeriodSeconds: 0,
            legChannelFactory: { leg, _ in
                recorder.legs.append(leg)
                let channel = RelayMockClientTransportChannel(remoteDescription: "backoff-usb-preemption")
                recorder.channels.append(channel)
                return channel
            },
            relayBridgeFactory: { _, _, _, _ in
                let bridge = RelayMockPhoneBridge()
                recorder.bridges.append(bridge)
                return bridge
            }
        )
        defer { client.disconnect() }
        client.applyPairingCredentials(credentials)
        try await waitUntil { recorder.channels.count == 1 }
        recorder.channels[0].onDisconnect?(RelayConnectionError.macOffline)
        try await waitUntil { client.isLANBackoffReconnectActive }
        XCTAssertEqual(client.usbListeningBannerTitle, "正在经中继重试连接…")

        let usbChannel = RelayMockClientTransportChannel(remoteDescription: "usb-during-4404-backoff")
        client.injectUSBIncomingChannelForTesting(usbChannel, secretKey: credentials.secretKey)
        try await Task.sleep(nanoseconds: 160_000_000)
        XCTAssertEqual(recorder.channels.count, 1, "USB 接入后退避计时器不应再发起中继")
        XCTAssertEqual(recorder.legs, [.relay])
        XCTAssertEqual(recorder.bridges.first?.stopCount, 1)
    }

    @MainActor
    func testPhoneRelayBridgeDeinitClosesWaitingWebSocket() async throws {
        let connector = FakePhoneRelayWebSocketConnector()
        let configuration = try RelayConfiguration(url: "wss://relay.example.com/koala-relay", token: nil)
        var bridge: PhoneRelayBridge? = PhoneRelayBridge(
            relayConfiguration: configuration,
            roomIdentifier: String(repeating: "a", count: 64),
            webSocketConnector: connector,
            handshakeTimeoutSeconds: 1,
            pairedWaitTimeoutSeconds: 60
        )
        bridge?.start(
            onBridgeFailure: { _ in },
            completion: { _ in }
        )
        try await waitUntil {
            connector.sockets.count == 1
                && bridge?.stateSnapshotForTesting.hasWebSocketConnection == true
        }
        let socket = try XCTUnwrap(connector.sockets.first)

        bridge = nil
        try await waitUntil { socket.closeCount == 1 }
        XCTAssertEqual(socket.closeCount, 1, "桥接析构必须兜底关闭仍持有的 WebSocket")
        XCTAssertFalse(socket.emitPairedControlFrame())
    }

    @MainActor
    func testProtocolV5SessionNeverSendsOrAcceptsFileTransferMessages() async throws {
        let suiteName = "KoalaTestSuite.ProtocolV5NoFiles.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let store = SavedHostStore(defaults: defaults)
        let credentials = try makeLoopbackCredentials(usbPort: allocateEphemeralClosedLoopbackPort())
        let recorder = USBGraceRecorder()
        let client = makeUSBGraceClient(
            store: store,
            defaults: defaults,
            graceSeconds: 0,
            forceRelay: true,
            recorder: recorder,
            pasteboard: FakeSessionPasteboard()
        )
        defer { client.disconnect() }
        let fileURL = FileManager.default.temporaryDirectory.appendingPathComponent("koala-v5-\(UUID().uuidString).txt")
        try Data("waiting".utf8).write(to: fileURL)
        defer { try? FileManager.default.removeItem(at: fileURL) }
        client.fileTransferController.enqueueIncomingFiles([fileURL])

        client.applyPairingCredentials(credentials)
        try await waitUntil { recorder.channels.count == 1 }
        recorder.channels[0].onReady?()
        try await waitUntil { recorder.channels[0].sentMessages.contains { $0.messageType == .hello } }
        let rejection = PairingSecurityError.protocolVersionMismatch(clientVersion: ProtocolConstants.protocolVersion, serverVersion: 5).localizedDescription
        recorder.channels[0].onMessage?(.authenticationResult(
            AuthenticationResultPayload(isAuthenticated: false, message: rejection)
        ))
        try await waitUntil { recorder.channels.count == 2 }
        let fallback = recorder.channels[1]
        fallback.onReady?()
        try await completeMockSession(
            on: fallback,
            client: client,
            secretKey: credentials.secretKey,
            expectedPath: .relay,
            startsChannel: false
        )
        try await waitUntil {
            client.fileTransferController.items.first?.state == .failed("Mac 版本较旧不支持传文件")
        }
        let fileMessages = recorder.channels.flatMap(\.sentMessages).filter {
            (0x90...0x98).contains($0.messageType.rawValue)
        }
        XCTAssertTrue(fileMessages.isEmpty)
        client.fileTransferController.refreshRemoteFiles()
        fallback.onMessage?(.fileTransferListResult(.init(requestID: 1, entries: [
            .init(name: "forged.txt", size: 1, modificationTimestampNanoseconds: 1)
        ])))
        XCTAssertTrue(client.fileTransferController.remoteFiles.isEmpty)
        XCTAssertEqual(client.fileTransferController.remoteListError, "Mac 版本较旧不支持传文件")
    }

    @MainActor
    private func renderT23ScreenshotIfRequested<V: View>(
        _ view: V,
        name: String,
        size: CGSize
    ) throws {
        let directory = ProcessInfo.processInfo.environment["KOALA_SCREENSHOT_DIR"]
            ?? "/tmp/koala-screenshots"
        let directoryURL = URL(fileURLWithPath: directory, isDirectory: true)
        try FileManager.default.createDirectory(at: directoryURL, withIntermediateDirectories: true)
        let controller = UIHostingController(
            rootView: view.frame(width: size.width, height: size.height)
        )
        let window = UIWindow(frame: CGRect(origin: .zero, size: size))
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        controller.view.frame = window.bounds
        controller.view.setNeedsLayout()
        controller.view.layoutIfNeeded()

        let format = UIGraphicsImageRendererFormat()
        format.scale = 2
        let renderer = UIGraphicsImageRenderer(size: size, format: format)
        let image = renderer.image { _ in
            controller.view.drawHierarchy(in: controller.view.bounds, afterScreenUpdates: true)
        }
        let data = try XCTUnwrap(image.pngData())
        let outputURL = directoryURL.appendingPathComponent(name)
        try data.write(to: outputURL)
        XCTAssertTrue(FileManager.default.fileExists(atPath: outputURL.path))
    }

    private func makeEncodedH264SampleForTesting() throws -> (VideoParameterSetsPayload, VideoFramePayload) {
        var pixelBufferOut: CVPixelBuffer?
        let cvStatus = CVPixelBufferCreate(
            kCFAllocatorDefault,
            64,
            64,
            kCVPixelFormatType_32BGRA,
            [kCVPixelBufferIOSurfacePropertiesKey: [:] as [String: Any]] as CFDictionary,
            &pixelBufferOut
        )
        XCTAssertEqual(cvStatus, kCVReturnSuccess)
        let pixelBuffer = try XCTUnwrap(pixelBufferOut)

        var compressionOut: VTCompressionSession?
        let createStatus = VTCompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            width: 64,
            height: 64,
            codecType: kCMVideoCodecType_H264,
            encoderSpecification: nil,
            imageBufferAttributes: nil,
            compressedDataAllocator: nil,
            outputCallback: nil,
            refcon: nil,
            compressionSessionOut: &compressionOut
        )
        XCTAssertEqual(createStatus, noErr)
        let compression = try XCTUnwrap(compressionOut)
        defer { VTCompressionSessionInvalidate(compression) }
        VTSessionSetProperty(compression, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        VTSessionSetProperty(compression, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)

        var capturedParameterSets: VideoParameterSetsPayload?
        var capturedFrame: VideoFramePayload?
        let encodeStatus = VTCompressionSessionEncodeFrame(
            compression,
            imageBuffer: pixelBuffer,
            presentationTimeStamp: CMTime(value: 0, timescale: 60),
            duration: .invalid,
            frameProperties: [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary,
            infoFlagsOut: nil
        ) { status, _, sampleBuffer in
            guard status == noErr,
                  let sampleBuffer,
                  let formatDesc = CMSampleBufferGetFormatDescription(sampleBuffer),
                  let dataBuffer = CMSampleBufferGetDataBuffer(sampleBuffer) else { return }
            capturedParameterSets = try? VideoFormatUtilities.extractParameterSets(from: formatDesc, codec: .h264)
            let length = CMBlockBufferGetDataLength(dataBuffer)
            var bytes = Data(count: length)
            _ = bytes.withUnsafeMutableBytes { rawBuffer -> OSStatus in
                guard let base = rawBuffer.baseAddress else { return -1 }
                return CMBlockBufferCopyDataBytes(dataBuffer, atOffset: 0, dataLength: length, destination: base)
            }
            capturedFrame = VideoFramePayload(
                codec: .h264,
                frameSequenceNumber: 1,
                captureTimestampNanoseconds: 1_000,
                presentationTimestampMicroseconds: 0,
                isKeyframe: true,
                avccOrHvccData: bytes
            )
        }
        XCTAssertEqual(encodeStatus, noErr)
        VTCompressionSessionCompleteFrames(compression, untilPresentationTimeStamp: .invalid)
        return (try XCTUnwrap(capturedParameterSets), try XCTUnwrap(capturedFrame))
    }

    @MainActor
    func testStaleDecoderGenerationFailureDoesNotCountOrRequestKeyframe() async throws {
        let suiteName = "KoalaTestSuite.StaleDecoderGen.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let store = SavedHostStore(defaults: defaults)
        store.isUSBAutoListenEnabled = false
        let credentials = try makeCredentials(relayConfiguration: makeRelayConfiguration())
        let recorder = USBGraceRecorder()
        let client = makeUSBGraceClient(
            store: store,
            defaults: defaults,
            graceSeconds: 0,
            forceRelay: true,
            recorder: recorder,
            pasteboard: FakeSessionPasteboard()
        )
        defer { client.disconnect() }

        client.applyPairingCredentials(credentials)
        try await waitUntil { recorder.channels.count == 1 }
        let channel = recorder.channels[0]
        try await completeMockSession(
            on: channel,
            client: client,
            secretKey: credentials.secretKey,
            expectedPath: .relay
        )

        let unconfiguredFrame = VideoFramePayload(
            codec: .h264,
            frameSequenceNumber: 1,
            captureTimestampNanoseconds: 0,
            presentationTimestampMicroseconds: 0,
            isKeyframe: true,
            avccOrHvccData: Data([0x00, 0x00, 0x00, 0x01, 0x65])
        )

        // 1. 当前代次解码失败：正常计入 decodeFailureCount 并请求关键帧
        channel.onMessage?(.videoFrame(unconfiguredFrame))
        XCTAssertEqual(client.decodeFailureCountForTesting, 1)
        XCTAssertEqual(channel.sentMessages.filter { $0.messageType == .requestKeyframe }.count, 1)

        // 2. 换代重置后，若在途旧代次解码失败落入 catch，不得计数、不得发 requestKeyframe
        client.replaceDecoderForTesting()
        XCTAssertEqual(client.decodeFailureCountForTesting, 0)
        let keyframeRequestsBeforeStaleError = channel.sentMessages.filter { $0.messageType == .requestKeyframe }.count
        let staleGeneration = client.decoderGeneration

        client.onVideoFrameDecodeErrorBeforeHandlingForTesting = { [weak client] in
            client?.replaceDecoderForTesting()
        }
        channel.onMessage?(.videoFrame(unconfiguredFrame))
        client.onVideoFrameDecodeErrorBeforeHandlingForTesting = nil

        XCTAssertGreaterThan(client.decoderGeneration, staleGeneration)
        XCTAssertEqual(client.decodeFailureCountForTesting, 0, "过期代次的解码异常不得计入当前解码失败计数")
        XCTAssertEqual(
            channel.sentMessages.filter { $0.messageType == .requestKeyframe }.count,
            keyframeRequestsBeforeStaleError,
            "过期代次的解码异常不得发送 requestKeyframe"
        )

        // 3. 直接向 recordDecodeFailure 传入过期代次同样不得计数
        client.recordDecodeFailureForTesting(VideoCodecError.missingFormatDescription, generation: staleGeneration)
        XCTAssertEqual(client.decodeFailureCountForTesting, 0)
    }

    @MainActor
    func testRemoteClipboardTextOnlyAppliesOnAuthenticatedActiveChannel() async throws {
        let suiteName = "KoalaTestSuite.ClipboardAuthChannel.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let store = SavedHostStore(defaults: defaults)
        let credentials = try makeLoopbackCredentials(
            usbPort: allocateEphemeralClosedLoopbackPort(),
            includeRelay: false
        )
        let pasteboard = FakeSessionPasteboard()
        pasteboard.string = "本地初始剪贴板"
        let recorder = USBGraceRecorder()
        let client = makeUSBGraceClient(
            store: store,
            defaults: defaults,
            graceSeconds: 0,
            recorder: recorder,
            pasteboard: pasteboard
        )
        defer { client.disconnect() }
        client.applyPairingCredentials(credentials)

        // 1. 认证前：通道已成为 activeChannel 但尚未完成双向认证，发来的 clipboardText 不得写入 pasteboard
        let channel1 = RelayMockClientTransportChannel(remoteDescription: "usb-clipboard-1")
        client.injectUSBIncomingChannelForTesting(channel1, secretKey: credentials.secretKey)
        channel1.onReady?()
        try await waitUntil { channel1.sentMessages.contains { $0.messageType == .hello } }
        channel1.onMessage?(.clipboardText(ClipboardTextPayload(text: "未认证伪造文本", changeCount: 1)))
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(pasteboard.string, "本地初始剪贴板", "认证前收到的 clipboardText 不得写入剪贴板")

        // 完成 channel1 认证后，当前已认证通道发来的 clipboardText 正常写入
        try await completeMockSession(
            on: channel1,
            client: client,
            secretKey: credentials.secretKey,
            expectedPath: .usb,
            startsChannel: false
        )
        channel1.onMessage?(.clipboardText(ClipboardTextPayload(text: "通道一已认证文本", changeCount: 2)))
        try await waitUntil { pasteboard.string == "通道一已认证文本" }

        // 2. 切换到新认证通道 channel2 后，旧通道 channel1 发来的迟到 clipboardText 不得覆盖 pasteboard
        let channel2 = RelayMockClientTransportChannel(remoteDescription: "usb-clipboard-2")
        client.injectUSBIncomingChannelForTesting(channel2, secretKey: credentials.secretKey)
        try await completeMockSession(
            on: channel2,
            client: client,
            secretKey: credentials.secretKey,
            expectedPath: .usb
        )
        channel1.onMessage?(.clipboardText(ClipboardTextPayload(text: "旧通道迟到文本", changeCount: 3)))
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(pasteboard.string, "通道一已认证文本", "旧通道发来的 clipboardText 不得写入剪贴板")

        // 3. 当前已认证通道 channel2 发来的 clipboardText 正常写入
        channel2.onMessage?(.clipboardText(ClipboardTextPayload(text: "通道二已认证文本", changeCount: 4)))
        try await waitUntil { pasteboard.string == "通道二已认证文本" }
    }

    @MainActor
    func testFileTransferControllerIsEagerlyInitializedAndForwardsMessages() async throws {
        let suiteName = "KoalaTestSuite.EagerFileTransfer.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let store = SavedHostStore(defaults: defaults)
        store.isUSBAutoListenEnabled = false
        let credentials = try makeCredentials(relayConfiguration: makeRelayConfiguration())
        let recorder = USBGraceRecorder()

        var controllerRef: PhoneFileTransferController?
        do {
            let client = makeUSBGraceClient(
                store: store,
                defaults: defaults,
                graceSeconds: 0,
                forceRelay: true,
                recorder: recorder,
                pasteboard: FakeSessionPasteboard()
            )
            // init 完成后即为常量且已绑定 messageSender
            let controller = client.fileTransferController
            controllerRef = controller
            XCTAssertNotNil(controller.messageSender)

            client.applyPairingCredentials(credentials)
            try await waitUntil { recorder.channels.count == 1 }
            let channel = recorder.channels[0]
            try await completeMockSession(
                on: channel,
                client: client,
                secretKey: credentials.secretKey,
                expectedPath: .relay
            )
            try await waitUntil {
                channel.sentMessages.contains { $0.messageType == .fileTransferListRequest }
            }
            client.disconnect()
        }

        let retainedController = try XCTUnwrap(controllerRef)
        let sendFailedExpectation = expectation(description: "client 释放后 messageSender 回报连接已关闭")
        retainedController.messageSender?(.fileTransferListRequest(.init(requestID: 99))) { error in
            XCTAssertNotNil(error)
            sendFailedExpectation.fulfill()
        }
        await fulfillment(of: [sendFailedExpectation], timeout: 1.0)
    }

    @MainActor
    func testRacingLegBuffersPostAuthenticationResultVideoUntilPromotedAndDropsOnRejection() async throws {
        let (validParameterSets, validKeyframe) = try makeEncodedH264SampleForTesting()
        let invalidParameterSets = VideoParameterSetsPayload(
            codec: .h264,
            parameterSets: [Data([0x00]), Data([0x01])]
        )

        // 1. 竞速路径认证失败时：紧跟 authenticationResult 入队的参数集被 rejectAndClear 丢弃，不触发解码或 requestKeyframe
        do {
            let suiteName = "KoalaTestSuite.RaceVideoReject.\(UUID().uuidString)"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
            defer { defaults.removePersistentDomain(forName: suiteName) }
            let store = SavedHostStore(defaults: defaults)
            store.isUSBAutoListenEnabled = false
            let credentials = try makeCredentials(relayConfiguration: makeRelayConfiguration())
            let recorder = USBGraceRecorder()
            let client = makeUSBGraceClient(
                store: store,
                defaults: defaults,
                graceSeconds: 0,
                recorder: recorder,
                pasteboard: FakeSessionPasteboard()
            )
            defer { client.disconnect() }

            client.applyPairingCredentials(credentials)
            try await waitUntil { recorder.legs == [.lan, .relay] && recorder.channels.count == 2 }
            let lanChannel = recorder.channels[0]
            lanChannel.onReady?()
            try await waitUntil { lanChannel.sentMessages.contains { $0.messageType == .hello } }
            let helloMessage = try XCTUnwrap(lanChannel.sentMessages.first { $0.messageType == .hello })
            let gate = ServerSessionSecurityGate(masterSecret: credentials.secretKey)
            guard case .sendChallenge(let challenge) = try gate.processIncomingMessage(helloMessage) else {
                return XCTFail("预期生成认证挑战")
            }
            lanChannel.onMessage?(.authenticationChallenge(challenge))
            try await waitUntil {
                lanChannel.sentMessages.contains {
                    $0.messageType == .authenticationResponseWithInitialDisplaySource ||
                        $0.messageType == .authenticationResponse
                }
            }
            try await Task.sleep(nanoseconds: 20_000_000)

            let lanBox = UncheckedSendableBox(value: lanChannel)
            let group = DispatchGroup()
            group.enter()
            let deliverRejectionAndVideo: () -> Void = {
                DispatchQueue.global(qos: .userInitiated).async {
                    let ch = lanBox.value
                    ch.onMessage?(.authenticationResult(
                        AuthenticationResultPayload(isAuthenticated: false, message: "HMAC 校验失败")
                    ))
                    ch.onMessage?(.videoParameterSets(invalidParameterSets))
                    ch.onMessage?(.videoFrame(validKeyframe))
                    group.leave()
                }
                XCTAssertEqual(group.wait(timeout: .now() + 2), .success)
            }
            deliverRejectionAndVideo()

            try await waitUntil { lanChannel.didClose }
            XCTAssertEqual(client.decodeFailureCountForTesting, 0)
            XCTAssertFalse(
                lanChannel.sentMessages.contains { $0.messageType == .requestKeyframe },
                "认证失败的竞速候选通道必须丢弃暂存视频，不得送入解码器"
            )
            XCTAssertNil(client.streamSurfaceView.videoContentsForTesting)
        }

        // 2. 竞速路径认证成功时：主线程尚未处理认证结果前到达的参数集与关键帧先暂存，晋升排空后被正常解码上屏
        do {
            let suiteName = "KoalaTestSuite.RaceVideoPromote.\(UUID().uuidString)"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
            defer { defaults.removePersistentDomain(forName: suiteName) }
            let store = SavedHostStore(defaults: defaults)
            store.isUSBAutoListenEnabled = false
            let credentials = try makeCredentials(relayConfiguration: makeRelayConfiguration())
            let recorder = USBGraceRecorder()
            let client = makeUSBGraceClient(
                store: store,
                defaults: defaults,
                graceSeconds: 0,
                recorder: recorder,
                pasteboard: FakeSessionPasteboard()
            )
            defer { client.disconnect() }

            client.applyPairingCredentials(credentials)
            try await waitUntil { recorder.legs == [.lan, .relay] && recorder.channels.count == 2 }
            let lanChannel = recorder.channels[0]
            let relayChannel = recorder.channels[1]
            lanChannel.onReady?()
            try await waitUntil { lanChannel.sentMessages.contains { $0.messageType == .hello } }
            let helloMessage = try XCTUnwrap(lanChannel.sentMessages.first { $0.messageType == .hello })
            let gate = ServerSessionSecurityGate(masterSecret: credentials.secretKey)
            guard case .sendChallenge(let challenge) = try gate.processIncomingMessage(helloMessage) else {
                return XCTFail("预期生成认证挑战")
            }
            lanChannel.onMessage?(.authenticationChallenge(challenge))
            try await waitUntil {
                lanChannel.sentMessages.contains {
                    $0.messageType == .authenticationResponseWithInitialDisplaySource ||
                        $0.messageType == .authenticationResponse
                }
            }
            // 等待 challenge 分支在主线程保存 legContext.serverNonce / clientNonce
            try await Task.sleep(nanoseconds: 20_000_000)

            let responseMessage = try XCTUnwrap(lanChannel.sentMessages.first {
                $0.messageType == .authenticationResponseWithInitialDisplaySource ||
                    $0.messageType == .authenticationResponse
            })
            guard case .authenticationSucceeded(let okResult, _) = try gate.processIncomingMessage(responseMessage) else {
                return XCTFail("预期认证成功")
            }

            let lanBox = UncheckedSendableBox(value: lanChannel)
            let group = DispatchGroup()
            group.enter()
            let deliverSuccessAndVideoBeforeMainActor: () -> Void = {
                DispatchQueue.global(qos: .userInitiated).async {
                    let ch = lanBox.value
                    ch.onMessage?(.authenticationResult(okResult))
                    ch.onMessage?(.videoParameterSets(validParameterSets))
                    ch.onMessage?(.videoFrame(validKeyframe))
                    group.leave()
                }
                XCTAssertEqual(group.wait(timeout: .now() + 2), .success)
            }
            deliverSuccessAndVideoBeforeMainActor()

            try await waitUntil {
                client.activeConnectionPath == .lan && client.streamSurfaceView.videoContentsForTesting != nil
            }
            XCTAssertEqual(client.decodeFailureCountForTesting, 0)
            XCTAssertFalse(
                lanChannel.sentMessages.contains { $0.messageType == .requestKeyframe },
                "晋升排空时参数集先于关键帧送达解码器，不应出现解码失败或请求关键帧"
            )
            XCTAssertTrue(relayChannel.didClose, "竞速落败的另一路候选通道应被关闭")
        }
    }

    @MainActor
    private func waitUntil(
        timeout: TimeInterval = 1.5,
        condition: () -> Bool
    ) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() && Date() < deadline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertTrue(condition(), "等待条件在 \(timeout) 秒内未满足")
    }
}
