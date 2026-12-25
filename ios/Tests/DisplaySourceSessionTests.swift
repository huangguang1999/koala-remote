import CryptoKit
import Network
import SwiftUI
import UIKit
import XCTest
import KoalaShared
@testable import Koala

private final class DisplaySourceFakeChannel: ClientSessionTransportChannel {
    let remoteDescription: String
    var onMessage: ((ProtocolMessage) -> Void)?
    var onDisconnect: ((Error?) -> Void)?
    var onReady: (() -> Void)?
    var onWaiting: ((NWError) -> Void)?

    private let lock = NSLock()
    private var storedMessages: [ProtocolMessage] = []

    init(remoteDescription: String) {
        self.remoteDescription = remoteDescription
    }

    var sentMessages: [ProtocolMessage] {
        lock.lock()
        defer { lock.unlock() }
        return storedMessages
    }

    func start() {}

    func send(_ message: ProtocolMessage, completion: ((Error?) -> Void)?) {
        lock.lock()
        storedMessages.append(message)
        lock.unlock()
        completion?(nil)
    }

    func close() {}
}

private final class DisplaySourceFakePasteboard: SessionPasteboard {
    private var storedString: String?
    private(set) var changeCount = 0

    var hasStrings: Bool { storedString?.isEmpty == false }

    var string: String? {
        get { storedString }
        set {
            storedString = newValue
            changeCount += 1
        }
    }
}

/// 手动推进的开机时钟（纳秒），注入 `videoParameterSetWaitClock`。会话的 1 Hz 统计节拍也读它，所以真实节拍
/// 在测试里触发时得到的时间与测试设的一致，不依赖墙钟。
private final class ManualUptimeClock: @unchecked Sendable {
    private let lock = NSLock()
    private var storedNanoseconds: UInt64

    init(nanoseconds: UInt64) {
        storedNanoseconds = nanoseconds
    }

    var nanoseconds: UInt64 {
        get {
            lock.lock()
            defer { lock.unlock() }
            return storedNanoseconds
        }
        set {
            lock.lock()
            storedNanoseconds = newValue
            lock.unlock()
        }
    }

    var now: @Sendable () -> UInt64 {
        { [self] in nanoseconds }
    }
}

private final class DisplaySourceChannelBox {
    private(set) var channels: [DisplaySourceFakeChannel] = []

    func makeChannel() -> DisplaySourceFakeChannel {
        let channel = DisplaySourceFakeChannel(
            remoteDescription: "display-source-fake-\(channels.count + 1)"
        )
        channels.append(channel)
        return channel
    }
}

@MainActor
private final class DisplaySourceHarness {
    let client: KoalaSessionClient
    let credentials: PairingCredentials
    let defaults: UserDefaults
    let channelBox: DisplaySourceChannelBox
    private let suiteName: String

    init(
        client: KoalaSessionClient,
        credentials: PairingCredentials,
        defaults: UserDefaults,
        channelBox: DisplaySourceChannelBox,
        suiteName: String
    ) {
        self.client = client
        self.credentials = credentials
        self.defaults = defaults
        self.channelBox = channelBox
        self.suiteName = suiteName
    }

    func cleanup() {
        client.displaySourceCleanupRecorderForTesting = nil
        client.disconnect()
        defaults.removePersistentDomain(forName: suiteName)
    }
}

@MainActor
final class DisplaySourceSessionTests: XCTestCase {
    private let displaySourceMessageTypes: Set<ProtocolMessageType> = [
        .displaySourceListRequest,
        .displaySourceListResult,
        .displaySourceSelectionRequest,
        .displaySourceSelectionResult,
        .displaySourceReady,
        .authenticationResponseWithInitialDisplaySource
    ]

    private func makeHarness(
        secretByte: UInt8 = 0x63,
        videoDecoderFactory: KoalaSessionClient.VideoDecoderFactory? = nil,
        videoParameterSetWaitClock: (@Sendable () -> UInt64)? = nil
    ) throws -> DisplaySourceHarness {
        let suiteName = "KoalaTestSuite.DisplaySource.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        let store = SavedHostStore(defaults: defaults)
        store.isUSBAutoListenEnabled = false
        let channelBox = DisplaySourceChannelBox()
        let credentials = try PairingCredentials(
            secretKey: Data(repeating: secretByte, count: 32),
            host: "192.0.2.44",
            port: 47800,
            useTLS: false,
            serverName: "DisplaySourceFakeMac"
        )
        let client = KoalaSessionClient(
            hostStore: store,
            userDefaults: defaults,
            isSimulatorEnvironment: false,
            directConnectTimeoutSeconds: 30,
            fastReconnectDelaySeconds: 3_600,
            backoffReconnectIntervalsSeconds: [3_600],
            directChannelFactory: { _ in channelBox.makeChannel() },
            videoDecoderFactory: videoDecoderFactory,
            videoParameterSetWaitClock: videoParameterSetWaitClock,
            pasteboard: DisplaySourceFakePasteboard(),
            batteryStateProvider: { .unknown },
            enableNetworkPathMonitor: false,
            audioOutput: FakeMacAudioOutput()
        )
        return DisplaySourceHarness(
            client: client,
            credentials: credentials,
            defaults: defaults,
            channelBox: channelBox,
            suiteName: suiteName
        )
    }

    @discardableResult
    private func authenticate(
        _ channel: DisplaySourceFakeChannel,
        client: KoalaSessionClient,
        secretKey: Data,
        startsChannel: Bool = true
    ) async throws -> DisplaySourceTarget {
        if startsChannel {
            channel.onReady?()
        }
        try await waitUntil {
            channel.sentMessages.contains { $0.messageType == .hello }
        }
        let helloMessage = try XCTUnwrap(
            channel.sentMessages.first { $0.messageType == .hello }
        )
        guard case .hello(let hello) = helloMessage else {
            XCTFail("预期收到 Hello")
            return .virtualDisplay
        }
        let responseType: ProtocolMessageType = hello.protocolVersion >= 7
            ? .authenticationResponseWithInitialDisplaySource
            : .authenticationResponse
        let gate = ServerSessionSecurityGate(masterSecret: secretKey)
        guard case .sendChallenge(let challenge) = try gate.processIncomingMessage(helloMessage) else {
            XCTFail("预期生成认证挑战")
            return .virtualDisplay
        }
        channel.onMessage?(.authenticationChallenge(challenge))
        try await waitUntil {
            channel.sentMessages.contains { $0.messageType == responseType }
        }
        let response = try XCTUnwrap(
            channel.sentMessages.first { $0.messageType == responseType }
        )
        guard case .authenticationSucceeded(let result, _) = try gate.processIncomingMessage(response) else {
            XCTFail("预期认证成功")
            return .virtualDisplay
        }
        channel.onMessage?(.authenticationResult(result))
        try await waitUntil { client.activeConnectionPath != nil }
        if hello.protocolVersion >= 7 {
            try await waitUntil { client.activeSessionSupportsDisplaySources }
        }
        return gate.authenticatedInitialDisplaySource ?? .virtualDisplay
    }

    @discardableResult
    private func connectDirect(_ harness: DisplaySourceHarness) async throws -> DisplaySourceTarget {
        harness.client.applyPairingCredentials(harness.credentials)
        let channel = try XCTUnwrap(harness.channelBox.channels.last)
        return try await authenticate(
            channel,
            client: harness.client,
            secretKey: harness.credentials.secretKey
        )
    }

    @discardableResult
    private func reconnectDirect(_ harness: DisplaySourceHarness) async throws -> DisplaySourceTarget {
        let previousChannelCount = harness.channelBox.channels.count
        harness.client.disconnect()
        harness.client.applyPairingCredentials(harness.credentials)
        try await waitUntil { harness.channelBox.channels.count == previousChannelCount + 1 }
        let channel = try XCTUnwrap(harness.channelBox.channels.last)
        return try await authenticate(
            channel,
            client: harness.client,
            secretKey: harness.credentials.secretKey
        )
    }

    private func makeConfiguration(
        target: DisplaySourceTarget = .virtualDisplay,
        logicalWidth: Double = 390,
        logicalHeight: Double = 844,
        backingScaleFactor: Double = 2,
        displaySizeTier: DisplaySizeTier = .standard
    ) -> DisplayConfigurationPayload {
        let displayIdentifier: UInt32
        if case .physicalDisplay(let identifier) = target {
            displayIdentifier = identifier
        } else {
            displayIdentifier = 1
        }
        return DisplayConfigurationPayload(
            displayIdentifier: displayIdentifier,
            logicalWidth: logicalWidth,
            logicalHeight: logicalHeight,
            pixelWidth: UInt32((logicalWidth * backingScaleFactor).rounded()),
            pixelHeight: UInt32((logicalHeight * backingScaleFactor).rounded()),
            backingScaleFactor: backingScaleFactor,
            refreshRate: 60,
            orientation: logicalWidth > logicalHeight ? .landscape : .portrait,
            displaySizeTier: displaySizeTier,
            activeCodec: .hevc
        )
    }

    private func makeDisplay(
        _ identifier: UInt32,
        name: String = "Studio Display",
        logicalWidth: UInt32 = 2560,
        logicalHeight: UInt32 = 1440,
        renderedPixelWidth: UInt32 = 5120,
        renderedPixelHeight: UInt32 = 2880,
        isMain: Bool = false
    ) -> PhysicalDisplayInfo {
        PhysicalDisplayInfo(
            displayIdentifier: identifier,
            name: name,
            logicalWidth: logicalWidth,
            logicalHeight: logicalHeight,
            renderedPixelWidth: renderedPixelWidth,
            renderedPixelHeight: renderedPixelHeight,
            isMain: isMain
        )
    }

    private func emitInitialVirtualConfiguration(
        _ harness: DisplaySourceHarness,
        channel: DisplaySourceFakeChannel
    ) async throws {
        channel.onMessage?(.displayConfiguration(makeConfiguration()))
        try await waitUntil { harness.client.connectionState.isConnected }
    }

    private func selectionRequests(
        _ channel: DisplaySourceFakeChannel
    ) -> [DisplaySourceSelectionRequestPayload] {
        channel.sentMessages.compactMap { message in
            if case .displaySourceSelectionRequest(let request) = message {
                return request
            }
            return nil
        }
    }

    private func readyIdentifiers(_ channel: DisplaySourceFakeChannel) -> [UInt64] {
        channel.sentMessages.compactMap { message in
            if case .displaySourceReady(let ready) = message {
                return ready.changeID
            }
            return nil
        }
    }

    private func inputMessages(_ channel: DisplaySourceFakeChannel) -> [InputEventPayload] {
        channel.sentMessages.compactMap { message in
            if case .inputEvent(let input) = message {
                return input
            }
            return nil
        }
    }

    private func completeSuccessfulChange(
        _ harness: DisplaySourceHarness,
        channel: DisplaySourceFakeChannel,
        target: DisplaySourceTarget,
        changeID: UInt64,
        requestID: UInt64? = nil,
        configuration: DisplayConfigurationPayload? = nil,
        resultFirst: Bool = false
    ) async throws {
        let result = DisplaySourceSelectionResultPayload(
            requestID: requestID,
            changeID: changeID,
            outcome: .success,
            actualTarget: target
        )
        let configuration = configuration ?? makeConfiguration(target: target)
        if resultFirst {
            channel.onMessage?(.displaySourceSelectionResult(result))
            channel.onMessage?(.displayConfiguration(configuration))
        } else {
            channel.onMessage?(.displayConfiguration(configuration))
            channel.onMessage?(.displaySourceSelectionResult(result))
        }
        try await waitUntil { readyIdentifiers(channel).contains(changeID) }
    }

    private func makeHarnessWithRememberedPhysicalDisplay(
        displayIdentifier: UInt32 = 42
    ) async throws -> (DisplaySourceHarness, DisplaySourceFakeChannel) {
        let harness = try makeHarness()
        let initialTarget = try await connectDirect(harness)
        XCTAssertEqual(initialTarget, .virtualDisplay)
        let firstChannel = try XCTUnwrap(harness.channelBox.channels.last)
        try await emitInitialVirtualConfiguration(harness, channel: firstChannel)
        let target = DisplaySourceTarget.physicalDisplay(displayIdentifier: displayIdentifier)
        XCTAssertTrue(harness.client.selectDisplaySource(target))
        let requestID = try XCTUnwrap(selectionRequests(firstChannel).last?.requestID)
        try await completeSuccessfulChange(
            harness,
            channel: firstChannel,
            target: target,
            changeID: 1,
            requestID: requestID
        )
        let rememberedTarget = try await reconnectDirect(harness)
        XCTAssertEqual(rememberedTarget, target)
        return (harness, try XCTUnwrap(harness.channelBox.channels.last))
    }

    /// From protocol 9 the phone shows the text of the reason code; a Mac before protocol 9 sends only its own text.
    func testDisconnectNoticeShowsTheReasonCodeOrTheTextOfAnOlderMac() async throws {
        let cases: [(reason: ProtocolReason?, message: String, expected: String)] = [
            (ProtocolReason(.physicalDisplayDisconnected), "旧版 Mac 的原因", "那块屏幕已断开，已切回手机比例虚拟屏"),
            (nil, "旧版 Mac 的原因", "旧版 Mac 的原因"),
            (ProtocolReason(rawCode: 60_000), "新版 Mac 的原因", "Mac 返回了这个版本不认识的原因（代码 60000），请把 App 更新到最新版本"),
        ]
        for item in cases {
            let (harness, channel) = try await makeStablePhysicalSession()
            defer { harness.cleanup() }
            XCTAssertNil(harness.client.displaySourceNotice)
            var result = DisplaySourceSelectionResultPayload(
                requestID: nil,
                changeID: 2,
                outcome: .physicalDisplayDisconnected,
                actualTarget: .virtualDisplay,
                message: item.message
            )
            result.reason = item.reason
            channel.onMessage?(.displaySourceSelectionResult(result))
            try await waitUntil { harness.client.displaySourceNotice != nil }
            XCTAssertEqual(harness.client.displaySourceNotice?.text, item.expected)
        }
    }

    private func makeStablePhysicalSession(
        displayIdentifier: UInt32 = 42,
        backingScaleFactor: Double = 2
    ) async throws -> (DisplaySourceHarness, DisplaySourceFakeChannel) {
        let (harness, channel) = try await makeHarnessWithRememberedPhysicalDisplay(
            displayIdentifier: displayIdentifier
        )
        let target = DisplaySourceTarget.physicalDisplay(displayIdentifier: displayIdentifier)
        try await completeSuccessfulChange(
            harness,
            channel: channel,
            target: target,
            changeID: 1,
            configuration: makeConfiguration(
                target: target,
                logicalWidth: 2560,
                logicalHeight: 1440,
                backingScaleFactor: backingScaleFactor
            )
        )
        return (harness, channel)
    }

    private func waitUntil(
        timeout: TimeInterval = 1.5,
        file: StaticString = #filePath,
        line: UInt = #line,
        condition: () -> Bool
    ) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() && Date() < deadline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertTrue(condition(), "等待条件在 \(timeout) 秒内未满足", file: file, line: line)
    }

    func testIOS01Protocol7RowsAndProtocol6HiddenWithoutNewMessages() async throws {
        let harness = try makeHarness()
        defer { harness.cleanup() }
        let coldTarget = try await connectDirect(harness)
        XCTAssertEqual(coldTarget, .virtualDisplay)
        let channel = try XCTUnwrap(harness.channelBox.channels.last)
        let entries = [
            makeDisplay(42, name: "工作台", isMain: true),
            makeDisplay(
                7,
                name: "竖屏",
                logicalWidth: 1440,
                logicalHeight: 2560,
                renderedPixelWidth: 2880,
                renderedPixelHeight: 5120
            )
        ]
        channel.onMessage?(.displaySourceListResult(DisplaySourceListResultPayload(
            requestID: 1,
            entries: entries,
            currentTarget: .virtualDisplay,
            isSwitching: false
        )))
        try await waitUntil { harness.client.availablePhysicalDisplays.count == 2 }
        XCTAssertEqual(harness.client.currentDisplaySourceTarget, .virtualDisplay)
        XCTAssertEqual(
            DisplaySourceRowPresentation.primaryTitle(for: entries[0]),
            "工作台 · 2560×1440 点"
        )
        XCTAssertEqual(
            DisplaySourceRowPresentation.secondaryTitle(for: entries[0]),
            "渲染 5120×2880 像素"
        )
        XCTAssertTrue(entries[0].isMain)
        XCTAssertEqual(
            DisplaySourceRowPresentation.primaryTitle(for: entries[1]),
            "竖屏 · 1440×2560 点"
        )

        let legacyHarness = try makeHarness(secretByte: 0x64)
        defer { legacyHarness.cleanup() }
        legacyHarness.client.applyPairingCredentials(legacyHarness.credentials)
        let firstChannel = try XCTUnwrap(legacyHarness.channelBox.channels.last)
        firstChannel.onReady?()
        try await waitUntil {
            firstChannel.sentMessages.contains { $0.messageType == .hello }
        }
        let rejection = PairingSecurityError.protocolVersionMismatch(
            clientVersion: ProtocolConstants.protocolVersion,
            serverVersion: 6
        ).localizedDescription
        firstChannel.onMessage?(.authenticationResult(AuthenticationResultPayload(
            isAuthenticated: false,
            serverHMAC: Data(),
            message: rejection
        )))
        try await waitUntil { legacyHarness.channelBox.channels.count == 2 }
        let legacyChannel = try XCTUnwrap(legacyHarness.channelBox.channels.last)
        _ = try await authenticate(
            legacyChannel,
            client: legacyHarness.client,
            secretKey: legacyHarness.credentials.secretKey
        )
        XCTAssertFalse(legacyHarness.client.activeSessionSupportsDisplaySources)
        legacyHarness.client.requestDisplaySourceList()
        XCTAssertFalse(legacyHarness.client.selectDisplaySource(.physicalDisplay(displayIdentifier: 42)))
        legacyChannel.onMessage?(.displaySourceListResult(DisplaySourceListResultPayload(
            requestID: 1,
            entries: entries,
            currentTarget: .physicalDisplay(displayIdentifier: 42),
            isSwitching: false
        )))
        await Task.yield()
        XCTAssertTrue(legacyHarness.client.availablePhysicalDisplays.isEmpty)
        XCTAssertEqual(legacyHarness.client.currentDisplaySourceTarget, .virtualDisplay)
        XCTAssertTrue(
            legacyChannel.sentMessages.allSatisfy {
                !displaySourceMessageTypes.contains($0.messageType)
            },
            "协议 6 会话不得发送 0xA0～0xA5"
        )
    }

    func testIOS02SwitchDisablesOptionsShowsChineseAndSeparatesSameNameDisplays() async throws {
        let harness = try makeHarness()
        defer { harness.cleanup() }
        _ = try await connectDirect(harness)
        let channel = try XCTUnwrap(harness.channelBox.channels.last)
        try await emitInitialVirtualConfiguration(harness, channel: channel)
        let sameNameDisplays = [
            makeDisplay(11, name: "同名显示器"),
            makeDisplay(22, name: "同名显示器")
        ]
        channel.onMessage?(.displaySourceListResult(DisplaySourceListResultPayload(
            requestID: 1,
            entries: sameNameDisplays,
            currentTarget: .virtualDisplay,
            isSwitching: false
        )))
        try await waitUntil { harness.client.availablePhysicalDisplays.count == 2 }
        XCTAssertEqual(
            DisplaySourceRowPresentation.primaryTitle(
                for: sameNameDisplays[0],
                showsDisplayIdentifier: true
            ),
            "同名显示器 · 2560×1440 点 · #11"
        )
        XCTAssertEqual(
            DisplaySourceRowPresentation.primaryTitle(
                for: sameNameDisplays[1],
                showsDisplayIdentifier: true
            ),
            "同名显示器 · 2560×1440 点 · #22"
        )

        let firstTarget = DisplaySourceTarget.physicalDisplay(displayIdentifier: 11)
        let secondTarget = DisplaySourceTarget.physicalDisplay(displayIdentifier: 22)
        XCTAssertTrue(harness.client.selectDisplaySource(firstTarget))
        XCTAssertTrue(harness.client.isDisplaySourceSwitching)
        channel.onMessage?(.displaySourceListResult(DisplaySourceListResultPayload(
            requestID: 2,
            entries: sameNameDisplays,
            currentTarget: .virtualDisplay,
            isSwitching: false
        )))
        await Task.yield()
        XCTAssertTrue(
            harness.client.isDisplaySourceSwitching,
            "选择前生成的旧目录结果不能提前解除本地切换屏障"
        )
        XCTAssertFalse(harness.client.selectDisplaySource(secondTarget))
        XCTAssertEqual(selectionRequests(channel).map(\.requestedTarget), [firstTarget])
        let firstRequestID = try XCTUnwrap(selectionRequests(channel).last?.requestID)
        channel.onMessage?(.displaySourceSelectionResult(DisplaySourceSelectionResultPayload(
            requestID: firstRequestID,
            changeID: 0,
            outcome: .failure,
            actualTarget: .virtualDisplay,
            message: "物理屏采集失败，请稍后重试"
        )))
        try await waitUntil { harness.client.displaySourceNotice != nil }
        XCTAssertEqual(harness.client.displaySourceNotice?.text, "物理屏采集失败，请稍后重试")
        XCTAssertFalse(harness.client.isDisplaySourceSwitching)
        XCTAssertEqual(harness.client.currentDisplaySourceTarget, .virtualDisplay)

        XCTAssertTrue(harness.client.selectDisplaySource(secondTarget))
        let secondRequestID = try XCTUnwrap(selectionRequests(channel).last?.requestID)
        try await completeSuccessfulChange(
            harness,
            channel: channel,
            target: secondTarget,
            changeID: 9,
            requestID: secondRequestID
        )
        XCTAssertEqual(harness.client.currentDisplaySourceTarget, secondTarget)
        XCTAssertNotEqual(harness.client.currentDisplaySourceTarget, firstTarget)
    }

    func testIOS03AuthenticationRestoresOnlyMemoryAndDoesNotRepeatSelection() async throws {
        let harness = try makeHarness()
        defer { harness.cleanup() }
        let coldTarget = try await connectDirect(harness)
        XCTAssertEqual(coldTarget, .virtualDisplay)
        let firstChannel = try XCTUnwrap(harness.channelBox.channels.last)
        try await emitInitialVirtualConfiguration(harness, channel: firstChannel)
        let target = DisplaySourceTarget.physicalDisplay(displayIdentifier: 77)
        XCTAssertTrue(harness.client.selectDisplaySource(target))
        let requestID = try XCTUnwrap(selectionRequests(firstChannel).last?.requestID)
        firstChannel.onMessage?(.displaySourceSelectionResult(DisplaySourceSelectionResultPayload(
            requestID: requestID,
            changeID: 4,
            outcome: .success,
            actualTarget: target
        )))
        await Task.yield()
        XCTAssertNil(
            harness.client.preferredDisplaySourceByMac.values.first,
            "ready 尚未发送时不能更新记忆"
        )
        firstChannel.onMessage?(.displayConfiguration(makeConfiguration(target: target)))
        try await waitUntil { readyIdentifiers(firstChannel) == [4] }
        let macIdentifier = Data(SHA256.hash(data: harness.credentials.secretKey))
        XCTAssertEqual(harness.client.preferredDisplaySourceByMac.count, 1)
        XCTAssertEqual(harness.client.preferredDisplaySourceByMac.keys.first?.count, 32)
        XCTAssertNotEqual(harness.client.preferredDisplaySourceByMac.keys.first, harness.credentials.secretKey)
        XCTAssertEqual(harness.client.preferredDisplaySourceByMac[macIdentifier], target)
        XCTAssertFalse(
            harness.defaults.dictionaryRepresentation().keys.contains {
                $0.localizedCaseInsensitiveContains("DisplaySource")
            },
            "显示源偏好不得进入 UserDefaults"
        )

        let directTarget = try await reconnectDirect(harness)
        XCTAssertEqual(directTarget, target)
        let directChannel = try XCTUnwrap(harness.channelBox.channels.last)
        XCTAssertTrue(selectionRequests(directChannel).isEmpty, "认证后只请求目录，不重复自动选择")
        XCTAssertEqual(
            directChannel.sentMessages.filter { $0.messageType == .displaySourceListRequest }.count,
            1
        )

        harness.client.disconnect()
        let usbChannel = DisplaySourceFakeChannel(remoteDescription: "display-source-fake-usb")
        harness.client.startUSBHandshakeForTesting(
            on: usbChannel,
            secretKey: harness.credentials.secretKey
        )
        let usbTarget = try await authenticate(
            usbChannel,
            client: harness.client,
            secretKey: harness.credentials.secretKey,
            startsChannel: false
        )
        XCTAssertEqual(usbTarget, target, "USB 的 0xA5 也必须携带记忆目标")
        XCTAssertTrue(selectionRequests(usbChannel).isEmpty)
    }

    func testIOS04InitialPhysicalSkipsVirtualConfigurationAndMissingTargetResetsMemory() async throws {
        let (harness, channel) = try await makeHarnessWithRememberedPhysicalDisplay(displayIdentifier: 88)
        defer { harness.cleanup() }
        let target = DisplaySourceTarget.physicalDisplay(displayIdentifier: 88)
        channel.onMessage?(.displayConfiguration(makeConfiguration()))
        channel.onMessage?(.displaySourceListResult(DisplaySourceListResultPayload(
            requestID: 1,
            entries: [makeDisplay(88)],
            currentTarget: target,
            isSwitching: false
        )))
        await Task.yield()
        await Task.yield()
        XCTAssertNil(
            harness.client.displayConfiguration,
            "初始物理屏不能先发布虚拟屏配置"
        )
        XCTAssertTrue(harness.client.isDisplaySourceInputBlocked)
        try await completeSuccessfulChange(
            harness,
            channel: channel,
            target: target,
            changeID: 3
        )
        XCTAssertEqual(harness.client.displayConfiguration?.displayIdentifier, 88)
        XCTAssertEqual(harness.client.currentDisplaySourceTarget, target)

        let rememberedTarget = try await reconnectDirect(harness)
        XCTAssertEqual(rememberedTarget, target)
        let missingChannel = try XCTUnwrap(harness.channelBox.channels.last)
        missingChannel.onMessage?(.displaySourceListResult(DisplaySourceListResultPayload(
            requestID: 1,
            entries: [],
            currentTarget: .virtualDisplay,
            isSwitching: false
        )))
        try await waitUntil { harness.client.displaySourceNotice != nil }
        let macIdentifier = Data(SHA256.hash(data: harness.credentials.secretKey))
        XCTAssertEqual(harness.client.preferredDisplaySourceByMac[macIdentifier], .virtualDisplay)
        XCTAssertEqual(
            harness.client.displaySourceNotice?.text,
            "所选物理屏已断开，已切回手机比例虚拟屏"
        )
        XCTAssertFalse(harness.client.isDisplaySourceSwitching)
        XCTAssertEqual(
            harness.client.displaySourceFailureCountForTesting(
                secretKey: harness.credentials.secretKey,
                displayIdentifier: 88
            ),
            0
        )
    }

    func testIOS05FailureBudgetReadyResetAndNonLocalDisconnect() async throws {
        let (harness, firstChannel) = try await makeHarnessWithRememberedPhysicalDisplay(displayIdentifier: 91)
        defer { harness.cleanup() }
        let key = harness.credentials.secretKey
        let target = DisplaySourceTarget.physicalDisplay(displayIdentifier: 91)
        let macIdentifier = Data(SHA256.hash(data: key))

        firstChannel.onMessage?(.displayConfiguration(makeConfiguration()))
        firstChannel.onMessage?(.displaySourceSelectionResult(DisplaySourceSelectionResultPayload(
            requestID: nil,
            changeID: 2,
            outcome: .failure,
            actualTarget: .virtualDisplay,
            message: "物理屏采集失败，已切回手机比例虚拟屏"
        )))
        try await waitUntil { readyIdentifiers(firstChannel) == [2] }
        XCTAssertEqual(harness.client.displaySourceFailureCountForTesting(secretKey: key, displayIdentifier: 91), 1)
        XCTAssertEqual(
            harness.client.preferredDisplaySourceByMac[macIdentifier],
            target,
            "第一次失败以及失败后的虚拟屏 ready 都不能清掉重试机会"
        )

        let secondInitialTarget = try await reconnectDirect(harness)
        XCTAssertEqual(secondInitialTarget, target)
        let timeoutChannel = try XCTUnwrap(harness.channelBox.channels.last)
        timeoutChannel.onMessage?(.displaySourceSelectionResult(DisplaySourceSelectionResultPayload(
            requestID: nil,
            changeID: 3,
            outcome: .failure,
            actualTarget: target,
            message: "等待手机确认显示内容超时"
        )))
        try await waitUntil {
            harness.client.displaySourceFailureCountForTesting(secretKey: key, displayIdentifier: 91) == 2
        }
        timeoutChannel.onDisconnect?(TransportError.connectionClosed)
        await Task.yield()
        XCTAssertEqual(harness.client.displaySourceFailureCountForTesting(secretKey: key, displayIdentifier: 91), 2)
        XCTAssertEqual(harness.client.preferredDisplaySourceByMac[macIdentifier], .virtualDisplay)
        XCTAssertEqual(
            harness.client.latestDisplaySourceFailureReasonForTesting(secretKey: key, displayIdentifier: 91),
            "等待手机确认显示内容超时"
        )
        XCTAssertEqual(harness.client.displaySourceNotice?.text, "等待手机确认显示内容超时")
        XCTAssertTrue(readyIdentifiers(timeoutChannel).isEmpty, "超时会结束会话，不应补发 ready")

        let thirdInitialTarget = try await reconnectDirect(harness)
        XCTAssertEqual(thirdInitialTarget, .virtualDisplay)
        let retryChannel = try XCTUnwrap(harness.channelBox.channels.last)
        try await emitInitialVirtualConfiguration(harness, channel: retryChannel)
        XCTAssertTrue(harness.client.selectDisplaySource(target))
        let retryRequestID = try XCTUnwrap(selectionRequests(retryChannel).last?.requestID)
        try await completeSuccessfulChange(
            harness,
            channel: retryChannel,
            target: target,
            changeID: 4,
            requestID: retryRequestID
        )
        XCTAssertEqual(
            harness.client.displaySourceFailureCountForTesting(secretKey: key, displayIdentifier: 91),
            0,
            "只有该物理屏自己的成功 ready 才清零"
        )

        let otherTarget = DisplaySourceTarget.physicalDisplay(displayIdentifier: 92)
        XCTAssertTrue(harness.client.selectDisplaySource(otherTarget))
        retryChannel.onDisconnect?(TransportError.connectionClosed)
        try await waitUntil {
            harness.client.displaySourceFailureCountForTesting(secretKey: key, displayIdentifier: 92) == 1
        }
        XCTAssertEqual(harness.client.preferredDisplaySourceByMac[macIdentifier], target)

        for reason in ["物理屏采集失败", "ready 超时", "非本机确认前断线"] {
            var store = DisplaySourceMemoryStore()
            store.confirmReady(secretKey: key, target: target)
            XCTAssertEqual(store.recordFailure(secretKey: key, displayIdentifier: 91, reason: reason), 1)
            XCTAssertEqual(store.initialTarget(secretKey: key), target)
            XCTAssertEqual(store.recordFailure(secretKey: key, displayIdentifier: 91, reason: reason), 2)
            XCTAssertEqual(store.initialTarget(secretKey: key), .virtualDisplay)
            XCTAssertEqual(store.latestFailureReason(secretKey: key, displayIdentifier: 91), reason)
        }
    }

    func testIOS05BackgroundLockAndNormalDisconnectDoNotConsumeFailureBudget() async throws {
        let (harness, channel) = try await makeStablePhysicalSession(displayIdentifier: 93)
        defer { harness.cleanup() }
        let key = harness.credentials.secretKey
        let otherTarget = DisplaySourceTarget.physicalDisplay(displayIdentifier: 94)

        XCTAssertTrue(harness.client.selectDisplaySource(otherTarget))
        NotificationCenter.default.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
        channel.onDisconnect?(TransportError.connectionClosed)
        await Task.yield()
        await Task.yield()
        XCTAssertEqual(harness.client.displaySourceFailureCountForTesting(secretKey: key, displayIdentifier: 94), 0)

        harness.client.disconnect()
        NotificationCenter.default.post(name: UIApplication.willEnterForegroundNotification, object: nil)
        _ = try await reconnectDirect(harness)
        let lockChannel = try XCTUnwrap(harness.channelBox.channels.last)
        let rememberedTarget = DisplaySourceTarget.physicalDisplay(displayIdentifier: 93)
        try await completeSuccessfulChange(
            harness,
            channel: lockChannel,
            target: rememberedTarget,
            changeID: 5
        )
        XCTAssertTrue(harness.client.selectDisplaySource(otherTarget))
        NotificationCenter.default.post(
            name: UIApplication.protectedDataWillBecomeUnavailableNotification,
            object: nil
        )
        lockChannel.onDisconnect?(TransportError.connectionClosed)
        await Task.yield()
        await Task.yield()
        XCTAssertEqual(harness.client.displaySourceFailureCountForTesting(secretKey: key, displayIdentifier: 94), 0)

        _ = try await reconnectDirect(harness)
        let disconnectChannel = try XCTUnwrap(harness.channelBox.channels.last)
        try await completeSuccessfulChange(
            harness,
            channel: disconnectChannel,
            target: rememberedTarget,
            changeID: 6
        )
        disconnectChannel.onMessage?(.displayConfiguration(makeConfiguration()))
        disconnectChannel.onMessage?(.displaySourceSelectionResult(DisplaySourceSelectionResultPayload(
            requestID: nil,
            changeID: 7,
            outcome: .physicalDisplayDisconnected,
            actualTarget: .virtualDisplay,
            message: "那块屏幕已断开，已切回手机比例虚拟屏"
        )))
        try await waitUntil { readyIdentifiers(disconnectChannel) == [6, 7] }
        XCTAssertEqual(harness.client.displaySourceFailureCountForTesting(secretKey: key, displayIdentifier: 93), 0)
        XCTAssertEqual(
            harness.client.displaySourceNotice?.text,
            "那块屏幕已断开，已切回手机比例虚拟屏"
        )
    }

    func testT33dFailureClassificationUsesProtocolFieldsInsteadOfMessages() async throws {
        let (harness, captureChannel) = try await makeHarnessWithRememberedPhysicalDisplay(displayIdentifier: 106)
        defer { harness.cleanup() }
        let key = harness.credentials.secretKey
        let target = DisplaySourceTarget.physicalDisplay(displayIdentifier: 106)
        let changedCaptureMessage = "采集暂时不可用，提示文案已经修改"

        captureChannel.onMessage?(.displayConfiguration(makeConfiguration()))
        captureChannel.onMessage?(.displaySourceSelectionResult(DisplaySourceSelectionResultPayload(
            requestID: nil,
            changeID: 30,
            outcome: .failure,
            actualTarget: .virtualDisplay,
            message: changedCaptureMessage
        )))
        try await waitUntil {
            harness.client.displaySourceFailureCountForTesting(secretKey: key, displayIdentifier: 106) == 1
        }
        XCTAssertEqual(harness.client.displaySourceNotice?.text, changedCaptureMessage)
        XCTAssertEqual(readyIdentifiers(captureChannel), [30])

        captureChannel.onMessage?(.displaySourceSelectionResult(DisplaySourceSelectionResultPayload(
            requestID: nil,
            changeID: 30,
            outcome: .failure,
            actualTarget: target,
            message: "已经确认过的旧 changeID"
        )))
        await Task.yield()
        XCTAssertEqual(
            harness.client.displaySourceFailureCountForTesting(secretKey: key, displayIdentifier: 106),
            1,
            "已经确认过的旧 changeID 不能再次计数"
        )

        let initialTarget = try await reconnectDirect(harness)
        XCTAssertEqual(initialTarget, target)
        let timeoutChannel = try XCTUnwrap(harness.channelBox.channels.last)
        timeoutChannel.onMessage?(.displaySourceSelectionResult(DisplaySourceSelectionResultPayload(
            requestID: nil,
            changeID: 31,
            outcome: .success,
            actualTarget: target
        )))
        try await waitUntil { harness.client.awaitingDisplaySourceChangeID == 31 }
        let changedTimeoutMessage = "手机确认超时，提示文案已经修改"
        timeoutChannel.onMessage?(.displaySourceSelectionResult(DisplaySourceSelectionResultPayload(
            requestID: nil,
            changeID: 31,
            outcome: .failure,
            actualTarget: target,
            message: changedTimeoutMessage
        )))
        try await waitUntil {
            harness.client.displaySourceFailureCountForTesting(secretKey: key, displayIdentifier: 106) == 2
        }
        timeoutChannel.onDisconnect?(TransportError.connectionClosed)
        try await waitUntil { harness.client.activeConnectionPath == nil }
        XCTAssertEqual(harness.client.displaySourceFailureCountForTesting(secretKey: key, displayIdentifier: 106), 2)
        XCTAssertEqual(
            harness.client.latestDisplaySourceFailureReasonForTesting(secretKey: key, displayIdentifier: 106),
            changedTimeoutMessage
        )
        XCTAssertEqual(harness.client.displaySourceNotice?.text, changedTimeoutMessage)
        XCTAssertTrue(readyIdentifiers(timeoutChannel).isEmpty, "超时 failure 不得补发 ready")

        let busyHarness = try makeHarness(secretByte: 0x65)
        defer { busyHarness.cleanup() }
        _ = try await connectDirect(busyHarness)
        let busyChannel = try XCTUnwrap(busyHarness.channelBox.channels.last)
        try await emitInitialVirtualConfiguration(busyHarness, channel: busyChannel)
        XCTAssertTrue(busyHarness.client.selectDisplaySource(target))
        let busyRequestID = try XCTUnwrap(selectionRequests(busyChannel).last?.requestID)
        let changedBusyMessage = "正在处理另一次切换，提示文案已经修改"
        busyChannel.onMessage?(.displaySourceSelectionResult(DisplaySourceSelectionResultPayload(
            requestID: busyRequestID,
            changeID: 0,
            outcome: .failure,
            actualTarget: .virtualDisplay,
            message: changedBusyMessage
        )))
        try await waitUntil { busyHarness.client.displaySourceNotice?.text == changedBusyMessage }
        XCTAssertEqual(
            busyHarness.client.displaySourceFailureCountForTesting(
                secretKey: busyHarness.credentials.secretKey,
                displayIdentifier: 106
            ),
            0,
            "changeID 为 0 的忙碌或拒绝不计数"
        )
        XCTAssertFalse(busyHarness.client.isDisplaySourceSwitching)

        XCTAssertTrue(busyHarness.client.selectDisplaySource(target))
        let disconnectRequestID = try XCTUnwrap(selectionRequests(busyChannel).last?.requestID)
        let changedDisconnectMessage = "显示器已经移除，提示文案已经修改"
        busyChannel.onMessage?(.displayConfiguration(makeConfiguration()))
        busyChannel.onMessage?(.displaySourceSelectionResult(DisplaySourceSelectionResultPayload(
            requestID: disconnectRequestID,
            changeID: 40,
            outcome: .physicalDisplayDisconnected,
            actualTarget: .virtualDisplay,
            message: changedDisconnectMessage
        )))
        try await waitUntil { readyIdentifiers(busyChannel) == [40] }
        XCTAssertEqual(
            busyHarness.client.displaySourceFailureCountForTesting(
                secretKey: busyHarness.credentials.secretKey,
                displayIdentifier: 106
            ),
            0,
            "断屏回退不计数"
        )
        XCTAssertEqual(busyHarness.client.displaySourceNotice?.text, changedDisconnectMessage)
    }

    func testT33eDirectoryAfterReadyCannotRestoreSwitchingOrOverwriteConfirmedTarget() async throws {
        let (harness, channel) = try await makeHarnessWithRememberedPhysicalDisplay(displayIdentifier: 5)
        defer { harness.cleanup() }
        let target = DisplaySourceTarget.physicalDisplay(displayIdentifier: 5)
        let displays = [makeDisplay(5)]
        try await completeSuccessfulChange(
            harness,
            channel: channel,
            target: target,
            changeID: 50,
            configuration: makeConfiguration(
                target: target,
                logicalWidth: 2560,
                logicalHeight: 1440
            ),
            resultFirst: true
        )
        XCTAssertEqual(readyIdentifiers(channel), [50])
        XCTAssertFalse(harness.client.isDisplaySourceSwitching)
        XCTAssertFalse(harness.client.isDisplaySourceInputBlocked)

        // 真机顺序：目录请求在 Mac 建立初始物理屏前进入队列，却在 ready 后才返回旧快照。
        channel.onMessage?(.displaySourceListResult(DisplaySourceListResultPayload(
            requestID: 1,
            entries: displays,
            currentTarget: target,
            isSwitching: true
        )))
        try await waitUntil { harness.client.availablePhysicalDisplays == displays }
        XCTAssertFalse(harness.client.isDisplaySourceSwitching)
        XCTAssertFalse(harness.client.isDisplaySourceInputBlocked)
        XCTAssertEqual(harness.client.currentDisplaySourceTarget, target)

        channel.onMessage?(.displaySourceListResult(DisplaySourceListResultPayload(
            requestID: 2,
            entries: displays,
            currentTarget: .virtualDisplay,
            isSwitching: true
        )))
        await Task.yield()
        await Task.yield()
        XCTAssertEqual(
            harness.client.currentDisplaySourceTarget,
            target,
            "过时的目录不能把已确认物理屏改回虚拟屏"
        )
        XCTAssertFalse(harness.client.isDisplaySourceSwitching)
        XCTAssertFalse(harness.client.isDisplaySourceInputBlocked)
        let oldInputCount = inputMessages(channel).count
        harness.client.clickAtCurrentPointer()
        XCTAssertEqual(inputMessages(channel).count, oldInputCount + 1)
        XCTAssertTrue(
            harness.client.selectDisplaySource(.virtualDisplay),
            "目录中的 isSwitching 不得禁用本机选项"
        )
    }

    func testT33eDirectoryBeforeInitialResultKeepsBarrierUntilReady() async throws {
        let (harness, channel) = try await makeHarnessWithRememberedPhysicalDisplay(displayIdentifier: 5)
        defer { harness.cleanup() }
        let target = DisplaySourceTarget.physicalDisplay(displayIdentifier: 5)
        let displays = [makeDisplay(5)]
        channel.onMessage?(.displaySourceListResult(DisplaySourceListResultPayload(
            requestID: 1,
            entries: displays,
            currentTarget: target,
            isSwitching: true
        )))
        try await waitUntil { harness.client.availablePhysicalDisplays == displays }
        XCTAssertTrue(harness.client.isDisplaySourceSwitching)
        XCTAssertTrue(harness.client.isDisplaySourceInputBlocked)
        XCTAssertFalse(harness.client.selectDisplaySource(.virtualDisplay))

        try await completeSuccessfulChange(
            harness,
            channel: channel,
            target: target,
            changeID: 51,
            configuration: makeConfiguration(
                target: target,
                logicalWidth: 2560,
                logicalHeight: 1440
            ),
            resultFirst: true
        )
        XCTAssertEqual(readyIdentifiers(channel), [51])
        XCTAssertEqual(harness.client.currentDisplaySourceTarget, target)
        XCTAssertFalse(harness.client.isDisplaySourceSwitching)
        XCTAssertFalse(harness.client.isDisplaySourceInputBlocked)
        XCTAssertTrue(harness.client.selectDisplaySource(.virtualDisplay))
    }

    func testT33gPushedCatalogWithZeroRequestIDRefreshesRows() async throws {
        let harness = try makeHarness()
        defer { harness.cleanup() }
        _ = try await connectDirect(harness)
        let channel = try XCTUnwrap(harness.channelBox.channels.last)
        let entries = [
            makeDisplay(2, name: "Samsung", logicalWidth: 1920, logicalHeight: 1080),
            makeDisplay(3, name: "DELL", logicalWidth: 2560, logicalHeight: 1440, isMain: true)
        ]

        channel.onMessage?(.displaySourceListResult(DisplaySourceListResultPayload(
            requestID: 0,
            entries: entries,
            currentTarget: .virtualDisplay,
            isSwitching: false
        )))

        try await waitUntil { harness.client.availablePhysicalDisplays.count == 2 }
        XCTAssertEqual(harness.client.availablePhysicalDisplays, entries)
        XCTAssertTrue(
            channel.sentMessages.filter { $0.messageType == .displaySourceListRequest }.count == 1,
            "接收主动推送不应再发一次目录请求"
        )
    }

    func testT33gRemappedReadyUpdatesCurrentTargetMemoryAndFutureAuthentication() async throws {
        let harness = try makeHarness()
        defer { harness.cleanup() }
        _ = try await connectDirect(harness)
        let channel = try XCTUnwrap(harness.channelBox.channels.last)
        try await emitInitialVirtualConfiguration(harness, channel: channel)
        let staleTarget = DisplaySourceTarget.physicalDisplay(displayIdentifier: 3)
        let remappedTarget = DisplaySourceTarget.physicalDisplay(displayIdentifier: 2)
        XCTAssertTrue(harness.client.selectDisplaySource(staleTarget))
        let requestID = try XCTUnwrap(selectionRequests(channel).last?.requestID)

        try await completeSuccessfulChange(
            harness,
            channel: channel,
            target: remappedTarget,
            changeID: 7,
            requestID: requestID
        )

        XCTAssertEqual(harness.client.currentDisplaySourceTarget, remappedTarget)
        let macIdentifier = Data(SHA256.hash(data: harness.credentials.secretKey))
        XCTAssertEqual(harness.client.preferredDisplaySourceByMac[macIdentifier], remappedTarget)
        let restoredTarget = try await reconnectDirect(harness)
        XCTAssertEqual(restoredTarget, remappedTarget, "下一次 0xA5 必须携带 Mac 实际确认的新编号")
    }

    func testT33gCatalogAndDisconnectResultPresentOnlyOneNotice() async throws {
        let (harness, channel) = try await makeHarnessWithRememberedPhysicalDisplay(displayIdentifier: 88)
        defer { harness.cleanup() }
        channel.onMessage?(.displaySourceListResult(DisplaySourceListResultPayload(
            requestID: 0,
            entries: [],
            currentTarget: .virtualDisplay,
            isSwitching: false
        )))
        try await waitUntil { harness.client.displaySourceNotice != nil }
        let firstNotice = try XCTUnwrap(harness.client.displaySourceNotice)

        channel.onMessage?(.displaySourceListResult(DisplaySourceListResultPayload(
            requestID: 0,
            entries: [],
            currentTarget: .virtualDisplay,
            isSwitching: false
        )))
        channel.onMessage?(.displaySourceSelectionResult(DisplaySourceSelectionResultPayload(
            requestID: nil,
            changeID: 4,
            outcome: .physicalDisplayDisconnected,
            actualTarget: .virtualDisplay,
            message: "那块屏幕已断开，已切回手机比例虚拟屏"
        )))
        await Task.yield()

        XCTAssertEqual(harness.client.displaySourceNotice?.id, firstNotice.id)
        XCTAssertEqual(harness.client.displaySourceNotice?.text, firstNotice.text)
    }

    func testIOS06ReadyCleanupOrderClearsInputGesturesZoomAndDecoderWithoutFlush() async throws {
        let harness = try makeHarness()
        defer { harness.cleanup() }
        _ = try await connectDirect(harness)
        let channel = try XCTUnwrap(harness.channelBox.channels.last)
        try await emitInitialVirtualConfiguration(harness, channel: channel)
        let surface = StreamSurfaceUIView(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        harness.client.attachSurfaceView(surface)
        var oldPixelBuffer: CVPixelBuffer?
        XCTAssertEqual(
            CVPixelBufferCreate(
                kCFAllocatorDefault,
                2,
                2,
                kCVPixelFormatType_32BGRA,
                nil,
                &oldPixelBuffer
            ),
            kCVReturnSuccess
        )
        surface.displayPixelBuffer(try XCTUnwrap(oldPixelBuffer))
        XCTAssertNotNil(surface.videoContentsForTesting, "主线程帧发布不能再多一次异步跳转")
        harness.client.zoomTransform = ViewportZoomTransform(
            scale: 2,
            offset: CGPoint(x: 20, y: -20)
        )
        let overlay = TouchGestureOverlayUIView(frame: surface.frame)
        var controlsHidden = false
        var localZoomActive = true
        var modifiers = OneShotModifierBarState()
        let coordinator = TouchGestureOverlayRepresentable.Coordinator(
            session: harness.client,
            areControlsHidden: Binding(get: { controlsHidden }, set: { controlsHidden = $0 }),
            isLocalZoomModeActive: Binding(get: { localZoomActive }, set: { localZoomActive = $0 }),
            modifierState: Binding(get: { modifiers }, set: { modifiers = $0 })
        )
        coordinator.installRecognizers(on: overlay)
        coordinator.startMomentumScrollForTesting(
            velocity: CGPoint(x: 0, y: -900),
            anchor: CGPoint(x: 180, y: 400)
        )
        coordinator.startLongPressDragForTesting(at: CGPoint(x: 180, y: 400))
        // 合并的指针移动由主线程的 CADisplayLink 在屏幕刷新时发出，而下面的切换结果要经主线程 Task 才开始清理，
        // 两者谁先跑取决于刷新时机。刷新先到时，这条移动在清理之前正常发出，断言就把它误算成清理时冲刷的旧输入。
        // 先停掉刷新，让这条移动确定地留到清理开始，断言检验的就只是清理本身会不会把它发出去。
        harness.client.displayLink?.invalidate()
        harness.client.displayLink = nil
        harness.client.movePointerByTrackpadDelta(
            CGVector(dx: 12, dy: 9),
            in: surface.bounds.size
        )
        XCTAssertTrue(coordinator.hasMomentumScrollForTesting)
        XCTAssertTrue(coordinator.hasActiveLongPressDragForTesting)
        XCTAssertTrue(harness.client.hasPendingPointerInputForTesting)

        let oldDecoderGeneration = harness.client.decoderGeneration
        var stages: [String] = []
        harness.client.displaySourceCleanupRecorderForTesting = { stage in
            stages.append(stage)
            switch stage {
            case "disableInput":
                XCTAssertTrue(harness.client.isDisplaySourceInputBlocked)
            case "discardOtherPendingInput":
                XCTAssertFalse(harness.client.hasPendingPointerInputForTesting)
                XCTAssertFalse(coordinator.hasMomentumScrollForTesting)
                XCTAssertFalse(coordinator.hasActiveLongPressDragForTesting)
            case "ready":
                XCTAssertEqual(harness.client.zoomTransform, .identity)
                XCTAssertGreaterThan(harness.client.decoderGeneration, oldDecoderGeneration)
                XCTAssertNil(surface.videoContentsForTesting)
            default:
                break
            }
        }
        let target = DisplaySourceTarget.physicalDisplay(displayIdentifier: 95)
        let result = DisplaySourceSelectionResultPayload(
            requestID: nil,
            changeID: 8,
            outcome: .success,
            actualTarget: target
        )
        channel.onMessage?(.displaySourceSelectionResult(result))
        channel.onMessage?(.displayConfiguration(makeConfiguration(
            target: target,
            logicalWidth: 2560,
            logicalHeight: 1440
        )))
        try await waitUntil { readyIdentifiers(channel) == [8] }
        XCTAssertEqual(stages, [
            "disableInput",
            "discardPointerInput",
            "stopMomentumScroll",
            "cancelGestures",
            "discardOtherPendingInput",
            "applyDisplayConfiguration",
            "ready"
        ])
        XCTAssertFalse(
            inputMessages(channel).contains {
                if case .pointerMove = $0 { return true }
                if case .mouseDragged = $0 { return true }
                return false
            },
            "ready 清理不得 flush 旧的合并指针输入"
        )
        XCTAssertEqual(
            harness.client.pointerPositionInDisplay,
            CGPoint(x: 1280, y: 720)
        )
    }

    private func makeVideoParameterSets() -> VideoParameterSetsPayload {
        VideoParameterSetsPayload(
            codec: .hevc,
            parameterSets: [Data([0x40, 0x01]), Data([0x42, 0x01]), Data([0x44, 0x01])]
        )
    }

    private func makeVideoFrame(_ sequenceNumber: UInt64, isKeyframe: Bool = false) -> VideoFramePayload {
        VideoFramePayload(
            codec: .hevc,
            frameSequenceNumber: sequenceNumber,
            captureTimestampNanoseconds: 0,
            presentationTimestampMicroseconds: sequenceNumber * 16_667,
            isKeyframe: isKeyframe,
            avccOrHvccData: Data([0x00, 0x00, 0x00, 0x01, isKeyframe ? 0x26 : 0x02])
        )
    }

    private func keyframeRequestCount(_ channel: DisplaySourceFakeChannel) -> Int {
        channel.sentMessages.filter { $0.messageType == .requestKeyframe }.count
    }

    /// 连上 Mac，送一组参数集和一个关键帧，确认当前解码器能解码。返回会话的通道。
    private func connectAndDecodeFirstFrame(
        _ harness: DisplaySourceHarness,
        factory: InvalidationRecordingDecoderFactory
    ) async throws -> DisplaySourceFakeChannel {
        _ = try await connectDirect(harness)
        let channel = try XCTUnwrap(harness.channelBox.channels.last)
        try await emitInitialVirtualConfiguration(harness, channel: channel)
        channel.onMessage?(.videoParameterSets(makeVideoParameterSets()))
        channel.onMessage?(.videoFrame(makeVideoFrame(1, isKeyframe: true)))
        XCTAssertEqual(try XCTUnwrap(factory.decoders.last).decodedFrameSequenceNumbers, [1])
        XCTAssertEqual(harness.client.decodeFailureCountForTesting, 0)
        XCTAssertEqual(keyframeRequestCount(channel), 0)
        return channel
    }

    /// 像 Mac 那样完成一次显示内容切换：先发切换结果，再发新配置；手机换解码器并回 ready。返回换上的新解码器。
    private func switchDisplaySource(
        _ harness: DisplaySourceHarness,
        channel: DisplaySourceFakeChannel,
        factory: InvalidationRecordingDecoderFactory,
        to target: DisplaySourceTarget,
        changeID: UInt64
    ) async throws -> InvalidationRecordingVideoDecoder {
        let previousDecoder = try XCTUnwrap(factory.decoders.last)
        try await completeSuccessfulChange(
            harness,
            channel: channel,
            target: target,
            changeID: changeID,
            resultFirst: true
        )
        let newDecoder = try XCTUnwrap(factory.decoders.last)
        XCTAssertFalse(newDecoder === previousDecoder, "显示内容切换后必须换上新解码器")
        return newDecoder
    }

    /// 2026-12-22 真机：在手机设置里切换显示内容（虚拟屏 → 主屏 → 虚拟屏）后，系统日志两次出现
    /// `decodeFailed ... status=-1`（`VideoCodecError.missingFormatDescription`），每次多请求一个关键帧。
    /// Mac 在等手机 ready 期间丢弃了新画面的参数集，ready 之后、补发参数集的关键帧之前编出的 P 帧先到了手机的新解码器。
    /// 这样的帧要静默丢弃：不计入解码失败，也不请求关键帧；随后到达的参数集和关键帧照常解码。
    func testDisplaySourceSwitchSilentlyDropsFramesThatReachTheNewDecoderBeforeItsParameterSets() async throws {
        let factory = InvalidationRecordingDecoderFactory(decodersRequireParameterSets: true)
        let harness = try makeHarness(videoDecoderFactory: factory.makeDecoder)
        defer { harness.cleanup() }
        let channel = try await connectAndDecodeFirstFrame(harness, factory: factory)

        let switches: [(target: DisplaySourceTarget, changeID: UInt64, strayFrame: UInt64)] = [
            (.physicalDisplay(displayIdentifier: 95), 8, 10),
            (.virtualDisplay, 9, 20)
        ]
        for step in switches {
            let newDecoder = try await switchDisplaySource(
                harness,
                channel: channel,
                factory: factory,
                to: step.target,
                changeID: step.changeID
            )

            channel.onMessage?(.videoFrame(makeVideoFrame(step.strayFrame)))

            XCTAssertEqual(
                newDecoder.rejectedFrameSequenceNumbers,
                [step.strayFrame],
                "切换 \(step.changeID)：参数集之前的帧应已交给新解码器并被拒绝"
            )
            XCTAssertEqual(
                harness.client.decodeFailureCountForTesting,
                0,
                "切换 \(step.changeID)：新解码器收到参数集之前的帧不得计入解码失败"
            )
            XCTAssertEqual(
                keyframeRequestCount(channel),
                0,
                "切换 \(step.changeID)：新解码器收到参数集之前的帧不得立即请求关键帧"
            )

            channel.onMessage?(.videoParameterSets(makeVideoParameterSets()))
            channel.onMessage?(.videoFrame(makeVideoFrame(step.strayFrame + 1, isKeyframe: true)))

            XCTAssertEqual(newDecoder.decodedFrameSequenceNumbers, [step.strayFrame + 1])
            XCTAssertEqual(harness.client.decodeFailureCountForTesting, 0)
            XCTAssertEqual(keyframeRequestCount(channel), 0)
        }
    }

    /// 换解码器的另一个入口是通道关闭（`closeActiveChannelOnly`）：重连后的新会话在第一组参数集之前收到的帧同样静默丢弃。
    func testReconnectedSessionSilentlyDropsFramesBeforeItsFirstParameterSets() async throws {
        let factory = InvalidationRecordingDecoderFactory(decodersRequireParameterSets: true)
        let harness = try makeHarness(videoDecoderFactory: factory.makeDecoder)
        defer { harness.cleanup() }
        let firstChannel = try await connectAndDecodeFirstFrame(harness, factory: factory)
        let firstSessionDecoder = try XCTUnwrap(factory.decoders.last)

        _ = try await reconnectDirect(harness)
        let channel = try XCTUnwrap(harness.channelBox.channels.last)
        XCTAssertFalse(channel === firstChannel)
        try await emitInitialVirtualConfiguration(harness, channel: channel)
        let newDecoder = try XCTUnwrap(factory.decoders.last)
        XCTAssertFalse(newDecoder === firstSessionDecoder, "重连后必须换上新解码器")

        channel.onMessage?(.videoFrame(makeVideoFrame(2)))

        XCTAssertEqual(newDecoder.rejectedFrameSequenceNumbers, [2])
        XCTAssertEqual(harness.client.decodeFailureCountForTesting, 0, "重连后参数集之前的帧不得计入解码失败")
        XCTAssertEqual(keyframeRequestCount(channel), 0, "重连后参数集之前的帧不得立即请求关键帧")

        channel.onMessage?(.videoParameterSets(makeVideoParameterSets()))
        channel.onMessage?(.videoFrame(makeVideoFrame(3, isKeyframe: true)))

        XCTAssertEqual(newDecoder.decodedFrameSequenceNumbers, [3])
        XCTAssertEqual(harness.client.decodeFailureCountForTesting, 0)
        XCTAssertEqual(keyframeRequestCount(channel), 0)
    }

    /// 参数集迟迟不到、帧还在到：每丢满 30 帧请求一次关键帧，不会一直等下去，也不会每帧都请求。
    /// 时钟不动，只有帧数上限起作用。
    func testFramesBeforeParameterSetsRequestOneKeyframeForEveryThirtyDroppedFrames() async throws {
        let clock = ManualUptimeClock(nanoseconds: 5_000_000_000)
        let factory = InvalidationRecordingDecoderFactory(decodersRequireParameterSets: true)
        let harness = try makeHarness(videoDecoderFactory: factory.makeDecoder, videoParameterSetWaitClock: clock.now)
        defer { harness.cleanup() }
        let channel = try await connectAndDecodeFirstFrame(harness, factory: factory)
        let newDecoder = try await switchDisplaySource(
            harness,
            channel: channel,
            factory: factory,
            to: .physicalDisplay(displayIdentifier: 95),
            changeID: 8
        )
        let limit = UInt64(VideoParameterSetWait.maximumDroppedFrames)
        XCTAssertEqual(limit, 30)

        for sequence in 1..<limit {
            channel.onMessage?(.videoFrame(makeVideoFrame(100 + sequence)))
        }
        XCTAssertEqual(keyframeRequestCount(channel), 0, "前 29 帧只丢弃，不请求关键帧")
        channel.onMessage?(.videoFrame(makeVideoFrame(100 + limit)))
        XCTAssertEqual(keyframeRequestCount(channel), 1, "丢满 30 帧请求一次关键帧")

        for sequence in (limit + 1)..<(2 * limit) {
            channel.onMessage?(.videoFrame(makeVideoFrame(100 + sequence)))
        }
        XCTAssertEqual(keyframeRequestCount(channel), 1, "请求之后重新计数，第 31 到 59 帧不再请求")
        channel.onMessage?(.videoFrame(makeVideoFrame(100 + 2 * limit)))
        XCTAssertEqual(keyframeRequestCount(channel), 2, "再丢满 30 帧再请求一次")

        harness.client.handleOneSecondTelemetryTick()
        XCTAssertEqual(keyframeRequestCount(channel), 2, "刚请求过、时间没到，统计节拍不再请求")
        XCTAssertEqual(newDecoder.rejectedFrameSequenceNumbers.count, Int(2 * limit))
        XCTAssertEqual(harness.client.decodeFailureCountForTesting, 0, "参数集之前丢弃的帧不计入解码失败")

        channel.onMessage?(.videoParameterSets(makeVideoParameterSets()))
        channel.onMessage?(.videoFrame(makeVideoFrame(1_000, isKeyframe: true)))
        XCTAssertEqual(newDecoder.decodedFrameSequenceNumbers, [1_000])
        XCTAssertEqual(keyframeRequestCount(channel), 2)
        XCTAssertEqual(harness.client.decodeFailureCountForTesting, 0)
    }

    /// 参数集迟迟不到、帧也不再来（画面静止时 Mac 不发帧）：第一帧被丢弃 1 秒后，每秒的统计节拍请求一次关键帧；
    /// 之后没有新的帧被丢弃就不再请求。帧还在到时，窗口满 1 秒由那一帧请求。时钟由测试推进。
    func testFramesBeforeParameterSetsRequestOneKeyframeAfterOneSecond() async throws {
        let start: UInt64 = 10_000_000_000
        let second = VideoParameterSetWait.maximumWaitNanoseconds
        XCTAssertEqual(second, 1_000_000_000)
        let clock = ManualUptimeClock(nanoseconds: start)
        let factory = InvalidationRecordingDecoderFactory(decodersRequireParameterSets: true)
        let harness = try makeHarness(videoDecoderFactory: factory.makeDecoder, videoParameterSetWaitClock: clock.now)
        defer { harness.cleanup() }
        let channel = try await connectAndDecodeFirstFrame(harness, factory: factory)
        let newDecoder = try await switchDisplaySource(
            harness,
            channel: channel,
            factory: factory,
            to: .physicalDisplay(displayIdentifier: 95),
            changeID: 8
        )
        XCTAssertTrue(harness.client.connectionState.isConnected)

        harness.client.handleOneSecondTelemetryTick()
        XCTAssertEqual(keyframeRequestCount(channel), 0, "还没有帧被丢弃时，统计节拍不请求")

        channel.onMessage?(.videoFrame(makeVideoFrame(201)))
        clock.nanoseconds = start + second - 1_000_000
        harness.client.handleOneSecondTelemetryTick()
        XCTAssertEqual(keyframeRequestCount(channel), 0, "不到 1 秒不请求")

        clock.nanoseconds = start + second
        harness.client.handleOneSecondTelemetryTick()
        XCTAssertEqual(keyframeRequestCount(channel), 1, "第一帧被丢弃满 1 秒，统计节拍请求一次关键帧")

        clock.nanoseconds = start + 3 * second
        harness.client.handleOneSecondTelemetryTick()
        XCTAssertEqual(keyframeRequestCount(channel), 1, "之后没有新的帧被丢弃，不再请求")

        channel.onMessage?(.videoFrame(makeVideoFrame(202)))
        clock.nanoseconds = start + 3 * second + second / 2
        channel.onMessage?(.videoFrame(makeVideoFrame(203)))
        XCTAssertEqual(keyframeRequestCount(channel), 1, "新窗口不到 1 秒不请求")
        clock.nanoseconds = start + 4 * second
        channel.onMessage?(.videoFrame(makeVideoFrame(204)))
        XCTAssertEqual(keyframeRequestCount(channel), 2, "帧还在到时，新窗口满 1 秒由那一帧请求一次")

        XCTAssertEqual(newDecoder.rejectedFrameSequenceNumbers, [201, 202, 203, 204])
        XCTAssertEqual(harness.client.decodeFailureCountForTesting, 0, "参数集之前丢弃的帧不计入解码失败")

        channel.onMessage?(.videoFrame(makeVideoFrame(205)))
        channel.onMessage?(.videoParameterSets(makeVideoParameterSets()))
        clock.nanoseconds = start + 10 * second
        harness.client.handleOneSecondTelemetryTick()
        XCTAssertEqual(keyframeRequestCount(channel), 2, "参数集到了之后，统计节拍不再请求")
        channel.onMessage?(.videoFrame(makeVideoFrame(206, isKeyframe: true)))
        XCTAssertEqual(newDecoder.decodedFrameSequenceNumbers, [206])
    }

    func testIOS07DuplicateResultsAndOrdinaryInputBlockedWhileIndependentChannelsWork() async throws {
        let harness = try makeHarness()
        defer { harness.cleanup() }
        _ = try await connectDirect(harness)
        let channel = try XCTUnwrap(harness.channelBox.channels.last)
        try await emitInitialVirtualConfiguration(harness, channel: channel)
        let target = DisplaySourceTarget.physicalDisplay(displayIdentifier: 96)
        channel.onMessage?(.displaySourceSelectionResult(DisplaySourceSelectionResultPayload(
            requestID: nil,
            changeID: 20,
            outcome: .success,
            actualTarget: target
        )))
        try await waitUntil { harness.client.isDisplaySourceInputBlocked }

        let oldInputCount = inputMessages(channel).count
        harness.client.beginDragAtCurrentPointer()
        harness.client.clickAtCurrentPointer()
        harness.client.sendCommittedText("不应到达")
        harness.client.sendScroll(deltaX: 3, deltaY: 4, phase: .began)
        XCTAssertEqual(inputMessages(channel).count, oldInputCount)
        XCTAssertFalse(harness.client.selectDisplaySource(.virtualDisplay))

        // 认证后文件传输控制器会在自己的后台队列里自动请求一次文件列表。先等这次请求发出再记初始数量，
        // 否则后台队列慢时它会和下面手动的刷新一起到达，数量一次加 2，「刚好加 1」的条件永远等不到。
        // 那个队列优先级低，CI 机器忙时 1.5 秒内可能轮不到它，所以先等它跑完，再等主队列把消息发出去。
        harness.client.fileTransferController.flushForTesting()
        try await waitUntil {
            channel.sentMessages.contains { $0.messageType == .fileTransferListRequest }
        }

        let oldPingCount = channel.sentMessages.filter { $0.messageType == .ping }.count
        let oldHeartbeatCount = channel.sentMessages.filter { $0.messageType == .receiverStatistics }.count
        let oldFileRequestCount = channel.sentMessages.filter { $0.messageType == .fileTransferListRequest }.count
        let oldAudioRequestCount = channel.sentMessages.filter { $0.messageType == .audioStreamRequest }.count
        harness.client.handleOneSecondTelemetryTick()
        harness.client.fileTransferController.refreshRemoteFiles()
        harness.client.isMacAudioPlaybackEnabled = false
        harness.client.applyMacStatusUpdate(MacStatusPayload(
            isScreenLocked: true,
            isAccessibilityTrusted: true,
            hasPostEventAccess: true
        ))
        XCTAssertTrue(harness.client.submitMacUnlockPassword("假密码"))
        XCTAssertEqual(channel.sentMessages.filter { $0.messageType == .ping }.count, oldPingCount + 1)
        XCTAssertEqual(
            channel.sentMessages.filter { $0.messageType == .receiverStatistics }.count,
            oldHeartbeatCount + 1
        )
        harness.client.fileTransferController.flushForTesting()
        try await waitUntil {
            channel.sentMessages.filter { $0.messageType == .fileTransferListRequest }.count == oldFileRequestCount + 1
        }
        XCTAssertEqual(
            channel.sentMessages.filter { $0.messageType == .audioStreamRequest }.count,
            oldAudioRequestCount + 1
        )
        XCTAssertTrue(channel.sentMessages.contains { $0.messageType == .unlockMacRequest })

        channel.onMessage?(.displayConfiguration(makeConfiguration(target: target)))
        try await waitUntil { readyIdentifiers(channel) == [20] }
        let duplicate = DisplaySourceSelectionResultPayload(
            requestID: nil,
            changeID: 20,
            outcome: .success,
            actualTarget: target
        )
        channel.onMessage?(.displaySourceSelectionResult(duplicate))
        channel.onMessage?(.displaySourceSelectionResult(DisplaySourceSelectionResultPayload(
            requestID: nil,
            changeID: 19,
            outcome: .success,
            actualTarget: .virtualDisplay
        )))
        await Task.yield()
        XCTAssertEqual(readyIdentifiers(channel), [20])
        XCTAssertEqual(harness.client.currentDisplaySourceTarget, target)
    }

    func testIOS08PhysicalAspectRatioLetterboxingCursorAndCoordinatesAgree() {
        let landscapeConfiguration = makeConfiguration(
            target: .physicalDisplay(displayIdentifier: 100),
            logicalWidth: 2560,
            logicalHeight: 1440
        )
        let portraitPhone = CGSize(width: 390, height: 844)
        let landscapeRect = ViewportZoomTransform.videoContentRect(
            in: portraitPhone,
            displayConfig: landscapeConfiguration
        )
        XCTAssertEqual(landscapeRect.width, 390, accuracy: 0.001)
        XCTAssertEqual(landscapeRect.height, 390 * 1440 / 2560, accuracy: 0.001)
        XCTAssertEqual(landscapeRect.minX, 0, accuracy: 0.001)
        XCTAssertGreaterThan(landscapeRect.minY, 0, "横屏画面在竖屏手机应有上下黑边")

        let portraitConfiguration = makeConfiguration(
            target: .physicalDisplay(displayIdentifier: 101),
            logicalWidth: 1440,
            logicalHeight: 2560
        )
        let landscapePhone = CGSize(width: 844, height: 390)
        let portraitRect = ViewportZoomTransform.videoContentRect(
            in: landscapePhone,
            displayConfig: portraitConfiguration
        )
        XCTAssertEqual(portraitRect.height, 390, accuracy: 0.001)
        XCTAssertEqual(portraitRect.width, 390 * 1440 / 2560, accuracy: 0.001)
        XCTAssertEqual(portraitRect.minY, 0, accuracy: 0.001)
        XCTAssertGreaterThan(portraitRect.minX, 0, "竖屏画面在横屏手机应有左右黑边")

        for (viewSize, configuration, contentRect) in [
            (portraitPhone, landscapeConfiguration, landscapeRect),
            (landscapePhone, portraitConfiguration, portraitRect)
        ] {
            let remoteCenter = CGPoint(
                x: configuration.logicalWidth / 2,
                y: configuration.logicalHeight / 2
            )
            let viewCenter = ViewportZoomTransform.identity.mapRemoteDisplayPointToView(
                remoteCenter,
                viewSize: viewSize,
                displayConfig: configuration
            )
            XCTAssertEqual(viewCenter.x, contentRect.midX, accuracy: 0.001)
            XCTAssertEqual(viewCenter.y, contentRect.midY, accuracy: 0.001)
            let recovered = ViewportZoomTransform.identity.mapViewPointToRemoteDisplay(
                viewCenter,
                viewSize: viewSize,
                displayConfig: configuration
            )
            XCTAssertEqual(recovered.x, remoteCenter.x, accuracy: 0.001)
            XCTAssertEqual(recovered.y, remoteCenter.y, accuracy: 0.001)

            let surface = StreamSurfaceUIView(frame: CGRect(origin: .zero, size: viewSize))
            surface.updateDisplayConfiguration(configuration)
            surface.updatePointerPosition(remoteCenter)
            surface.layoutIfNeeded()
            XCTAssertEqual(surface.videoLayerFrameForTesting, contentRect)
            let cursorScale = contentRect.width / configuration.logicalWidth
            XCTAssertEqual(
                surface.cursorLayerFrameForTesting.origin.x,
                viewCenter.x - 2 * cursorScale,
                accuracy: 0.001
            )
            XCTAssertEqual(
                surface.cursorLayerFrameForTesting.origin.y,
                viewCenter.y - 2 * cursorScale,
                accuracy: 0.001
            )
        }
    }

    func testIOS09BlackBarTouchAndScrollRejectedWhileContentDragWorks() async throws {
        let (harness, channel) = try await makeStablePhysicalSession(displayIdentifier: 102)
        defer { harness.cleanup() }
        let viewSize = CGSize(width: 390, height: 844)
        let contentRect = ViewportZoomTransform.videoContentRect(
            in: viewSize,
            displayConfig: try XCTUnwrap(harness.client.displayConfiguration)
        )
        let oldInputCount = inputMessages(channel).count
        harness.client.clickAtViewPoint(CGPoint(x: 100, y: 10), in: viewSize)
        harness.client.sendScroll(
            atViewPoint: CGPoint(x: 100, y: 10),
            in: viewSize,
            deltaX: 0,
            deltaY: 10,
            phase: .began
        )
        harness.client.beginDirectDrag(at: CGPoint(x: 100, y: 10), in: viewSize)
        XCTAssertEqual(inputMessages(channel).count, oldInputCount)

        let start = CGPoint(x: contentRect.midX - 30, y: contentRect.midY)
        let end = CGPoint(x: contentRect.midX + 30, y: contentRect.midY)
        harness.client.beginDirectDrag(at: start, in: viewSize)
        harness.client.updateDirectDrag(at: end, in: viewSize)
        harness.client.endDirectDrag(at: end, in: viewSize)
        let newInputs = inputMessages(channel).suffix(2)
        XCTAssertEqual(newInputs.count, 2)
        guard let firstInput = newInputs.first,
              let lastInput = newInputs.last,
              case .mouseDown = firstInput,
              case .mouseUp = lastInput else {
            return XCTFail("内容区拖拽应保留 mouseDown 和 mouseUp")
        }
    }

    func testIOS10PhysicalDisplayTierOnlySavesViewportAndVirtualReturnUsesLatest() async throws {
        let (harness, channel) = try await makeStablePhysicalSession(displayIdentifier: 103)
        defer { harness.cleanup() }
        let oldConfiguration = try XCTUnwrap(harness.client.displayConfiguration)
        let oldViewportCount = channel.sentMessages.filter { $0.messageType == .updateViewport }.count
        let oldSelectionCount = selectionRequests(channel).count
        harness.client.setDisplaySizeTier(
            .moreSpace,
            currentViewportSize: CGSize(width: 844, height: 390),
            scale: 3
        )
        XCTAssertEqual(harness.client.displaySizeTier, .moreSpace)
        XCTAssertEqual(
            harness.defaults.object(forKey: "Koala.displaySizeTier") as? NSNumber,
            NSNumber(value: Int(DisplaySizeTier.moreSpace.rawValue))
        )
        XCTAssertEqual(harness.client.displayConfiguration, oldConfiguration)
        XCTAssertEqual(selectionRequests(channel).count, oldSelectionCount)
        let viewportMessages = channel.sentMessages.compactMap { message -> ViewportConfigurationPayload? in
            if case .updateViewport(let viewport) = message { return viewport }
            return nil
        }
        XCTAssertEqual(viewportMessages.count, oldViewportCount + 1)
        XCTAssertEqual(viewportMessages.last?.displaySizeTier, .moreSpace)
        XCTAssertEqual(viewportMessages.last?.availableWidthPoints, 844)

        XCTAssertTrue(harness.client.selectDisplaySource(.virtualDisplay))
        let requestID = try XCTUnwrap(selectionRequests(channel).last?.requestID)
        try await completeSuccessfulChange(
            harness,
            channel: channel,
            target: .virtualDisplay,
            changeID: 12,
            requestID: requestID,
            configuration: makeConfiguration(displaySizeTier: .moreSpace)
        )
        XCTAssertEqual(harness.client.currentDisplaySourceTarget, .virtualDisplay)
        XCTAssertEqual(harness.client.displayConfiguration?.displaySizeTier, .moreSpace)
    }

    func testIOS11ScaleFormattingSharedBySettingsAndDiagnostics() async throws {
        XCTAssertEqual(DisplaySourceScaleFormatter.string(from: 2), "@2x")
        XCTAssertEqual(DisplaySourceScaleFormatter.string(from: 1.5), "@1.5x")
        XCTAssertEqual(DisplaySourceScaleFormatter.string(from: 0.75), "@0.75x")
        XCTAssertEqual(DisplaySourceScaleFormatter.string(from: 1.50001), "@1.5x")

        let (harness, _) = try await makeStablePhysicalSession(
            displayIdentifier: 104,
            backingScaleFactor: 1.5
        )
        defer { harness.cleanup() }
        let diagnostics = harness.client.makeDiagnosticsText()
        let formattedScale = DisplaySourceScaleFormatter.string(
            from: try XCTUnwrap(harness.client.displayConfiguration).backingScaleFactor
        )
        XCTAssertTrue(diagnostics.contains("显示器尺寸：2560×1440 pt (@1.5x)"))
        XCTAssertTrue(diagnostics.contains(formattedScale))
        XCTAssertFalse(diagnostics.contains("2560×1440 pt (@1x)"))
        XCTAssertFalse(diagnostics.contains("虚拟显示器尺寸"))
    }

    func testIOS12DiagnosticsNeverContainPhysicalDisplayNames() async throws {
        let harness = try makeHarness()
        defer { harness.cleanup() }
        _ = try await connectDirect(harness)
        let channel = try XCTUnwrap(harness.channelBox.channels.last)
        let sensitiveName = "机密显示器-不要进入诊断-9F3A"
        channel.onMessage?(.displaySourceListResult(DisplaySourceListResultPayload(
            requestID: 1,
            entries: [makeDisplay(105, name: sensitiveName)],
            currentTarget: .virtualDisplay,
            isSwitching: false
        )))
        try await waitUntil { harness.client.availablePhysicalDisplays.count == 1 }
        try await emitInitialVirtualConfiguration(harness, channel: channel)
        let diagnostics = harness.client.makeDiagnosticsText()
        XCTAssertFalse(diagnostics.contains(sensitiveName))
        XCTAssertFalse(diagnostics.contains(sensitiveName.uppercased()))
        XCTAssertTrue(diagnostics.contains("显示器尺寸"))
    }
}
