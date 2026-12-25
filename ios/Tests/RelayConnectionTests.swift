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
    /// 模拟 `NWConnectionTransportChannel` 调用 `onMessage` 的串行接收队列；nil 时会话使用自己的排空队列。
    let messageDeliveryQueue: DispatchQueue?

    init(remoteDescription: String, messageDeliveryQueue: DispatchQueue? = nil) {
        self.remoteDescription = remoteDescription
        self.messageDeliveryQueue = messageDeliveryQueue
    }

    /// 像网络接收回调一样在接收队列上投递一条消息（异步，按调用顺序）。
    func deliverOnMessageQueue(_ message: ProtocolMessage) {
        guard let queue = messageDeliveryQueue else {
            preconditionFailure("deliverOnMessageQueue 需要 messageDeliveryQueue")
        }
        let box = UncheckedSendableBox(value: self)
        queue.async {
            box.value.onMessage?(message)
        }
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

/// 会话在读取队列上读 `hasStrings` 和 `string`，测试在主线程上读计数，所以全部状态都在锁内。
private final class FakeSessionPasteboard: SessionPasteboard, @unchecked Sendable {
    private let lock = NSLock()
    private var storedChangeCount = 0
    private var storedChangeCountReadCount = 0
    private var storedHasStringsReadCount = 0
    private var storedStringReadCount = 0
    private var storedStringWriteCount = 0
    private var storedString: String?
    private var stringsAvailable = false

    private func locked<Value>(_ body: () -> Value) -> Value {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }

    var changeCountReadCount: Int { locked { storedChangeCountReadCount } }
    var hasStringsReadCount: Int { locked { storedHasStringsReadCount } }
    var stringReadCount: Int { locked { storedStringReadCount } }
    var stringWriteCount: Int { locked { storedStringWriteCount } }

    var changeCount: Int {
        locked {
            storedChangeCountReadCount += 1
            return storedChangeCount
        }
    }

    var hasStrings: Bool {
        locked {
            storedHasStringsReadCount += 1
            return stringsAvailable
        }
    }

    var string: String? {
        get {
            locked {
                storedStringReadCount += 1
                return storedString
            }
        }
        set {
            locked {
                storedString = newValue
                stringsAvailable = newValue?.isEmpty == false
                storedStringWriteCount += 1
                storedChangeCount += 1
            }
        }
    }

    var stringForInspection: String? { locked { storedString } }

    func simulateExternalText(_ text: String) {
        locked {
            storedString = text
            stringsAvailable = true
            storedChangeCount += 1
        }
    }

    func simulateExternalContentWithoutStrings() {
        locked {
            storedString = "不应读取的内容"
            stringsAvailable = false
            storedChangeCount += 1
        }
    }
}

/// 读取文字会一直停住的剪贴板：内容来自别的 App 时，iOS 弹出「允许粘贴」，`string` 的 getter 一直阻塞到用户作答。
/// 这里每次读取都停在 getter 里，直到测试调用 `allowPaste()` 或 `declinePaste()`；不允许时像 iOS 那样返回 nil。
/// 测试 2 秒内没有作答时 getter 自行返回并记下超时，好让在主线程上同步读取的实现以断言失败结束，而不是卡死。
private final class BlockingSessionPasteboard: SessionPasteboard, @unchecked Sendable {
    private enum Answer {
        case allow
        case decline
    }

    private let lock = NSLock()
    private let answers = DispatchSemaphore(value: 0)
    private var storedChangeCount = 0
    private var storedText: String?
    private var pendingAnswers: [Answer] = []
    private var storedChangeCountReadCount = 0
    private var storedStringReadCount = 0
    private var storedPendingReadCount = 0
    private var storedFinishedReadCount = 0
    private var storedReadsOnMainThread: [Bool] = []
    private var storedAnswerTimedOut = false

    private func locked<Value>(_ body: () -> Value) -> Value {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }

    var changeCount: Int {
        locked {
            storedChangeCountReadCount += 1
            return storedChangeCount
        }
    }

    var hasStrings: Bool { locked { storedText?.isEmpty == false } }

    var string: String? {
        get {
            locked {
                storedStringReadCount += 1
                storedPendingReadCount += 1
                storedReadsOnMainThread.append(Thread.isMainThread)
            }
            let timedOut = answers.wait(timeout: .now() + 2) == .timedOut
            return locked {
                storedPendingReadCount -= 1
                storedFinishedReadCount += 1
                if timedOut {
                    storedAnswerTimedOut = true
                    return storedText
                }
                let answer = pendingAnswers.isEmpty ? .allow : pendingAnswers.removeFirst()
                return answer == .allow ? storedText : nil
            }
        }
        set {
            locked {
                storedText = newValue
                storedChangeCount += 1
            }
        }
    }

    var changeCountReadCount: Int { locked { storedChangeCountReadCount } }
    var stringReadCount: Int { locked { storedStringReadCount } }
    /// 正停在 getter 里等用户作答的读取数。
    var pendingReadCount: Int { locked { storedPendingReadCount } }
    var finishedReadCount: Int { locked { storedFinishedReadCount } }
    /// 每次读取文字时是否在主线程上，按读取顺序。
    var readsOnMainThread: [Bool] { locked { storedReadsOnMainThread } }
    var answerTimedOut: Bool { locked { storedAnswerTimedOut } }

    /// 像用户在别的 App 里复制了文字：内容和计数都变，读取它会触发「允许粘贴」。
    func copyFromAnotherApp(_ text: String) {
        locked {
            storedText = text
            storedChangeCount += 1
        }
    }

    func allowPaste() {
        locked { pendingAnswers.append(.allow) }
        answers.signal()
    }

    func declinePaste() {
        locked { pendingAnswers.append(.decline) }
        answers.signal()
    }

    /// 测试结束时放行仍在等待的读取，不留后台线程停在 getter 里。
    func allowPendingReads() {
        for _ in 0..<pendingReadCount {
            allowPaste()
        }
    }
}

/// 记下首页「粘贴」读取交回的结果；只在主 actor 上读写。
@MainActor
private final class ClipboardReadResultRecorder {
    var results: [ClipboardTextReadResult] = []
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
        audioOutput: MacAudioOutput? = nil,
        videoDecoderFactory: KoalaSessionClient.VideoDecoderFactory? = nil,
        legMessageDeliveryQueue: DispatchQueue? = nil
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
                let channel = RelayMockClientTransportChannel(
                    remoteDescription: "usb-grace-\(leg.rawValue)",
                    messageDeliveryQueue: legMessageDeliveryQueue
                )
                recorder.channels.append(channel)
                return channel
            },
            videoDecoderFactory: videoDecoderFactory,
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

    /// 用真实 VideoToolbox 解码的测试，其通道接收队列用 utility。生产环境的接收队列是 user-interactive，在上面解码并
    /// `VTDecompressionSessionWaitForAsynchronousFrames` 时，线程性能检查器会报告它在等 VideoToolbox 不带 QoS 的工作线程
    /// （`docs/subsystems/ios-client.md` 记为已知现象，生产代码保留这个优先级）。这些测试只核对在哪条队列上、按什么顺序解码，
    /// 与队列优先级无关；用 utility 后这条已知报告不再出现在测试输出里，别处新出现的优先级反转才看得出来。
    private func makeRealDecoderTestReceiveQueue(label: String) -> DispatchQueue {
        DispatchQueue(label: label, qos: .utility)
    }

    @MainActor
    private func makeConnectedClipboardSession(
        pasteboard: SessionPasteboard,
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
        let credentials = try makeLoopbackCredentials(usbPort: allocateFreeLoopbackTestPort())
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
        let usbPort = try allocateFreeLoopbackTestPort()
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
        let credentials = try makeLoopbackCredentials(usbPort: allocateFreeLoopbackTestPort())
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
        let credentials = try makeLoopbackCredentials(usbPort: allocateFreeLoopbackTestPort())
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
        let credentials = try makeLoopbackCredentials(usbPort: allocateFreeLoopbackTestPort())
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
        let credentials = try makeLoopbackCredentials(usbPort: allocateFreeLoopbackTestPort())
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
        let credentials = try makeLoopbackCredentials(usbPort: allocateFreeLoopbackTestPort())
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
        let credentials = try makeLoopbackCredentials(usbPort: allocateFreeLoopbackTestPort())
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
        let credentials = try makeLoopbackCredentials(usbPort: allocateFreeLoopbackTestPort())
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
            usbPort: allocateFreeLoopbackTestPort(),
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
            usbPort: allocateFreeLoopbackTestPort(),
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
            usbPort: allocateFreeLoopbackTestPort(),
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
        let credentials = try makeLoopbackCredentials(usbPort: allocateFreeLoopbackTestPort())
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
        let credentials = try makeLoopbackCredentials(usbPort: allocateFreeLoopbackTestPort())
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
        let credentials = try makeLoopbackCredentials(usbPort: allocateFreeLoopbackTestPort())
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
        let credentials = try makeLoopbackCredentials(usbPort: allocateFreeLoopbackTestPort())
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

    /// The app starts the USB listener with the saved Mac's key; after a USB session ends the client asks for the
    /// listener again without naming a key. That used to count as a different listener and rebuild it, and a Mac
    /// tunnel that had already reached the old listener was dropped without being closed, so the Mac waited on it
    /// and the phone stayed on the relay. The listener must stay, and the Mac's next tunnel must get the hello.
    /// (The tunnel arrives through `LoopbackUSBConnectionSource`, because the simulator drops a test socket's
    /// connection to the client's own local-only listener before the handler runs.)
    @MainActor
    func testUSBSessionEndKeepsTheListenerSoTheNextMacTunnelGetsTheHandshake() async throws {
        let suiteName = "KoalaTestSuite.USBListenerKept.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let store = SavedHostStore(defaults: defaults)
        let usbPort = try allocateFreeLoopbackTestPort()
        let credentials = try makeLoopbackCredentials(usbPort: usbPort)
        let recorder = USBGraceRecorder()
        let client = makeUSBGraceClient(store: store, defaults: defaults, graceSeconds: 0.12, recorder: recorder)
        defer { client.disconnect() }
        client.applyPairingCredentials(credentials)
        try await waitUntil { client.usbListenerState == .ready }
        let listenerBeforeSession = try XCTUnwrap(client.usbListener)
        XCTAssertEqual(client.usbListenerCreationCount, 1)

        let usbChannel = RelayMockClientTransportChannel(remoteDescription: "usb-session-before-drop")
        client.injectUSBIncomingChannelForTesting(usbChannel, secretKey: credentials.secretKey)
        try await completeMockSession(
            on: usbChannel,
            client: client,
            secretKey: credentials.secretKey,
            expectedPath: .usb
        )

        let legsBeforeDrop = recorder.legs.count
        usbChannel.onDisconnect?(NWError.posix(.ECONNRESET))
        try await waitUntil { recorder.legs.count == legsBeforeDrop + 1 }
        XCTAssertTrue(client.usbListener === listenerBeforeSession, "USB 会话结束后不能重建同端口同密钥的监听器")
        XCTAssertEqual(client.usbListenerCreationCount, 1)
        XCTAssertEqual(client.usbListenerState, .ready)

        // The Mac's next tunnel, handed over as the listener's connection handler hands it.
        let source = try LoopbackUSBConnectionSource { [weak client] connection in
            guard let client else {
                connection.cancel()
                return
            }
            client.acceptUSBListenerConnection(
                connection,
                from: listenerBeforeSession,
                preferredSecretKey: credentials.secretKey
            )
        }
        defer { source.cancel() }
        try await waitUntil { source.port != nil }
        let tunnelPort = try XCTUnwrap(source.port)
        let mac = try FakeMacTunnelEnd(port: tunnelPort)
        defer { mac.close() }
        try await waitUntil {
            mac.poll()
            return mac.firstFrameType != nil || mac.isClosedByPhone
        }
        XCTAssertFalse(mac.isClosedByPhone, "当前监听器交来的 USB 连接不能被关闭")
        XCTAssertEqual(mac.firstFrameType, ProtocolMessageType.hello.rawValue, "Mac 的下一条隧道应收到手机的 hello")
    }

    @MainActor
    func testLoopbackWithoutRelayNeverStartsRelayCandidate() async throws {
        let suiteName = "KoalaTestSuite.USBNoRelay.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let store = SavedHostStore(defaults: defaults)
        let usbPort = try allocateFreeLoopbackTestPort()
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
        let credentials = try makeLoopbackCredentials(usbPort: allocateFreeLoopbackTestPort())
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
        let credentials = try makeLoopbackCredentials(usbPort: allocateFreeLoopbackTestPort())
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
        try await waitForClipboardReadToFinish(session.client)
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
        try await waitForClipboardReadToFinish(session.client)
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
    func testClipboardIsNeverReadWithoutAnAuthenticatedSession() async throws {
        // 回到前台会调用 syncLocalClipboardToMacIfNeeded。没连上 Mac 时读剪贴板会弹出 iOS 的「允许粘贴」提示，
        // 而读到的文字也无处可发，所以同步时既不读文字，也不读 hasStrings 和计数。
        let pasteboard = FakeSessionPasteboard()
        let suiteName = "KoalaTestSuite.ClipboardIdle.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let idleClient = makeUSBGraceClient(
            store: SavedHostStore(defaults: defaults),
            defaults: defaults,
            graceSeconds: 0,
            recorder: USBGraceRecorder(),
            pasteboard: pasteboard
        )
        pasteboard.simulateExternalText("未连接时复制的文字")
        // 客户端创建时会读一次计数作为起点；读计数不会弹提示，这里只看同步本身有没有再读。
        let changeCountReadsBefore = pasteboard.changeCountReadCount

        idleClient.syncLocalClipboardToMacIfNeeded(force: false)
        idleClient.syncLocalClipboardToMacIfNeeded(force: true)

        XCTAssertEqual(pasteboard.stringReadCount, 0, "没有会话时不得读取剪贴板文字")
        XCTAssertEqual(pasteboard.hasStringsReadCount, 0)
        XCTAssertEqual(pasteboard.changeCountReadCount, changeCountReadsBefore)

        let session = try await makeConnectedClipboardSession(pasteboard: pasteboard)
        defer { session.defaults.removePersistentDomain(forName: session.suiteName) }
        session.client.disconnect()
        let readsBefore = pasteboard.stringReadCount
        let messagesBefore = clipboardMessages(from: session.channel).count
        pasteboard.simulateExternalText("断开后复制的文字")

        session.client.syncLocalClipboardToMacIfNeeded(force: false)

        XCTAssertEqual(pasteboard.stringReadCount, readsBefore, "断开后回到前台不得读取剪贴板文字")
        XCTAssertEqual(clipboardMessages(from: session.channel).count, messagesBefore)
    }

    /// 剪贴板在读取队列上读，读完回到主 actor 处理；等这次读取连同结果处理都结束。
    @MainActor
    private func waitForClipboardReadToFinish(_ client: KoalaSessionClient) async throws {
        try await waitUntil { !client.isClipboardReadInFlightForTesting }
    }

    private func pingCount(on channel: RelayMockClientTransportChannel) -> Int {
        channel.sentMessages.filter { $0.messageType == .ping }.count
    }

    /// 通道上 `v` 加上这组修饰键的按键消息在已发消息里的位置。
    private func modifiedVIndices(
        in channel: RelayMockClientTransportChannel,
        modifiers: InputModifierFlags
    ) -> [Int] {
        let messages = channel.sentMessages
        return messages.indices.filter { index in
            guard case .inputEvent(.modifiedCharacter(let character, let flags)) = messages[index] else {
                return false
            }
            return character == "v" && flags == modifiers
        }
    }

    /// 通道上剪贴板文字消息在已发消息里的位置。
    private func clipboardTextIndices(in channel: RelayMockClientTransportChannel) -> [Int] {
        let messages = channel.sentMessages
        return messages.indices.filter { index in
            guard case .clipboardText = messages[index] else { return false }
            return true
        }
    }

    private func specialKeyCount(on channel: RelayMockClientTransportChannel) -> Int {
        channel.sentMessages.filter { message in
            guard case .inputEvent(.specialKey) = message else { return false }
            return true
        }.count
    }

    /// 2026-12-22 真机：回到前台时 iOS 弹出「允许粘贴」，主线程同步读取剪贴板停了约 3 分钟，心跳停发，Mac 10 秒后结束会话，
    /// 点「允许粘贴」后文字也没有发出。读取必须在主线程以外等用户作答，等待期间心跳和输入照常发出，作答后文字发给 Mac。
    @MainActor
    func testClipboardReadWaitingForPastePermissionKeepsMainActorRunningAndSendsTextAfterAllow() async throws {
        let pasteboard = BlockingSessionPasteboard()
        let session = try await makeConnectedClipboardSession(pasteboard: pasteboard)
        defer {
            pasteboard.allowPendingReads()
            session.client.disconnect()
            session.defaults.removePersistentDomain(forName: session.suiteName)
        }
        pasteboard.copyFromAnotherApp("从别的 App 复制的文字")

        postWillEnterForeground()

        try await waitUntil { pasteboard.stringReadCount == 1 }
        XCTAssertEqual(pasteboard.readsOnMainThread, [false], "剪贴板文字必须在主线程以外读取")
        XCTAssertEqual(pasteboard.pendingReadCount, 1, "读取应仍在等用户回答「允许粘贴」")

        // 读取还在等作答：主 actor 上的心跳和输入照常发出。
        let pingsBefore = pingCount(on: session.channel)
        let keysBefore = specialKeyCount(on: session.channel)
        session.client.handleOneSecondTelemetryTick()
        session.client.sendSpecialKey(.returnKey)
        XCTAssertEqual(pingCount(on: session.channel), pingsBefore + 1, "等作答期间心跳必须照常发出")
        XCTAssertEqual(specialKeyCount(on: session.channel), keysBefore + 1, "等作答期间输入必须照常发出")
        XCTAssertEqual(pasteboard.pendingReadCount, 1, "心跳和输入发出时，读取仍在等作答")
        XCTAssertTrue(clipboardMessages(from: session.channel).isEmpty, "用户作答之前不得发出文字")

        pasteboard.allowPaste()

        try await waitUntil { clipboardMessages(from: session.channel).count == 1 }
        XCTAssertEqual(clipboardMessages(from: session.channel).map(\.text), ["从别的 App 复制的文字"])
        XCTAssertFalse(pasteboard.answerTimedOut, "读取应等到测试作答，而不是超时返回")
        XCTAssertTrue(session.client.connectionState.isConnected)
    }

    /// 用户点「不允许粘贴」：什么也不发；剪贴板没有再变化时回到前台不再读取，也就不再弹提示。
    /// 粘贴按钮被拒时提示用户没有粘贴。
    @MainActor
    func testDeclinedPastePermissionIsNotAskedAgainUntilTheClipboardChanges() async throws {
        let pasteboard = BlockingSessionPasteboard()
        let session = try await makeConnectedClipboardSession(pasteboard: pasteboard)
        defer {
            pasteboard.allowPendingReads()
            session.client.disconnect()
            session.defaults.removePersistentDomain(forName: session.suiteName)
        }
        pasteboard.copyFromAnotherApp("不允许粘贴的文字")
        let noticeBefore = session.client.windowActionNotice

        postWillEnterForeground()
        try await waitUntil { pasteboard.stringReadCount == 1 }
        pasteboard.declinePaste()
        try await waitForClipboardReadToFinish(session.client)

        XCTAssertTrue(clipboardMessages(from: session.channel).isEmpty, "用户不允许粘贴时不得发出任何文字")
        XCTAssertEqual(session.client.windowActionNotice, noticeBefore, "自动同步被拒时不提示")

        let changeCountReadsBefore = pasteboard.changeCountReadCount
        postWillEnterForeground()
        try await waitUntil { pasteboard.changeCountReadCount > changeCountReadsBefore }
        XCTAssertEqual(pasteboard.stringReadCount, 1, "剪贴板没有再变化，回到前台不得再读取，否则 iOS 会再次弹出提示")
        XCTAssertFalse(session.client.isClipboardReadInFlightForTesting)

        pasteboard.copyFromAnotherApp("再次复制的文字")
        postWillEnterForeground()
        try await waitUntil { pasteboard.stringReadCount == 2 }
        pasteboard.allowPaste()
        try await waitUntil { clipboardMessages(from: session.channel).count == 1 }
        XCTAssertEqual(clipboardMessages(from: session.channel).map(\.text), ["再次复制的文字"])

        session.client.pasteClipboardToMac()
        try await waitUntil { pasteboard.stringReadCount == 3 }
        pasteboard.declinePaste()
        try await waitForClipboardReadToFinish(session.client)
        XCTAssertEqual(session.client.windowActionNotice?.text, "未允许读取手机剪贴板，未粘贴")
        XCTAssertTrue(clipboardPasteRequests(from: session.channel).isEmpty)
        XCTAssertEqual(clipboardMessages(from: session.channel).count, 1)
        XCTAssertFalse(pasteboard.answerTimedOut)
    }

    /// 同一时间只读一次：上一次读取还在等用户作答时，自动同步不发起、不记计数，粘贴操作给出提示，都不再读取。
    @MainActor
    func testOnlyOneClipboardReadRunsAtATime() async throws {
        let pasteboard = BlockingSessionPasteboard()
        let session = try await makeConnectedClipboardSession(pasteboard: pasteboard)
        defer {
            pasteboard.allowPendingReads()
            session.client.disconnect()
            session.defaults.removePersistentDomain(forName: session.suiteName)
        }
        pasteboard.copyFromAnotherApp("第一次复制")
        postWillEnterForeground()
        try await waitUntil { pasteboard.stringReadCount == 1 }
        let changeCountReadsWhilePending = pasteboard.changeCountReadCount
        let noticeBefore = session.client.windowActionNotice

        session.client.syncLocalClipboardToMacIfNeeded(force: false)
        session.client.syncLocalClipboardToMacIfNeeded(force: true)
        XCTAssertEqual(session.client.windowActionNotice, noticeBefore, "自动同步不提示")
        session.client.syncLocalClipboardToMacThenSendModifiedCharacter("v", modifiers: [.command, .shift])
        XCTAssertEqual(session.client.windowActionNotice?.text, "正在读取手机剪贴板")
        session.client.windowActionNotice = nil
        session.client.pasteClipboardToMac()
        XCTAssertEqual(session.client.windowActionNotice?.text, "正在读取手机剪贴板")

        XCTAssertEqual(pasteboard.stringReadCount, 1, "读取进行中不得再发起第二次读取")
        XCTAssertEqual(pasteboard.pendingReadCount, 1)
        XCTAssertEqual(pasteboard.changeCountReadCount, changeCountReadsWhilePending, "读取进行中不记计数")
        XCTAssertTrue(modifiedVIndices(in: session.channel, modifiers: [.command, .shift]).isEmpty)

        pasteboard.allowPaste()
        try await waitForClipboardReadToFinish(session.client)
        XCTAssertEqual(clipboardMessages(from: session.channel).map(\.text), ["第一次复制"])
        XCTAssertTrue(clipboardPasteRequests(from: session.channel).isEmpty)
        XCTAssertEqual(pasteboard.stringReadCount, 1)
    }

    /// 读取期间用户打开「只看不操作」（哪怕随后又关掉）或主动断开：读到的文字直接丢弃，不发也不提示。
    @MainActor
    func testClipboardReadIsDiscardedWhenTheUserTurnsOnViewOnlyModeOrDisconnectsDuringIt() async throws {
        let pasteboard = BlockingSessionPasteboard()
        let session = try await makeConnectedClipboardSession(pasteboard: pasteboard)
        defer {
            pasteboard.allowPendingReads()
            session.client.disconnect()
            session.defaults.removePersistentDomain(forName: session.suiteName)
        }
        pasteboard.copyFromAnotherApp("切到只看模式前复制")
        let noticeBefore = session.client.windowActionNotice
        postWillEnterForeground()
        try await waitUntil { pasteboard.stringReadCount == 1 }

        session.client.isViewOnlyModeEnabled = true
        session.client.isViewOnlyModeEnabled = false
        pasteboard.allowPaste()
        try await waitForClipboardReadToFinish(session.client)

        XCTAssertTrue(clipboardMessages(from: session.channel).isEmpty, "读取期间开过只看模式，读到的文字不得发出")
        XCTAssertEqual(session.client.windowActionNotice, noticeBefore)

        pasteboard.copyFromAnotherApp("断开前复制")
        session.client.syncLocalClipboardToMacIfNeeded(force: false)
        try await waitUntil { pasteboard.stringReadCount == 2 }
        session.client.disconnect()
        pasteboard.allowPaste()
        try await waitForClipboardReadToFinish(session.client)

        XCTAssertTrue(clipboardMessages(from: session.channel).isEmpty, "用户断开后读到的文字不得发出")
        XCTAssertNil(session.client.windowActionNotice)
        XCTAssertFalse(pasteboard.answerTimedOut)
    }

    /// 读取期间会话断了又重连（同一台 Mac）：读到的文字不发给重连后的会话，界面明确提示没有发出；
    /// 计数恢复到读取前，下次回到前台再读一次并发给当前会话，文字不会无声丢失。
    @MainActor
    func testClipboardTextReadWhileTheSessionReconnectsIsDiscardedWithNoticeAndSyncedOnNextReturn() async throws {
        let pasteboard = BlockingSessionPasteboard()
        let session = try await makeConnectedClipboardSession(pasteboard: pasteboard)
        defer {
            pasteboard.allowPendingReads()
            session.client.disconnect()
            session.defaults.removePersistentDomain(forName: session.suiteName)
        }
        pasteboard.copyFromAnotherApp("断线前复制的文字")
        postWillEnterForeground()
        try await waitUntil { pasteboard.stringReadCount == 1 }

        let bridge = try XCTUnwrap(session.recorder.bridges.first)
        bridge.simulateTerminalError(RelayConnectionError.macOffline)
        session.channel.onDisconnect?(nil)
        try await waitUntil { session.client.lastConnectionError != nil }
        session.client.retryLastDirectConnection()
        try await waitUntil { session.recorder.channels.count == 2 }
        let reconnectedChannel = session.recorder.channels[1]
        try await completeMockSession(
            on: reconnectedChannel,
            client: session.client,
            secretKey: session.credentials.secretKey,
            expectedPath: .relay
        )
        XCTAssertEqual(pasteboard.pendingReadCount, 1, "重连完成时读取仍在等作答")

        pasteboard.allowPaste()
        try await waitForClipboardReadToFinish(session.client)

        XCTAssertTrue(clipboardMessages(from: session.channel).isEmpty)
        XCTAssertTrue(
            clipboardMessages(from: reconnectedChannel).isEmpty,
            "读取期间会话变了，读到的文字不得发给重连后的会话"
        )
        XCTAssertEqual(
            session.client.windowActionNotice?.text,
            "连接已变化，手机剪贴板的文字没有发给 Mac"
        )

        postWillEnterForeground()
        try await waitUntil { pasteboard.stringReadCount == 2 }
        pasteboard.allowPaste()
        try await waitUntil { clipboardMessages(from: reconnectedChannel).count == 1 }
        XCTAssertEqual(clipboardMessages(from: reconnectedChannel).map(\.text), ["断线前复制的文字"])
        XCTAssertFalse(pasteboard.answerTimedOut)
    }

    /// 「粘贴手机剪贴板到 Mac」和外接键盘 ⌘⇧V 同样在主线程以外读取：等作答期间主 actor 照常运行；
    /// ⌘⇧V 先发剪贴板文字再发按键；用户不允许时按键照常发出。
    @MainActor
    func testPasteAndHardwareKeyboardPasteReadOffTheMainThreadAndKeepOrder() async throws {
        let pasteboard = BlockingSessionPasteboard()
        let session = try await makeConnectedClipboardSession(pasteboard: pasteboard)
        defer {
            pasteboard.allowPendingReads()
            session.client.disconnect()
            session.defaults.removePersistentDomain(forName: session.suiteName)
        }
        pasteboard.copyFromAnotherApp("按钮粘贴的文字")

        session.client.pasteClipboardToMac()
        try await waitUntil { pasteboard.stringReadCount == 1 }
        let pingsBefore = pingCount(on: session.channel)
        session.client.handleOneSecondTelemetryTick()
        XCTAssertEqual(pingCount(on: session.channel), pingsBefore + 1, "等作答期间心跳必须照常发出")
        XCTAssertTrue(clipboardPasteRequests(from: session.channel).isEmpty)
        pasteboard.allowPaste()
        try await waitForClipboardReadToFinish(session.client)
        XCTAssertEqual(clipboardPasteRequests(from: session.channel).map(\.text), ["按钮粘贴的文字"])

        session.client.syncLocalClipboardToMacThenSendModifiedCharacter("v", modifiers: [.command, .shift])
        try await waitUntil { pasteboard.stringReadCount == 2 }
        XCTAssertTrue(
            modifiedVIndices(in: session.channel, modifiers: [.command, .shift]).isEmpty,
            "读到文字之前不得先发 ⌘⇧V"
        )
        pasteboard.allowPaste()
        try await waitForClipboardReadToFinish(session.client)
        let textIndex = try XCTUnwrap(clipboardTextIndices(in: session.channel).last)
        let keyIndex = try XCTUnwrap(modifiedVIndices(in: session.channel, modifiers: [.command, .shift]).last)
        XCTAssertLessThan(textIndex, keyIndex, "Mac 必须先收到剪贴板文字，再收到 ⌘⇧V")
        XCTAssertEqual(clipboardMessages(from: session.channel).map(\.text), ["按钮粘贴的文字"])

        session.client.syncLocalClipboardToMacThenSendModifiedCharacter("v", modifiers: [.command, .shift])
        try await waitUntil { pasteboard.stringReadCount == 3 }
        pasteboard.declinePaste()
        try await waitForClipboardReadToFinish(session.client)
        XCTAssertEqual(modifiedVIndices(in: session.channel, modifiers: [.command, .shift]).count, 2)
        XCTAssertEqual(clipboardMessages(from: session.channel).count, 1, "用户不允许时不发文字")

        XCTAssertEqual(pasteboard.readsOnMainThread, [false, false, false])
        XCTAssertFalse(pasteboard.answerTimedOut)
    }

    /// 首页「粘贴」配对串：不需要会话，同样在主线程以外读取，同一时间只读一次；用户不允许时交回 `.notAllowed`。
    @MainActor
    func testPairingPasteReadsTheClipboardOffTheMainThreadWithoutASession() async throws {
        let pasteboard = BlockingSessionPasteboard()
        let suiteName = "KoalaTestSuite.ClipboardPairing.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        let client = makeUSBGraceClient(
            store: SavedHostStore(defaults: defaults),
            defaults: defaults,
            graceSeconds: 0,
            recorder: USBGraceRecorder(),
            pasteboard: pasteboard
        )
        defer {
            pasteboard.allowPendingReads()
            client.disconnect()
            defaults.removePersistentDomain(forName: suiteName)
        }
        let recorder = ClipboardReadResultRecorder()
        pasteboard.copyFromAnotherApp("koala://pairing-sample-for-tests")

        XCTAssertTrue(client.readClipboardTextForPairing { recorder.results.append($0) })
        try await waitUntil { pasteboard.stringReadCount == 1 }
        XCTAssertEqual(pasteboard.readsOnMainThread, [false], "配对串也必须在主线程以外读取")
        XCTAssertFalse(
            client.readClipboardTextForPairing { recorder.results.append($0) },
            "上一次读取还没结束时不得再读"
        )
        XCTAssertTrue(recorder.results.isEmpty)

        pasteboard.allowPaste()
        try await waitUntil { recorder.results.count == 1 }
        XCTAssertEqual(recorder.results, [.text("koala://pairing-sample-for-tests")])

        XCTAssertTrue(client.readClipboardTextForPairing { recorder.results.append($0) })
        try await waitUntil { pasteboard.stringReadCount == 2 }
        pasteboard.declinePaste()
        try await waitUntil { recorder.results.count == 2 }
        XCTAssertEqual(recorder.results.last, .notAllowed)
        XCTAssertFalse(pasteboard.answerTimedOut)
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

        // 同一时间只读一次，所以等第一次读完再发起第二次。
        session.client.syncLocalClipboardToMacIfNeeded(force: false)
        try await waitForClipboardReadToFinish(session.client)
        session.client.syncLocalClipboardToMacIfNeeded(force: true)
        try await waitForClipboardReadToFinish(session.client)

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
        try await waitForClipboardReadToFinish(session.client)

        XCTAssertEqual(session.client.windowActionNotice?.text, "手机剪贴板里没有文字")
        XCTAssertEqual(session.channel.sentMessages.count, initialMessageCount)
        XCTAssertTrue(commandVMessages(from: session.channel).isEmpty)

        let oversizedText = String(
            repeating: "x",
            count: ProtocolConstants.maximumClipboardTextByteCount + 1
        )
        pasteboard.simulateExternalText(oversizedText)
        session.client.syncLocalClipboardToMacIfNeeded(force: true)
        try await waitForClipboardReadToFinish(session.client)
        session.client.pasteClipboardToMac()
        try await waitForClipboardReadToFinish(session.client)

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
        try await waitForClipboardReadToFinish(session.client)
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
        try await waitForClipboardReadToFinish(session.client)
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
        try await waitForClipboardReadToFinish(session.client)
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
        let credentials = try makeLoopbackCredentials(usbPort: allocateFreeLoopbackTestPort())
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
        let credentials = try makeLoopbackCredentials(usbPort: allocateFreeLoopbackTestPort())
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
        let credentials = try makeLoopbackCredentials(usbPort: allocateFreeLoopbackTestPort())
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
        try await waitForClipboardReadToFinish(client)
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
            usbPort: allocateFreeLoopbackTestPort(),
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

        // 主线程尚未核对服务端 HMAC：参数集只暂存，不会送进解码器，也就不会因解码失败请求关键帧
        XCTAssertFalse(
            channel.sentMessages.contains { $0.messageType == .requestKeyframe },
            "主线程核对服务端 HMAC 之前，紧随认证结果到达的视频参数集只能暂存"
        )
        // 认证核对完成后暂存的参数集被排空送进解码器（无效参数集因此请求关键帧），证明没有被静默丢弃
        try await waitUntil {
            channel.sentMessages.contains { $0.messageType == .requestKeyframe }
        }
        XCTAssertEqual(client.activeConnectionPath, .usb)
    }

    @MainActor
    func testOldMacUSBProtocolV7RejectionKeepsListenerAndRetriesWithV2() async throws {
        let suiteName = "KoalaTestSuite.USBFallback.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let store = SavedHostStore(defaults: defaults)
        let credentials = try makeLoopbackCredentials(
            usbPort: allocateFreeLoopbackTestPort(),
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
        try await waitForClipboardReadToFinish(client)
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
        let credentials = try makeLoopbackCredentials(usbPort: allocateFreeLoopbackTestPort())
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
        try await waitForClipboardReadToFinish(client)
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
        let credentials = try makeLoopbackCredentials(usbPort: allocateFreeLoopbackTestPort())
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
        try await waitForClipboardReadToFinish(client)
        XCTAssertTrue(commandVMessages(from: fallbackChannel).isEmpty, "旧 Mac 空剪贴板也不能发送 ⌘V")
        XCTAssertTrue(clipboardMessages(from: fallbackChannel).isEmpty)
        pasteboard.simulateExternalText("协议 3 Mac 旧粘贴")
        client.pasteClipboardToMac()
        try await waitForClipboardReadToFinish(client)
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
        let credentials = try makeLoopbackCredentials(usbPort: allocateFreeLoopbackTestPort())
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
        let sharedUSBPort = try allocateFreeLoopbackTestPort()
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

    /// A version rejection from a Mac on protocol 9 or later, whose reason code names the Mac's version. The
    /// text is empty here, so only the code can lead to the retry.
    private func versionRejectionWithCodeOnly(macVersion: String) -> AuthenticationResultPayload {
        var rejection = AuthenticationResultPayload(
            isAuthenticated: false,
            reason: ProtocolReason(.protocolVersionMismatch, String(ProtocolConstants.protocolVersion), macVersion)
        )
        rejection.message = ""
        return rejection
    }

    @MainActor
    func testVersionRejectionCodeFromNewerMacRetriesWithTheVersionInTheCode() async throws {
        let suiteName = "KoalaTestSuite.ReasonCodeFallback.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let store = SavedHostStore(defaults: defaults)
        let credentials = try makeLoopbackCredentials(usbPort: allocateFreeLoopbackTestPort())
        let recorder = USBGraceRecorder()
        let client = makeUSBGraceClient(store: store, defaults: defaults, graceSeconds: 0, recorder: recorder)
        defer { client.disconnect() }
        client.applyPairingCredentials(credentials)
        try await waitUntil { recorder.channels.count == 1 }
        recorder.channels[0].onReady?()
        try await waitUntil { recorder.channels[0].sentMessages.contains { $0.messageType == .hello } }

        let macVersion = ProtocolConstants.protocolVersion - 1
        recorder.channels[0].onMessage?(.authenticationResult(versionRejectionWithCodeOnly(macVersion: String(macVersion))))

        try await waitUntil { recorder.channels.count == 2 }
        let fallbackChannel = try XCTUnwrap(recorder.channels.dropFirst().first, "the phone did not connect again")
        fallbackChannel.onReady?()
        try await waitUntil { fallbackChannel.sentMessages.contains { $0.messageType == .hello } }
        guard case .hello(let fallbackHello) = fallbackChannel.sentMessages.first(where: { $0.messageType == .hello }) else {
            return XCTFail("expected the retry's hello")
        }
        XCTAssertEqual(fallbackHello.protocolVersion, macVersion)
        try await completeMockSession(
            on: fallbackChannel,
            client: client,
            secretKey: credentials.secretKey,
            expectedPath: .relay,
            startsChannel: false
        )
        XCTAssertTrue(client.connectionState.isConnected)
        XCTAssertNil(client.lastConnectionError)
    }

    /// A code whose version argument cannot be read is an unknown version: the phone does not retry, even though
    /// the text names a version it could use, and shows the rejection.
    @MainActor
    func testVersionRejectionCodeWithUnreadableVersionFailsWithoutRetrying() async throws {
        let suiteName = "KoalaTestSuite.ReasonCodeNoFallback.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let store = SavedHostStore(defaults: defaults)
        let credentials = try makeLoopbackCredentials(usbPort: allocateFreeLoopbackTestPort())
        let recorder = USBGraceRecorder()
        let client = makeUSBGraceClient(store: store, defaults: defaults, graceSeconds: 0, recorder: recorder)
        defer { client.disconnect() }
        client.applyPairingCredentials(credentials)
        try await waitUntil { recorder.channels.count == 1 }
        recorder.channels[0].onReady?()
        try await waitUntil { recorder.channels[0].sentMessages.contains { $0.messageType == .hello } }

        var rejection = AuthenticationResultPayload(
            isAuthenticated: false,
            message: PairingSecurityError.protocolVersionMismatch(
                clientVersion: ProtocolConstants.protocolVersion,
                serverVersion: 2
            ).localizedDescription
        )
        rejection.reason = ProtocolReason(
            rawCode: ProtocolReasonCode.protocolVersionMismatch.rawValue,
            arguments: [String(ProtocolConstants.protocolVersion), "v2"]
        )
        recorder.channels[0].onMessage?(.authenticationResult(rejection))

        try await waitUntil { client.lastConnectionError != nil }
        XCTAssertEqual(recorder.channels.count, 1, "no retry with a version read from the text")
        XCTAssertEqual(
            client.lastConnectionError?.message,
            "连接失败：协议版本不匹配：客户端 v\(ProtocolConstants.protocolVersion)，服务端 vv2"
        )
    }

    @MainActor
    func testUSBVersionRejectionCodeKeepsListenerAndRetriesWithTheVersionInTheCode() async throws {
        let suiteName = "KoalaTestSuite.USBReasonCodeFallback.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let store = SavedHostStore(defaults: defaults)
        let credentials = try makeLoopbackCredentials(
            usbPort: allocateFreeLoopbackTestPort(),
            includeRelay: false
        )
        let recorder = USBGraceRecorder()
        let client = makeUSBGraceClient(store: store, defaults: defaults, graceSeconds: 0, recorder: recorder)
        defer { client.disconnect() }
        client.applyPairingCredentials(credentials)
        let firstChannel = RelayMockClientTransportChannel(remoteDescription: "new-mac-usb")
        client.injectUSBIncomingChannelForTesting(firstChannel, secretKey: credentials.secretKey)
        firstChannel.onReady?()
        try await waitUntil { firstChannel.sentMessages.contains { $0.messageType == .hello } }

        let macVersion = ProtocolConstants.protocolVersion - 1
        firstChannel.onMessage?(.authenticationResult(versionRejectionWithCodeOnly(macVersion: String(macVersion))))

        try await waitUntil { firstChannel.didClose }
        XCTAssertNil(client.lastConnectionError)
        XCTAssertTrue(client.hasUSBListenerForTesting)
        let fallbackChannel = RelayMockClientTransportChannel(remoteDescription: "new-mac-usb-retry")
        client.injectUSBIncomingChannelForTesting(fallbackChannel, secretKey: credentials.secretKey)
        fallbackChannel.onReady?()
        try await waitUntil { fallbackChannel.sentMessages.contains { $0.messageType == .hello } }
        guard case .hello(let fallbackHello) = fallbackChannel.sentMessages.first(where: { $0.messageType == .hello }) else {
            return XCTFail("expected the USB retry's hello")
        }
        XCTAssertEqual(fallbackHello.protocolVersion, macVersion)
    }

    @MainActor
    func testSessionWaitsForDecodedFrameBeforeOperationalAndRecordsConnectionDuration() async throws {
        let suiteName = "KoalaTestSuite.FirstFrameDiagnostics.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let store = SavedHostStore(defaults: defaults)
        let credentials = try makeLoopbackCredentials(usbPort: allocateFreeLoopbackTestPort())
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
            usbPort: allocateFreeLoopbackTestPort(),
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
        let credentials = try makeLoopbackCredentials(usbPort: allocateFreeLoopbackTestPort())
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
        let credentials = try makeLoopbackCredentials(usbPort: allocateFreeLoopbackTestPort())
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
        let credentials = try makeLoopbackCredentials(usbPort: allocateFreeLoopbackTestPort())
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
        // The controller's low-priority I/O queue may not get to run within the wait on a busy machine.
        client.fileTransferController.flushForTesting()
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
        // The controller publishes through its I/O queue and then the main queue. Wait for both
        // before checking, so a forged list that was accepted would already show in remoteFiles.
        client.fileTransferController.flushForTesting()
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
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

    /// Encodes one 64x64 H.264 keyframe. Completing and invalidating the compression session wait
    /// for VideoToolbox's encoder thread, which has no QoS class, and on the main thread that wait
    /// is a priority inversion. Called on the main thread, the helper therefore encodes on a
    /// utility-priority queue, which ranks below that thread, and polls for the result instead of
    /// blocking on another thread.
    private func makeEncodedH264SampleForTesting() throws -> (VideoParameterSetsPayload, VideoFramePayload) {
        if Thread.isMainThread {
            // The lock guards `stored`; a class lets the utility queue and the main thread share it.
            final class EncodedSampleBox: @unchecked Sendable {
                private let lock = NSLock()
                private var stored: Result<(VideoParameterSetsPayload, VideoFramePayload), Error>?
                var result: Result<(VideoParameterSetsPayload, VideoFramePayload), Error>? {
                    get { lock.lock(); defer { lock.unlock() }; return stored }
                    set { lock.lock(); stored = newValue; lock.unlock() }
                }
            }
            let box = EncodedSampleBox()
            let testCase = UncheckedSendableBox(value: self)
            DispatchQueue.global(qos: .utility).async {
                box.result = Result { try testCase.value.makeEncodedH264SampleForTesting() }
            }
            let deadline = Date().addingTimeInterval(10)
            while box.result == nil, Date() < deadline {
                Thread.sleep(forTimeInterval: 0.005)
            }
            return try XCTUnwrap(box.result, "10 秒内没有编码出 H.264 样本").get()
        }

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
        let parameterSets = try XCTUnwrap(capturedParameterSets)
        // The first decompression session in a process starts the media services and can take
        // longer than the tests' 1.5-second waits: on the public CI runner on 2026-12-22 it took
        // about 1.6 seconds, so a drain test saw only the parameter sets reach the decoder.
        // Create and drop one session here, before any test starts timing, so the tests that
        // decode for real measure delivery order and not that one-time start.
        let warmUpDecoder = HardwareVideoDecoder()
        try warmUpDecoder.updateParameterSets(parameterSets)
        warmUpDecoder.invalidate()
        return (parameterSets, try XCTUnwrap(capturedFrame))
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

        // 1. 当前代次解码失败：正常计入 decodeFailureCount 并请求关键帧。参数集之前的帧会被静默丢弃
        //    （见 VideoParameterSetWait），所以先送一组无效参数集：创建失败请求一次关键帧，之后解不了的帧照常计数。
        channel.onMessage?(.videoParameterSets(VideoParameterSetsPayload(
            codec: .h264,
            parameterSets: [Data([0x00]), Data([0x01])]
        )))
        XCTAssertEqual(channel.sentMessages.filter { $0.messageType == .requestKeyframe }.count, 1)
        channel.onMessage?(.videoFrame(unconfiguredFrame))
        XCTAssertEqual(client.decodeFailureCountForTesting, 1)
        XCTAssertEqual(channel.sentMessages.filter { $0.messageType == .requestKeyframe }.count, 2)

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

    /// 可控的解码器：被 `holdNextDecodeUntilInvalidated()` 选中的那次 `decode` 停在「已拿到解码会话、尚未解码」处，
    /// 直到本解码器被作废，再像 VideoToolbox 在已作废会话上那样报错；`invalidate` 等这次报错被会话层处理完才返回。
    /// 这样「在途帧恰好在换解码器期间报错」每次都按同一顺序发生，不依赖线程调度。
    private final class InFlightFailureVideoDecoder: SessionVideoDecoding {
        var onDecodedFrame: ((CVPixelBuffer, VideoFramePayload, UInt32, UInt64) -> Void)?
        var onDecompressionSessionCreated: (() -> Void)?
        /// 在 `invalidate` 里、在途帧的报错已处理完时同步回调，此时这次作废还没有结束。
        var onInFlightFailureHandledDuringInvalidate: (() -> Void)?

        private let lock = NSLock()
        private var holdsNextDecode = false
        private var hasInFlightDecode = false
        private var storedHasEnteredHeldDecode = false
        private var storedHasFinishedInFlightInvalidate = false
        private let invalidated = DispatchSemaphore(value: 0)
        private let failureHandled = DispatchSemaphore(value: 0)
        private(set) var waitTimedOut = false

        func holdNextDecodeUntilInvalidated() {
            lock.lock()
            holdsNextDecode = true
            lock.unlock()
        }

        func updateParameterSets(_ parameterSets: VideoParameterSetsPayload) throws {}

        func decode(_ frame: VideoFramePayload) throws -> CVPixelBuffer? {
            lock.lock()
            let holds = holdsNextDecode
            holdsNextDecode = false
            hasInFlightDecode = holds
            lock.unlock()
            guard holds else { return nil }
            lock.lock()
            storedHasEnteredHeldDecode = true
            lock.unlock()
            if invalidated.wait(timeout: .now() + 2) == .timedOut {
                markTimedOut()
            }
            // kVTInvalidSessionErr：解码会话已被作废
            throw VideoCodecError.decodeFrameFailed(-12903)
        }

        func invalidate() {
            lock.lock()
            let inFlight = hasInFlightDecode
            hasInFlightDecode = false
            lock.unlock()
            guard inFlight else { return }
            invalidated.signal()
            if failureHandled.wait(timeout: .now() + 2) == .timedOut {
                markTimedOut()
            }
            onInFlightFailureHandledDuringInvalidate?()
            lock.lock()
            storedHasFinishedInFlightInvalidate = true
            lock.unlock()
        }

        /// 被选中的那次 `decode` 已拿到解码器、正在等作废。
        var hasEnteredHeldDecode: Bool {
            lock.lock()
            defer { lock.unlock() }
            return storedHasEnteredHeldDecode
        }

        /// 作废在途帧那次 `invalidate` 已执行完：在途帧的报错已由会话层处理，回调也已执行。
        var hasFinishedInFlightInvalidate: Bool {
            lock.lock()
            defer { lock.unlock() }
            return storedHasFinishedInFlightInvalidate
        }

        func markInFlightFailureHandled() {
            failureHandled.signal()
        }

        private func markTimedOut() {
            lock.lock()
            waitTimedOut = true
            lock.unlock()
        }
    }

    @MainActor
    func testDecoderReplacementIgnoresInFlightFrameFailingBecauseOldDecoderWasInvalidated() async throws {
        let suiteName = "KoalaTestSuite.DecoderReplacementOrder.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let store = SavedHostStore(defaults: defaults)
        store.isUSBAutoListenEnabled = false
        let secretKey = Data(repeating: 0x5A, count: 32)
        var createdDecoders: [InFlightFailureVideoDecoder] = []
        let client = KoalaSessionClient(
            hostStore: store,
            userDefaults: defaults,
            isSimulatorEnvironment: false,
            videoDecoderFactory: {
                let decoder = InFlightFailureVideoDecoder()
                createdDecoders.append(decoder)
                return decoder
            },
            pasteboard: FakeSessionPasteboard(),
            batteryStateProvider: { .unknown },
            enableNetworkPathMonitor: false
        )
        defer { client.disconnect() }
        let channel = RelayMockClientTransportChannel(remoteDescription: "decoder-replacement-order")
        client.injectUSBIncomingChannelForTesting(channel, secretKey: secretKey)
        try await completeMockSession(on: channel, client: client, secretKey: secretKey, expectedPath: .usb)

        let oldDecoder = try XCTUnwrap(createdDecoders.last)
        let decoderCountBeforeReplacement = createdDecoders.count
        let keyframeRequestsBefore = channel.sentMessages.filter { $0.messageType == .requestKeyframe }.count
        XCTAssertEqual(client.decodeFailureCountForTesting, 0)

        var failureCountSeenWhenOldDecoderFailed: UInt64?
        oldDecoder.onInFlightFailureHandledDuringInvalidate = { [weak client] in
            failureCountSeenWhenOldDecoderFailed = client?.decodeFailureCountForTesting
        }
        oldDecoder.holdNextDecodeUntilInvalidated()

        // 1. 接收线程上的一帧拿到了旧解码器，正在解码
        let channelBox = UncheckedSendableBox(value: channel)
        let decoderBox = UncheckedSendableBox(value: oldDecoder)
        let inFlightFrame = VideoFramePayload(
            codec: .h264,
            frameSequenceNumber: 7,
            captureTimestampNanoseconds: 0,
            presentationTimestampMicroseconds: 0,
            isKeyframe: false,
            avccOrHvccData: Data([0x00, 0x00, 0x00, 0x01, 0x41])
        )
        // 这个假解码器让接收线程等作废队列上的 invalidate，好让报错固定发生在作废期间。作废队列是 utility，
        // 接收线程若高于它，这次等待就成了测试自己造出的优先级反转，所以这里也用 utility；
        // 主线程只轮询状态，不阻塞等这两条线程。
        DispatchQueue.global(qos: .utility).async {
            channelBox.value.onMessage?(.videoFrame(inFlightFrame))
            decoderBox.value.markInFlightFailureHandled()
        }
        try await waitUntil(timeout: 2) { oldDecoder.hasEnteredHeldDecode }
        XCTAssertTrue(oldDecoder.hasEnteredHeldDecode, "在途帧应已进入旧解码器")

        // 2. 主线程换解码器；旧解码器在作废队列上被作废时，在途帧因会话失效报错，并在 invalidate 返回前处理完
        client.replaceDecoderForTesting()
        try await waitUntil(timeout: 3) { oldDecoder.hasFinishedInFlightInvalidate }
        XCTAssertTrue(oldDecoder.hasFinishedInFlightInvalidate, "旧解码器的作废应已执行完")
        XCTAssertFalse(oldDecoder.waitTimedOut, "在途帧必须在换解码器期间报错并处理完，测试的时序才成立")
        XCTAssertEqual(createdDecoders.count, decoderCountBeforeReplacement + 1)

        // 3. 这次报错属于已被换掉的旧解码器：不得记为解码失败，也不得请求关键帧
        XCTAssertEqual(
            failureCountSeenWhenOldDecoderFailed,
            0,
            "旧解码器作废时在途帧的报错不得记为解码失败"
        )
        XCTAssertEqual(client.decodeFailureCountForTesting, 0)
        XCTAssertEqual(
            channel.sentMessages.filter { $0.messageType == .requestKeyframe }.count,
            keyframeRequestsBefore,
            "旧解码器作废时在途帧的报错不得请求关键帧"
        )
    }

    private enum DecoderInvalidationPath: String {
        case usb
        case lanRaceLeg
        case relay
    }

    /// 在一条路径上建立会话，再依次经过三个换解码器的入口：显示源切换调用的 `replaceDecoder`、通道断开和主动断开。
    /// 每个换下来的解码器都必须在作废队列上作废一次，不在主线程作废；当前解码器不被作废。
    @MainActor
    private func runDecoderInvalidationScenario(_ path: DecoderInvalidationPath) async throws {
        let suiteName = "KoalaTestSuite.DecoderInvalidation.\(path.rawValue).\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let store = SavedHostStore(defaults: defaults)
        store.isUSBAutoListenEnabled = false
        let factory = InvalidationRecordingDecoderFactory()
        let recorder = USBGraceRecorder()
        let client = makeUSBGraceClient(
            store: store,
            defaults: defaults,
            graceSeconds: 0,
            recorder: recorder,
            pasteboard: FakeSessionPasteboard(),
            videoDecoderFactory: factory.makeDecoder
        )
        defer { client.disconnect() }

        let channel: RelayMockClientTransportChannel
        switch path {
        case .usb:
            let secretKey = Data(repeating: 0x5A, count: 32)
            channel = RelayMockClientTransportChannel(remoteDescription: "decoder-invalidation-usb")
            client.injectUSBIncomingChannelForTesting(channel, secretKey: secretKey)
            try await completeMockSession(on: channel, client: client, secretKey: secretKey, expectedPath: .usb)
        case .lanRaceLeg:
            let credentials = try makeCredentials(relayConfiguration: makeRelayConfiguration())
            client.applyPairingCredentials(credentials)
            try await waitUntil { recorder.legs == [.lan, .relay] && recorder.channels.count == 2 }
            channel = recorder.channels[0]
            try await completeMockSession(
                on: channel,
                client: client,
                secretKey: credentials.secretKey,
                expectedPath: .lan
            )
        case .relay:
            let credentials = try makeLoopbackCredentials(usbPort: allocateFreeLoopbackTestPort())
            client.applyPairingCredentials(credentials)
            try await waitUntil { recorder.channels.count == 1 }
            channel = try XCTUnwrap(recorder.channels.first)
            try await completeMockSession(
                on: channel,
                client: client,
                secretKey: credentials.secretKey,
                expectedPath: .relay
            )
        }

        let decoderCountWhenConnected = factory.decoders.count
        // 1. 显示源切换走的就是 replaceDecoder
        client.replaceDecoderForTesting()
        // 2. 通道断开
        try await failMockChannel(channel)
        try await waitUntil { factory.decoders.count >= decoderCountWhenConnected + 2 }
        // 3. 主动断开
        client.disconnect()
        try await waitUntil { factory.decoders.count >= decoderCountWhenConnected + 3 }

        await assertReplacedDecodersInvalidatedOffMainThread(
            factory,
            client: client,
            minimumReplacedCount: decoderCountWhenConnected + 2,
            context: path.rawValue
        )
    }

    @MainActor
    func testUSBDecoderReplacementInvalidatesOldDecoderOffMainThread() async throws {
        try await runDecoderInvalidationScenario(.usb)
    }

    @MainActor
    func testLANDecoderReplacementInvalidatesOldDecoderOffMainThread() async throws {
        try await runDecoderInvalidationScenario(.lanRaceLeg)
    }

    @MainActor
    func testRelayDecoderReplacementInvalidatesOldDecoderOffMainThread() async throws {
        try await runDecoderInvalidationScenario(.relay)
    }

    /// 旧解码器在作废队列上作废时，VideoToolbox 仍可能交出一帧正在解码的画面。这一帧带旧代次，回到主线程后必须丢弃，
    /// 界面只显示新解码器的帧。
    @MainActor
    func testFrameDeliveredWhileOldDecoderIsInvalidatedOffMainNeverReachesSurface() async throws {
        let suiteName = "KoalaTestSuite.DecoderInvalidationFrame.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let store = SavedHostStore(defaults: defaults)
        store.isUSBAutoListenEnabled = false
        let factory = InvalidationRecordingDecoderFactory()
        let client = makeUSBGraceClient(
            store: store,
            defaults: defaults,
            graceSeconds: 0,
            recorder: USBGraceRecorder(),
            pasteboard: FakeSessionPasteboard(),
            videoDecoderFactory: factory.makeDecoder
        )
        defer { client.disconnect() }
        let secretKey = Data(repeating: 0x5A, count: 32)
        let channel = RelayMockClientTransportChannel(remoteDescription: "decoder-invalidation-frame")
        client.injectUSBIncomingChannelForTesting(channel, secretKey: secretKey)
        try await completeMockSession(on: channel, client: client, secretKey: secretKey, expectedPath: .usb)

        // 界面上显示过的每一帧都经过这个出口，按显示顺序记下来
        var presentedBuffers: [CVPixelBuffer] = []
        client.streamSurfaceView.sampleBufferSinkForTesting = { sampleBuffer in
            if let imageBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) {
                presentedBuffers.append(imageBuffer)
            }
        }
        func frame(_ sequence: UInt64) -> VideoFramePayload {
            VideoFramePayload(
                codec: .h264,
                frameSequenceNumber: sequence,
                captureTimestampNanoseconds: 0,
                presentationTimestampMicroseconds: 0,
                isKeyframe: true,
                avccOrHvccData: Data([0x00, 0x00, 0x00, 0x01, 0x65])
            )
        }

        let oldDecoder = try XCTUnwrap(factory.decoders.last)
        let staleBuffer = try makeIOSurfacePixelBufferForTesting()
        oldDecoder.deliverDuringInvalidate(staleBuffer, frame: frame(41))
        client.replaceDecoderForTesting()
        await client.waitForDecoderInvalidationsForTesting()
        XCTAssertEqual(oldDecoder.invalidations.map(\.isMainThread), [false], "旧解码器必须在作废队列上作废")

        // 新解码器的帧在旧帧之后才排进主线程，它显示出来时旧帧回到主线程的那一步已经执行过
        let newDecoder = try XCTUnwrap(factory.decoders.last)
        XCTAssertFalse(newDecoder === oldDecoder)
        let currentBuffer = try makeIOSurfacePixelBufferForTesting()
        newDecoder.onDecodedFrame?(currentBuffer, frame(42), 0, DispatchTime.now().uptimeNanoseconds)
        try await waitUntil { presentedBuffers.contains { $0 === currentBuffer } }
        XCTAssertFalse(
            presentedBuffers.contains { $0 === staleBuffer },
            "旧解码器作废时交出的帧不得显示到界面"
        )
    }

    private func makeIOSurfacePixelBufferForTesting() throws -> CVPixelBuffer {
        var pixelBuffer: CVPixelBuffer?
        let status = CVPixelBufferCreate(
            kCFAllocatorDefault,
            16,
            16,
            kCVPixelFormatType_32BGRA,
            [kCVPixelBufferIOSurfacePropertiesKey: [:] as [String: Any]] as CFDictionary,
            &pixelBuffer
        )
        XCTAssertEqual(status, kCVReturnSuccess)
        return try XCTUnwrap(pixelBuffer)
    }

    private enum SingleChannelVideoGatePath: String {
        case usbLoopback
        case bonjourTLSPSK
    }

    private enum SingleChannelVideoGateOutcome {
        case authenticated
        case rejectedByMac
        case forgedServerHMAC
    }

    /// 记录交给解码器的视频消息；标签形如 `parameterSets`、`frame#2`，便于在失败输出里直接看出顺序。
    /// 接收线程和主线程都会写入，`storedLabels` 只在 `lock` 内读写。
    private final class DecoderDeliveryRecorder {
        private let lock = NSLock()
        private var storedLabels: [String] = []

        func record(_ message: ProtocolMessage) {
            let label: String
            switch message {
            case .videoParameterSets:
                label = "parameterSets"
            case .videoFrame(let frame):
                label = "frame#\(frame.frameSequenceNumber)"
            default:
                label = "unexpected:\(message.messageType)"
            }
            lock.lock()
            storedLabels.append(label)
            lock.unlock()
        }

        var labels: [String] {
            lock.lock()
            defer { lock.unlock() }
            return storedLabels
        }
    }

    /// 单通道路径（USB 本机回环、无中继的 Bonjour TLS-PSK）：认证挑战前、回应后、紧随认证结果到达的视频都只暂存；
    /// 认证成功后按到达顺序送达解码器并显示首帧；Mac 拒绝或服务端 HMAC 不对时一帧都不送达。
    @MainActor
    private func runSingleChannelVideoGateScenario(
        path: SingleChannelVideoGatePath,
        outcome: SingleChannelVideoGateOutcome
    ) async throws {
        let (parameterSets, keyframe) = try makeEncodedH264SampleForTesting()
        func frame(_ sequence: UInt64) -> VideoFramePayload {
            var copy = keyframe
            copy.frameSequenceNumber = sequence
            return copy
        }

        let suiteName = "KoalaTestSuite.SingleChannelVideoGate.\(path.rawValue).\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let store = SavedHostStore(defaults: defaults)
        store.isUSBAutoListenEnabled = false
        let secretKey = Data(repeating: 0x5A, count: 32)
        let channel = RelayMockClientTransportChannel(
            remoteDescription: "single-channel-\(path.rawValue)",
            messageDeliveryQueue: makeRealDecoderTestReceiveQueue(label: "test.single-channel.\(path.rawValue).receive")
        )
        var bonjourParameters: NWParameters?
        let client = KoalaSessionClient(
            hostStore: store,
            userDefaults: defaults,
            isSimulatorEnvironment: false,
            bonjourChannelFactory: { _, parameters in
                bonjourParameters = parameters
                return channel
            },
            pasteboard: FakeSessionPasteboard(),
            batteryStateProvider: { .unknown },
            enableNetworkPathMonitor: false
        )
        defer { client.disconnect() }
        let recorder = DecoderDeliveryRecorder()
        client.onVideoMessageReachingDecoderForTesting = { recorder.record($0) }

        let expectedPath: SessionConnectionPath
        switch path {
        case .usbLoopback:
            expectedPath = .usb
            client.injectUSBIncomingChannelForTesting(channel, secretKey: secretKey)
        case .bonjourTLSPSK:
            expectedPath = .lan
            client.connectToBonjourEndpoint(
                .service(name: "GateTestMac", type: "_koala._tcp", domain: "local.", interface: nil),
                serviceName: "GateTestMac",
                secretKey: secretKey,
                useTLS: true
            )
            let parameters = try XCTUnwrap(bonjourParameters, "未配置中继的 Bonjour 连接应走单通道工厂")
            XCTAssertTrue(
                parameters.defaultProtocolStack.applicationProtocols.contains { $0 is NWProtocolTLS.Options },
                "Bonjour 单通道必须使用 TLS-PSK 参数"
            )
        }
        XCTAssertTrue(channel.didStart)
        channel.onReady?()
        try await waitUntil { channel.sentMessages.contains { $0.messageType == .hello } }
        let helloMessage = try XCTUnwrap(channel.sentMessages.first { $0.messageType == .hello })
        let gate = ServerSessionSecurityGate(masterSecret: secretKey)
        guard case .sendChallenge(let challenge) = try gate.processIncomingMessage(helloMessage) else {
            return XCTFail("预期生成认证挑战")
        }

        // 1. 认证挑战之前就到达的视频：只暂存，不送解码器、不显示
        channel.onMessage?(.videoParameterSets(parameterSets))
        channel.onMessage?(.videoFrame(frame(1)))
        XCTAssertEqual(recorder.labels, [], "\(path.rawValue)：认证挑战之前到达的视频不得送达解码器")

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

        // 2. 手机已回应挑战、认证结果尚未到达时的视频
        channel.onMessage?(.videoFrame(frame(2)))
        XCTAssertEqual(recorder.labels, [], "\(path.rawValue)：认证结果之前到达的视频不得送达解码器")

        let result: AuthenticationResultPayload
        switch outcome {
        case .authenticated:
            guard case .authenticationSucceeded(let okResult, _) = try gate.processIncomingMessage(responseMessage) else {
                return XCTFail("预期认证成功")
            }
            result = okResult
        case .rejectedByMac:
            result = AuthenticationResultPayload(isAuthenticated: false, message: "HMAC 校验失败")
        case .forgedServerHMAC:
            result = AuthenticationResultPayload(isAuthenticated: true, serverHMAC: Data(repeating: 0xA5, count: 32))
        }

        // 3. 认证结果与紧随其后的视频同一轮到达：主线程尚未核对服务端 HMAC，视频仍只暂存
        channel.onMessage?(.authenticationResult(result))
        channel.onMessage?(.videoFrame(frame(3)))
        XCTAssertEqual(
            recorder.labels,
            [],
            "\(path.rawValue)：主线程核对服务端 HMAC 之前，紧随认证结果到达的视频不得送达解码器"
        )

        switch outcome {
        case .authenticated:
            // 4. 认证成功：暂存的参数集与帧按到达顺序排空，晋升后的新帧在接收线程直接送达
            try await waitUntil { recorder.labels.count >= 4 }
            XCTAssertEqual(
                recorder.labels,
                ["parameterSets", "frame#1", "frame#2", "frame#3"],
                "\(path.rawValue)：认证成功后暂存的视频必须按到达顺序送达解码器"
            )
            // 晋升后的实时帧像网络回调一样在接收队列送达，测试本身也不在主线程解码
            channel.deliverOnMessageQueue(.videoFrame(frame(4)))
            try await waitUntil { recorder.labels.count >= 5 }
            XCTAssertEqual(
                recorder.labels,
                ["parameterSets", "frame#1", "frame#2", "frame#3", "frame#4"],
                "\(path.rawValue)：晋升完成后的实时帧排在暂存帧之后送达解码器"
            )
            try await waitUntil { client.streamSurfaceView.videoContentsForTesting != nil }
            XCTAssertEqual(client.activeConnectionPath, expectedPath)
            XCTAssertEqual(client.decodeFailureCountForTesting, 0, "\(path.rawValue)：参数集必须先于关键帧送达")
            XCTAssertFalse(
                channel.sentMessages.contains { $0.messageType == .requestKeyframe },
                "\(path.rawValue)：首个关键帧不能丢，不应出现解码失败后的关键帧请求"
            )

        case .rejectedByMac, .forgedServerHMAC:
            // 4. 认证失败：暂存视频整批丢弃，之后再到达的视频也不送达
            try await waitUntil { channel.didClose }
            channel.onMessage?(.videoParameterSets(parameterSets))
            channel.onMessage?(.videoFrame(frame(4)))
            XCTAssertEqual(recorder.labels, [], "\(path.rawValue)：认证失败的通道一帧视频都不得送达解码器")
            XCTAssertNil(client.streamSurfaceView.videoContentsForTesting)
            XCTAssertEqual(client.decodeFailureCountForTesting, 0)
            XCTAssertFalse(channel.sentMessages.contains { $0.messageType == .requestKeyframe })
            XCTAssertFalse(client.connectionState.isConnected)
        }
    }

    @MainActor
    func testUSBSingleChannelHoldsVideoUntilServerAuthenticatedThenDrainsInOrder() async throws {
        try await runSingleChannelVideoGateScenario(path: .usbLoopback, outcome: .authenticated)
    }

    @MainActor
    func testUSBSingleChannelDropsHeldVideoWhenAuthenticationFails() async throws {
        try await runSingleChannelVideoGateScenario(path: .usbLoopback, outcome: .rejectedByMac)
        try await runSingleChannelVideoGateScenario(path: .usbLoopback, outcome: .forgedServerHMAC)
    }

    @MainActor
    func testBonjourSingleChannelHoldsVideoUntilServerAuthenticatedThenDrainsInOrder() async throws {
        try await runSingleChannelVideoGateScenario(path: .bonjourTLSPSK, outcome: .authenticated)
    }

    @MainActor
    func testBonjourSingleChannelDropsHeldVideoWhenAuthenticationFails() async throws {
        try await runSingleChannelVideoGateScenario(path: .bonjourTLSPSK, outcome: .rejectedByMac)
        try await runSingleChannelVideoGateScenario(path: .bonjourTLSPSK, outcome: .forgedServerHMAC)
    }

    /// 认证后排空在哪条线程解码：记录每次 `updateParameterSets` 与 `decode` 的标签、是否主线程、所在队列标签；
    /// 可以让指定的一帧停在解码器里，直到测试放行，用来在排空进行中再送来新帧。
    private final class DecoderCallLog {
        struct Call: Equatable {
            let label: String
            let isMainThread: Bool
            let queueLabel: String
        }

        private let lock = NSLock()
        private var storedCalls: [Call] = []
        private var heldFrameSequence: UInt64?
        private var storedIsHolding = false
        private var storedHoldTimedOut = false
        private let release = DispatchSemaphore(value: 0)

        var calls: [Call] {
            lock.lock()
            defer { lock.unlock() }
            return storedCalls
        }

        var isHoldingDecode: Bool {
            lock.lock()
            defer { lock.unlock() }
            return storedIsHolding
        }

        var holdTimedOut: Bool {
            lock.lock()
            defer { lock.unlock() }
            return storedHoldTimedOut
        }

        func holdDecode(ofFrame sequence: UInt64) {
            lock.lock()
            heldFrameSequence = sequence
            lock.unlock()
        }

        func releaseHeldDecode() {
            release.signal()
        }

        func record(_ label: String, holdingFrame sequence: UInt64? = nil) {
            let call = Call(
                label: label,
                isMainThread: Thread.isMainThread,
                queueLabel: String(cString: __dispatch_queue_get_label(nil))
            )
            lock.lock()
            storedCalls.append(call)
            let holds = sequence != nil && sequence == heldFrameSequence
            if holds {
                heldFrameSequence = nil
                storedIsHolding = true
            }
            lock.unlock()
            guard holds else { return }
            let timedOut = release.wait(timeout: .now() + 2) == .timedOut
            lock.lock()
            storedIsHolding = false
            storedHoldTimedOut = storedHoldTimedOut || timedOut
            lock.unlock()
        }
    }

    /// 不调用 VideoToolbox 的解码器：只把调用记进 `DecoderCallLog`。
    private final class CallLoggingVideoDecoder: SessionVideoDecoding {
        var onDecodedFrame: ((CVPixelBuffer, VideoFramePayload, UInt32, UInt64) -> Void)?
        var onDecompressionSessionCreated: (() -> Void)?
        private let log: DecoderCallLog

        init(log: DecoderCallLog) {
            self.log = log
        }

        func updateParameterSets(_ parameterSets: VideoParameterSetsPayload) throws {
            log.record("parameterSets")
        }

        func decode(_ frame: VideoFramePayload) throws -> CVPixelBuffer? {
            log.record("frame#\(frame.frameSequenceNumber)", holdingFrame: frame.frameSequenceNumber)
            return nil
        }

        func invalidate() {}
    }

    private enum HeldVideoDrainPath: String {
        case usbLoopback
        case bonjourTLSPSK
        case raceLAN
        /// USB 通道说不出自己的接收队列时，会话改用 `heldMessageDrainFallbackQueue`。
        case usbLoopbackWithoutChannelQueue
    }

    /// 认证后排空不在主线程：暂存的参数集与帧在通道接收队列上交给解码器（没有接收队列时在会话自己的串行队列上），
    /// 排空进行中从另一条线程送来的帧排在暂存帧之后，排空结束后接收队列送来的帧再排在其后。
    @MainActor
    private func runHeldVideoDrainThreadScenario(_ path: HeldVideoDrainPath) async throws {
        let suiteName = "KoalaTestSuite.HeldVideoDrainThread.\(path.rawValue).\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let store = SavedHostStore(defaults: defaults)
        store.isUSBAutoListenEnabled = false
        let log = DecoderCallLog()
        let receiveQueueLabel = "test.held-video-drain.\(path.rawValue).receive"
        let receiveQueue: DispatchQueue? = path == .usbLoopbackWithoutChannelQueue
            ? nil
            : DispatchQueue(label: receiveQueueLabel, qos: .userInteractive)
        let expectedDecodeQueueLabel = receiveQueue == nil
            ? KoalaIdentifiers.queueLabel("session.held-messages")
            : receiveQueueLabel

        var legChannels: [ConnectionRaceLeg: RelayMockClientTransportChannel] = [:]
        let singleChannel = RelayMockClientTransportChannel(
            remoteDescription: "held-video-drain-\(path.rawValue)",
            messageDeliveryQueue: receiveQueue
        )
        let client = KoalaSessionClient(
            hostStore: store,
            userDefaults: defaults,
            isSimulatorEnvironment: false,
            relayRaceDelaySeconds: 0.02,
            legChannelFactory: { leg, _ in
                let channel = RelayMockClientTransportChannel(
                    remoteDescription: "held-video-drain-\(leg.rawValue)",
                    messageDeliveryQueue: leg == .lan
                        ? receiveQueue
                        : DispatchQueue(label: "test.held-video-drain.relay.receive", qos: .userInteractive)
                )
                legChannels[leg] = channel
                return channel
            },
            bonjourChannelFactory: { _, _ in singleChannel },
            videoDecoderFactory: { CallLoggingVideoDecoder(log: log) },
            relayBridgeFactory: { _, _, _, _ in RelayMockPhoneBridge() },
            pasteboard: FakeSessionPasteboard(),
            batteryStateProvider: { .unknown },
            enableNetworkPathMonitor: false
        )
        defer { client.disconnect() }

        let secretKey = Data(repeating: 0x5A, count: 32)
        let channel: RelayMockClientTransportChannel
        switch path {
        case .usbLoopback, .usbLoopbackWithoutChannelQueue:
            client.injectUSBIncomingChannelForTesting(singleChannel, secretKey: secretKey)
            channel = singleChannel
        case .bonjourTLSPSK:
            client.connectToBonjourEndpoint(
                .service(name: "DrainTestMac", type: "_koala._tcp", domain: "local.", interface: nil),
                serviceName: "DrainTestMac",
                secretKey: secretKey,
                useTLS: true
            )
            channel = singleChannel
        case .raceLAN:
            let credentials = try makeCredentials(relayConfiguration: makeRelayConfiguration())
            client.applyPairingCredentials(credentials)
            try await waitUntil { legChannels[.lan] != nil }
            channel = try XCTUnwrap(legChannels[.lan])
        }
        let channelBox = UncheckedSendableBox(value: channel)
        // 有接收队列时消息都从接收队列送达；没有时从一条全局队列送达（不是主线程，也不是会话的排空队列）
        let fallbackDeliveryQueue = DispatchQueue(label: "test.held-video-drain.sender")
        func deliver(_ message: ProtocolMessage) {
            if channel.messageDeliveryQueue != nil {
                channel.deliverOnMessageQueue(message)
            } else {
                fallbackDeliveryQueue.async { channelBox.value.onMessage?(message) }
            }
        }
        let parameterSets = VideoParameterSetsPayload(codec: .h264, parameterSets: [Data([0x67]), Data([0x68])])
        func frame(_ sequence: UInt64) -> ProtocolMessage {
            .videoFrame(VideoFramePayload(
                codec: .h264,
                frameSequenceNumber: sequence,
                captureTimestampNanoseconds: 0,
                presentationTimestampMicroseconds: sequence,
                isKeyframe: sequence == 1,
                avccOrHvccData: Data([0x00, 0x00, 0x00, 0x01, 0x65])
            ))
        }

        channel.onReady?()
        try await waitUntil { channel.sentMessages.contains { $0.messageType == .hello } }
        let helloMessage = try XCTUnwrap(channel.sentMessages.first { $0.messageType == .hello })
        let gate = ServerSessionSecurityGate(masterSecret: secretKey)
        guard case .sendChallenge(let challenge) = try gate.processIncomingMessage(helloMessage) else {
            return XCTFail("预期生成认证挑战")
        }

        // 1. 认证前到达的参数集与帧只暂存
        log.holdDecode(ofFrame: 1)
        deliver(.videoParameterSets(parameterSets))
        deliver(frame(1))
        deliver(frame(2))
        deliver(.authenticationChallenge(challenge))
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
        guard case .authenticationSucceeded(let okResult, _) = try gate.processIncomingMessage(responseMessage) else {
            return XCTFail("预期认证成功")
        }
        XCTAssertEqual(log.calls, [], "\(path.rawValue)：认证前不得调用解码器")

        // 2. 认证结果与紧随其后的一帧；主线程核对通过后开始排空，排空停在第 1 帧的解码里
        deliver(.authenticationResult(okResult))
        deliver(frame(3))
        try await waitUntil { log.isHoldingDecode }
        XCTAssertEqual(log.calls.map(\.label), ["parameterSets", "frame#1"])

        // 3. 排空进行中，另一条线程送来第 4 帧：只能排到暂存帧之后，不能直接送进解码器
        let midDrainDelivered = DispatchGroup()
        let midDrainFrame = frame(4)
        midDrainDelivered.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            channelBox.value.onMessage?(midDrainFrame)
            midDrainDelivered.leave()
        }
        try await waitUntil { midDrainDelivered.wait(timeout: .now()) == .success }
        XCTAssertEqual(
            log.calls.map(\.label),
            ["parameterSets", "frame#1"],
            "\(path.rawValue)：排空进行中到达的新帧不得越过暂存帧直接送进解码器"
        )
        // 有接收队列时，再从接收队列送来第 5 帧：它排在被挡住的排空之后
        if channel.messageDeliveryQueue != nil {
            deliver(frame(5))
        }

        // 4. 放行：排空依次交付第 2、3、4 帧，切换为直接投递后才轮到第 5 帧
        log.releaseHeldDecode()
        let expectedLabels = channel.messageDeliveryQueue != nil
            ? ["parameterSets", "frame#1", "frame#2", "frame#3", "frame#4", "frame#5"]
            : ["parameterSets", "frame#1", "frame#2", "frame#3", "frame#4"]
        try await waitUntil { log.calls.count >= expectedLabels.count }
        XCTAssertFalse(log.holdTimedOut, "\(path.rawValue)：被挡住的解码必须由测试放行，而不是等到超时")
        XCTAssertEqual(
            log.calls.map(\.label),
            expectedLabels,
            "\(path.rawValue)：认证后暂存的视频按到达顺序排空，排空结束前到达的新帧排在其后"
        )
        for call in log.calls {
            XCTAssertFalse(call.isMainThread, "\(path.rawValue)：\(call.label) 不得在主线程交给解码器")
            XCTAssertEqual(
                call.queueLabel,
                expectedDecodeQueueLabel,
                "\(path.rawValue)：\(call.label) 应在\(receiveQueue == nil ? "会话的排空队列" : "通道接收队列")上交给解码器"
            )
        }
        XCTAssertEqual(client.activeConnectionPath, path == .raceLAN || path == .bonjourTLSPSK ? .lan : .usb)
    }

    @MainActor
    func testUSBDrainAfterAuthenticationDecodesOnReceiveQueueInArrivalOrder() async throws {
        try await runHeldVideoDrainThreadScenario(.usbLoopback)
    }

    @MainActor
    func testBonjourDrainAfterAuthenticationDecodesOnReceiveQueueInArrivalOrder() async throws {
        try await runHeldVideoDrainThreadScenario(.bonjourTLSPSK)
    }

    @MainActor
    func testRaceLegDrainAfterAuthenticationDecodesOnReceiveQueueInArrivalOrder() async throws {
        try await runHeldVideoDrainThreadScenario(.raceLAN)
    }

    @MainActor
    func testDrainAfterAuthenticationUsesSessionQueueWhenChannelNamesNoReceiveQueue() async throws {
        try await runHeldVideoDrainThreadScenario(.usbLoopbackWithoutChannelQueue)
    }

    @MainActor
    func testRemoteClipboardTextOnlyAppliesOnAuthenticatedActiveChannel() async throws {
        let suiteName = "KoalaTestSuite.ClipboardAuthChannel.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let store = SavedHostStore(defaults: defaults)
        let credentials = try makeLoopbackCredentials(
            usbPort: allocateFreeLoopbackTestPort(),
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
            controller.flushForTesting()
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
                pasteboard: FakeSessionPasteboard(),
                legMessageDeliveryQueue: makeRealDecoderTestReceiveQueue(label: "test.race-video.reject.receive")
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
                pasteboard: FakeSessionPasteboard(),
                legMessageDeliveryQueue: makeRealDecoderTestReceiveQueue(label: "test.race-video.promote.receive")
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
