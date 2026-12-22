import AVFoundation
@preconcurrency import AVKit
import CoreMedia
import CoreVideo
import CryptoKit
import Network
import UIKit
import XCTest
import KoalaShared
@testable import Koala

@MainActor
private final class FakePictureInPictureSession: PictureInPictureSessionControlling {
    var isActive = false
    private var isStarting = false
    private var shouldReleaseAfterStop = false
    var isSystemStartPossible = true
    private(set) var isAutomaticStartAllowed = false
    private(set) var hasController = false
    private(set) var controllerCreationCount = 0
    private(set) var controllerReleaseCount = 0
    private(set) var attachCount = 0
    private(set) weak var attachedSampleBufferDisplayLayer: AVSampleBufferDisplayLayer?
    var canStartAutomatically: Bool {
        isAutomaticStartAllowed && isSystemStartPossible && hasController
    }
    var onWillStart: (() -> Void)?
    var onDidStart: (() -> Void)?
    var onDidStop: ((PictureInPictureStopReason) -> Void)?
    var onRestore: (() -> Void)?
    var onStartFailure: (() -> Void)?
    private(set) var stopRequestReasons: [PictureInPictureStopReason] = []
    private(set) var stopReasons: [PictureInPictureStopReason] = []
    private(set) var reportedStopReasons: [PictureInPictureStopReason] = []

    func attach(sampleBufferDisplayLayer: AVSampleBufferDisplayLayer) {
        attachCount += 1
        attachedSampleBufferDisplayLayer = sampleBufferDisplayLayer
        createControllerIfNeeded()
    }

    func setAutomaticStartAllowed(
        _ isAllowed: Bool,
        stopReason: PictureInPictureStopReason
    ) {
        if isAutomaticStartAllowed == isAllowed {
            if isAllowed {
                createControllerIfNeeded()
            } else if (isActive || isStarting), !shouldReleaseAfterStop {
                shouldReleaseAfterStop = true
                stop(reason: stopReason)
            }
            return
        }
        isAutomaticStartAllowed = isAllowed
        if isAllowed {
            createControllerIfNeeded()
        } else if isActive || isStarting {
            shouldReleaseAfterStop = true
            stop(reason: stopReason)
        } else {
            releaseController()
        }
    }

    /// 模拟系统忽略停止请求：例如 iOS 的「允许粘贴」提示挡着，App 回到前台后还没有变为活跃。
    var ignoresStopRequests = false

    func stop(reason: PictureInPictureStopReason) {
        guard isActive || isStarting else { return }
        stopRequestReasons.append(reason)
        // 模拟系统启动动画期间忽略停止；didStart 后由 session 在下一主线程周期重试。
        guard isActive, !ignoresStopRequests else { return }
        completeStop(reason: reason, wasRequested: true)
    }

    func closeInBackground() {
        completeStop(reason: .closed, wasRequested: false)
    }

    func externallyStopWithoutDidStop() {
        // 生产控制器由 KVO 发现后，以 .system 走与 didStop 相同的 session 回调。
        completeStop(reason: .system, wasRequested: false)
    }

    func restore() {
        onRestore?()
        completeStop(reason: .restore, wasRequested: false)
    }

    func willStart() {
        isStarting = true
        onWillStart?()
    }

    func completeAutomaticStart() {
        isStarting = false
        isActive = true
        onDidStart?()
    }

    func failAutomaticStart() {
        isActive = false
        isStarting = false
        onStartFailure?()
        if shouldReleaseAfterStop { releaseController() }
    }

    func startAfterAutomaticStartFailure() {
        completeAutomaticStart()
    }

    private func completeStop(reason: PictureInPictureStopReason, wasRequested: Bool) {
        if wasRequested { stopReasons.append(reason) }
        reportedStopReasons.append(reason)
        isActive = false
        isStarting = false
        onDidStop?(reason)
        if shouldReleaseAfterStop { releaseController() }
    }

    private func createControllerIfNeeded() {
        guard isAutomaticStartAllowed, !hasController, attachedSampleBufferDisplayLayer != nil else { return }
        hasController = true
        controllerCreationCount += 1
    }

    private func releaseController() {
        guard hasController else { return }
        hasController = false
        controllerReleaseCount += 1
        shouldReleaseAfterStop = false
    }
}

private final class PictureInPictureFakeChannel: ClientSessionTransportChannel {
    let remoteDescription: String
    var onMessage: ((ProtocolMessage) -> Void)?
    var onDisconnect: ((Error?) -> Void)?
    var onReady: (() -> Void)?
    var onWaiting: ((NWError) -> Void)?
    private(set) var sentMessages: [ProtocolMessage] = []

    init(index: Int) {
        remoteDescription = "pip-test-\(index)"
    }

    func start() {}

    func send(_ message: ProtocolMessage, completion: ((Error?) -> Void)?) {
        sentMessages.append(message)
        completion?(nil)
    }

    func close() {}
}

private final class PictureInPictureFakePasteboard: SessionPasteboard {
    var string: String?
    private(set) var changeCount = 0
    var hasStrings: Bool { string?.isEmpty == false }
}

private final class PictureInPictureChannelBox {
    var channels: [PictureInPictureFakeChannel] = []
}

@MainActor
private final class PictureInPictureTestHarness {
    let defaults: UserDefaults
    let credentials: PairingCredentials
    let pictureInPicture: FakePictureInPictureSession
    let client: KoalaSessionClient
    var channels: [PictureInPictureFakeChannel] { channelBox.channels }
    private let channelBox: PictureInPictureChannelBox
    private let suiteName: String

    init(
        suiteName: String,
        defaults: UserDefaults,
        initialStartTimeout: TimeInterval = 1.0,
        willStartTimeout: TimeInterval = 3.0,
        videoDecoderFactory: KoalaSessionClient.VideoDecoderFactory? = nil
    ) throws {
        self.suiteName = suiteName
        self.defaults = defaults
        pictureInPicture = FakePictureInPictureSession()
        let channelBox = PictureInPictureChannelBox()
        self.channelBox = channelBox
        let store = SavedHostStore(defaults: defaults)
        store.isUSBAutoListenEnabled = false
        credentials = try PairingCredentials(
            secretKey: Data(repeating: 0x71, count: 32),
            host: "192.0.2.71",
            port: 47800,
            useTLS: false,
            serverName: "PictureInPictureTestMac"
        )
        client = KoalaSessionClient(
            hostStore: store,
            userDefaults: defaults,
            isSimulatorEnvironment: false,
            fastReconnectDelaySeconds: 0.01,
            backoffReconnectIntervalsSeconds: [3_600],
            directChannelFactory: { [channelBox] _ in
                let channel = PictureInPictureFakeChannel(index: channelBox.channels.count + 1)
                channelBox.channels.append(channel)
                return channel
            },
            videoDecoderFactory: videoDecoderFactory,
            pasteboard: PictureInPictureFakePasteboard(),
            batteryStateProvider: { .unknown },
            enableNetworkPathMonitor: false,
            audioOutput: FakeMacAudioOutput(),
            pictureInPictureSession: pictureInPicture,
            pictureInPictureInitialStartTimeoutSeconds: initialStartTimeout,
            pictureInPictureWillStartTimeoutSeconds: willStartTimeout
        )
    }

    func connect() async throws -> PictureInPictureFakeChannel {
        client.applyPairingCredentials(credentials)
        let channel = try XCTUnwrap(channels.last)
        channel.onReady?()
        try await pictureInPictureWaitUntil("等待 hello") {
            channel.sentMessages.contains { $0.messageType == .hello }
        }
        let helloMessage = try XCTUnwrap(channel.sentMessages.first { $0.messageType == .hello })
        let gate = ServerSessionSecurityGate(masterSecret: credentials.secretKey)
        guard case .sendChallenge(let challenge) = try gate.processIncomingMessage(helloMessage) else {
            throw PairingSecurityError.authenticationFailed
        }
        channel.onMessage?(.authenticationChallenge(challenge))
        try await pictureInPictureWaitUntil("等待认证响应") {
            channel.sentMessages.contains { $0.messageType == .authenticationResponseWithInitialDisplaySource }
        }
        let response = try XCTUnwrap(channel.sentMessages.first {
            $0.messageType == .authenticationResponseWithInitialDisplaySource
        })
        guard case .authenticationSucceeded(let result, _) = try gate.processIncomingMessage(response) else {
            throw PairingSecurityError.authenticationFailed
        }
        channel.onMessage?(.authenticationResult(result))
        do {
            try await pictureInPictureWaitUntil("等待认证完成") { self.client.activeConnectionPath != nil }
        } catch {
            XCTFail("认证后的连接状态：\(self.client.connectionState)")
            throw error
        }
        channel.onMessage?(.displayConfiguration(DisplayConfigurationPayload(
            displayIdentifier: 77,
            logicalWidth: 526,
            logicalHeight: 1068,
            pixelWidth: 1052,
            pixelHeight: 2136,
            backingScaleFactor: 2,
            refreshRate: 60,
            orientation: .portrait,
            displaySizeTier: .standard,
            activeCodec: .hevc
        )))
        try await pictureInPictureWaitUntil("等待显示配置") { self.client.displayConfiguration != nil }
        return channel
    }

    func cleanup() {
        client.disconnect()
        defaults.removePersistentDomain(forName: suiteName)
    }
}

@MainActor
private func pictureInPictureWaitUntil(
    _ description: String = "等待状态",
    timeoutNanoseconds: UInt64 = 2_000_000_000,
    condition: () -> Bool
) async throws {
    let start = DispatchTime.now().uptimeNanoseconds
    while !condition() {
        if DispatchTime.now().uptimeNanoseconds - start > timeoutNanoseconds {
            XCTFail(description)
            throw XCTestError(.timeoutWhileWaiting)
        }
        try await Task.sleep(nanoseconds: 10_000_000)
    }
}

@MainActor
final class PictureInPictureSessionTests: XCTestCase {
    private func makeHarness(
        initialStartTimeout: TimeInterval = 1.0,
        willStartTimeout: TimeInterval = 3.0,
        videoDecoderFactory: KoalaSessionClient.VideoDecoderFactory? = nil
    ) throws -> PictureInPictureTestHarness {
        let suiteName = "KoalaTestSuite.PictureInPicture.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        return try PictureInPictureTestHarness(
            suiteName: suiteName,
            defaults: defaults,
            initialStartTimeout: initialStartTimeout,
            willStartTimeout: willStartTimeout,
            videoDecoderFactory: videoDecoderFactory
        )
    }

    func testBackgroundWithActivePictureInPictureSkipsLegacyFlowAndBlocksInput() async throws {
        let harness = try makeHarness()
        defer { harness.cleanup() }
        let channel = try await harness.connect()
        harness.pictureInPicture.isActive = true

        NotificationCenter.default.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
        try await pictureInPictureWaitUntil { harness.client.isAppInBackgroundForTesting }
        harness.client.sendCommittedText("不应发送")

        XCTAssertEqual(harness.client.legacyBackgroundFlowCountForTesting, 0)
        XCTAssertTrue(harness.client.connectionState.isConnected)
        XCTAssertTrue(harness.pictureInPicture.stopReasons.isEmpty)
        XCTAssertFalse(channel.sentMessages.contains {
            if case .inputEvent = $0 { return true }
            return false
        })
    }

    func testBackgroundWithPreferenceDisabledRunsLegacyFlow() async throws {
        let harness = try makeHarness()
        defer { harness.cleanup() }
        _ = try await harness.connect()
        harness.client.isBackgroundPictureInPictureEnabled = false

        NotificationCenter.default.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
        try await pictureInPictureWaitUntil { harness.client.legacyBackgroundFlowCountForTesting == 1 }

        XCTAssertTrue(harness.client.isAppInBackgroundForTesting)
        XCTAssertFalse(harness.client.isPictureInPictureActive)
    }

    func testClosingPictureInPictureInBackgroundRunsLegacyFlowOnce() async throws {
        let harness = try makeHarness()
        defer { harness.cleanup() }
        _ = try await harness.connect()
        harness.pictureInPicture.isActive = true
        NotificationCenter.default.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
        try await pictureInPictureWaitUntil { harness.client.isAppInBackgroundForTesting }
        XCTAssertEqual(harness.client.legacyBackgroundFlowCountForTesting, 0)

        harness.pictureInPicture.closeInBackground()
        harness.pictureInPicture.closeInBackground()
        try await pictureInPictureWaitUntil { harness.client.legacyBackgroundFlowCountForTesting == 1 }
        XCTAssertEqual(harness.client.legacyBackgroundFlowCountForTesting, 1)
    }

    func testRestoringPictureInPictureDoesNotReconnect() async throws {
        let harness = try makeHarness()
        defer { harness.cleanup() }
        _ = try await harness.connect()
        harness.pictureInPicture.isActive = true
        NotificationCenter.default.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
        try await pictureInPictureWaitUntil { harness.client.isAppInBackgroundForTesting }
        let channelCount = harness.channels.count

        harness.pictureInPicture.restore()
        NotificationCenter.default.post(name: UIApplication.willEnterForegroundNotification, object: nil)
        try await pictureInPictureWaitUntil { !harness.client.isAppInBackgroundForTesting }

        XCTAssertEqual(harness.channels.count, channelCount)
        XCTAssertEqual(harness.client.legacyBackgroundFlowCountForTesting, 0)
        XCTAssertTrue(harness.client.connectionState.isConnected)
        XCTAssertNotNil(harness.client.displayConfiguration)
    }

    func testReturningToAppStopsActivePictureInPictureWithoutLegacyFlowOrReconnect() async throws {
        let harness = try makeHarness()
        defer { harness.cleanup() }
        _ = try await harness.connect()
        harness.pictureInPicture.isActive = true
        NotificationCenter.default.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
        try await pictureInPictureWaitUntil { harness.client.isAppInBackgroundForTesting }
        let channelCount = harness.channels.count

        NotificationCenter.default.post(name: UIApplication.willEnterForegroundNotification, object: nil)
        try await pictureInPictureWaitUntil("等待回前台停止小窗") {
            harness.pictureInPicture.reportedStopReasons == [.returnedToApp]
        }
        NotificationCenter.default.post(name: UIApplication.willEnterForegroundNotification, object: nil)
        try await Task.sleep(nanoseconds: 20_000_000)

        XCTAssertEqual(harness.pictureInPicture.stopRequestReasons, [.returnedToApp])
        XCTAssertEqual(harness.pictureInPicture.stopReasons, [.returnedToApp])
        XCTAssertEqual(harness.pictureInPicture.reportedStopReasons, [.returnedToApp])
        XCTAssertFalse(harness.pictureInPicture.isActive)
        XCTAssertEqual(harness.client.legacyBackgroundFlowCountForTesting, 0)
        XCTAssertTrue(harness.client.connectionState.isConnected)
        XCTAssertEqual(harness.channels.count, channelCount)
        XCTAssertNotNil(harness.client.displayConfiguration)
    }

    /// 2026-12-22 真机：回到前台时 iOS 弹出「允许粘贴」，App 还没变为活跃，停止小窗的请求被系统忽略，
    /// 小窗一直挂在 App 画面上。App 变为活跃时小窗仍在，就再停一次；小窗已经停了就不再请求。
    func testPictureInPictureStillShownWhenTheAppBecomesActiveIsStoppedAgain() async throws {
        let harness = try makeHarness()
        defer { harness.cleanup() }
        _ = try await harness.connect()
        harness.pictureInPicture.isActive = true
        NotificationCenter.default.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
        try await pictureInPictureWaitUntil { harness.client.isAppInBackgroundForTesting }

        harness.pictureInPicture.ignoresStopRequests = true
        NotificationCenter.default.post(name: UIApplication.willEnterForegroundNotification, object: nil)
        try await pictureInPictureWaitUntil("等待回前台请求停止小窗") {
            harness.pictureInPicture.stopRequestReasons == [.returnedToApp]
        }
        XCTAssertTrue(harness.pictureInPicture.isActive, "系统忽略了停止请求，小窗仍在")

        harness.pictureInPicture.ignoresStopRequests = false
        NotificationCenter.default.post(name: UIApplication.didBecomeActiveNotification, object: nil)
        try await pictureInPictureWaitUntil("等待 App 变为活跃时再停一次小窗") {
            !harness.pictureInPicture.isActive
        }
        XCTAssertEqual(harness.pictureInPicture.stopRequestReasons, [.returnedToApp, .returnedToApp])
        XCTAssertEqual(harness.pictureInPicture.reportedStopReasons, [.returnedToApp])

        NotificationCenter.default.post(name: UIApplication.didBecomeActiveNotification, object: nil)
        try await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertEqual(harness.pictureInPicture.stopRequestReasons.count, 2, "小窗已经停了，不再请求停止")
        XCTAssertEqual(harness.client.legacyBackgroundFlowCountForTesting, 0)
        XCTAssertTrue(harness.client.connectionState.isConnected)
    }

    func testAuthenticationFailureDuringReconnectStopsPictureInPicture() async throws {
        let harness = try makeHarness()
        defer { harness.cleanup() }
        let channel = try await harness.connect()
        harness.pictureInPicture.isActive = true
        NotificationCenter.default.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
        try await pictureInPictureWaitUntil { harness.client.isAppInBackgroundForTesting }

        channel.onDisconnect?(TransportError.connectionClosed)
        try await pictureInPictureWaitUntil("等待重连通道") { harness.channels.count == 2 }
        let reconnectChannel = try XCTUnwrap(harness.channels.last)
        reconnectChannel.onReady?()
        try await pictureInPictureWaitUntil("等待重连 hello") {
            reconnectChannel.sentMessages.contains { $0.messageType == .hello }
        }
        reconnectChannel.onDisconnect?(PairingSecurityError.authenticationFailed)
        try await pictureInPictureWaitUntil("等待不可恢复的重连失败") {
            harness.pictureInPicture.stopReasons.contains(.reconnectFailed)
        }
        XCTAssertEqual(harness.pictureInPicture.stopReasons, [.reconnectFailed])
        XCTAssertFalse(harness.pictureInPicture.isAutomaticStartAllowed)
    }

    func testOrdinaryReconnectContinuesWhilePictureInPictureIsActive() async throws {
        let harness = try makeHarness()
        defer { harness.cleanup() }
        let channel = try await harness.connect()
        harness.pictureInPicture.isActive = true
        NotificationCenter.default.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
        try await pictureInPictureWaitUntil { harness.client.isAppInBackgroundForTesting }

        channel.onDisconnect?(TransportError.connectionClosed)
        try await pictureInPictureWaitUntil { harness.channels.count == 2 }
        XCTAssertTrue(harness.pictureInPicture.stopReasons.isEmpty)
        XCTAssertTrue(harness.pictureInPicture.isAutomaticStartAllowed)
    }

    /// 画中画进行中通道断开时，会话照常换解码器重连；旧解码器和其他路径一样在作废队列上作废，不在主线程作废。
    func testDecoderReplacedWhilePictureInPictureIsActiveIsInvalidatedOffMainThread() async throws {
        let factory = InvalidationRecordingDecoderFactory()
        let harness = try makeHarness(videoDecoderFactory: factory.makeDecoder)
        defer { harness.cleanup() }
        let channel = try await harness.connect()
        harness.pictureInPicture.isActive = true
        NotificationCenter.default.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
        try await pictureInPictureWaitUntil { harness.client.isAppInBackgroundForTesting }
        let decoderCountBeforeDrop = factory.decoders.count

        channel.onDisconnect?(TransportError.connectionClosed)
        try await pictureInPictureWaitUntil { harness.channels.count == 2 }
        XCTAssertGreaterThan(factory.decoders.count, decoderCountBeforeDrop, "通道断开后应换下当前解码器")
        XCTAssertTrue(harness.pictureInPicture.stopReasons.isEmpty)

        await assertReplacedDecodersInvalidatedOffMainThread(
            factory,
            client: harness.client,
            minimumReplacedCount: decoderCountBeforeDrop,
            context: "画中画"
        )
    }

    func testAutomaticStartFailureRunsLegacyFlow() async throws {
        let harness = try makeHarness()
        defer { harness.cleanup() }
        _ = try await harness.connect()
        harness.pictureInPicture.isSystemStartPossible = true
        NotificationCenter.default.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
        try await pictureInPictureWaitUntil { harness.client.isAppInBackgroundForTesting }
        XCTAssertEqual(harness.client.legacyBackgroundFlowCountForTesting, 0)

        harness.pictureInPicture.failAutomaticStart()
        try await pictureInPictureWaitUntil { harness.client.legacyBackgroundFlowCountForTesting == 1 }
    }

    func testLateAutomaticStartAfterFailureStopsAndKeepsLegacyFlow() async throws {
        let harness = try makeHarness()
        defer { harness.cleanup() }
        _ = try await harness.connect()
        harness.pictureInPicture.isSystemStartPossible = true
        NotificationCenter.default.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
        try await pictureInPictureWaitUntil { harness.client.isAppInBackgroundForTesting }
        harness.pictureInPicture.failAutomaticStart()
        try await pictureInPictureWaitUntil { harness.client.legacyBackgroundFlowCountForTesting == 1 }

        harness.pictureInPicture.startAfterAutomaticStartFailure()
        try await pictureInPictureWaitUntil("等待回调外停止") {
            harness.pictureInPicture.stopReasons.contains(.system)
        }

        XCTAssertEqual(harness.pictureInPicture.stopReasons, [.system])
        XCTAssertFalse(harness.pictureInPicture.isActive)
        XCTAssertEqual(harness.client.legacyBackgroundFlowCountForTesting, 1)
    }

    func testAutomaticStartIsDisabledWhenPreferenceIsOff() async throws {
        let harness = try makeHarness()
        defer { harness.cleanup() }
        _ = try await harness.connect()
        XCTAssertTrue(harness.pictureInPicture.isAutomaticStartAllowed)

        harness.client.isBackgroundPictureInPictureEnabled = false

        XCTAssertFalse(harness.pictureInPicture.isAutomaticStartAllowed)
        XCTAssertFalse(harness.pictureInPicture.canStartAutomatically)
    }

    func testAutomaticStartIsDisabledAfterDisconnect() async throws {
        let harness = try makeHarness()
        defer { harness.cleanup() }
        _ = try await harness.connect()
        XCTAssertTrue(harness.pictureInPicture.isAutomaticStartAllowed)

        harness.client.disconnect()

        XCTAssertFalse(harness.pictureInPicture.isAutomaticStartAllowed)
        XCTAssertFalse(harness.pictureInPicture.canStartAutomatically)
    }

    func testAutomaticStartIsEnabledWhenConnectedWithDisplay() async throws {
        let harness = try makeHarness()
        defer { harness.cleanup() }
        XCTAssertFalse(harness.pictureInPicture.isAutomaticStartAllowed)

        _ = try await harness.connect()

        XCTAssertTrue(harness.pictureInPicture.isAutomaticStartAllowed)
        XCTAssertTrue(harness.pictureInPicture.canStartAutomatically)
    }

    func testWillStartCancelsInitialTimeoutAndAllowsDelayedDidStart() async throws {
        let harness = try makeHarness(initialStartTimeout: 0.05, willStartTimeout: 0.5)
        defer { harness.cleanup() }
        _ = try await harness.connect()
        NotificationCenter.default.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
        try await pictureInPictureWaitUntil { harness.client.isAppInBackgroundForTesting }

        harness.pictureInPicture.willStart()
        try await Task.sleep(nanoseconds: 120_000_000)
        XCTAssertEqual(harness.client.legacyBackgroundFlowCountForTesting, 0)

        harness.pictureInPicture.completeAutomaticStart()
        try await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertTrue(harness.client.isPictureInPictureActive)
        XCTAssertEqual(harness.client.legacyBackgroundFlowCountForTesting, 0)
        XCTAssertTrue(harness.pictureInPicture.stopReasons.isEmpty)
    }

    func testWillStartFallbackTimeoutRunsLegacyFlowAndStopsStartingPictureInPicture() async throws {
        let harness = try makeHarness(initialStartTimeout: 0.05, willStartTimeout: 0.08)
        defer { harness.cleanup() }
        _ = try await harness.connect()
        NotificationCenter.default.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
        try await pictureInPictureWaitUntil { harness.client.isAppInBackgroundForTesting }

        harness.pictureInPicture.willStart()
        try await pictureInPictureWaitUntil { harness.client.legacyBackgroundFlowCountForTesting == 1 }

        XCTAssertEqual(harness.pictureInPicture.stopRequestReasons, [.system])
        XCTAssertFalse(harness.pictureInPicture.isActive)
    }

    func testStreamSurfaceViewSurvivesContainerRecreationAndAttachesOnce() throws {
        let harness = try makeHarness()
        defer { harness.cleanup() }
        let firstContainer = StreamSurfaceContainerUIView(frame: CGRect(x: 0, y: 0, width: 200, height: 400))
        let secondContainer = StreamSurfaceContainerUIView(frame: CGRect(x: 0, y: 0, width: 300, height: 500))
        harness.client.mountStreamSurfaceView(in: firstContainer)
        firstContainer.layoutIfNeeded()
        let persistentView = harness.client.streamSurfaceView
        persistentView.layoutIfNeeded()

        harness.client.mountStreamSurfaceView(in: secondContainer)
        secondContainer.layoutIfNeeded()
        persistentView.layoutIfNeeded()

        XCTAssertTrue(harness.client.streamSurfaceView === persistentView)
        XCTAssertTrue(persistentView.superview === secondContainer)
        XCTAssertFalse(firstContainer.subviews.contains { $0 === persistentView })
        XCTAssertEqual(persistentView.frame, secondContainer.bounds)
        let mountChangeCount = harness.client.surfaceMountChangeCountForTesting
        let mountedSampleLayerFrame = persistentView.sampleBufferDisplayLayer.frame

        harness.client.mountStreamSurfaceView(in: secondContainer)
        secondContainer.layoutIfNeeded()
        persistentView.layoutIfNeeded()

        XCTAssertEqual(harness.client.surfaceMountChangeCountForTesting, mountChangeCount)
        XCTAssertEqual(persistentView.frame, secondContainer.bounds)
        XCTAssertEqual(persistentView.sampleBufferDisplayLayer.frame, mountedSampleLayerFrame)
        XCTAssertEqual(harness.pictureInPicture.attachCount, 1)
        XCTAssertTrue(
            harness.pictureInPicture.attachedSampleBufferDisplayLayer === persistentView.sampleBufferDisplayLayer
        )
    }

    func testZeroSizeContainerMountPreservesVideoFramesUntilNonEmptyLayout() throws {
        let harness = try makeHarness()
        defer { harness.cleanup() }
        let firstContainer = StreamSurfaceContainerUIView(frame: CGRect(x: 0, y: 0, width: 200, height: 400))
        harness.client.mountStreamSurfaceView(in: firstContainer)
        firstContainer.layoutIfNeeded()
        let persistentView = harness.client.streamSurfaceView
        persistentView.layoutIfNeeded()
        let originalSurfaceFrame = persistentView.frame
        let originalSampleLayerFrame = persistentView.sampleBufferDisplayLayer.frame
        XCTAssertFalse(originalSurfaceFrame.isEmpty)
        XCTAssertFalse(originalSampleLayerFrame.isEmpty)

        let zeroContainer = StreamSurfaceContainerUIView(frame: .zero)
        harness.client.mountStreamSurfaceView(in: zeroContainer)
        zeroContainer.layoutIfNeeded()
        persistentView.layoutIfNeeded()

        XCTAssertEqual(persistentView.frame, originalSurfaceFrame)
        XCTAssertEqual(persistentView.sampleBufferDisplayLayer.frame, originalSampleLayerFrame)
        let zeroContainerMountChangeCount = harness.client.surfaceMountChangeCountForTesting

        harness.client.mountStreamSurfaceView(in: zeroContainer)
        zeroContainer.layoutIfNeeded()
        persistentView.layoutIfNeeded()

        XCTAssertEqual(harness.client.surfaceMountChangeCountForTesting, zeroContainerMountChangeCount)
        XCTAssertEqual(persistentView.frame, originalSurfaceFrame)
        XCTAssertEqual(persistentView.sampleBufferDisplayLayer.frame, originalSampleLayerFrame)

        let newBounds = CGRect(x: 0, y: 0, width: 320, height: 640)
        zeroContainer.bounds = newBounds
        zeroContainer.setNeedsLayout()
        zeroContainer.layoutIfNeeded()
        persistentView.layoutIfNeeded()

        XCTAssertEqual(persistentView.frame, newBounds)
        XCTAssertEqual(persistentView.sampleBufferDisplayLayer.frame, newBounds)

        let nonEmptySampleLayerFrame = persistentView.sampleBufferDisplayLayer.frame
        persistentView.bounds = .zero
        persistentView.updateDisplayConfiguration(nil)
        persistentView.layoutIfNeeded()
        XCTAssertEqual(persistentView.sampleBufferDisplayLayer.frame, nonEmptySampleLayerFrame)
    }

    func testAutomaticControllerIsReleasedAndRecreatedWithPreference() async throws {
        let harness = try makeHarness()
        defer { harness.cleanup() }
        _ = try await harness.connect()
        XCTAssertTrue(harness.pictureInPicture.hasController)
        XCTAssertEqual(harness.pictureInPicture.controllerCreationCount, 1)

        harness.client.isBackgroundPictureInPictureEnabled = false
        XCTAssertFalse(harness.pictureInPicture.hasController)
        XCTAssertEqual(harness.pictureInPicture.controllerReleaseCount, 1)

        harness.client.isBackgroundPictureInPictureEnabled = true
        XCTAssertTrue(harness.pictureInPicture.hasController)
        XCTAssertEqual(harness.pictureInPicture.controllerCreationCount, 2)
        XCTAssertTrue(harness.pictureInPicture.canStartAutomatically)
    }

    func testExternalStopWithoutDidStopClearsActiveAndRunsLegacyFlow() async throws {
        let harness = try makeHarness()
        defer { harness.cleanup() }
        _ = try await harness.connect()
        harness.pictureInPicture.isActive = true
        NotificationCenter.default.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
        try await pictureInPictureWaitUntil { harness.client.isAppInBackgroundForTesting }

        harness.pictureInPicture.externallyStopWithoutDidStop()

        try await pictureInPictureWaitUntil { harness.client.legacyBackgroundFlowCountForTesting == 1 }
        XCTAssertFalse(harness.client.isPictureInPictureActive)
        XCTAssertEqual(harness.pictureInPicture.reportedStopReasons, [.system])
    }

    func testDidStartDuringForegroundDoesNotStop() async throws {
        let harness = try makeHarness()
        defer { harness.cleanup() }
        _ = try await harness.connect()
        harness.pictureInPicture.willStart()

        harness.pictureInPicture.completeAutomaticStart()
        try await Task.sleep(nanoseconds: 20_000_000)

        XCTAssertTrue(harness.client.isPictureInPictureActive)
        XCTAssertTrue(harness.pictureInPicture.stopRequestReasons.isEmpty)
        XCTAssertEqual(harness.client.legacyBackgroundFlowCountForTesting, 0)
    }

    func testDidStartAfterPreferenceDisabledStopsAsynchronously() async throws {
        let harness = try makeHarness()
        defer { harness.cleanup() }
        _ = try await harness.connect()
        harness.pictureInPicture.willStart()
        harness.client.isBackgroundPictureInPictureEnabled = false

        harness.pictureInPicture.completeAutomaticStart()
        XCTAssertTrue(harness.pictureInPicture.stopReasons.isEmpty)
        try await pictureInPictureWaitUntil("等待 didStart 回调外停止") {
            harness.pictureInPicture.stopReasons.contains(.settingDisabled)
        }

        XCTAssertEqual(harness.pictureInPicture.reportedStopReasons, [.settingDisabled])
        XCTAssertFalse(harness.pictureInPicture.isActive)
        XCTAssertFalse(harness.pictureInPicture.hasController)
    }

    func testUserCloseReportsClosedAndRunsLegacyFlow() async throws {
        let harness = try makeHarness()
        defer { harness.cleanup() }
        _ = try await harness.connect()
        harness.pictureInPicture.isActive = true
        NotificationCenter.default.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
        try await pictureInPictureWaitUntil { harness.client.isAppInBackgroundForTesting }

        harness.pictureInPicture.closeInBackground()

        try await pictureInPictureWaitUntil { harness.client.legacyBackgroundFlowCountForTesting == 1 }
        XCTAssertEqual(harness.pictureInPicture.reportedStopReasons, [.closed])
        XCTAssertTrue(harness.pictureInPicture.stopReasons.isEmpty)
    }

    func testPictureInPicturePreferenceDefaultsOnAndPersists() async throws {
        let suiteName = "KoalaTestSuite.PictureInPicturePreference.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let first = try PictureInPictureTestHarness(suiteName: suiteName, defaults: defaults)
        XCTAssertTrue(first.client.isBackgroundPictureInPictureEnabled)

        first.client.isBackgroundPictureInPictureEnabled = false
        let second = try PictureInPictureTestHarness(suiteName: suiteName, defaults: defaults)
        XCTAssertFalse(second.client.isBackgroundPictureInPictureEnabled)
        first.client.disconnect()
        second.client.disconnect()
    }

    func testReadOnlyPlaybackQueriesFromOldControllerAreNonDestructive() {
        let session = StreamPictureInPictureController()
        let currentLayer = AVSampleBufferDisplayLayer()
        session.attach(sampleBufferDisplayLayer: currentLayer)
        session.setAutomaticStartAllowed(true, stopReason: .system)
        let oldLayer = AVSampleBufferDisplayLayer()
        let contentSource = AVPictureInPictureController.ContentSource(
            sampleBufferDisplayLayer: oldLayer,
            playbackDelegate: session
        )
        let oldController = AVPictureInPictureController(contentSource: contentSource)
        oldController.delegate = session

        XCTAssertFalse(session.pictureInPictureControllerIsPlaybackPaused(oldController))
        let timeRange = session.pictureInPictureControllerTimeRangeForPlayback(oldController)
        XCTAssertTrue(CMTimeRangeEqual(
            timeRange,
            CMTimeRange(start: .negativeInfinity, duration: .positiveInfinity)
        ))
        XCTAssertFalse(session.pictureInPictureControllerShouldProhibitBackgroundAudioPlayback(oldController))
        XCTAssertEqual(session.staleControllerRejectionCountForTesting, 0)

        oldController.delegate = nil
        session.setAutomaticStartAllowed(false, stopReason: .system)
    }

    func testSampleBufferLayerReceivesSameDecodedPixelBufferAsInlineLayer() throws {
        var pixelBuffer: CVPixelBuffer?
        let attributes: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: Int(kCVPixelFormatType_32BGRA),
            kCVPixelBufferIOSurfacePropertiesKey: [:] as [String: Any]
        ]
        XCTAssertEqual(
            CVPixelBufferCreate(
                kCFAllocatorDefault,
                16,
                16,
                kCVPixelFormatType_32BGRA,
                attributes as CFDictionary,
                &pixelBuffer
            ),
            kCVReturnSuccess
        )
        let decodedPixelBuffer = try XCTUnwrap(pixelBuffer)
        let view = StreamSurfaceUIView(frame: CGRect(x: 0, y: 0, width: 160, height: 320))
        var receivedSamples: [CMSampleBuffer] = []
        view.sampleBufferSinkForTesting = { receivedSamples.append($0) }

        view.displayPixelBuffer(decodedPixelBuffer)

        let sampleBuffer = try XCTUnwrap(receivedSamples.first)
        XCTAssertTrue(CMSampleBufferGetImageBuffer(sampleBuffer) === decodedPixelBuffer)
        let ioSurface = try XCTUnwrap(CVPixelBufferGetIOSurface(decodedPixelBuffer))
        let expectedContents = unsafeBitCast(ioSurface, to: AnyObject.self)
        XCTAssertTrue(view.videoContentsForTesting as AnyObject === expectedContents)
        XCTAssertNotNil(view.sampleBufferDisplayLayer.superlayer)
        let attachments = try XCTUnwrap(CMSampleBufferGetSampleAttachmentsArray(
            sampleBuffer,
            createIfNecessary: false
        ))
        let dictionary = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
        let value = try XCTUnwrap(CFDictionaryGetValue(
            dictionary,
            Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque()
        ))
        XCTAssertTrue(CFBooleanGetValue(unsafeBitCast(value, to: CFBoolean.self)))
    }
}
