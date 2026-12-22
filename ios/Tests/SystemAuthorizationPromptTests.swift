import CoreGraphics
import Network
import XCTest
import KoalaShared
@testable import Koala

private final class PromptFakeChannel: ClientSessionTransportChannel {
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

private final class PromptFakePasteboard: SessionPasteboard {
    var string: String?
    var changeCount = 0
    var hasStrings: Bool { string?.isEmpty == false }
}

private final class PromptChannelBox {
    private(set) var channels: [PromptFakeChannel] = []

    func makeChannel() -> PromptFakeChannel {
        let channel = PromptFakeChannel(remoteDescription: "prompt-fake-\(channels.count + 1)")
        channels.append(channel)
        return channel
    }
}

/// Collects the timers the session schedules for the return offer, so a test can fire them.
@MainActor
private final class PromptManualTimers {
    struct Scheduled {
        let seconds: TimeInterval
        let handler: @MainActor () -> Void
    }
    private(set) var scheduled: [Scheduled] = []
    private(set) var cancelledCount = 0

    func install(on client: KoalaSessionClient) {
        client.systemAuthorizationPromptTimerSchedulerForTesting = { [weak self] seconds, handler in
            self?.scheduled.append(Scheduled(seconds: seconds, handler: handler))
            return { [weak self] in self?.cancelledCount += 1 }
        }
    }
}

@MainActor
private final class PromptHarness {
    let client: KoalaSessionClient
    let credentials: PairingCredentials
    let channelBox: PromptChannelBox
    let timers = PromptManualTimers()
    private let defaults: UserDefaults
    private let suiteName: String

    init() throws {
        suiteName = "KoalaTestSuite.SystemAuthorizationPrompt.\(UUID().uuidString)"
        defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        let store = SavedHostStore(defaults: defaults)
        store.isUSBAutoListenEnabled = false
        let channelBox = PromptChannelBox()
        self.channelBox = channelBox
        credentials = try PairingCredentials(
            secretKey: Data(repeating: 0x6B, count: 32),
            host: "192.0.2.55",
            port: 47800,
            useTLS: false,
            serverName: "PromptFakeMac"
        )
        client = KoalaSessionClient(
            hostStore: store,
            userDefaults: defaults,
            isSimulatorEnvironment: false,
            directConnectTimeoutSeconds: 30,
            fastReconnectDelaySeconds: 3_600,
            backoffReconnectIntervalsSeconds: [3_600],
            directChannelFactory: { _ in channelBox.makeChannel() },
            pasteboard: PromptFakePasteboard(),
            batteryStateProvider: { .unknown },
            enableNetworkPathMonitor: false,
            audioOutput: FakeMacAudioOutput()
        )
        timers.install(on: client)
    }

    func cleanup() {
        client.disconnect()
        defaults.removePersistentDomain(forName: suiteName)
    }
}

/// From protocol 10 the Mac reports a macOS authorization prompt; the phone shows a banner, switches to the
/// prompt's display on request, zooms onto the prompt, and offers to switch back once the prompt closed.
@MainActor
final class SystemAuthorizationPromptTests: XCTestCase {
    private static let mainDisplayIdentifier: UInt32 = 5
    private static let sideDisplayIdentifier: UInt32 = 42
    private nonisolated static let promptFrame = CGRect(x: 1150, y: 532, width: 260, height: 375)
    /// A landscape canvas on a 6.1-inch phone, in points.
    private static let canvas = CGSize(width: 852, height: 393)

    // MARK: - Helpers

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
        XCTAssertTrue(condition(), "condition not met within \(timeout) s", file: file, line: line)
    }

    /// Waits until the session has handled every message received before this call. Inbound messages reach
    /// the session in order on the main actor, so a Mac status sent last and seen published means the
    /// messages before it were handled too.
    private var barrierCount = 0
    private func waitForEarlierMessages(on channel: PromptFakeChannel, client: KoalaSessionClient) async throws {
        barrierCount += 1
        let status = MacStatusPayload(
            isScreenLocked: barrierCount.isMultiple(of: 2),
            isAccessibilityTrusted: true,
            hasPostEventAccess: true
        )
        channel.onMessage?(.macStatus(status))
        try await waitUntil { client.macStatus == status }
    }

    /// Connects, authenticates with the phone's own protocol version, and shows the initial virtual display.
    private func connect(_ harness: PromptHarness) async throws -> PromptFakeChannel {
        harness.client.applyPairingCredentials(harness.credentials)
        let channel = try XCTUnwrap(harness.channelBox.channels.last)
        channel.onReady?()
        try await waitUntil { channel.sentMessages.contains { $0.messageType == .hello } }
        let helloMessage = try XCTUnwrap(channel.sentMessages.first { $0.messageType == .hello })
        let gate = ServerSessionSecurityGate(masterSecret: harness.credentials.secretKey)
        guard case .sendChallenge(let challenge) = try gate.processIncomingMessage(helloMessage) else {
            XCTFail("expected a challenge")
            return channel
        }
        channel.onMessage?(.authenticationChallenge(challenge))
        try await waitUntil {
            channel.sentMessages.contains { $0.messageType == .authenticationResponseWithInitialDisplaySource }
        }
        let response = try XCTUnwrap(channel.sentMessages.first {
            $0.messageType == .authenticationResponseWithInitialDisplaySource
        })
        guard case .authenticationSucceeded(let result, _) = try gate.processIncomingMessage(response) else {
            XCTFail("expected authentication to succeed")
            return channel
        }
        channel.onMessage?(.authenticationResult(result))
        try await waitUntil { harness.client.activeSessionSupportsDisplaySources }
        channel.onMessage?(.displayConfiguration(configuration(for: .virtualDisplay)))
        try await waitUntil { harness.client.connectionState.isConnected }
        channel.onMessage?(.displaySourceListResult(DisplaySourceListResultPayload(
            requestID: 0,
            entries: [
                display(Self.mainDisplayIdentifier, name: "Sample Main", isMain: true),
                display(Self.sideDisplayIdentifier, name: "Sample Side", isMain: false),
            ],
            currentTarget: .virtualDisplay,
            isSwitching: false
        )))
        try await waitUntil { harness.client.availablePhysicalDisplays.count == 2 }
        harness.client.updateViewport(ViewportConfigurationPayload(
            availableWidthPoints: Double(Self.canvas.width),
            availableHeightPoints: Double(Self.canvas.height),
            screenScale: 3,
            orientation: .landscape,
            displaySizeTier: .standard,
            preferredRefreshRate: 60
        ))
        return channel
    }

    private func configuration(for target: DisplaySourceTarget) -> DisplayConfigurationPayload {
        switch target {
        case .virtualDisplay:
            return DisplayConfigurationPayload(
                displayIdentifier: 1, logicalWidth: 852, logicalHeight: 393, pixelWidth: 1704, pixelHeight: 786,
                backingScaleFactor: 2, refreshRate: 60, orientation: .landscape, displaySizeTier: .standard,
                activeCodec: .hevc
            )
        case .physicalDisplay(let identifier):
            return DisplayConfigurationPayload(
                displayIdentifier: identifier, logicalWidth: 2560, logicalHeight: 1440, pixelWidth: 2880,
                pixelHeight: 1620, backingScaleFactor: 1.125, refreshRate: 60, orientation: .landscape,
                displaySizeTier: .standard, activeCodec: .hevc
            )
        }
    }

    private func display(_ identifier: UInt32, name: String, isMain: Bool) -> PhysicalDisplayInfo {
        PhysicalDisplayInfo(
            displayIdentifier: identifier, name: name, logicalWidth: 2560, logicalHeight: 1440,
            renderedPixelWidth: 5120, renderedPixelHeight: 2880, isMain: isMain
        )
    }

    private func selectionRequests(_ channel: PromptFakeChannel) -> [DisplaySourceSelectionRequestPayload] {
        channel.sentMessages.compactMap {
            guard case .displaySourceSelectionRequest(let request) = $0 else { return nil }
            return request
        }
    }

    /// Answers the last selection request as the Mac does and waits until the phone shows the new source.
    private func completeSwitch(
        _ harness: PromptHarness,
        channel: PromptFakeChannel,
        changeID: UInt64
    ) async throws {
        let request = try XCTUnwrap(selectionRequests(channel).last)
        channel.onMessage?(.displayConfiguration(configuration(for: request.requestedTarget)))
        channel.onMessage?(.displaySourceSelectionResult(DisplaySourceSelectionResultPayload(
            requestID: request.requestID,
            changeID: changeID,
            outcome: .success,
            actualTarget: request.requestedTarget
        )))
        try await waitUntil {
            harness.client.currentDisplaySourceTarget == request.requestedTarget &&
                !harness.client.isDisplaySourceSwitching
        }
    }

    private func sendPrompt(
        _ payload: SystemAuthorizationPromptPayload,
        on channel: PromptFakeChannel,
        harness: PromptHarness,
        until condition: () -> Bool
    ) async throws {
        channel.onMessage?(.systemAuthorizationPrompt(payload))
        try await waitUntil(condition: condition)
    }

    private static let promptOnMain = SystemAuthorizationPromptPayload.present(
        on: .physicalDisplay(displayIdentifier: mainDisplayIdentifier),
        isOnMainDisplay: true,
        frameInDisplay: promptFrame
    )

    /// Checks that the zoom shows the whole prompt, centered when the canvas edge allows it, at 2–4×.
    private func assertZoomShowsPrompt(
        _ transform: ViewportZoomTransform,
        configuration: DisplayConfigurationPayload,
        frame: CGRect = SystemAuthorizationPromptTests.promptFrame,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        XCTAssertGreaterThanOrEqual(transform.scale, 2, file: file, line: line)
        XCTAssertLessThanOrEqual(transform.scale, 4, file: file, line: line)
        let topLeft = transform.mapRemoteDisplayPointToView(frame.origin, viewSize: Self.canvas, displayConfig: configuration)
        let bottomRight = transform.mapRemoteDisplayPointToView(
            CGPoint(x: frame.maxX, y: frame.maxY), viewSize: Self.canvas, displayConfig: configuration
        )
        XCTAssertGreaterThanOrEqual(topLeft.x, -0.5, file: file, line: line)
        XCTAssertGreaterThanOrEqual(topLeft.y, -0.5, file: file, line: line)
        XCTAssertLessThanOrEqual(bottomRight.x, Self.canvas.width + 0.5, file: file, line: line)
        XCTAssertLessThanOrEqual(bottomRight.y, Self.canvas.height + 0.5, file: file, line: line)
    }

    // MARK: - Tests

    func testPromptOnAnotherDisplayOffersTheSwitchAndZoomsOntoThePromptAfterIt() async throws {
        let harness = try PromptHarness()
        defer { harness.cleanup() }
        let channel = try await connect(harness)
        let client = harness.client

        try await sendPrompt(Self.promptOnMain, on: channel, harness: harness) {
            client.systemAuthorizationPromptBanner != nil
        }
        let banner = try XCTUnwrap(client.systemAuthorizationPromptBanner)
        XCTAssertEqual(banner.message, "Mac 正在等你输入密码")
        XCTAssertEqual(banner.action, .showPrompt(.physicalDisplay(displayIdentifier: Self.mainDisplayIdentifier)))
        XCTAssertEqual(banner.actionTitle, "切到主屏查看")
        XCTAssertEqual(client.zoomTransform, .identity, "the virtual display is not zoomed for a prompt it does not show")

        XCTAssertTrue(client.showSystemAuthorizationPromptDisplay())
        XCTAssertEqual(
            selectionRequests(channel).map(\.requestedTarget),
            [.physicalDisplay(displayIdentifier: Self.mainDisplayIdentifier)],
            "the button uses the normal display source selection"
        )
        XCTAssertEqual(client.systemAuthorizationPromptBanner?.action, SystemAuthorizationPromptBanner.Action.none)
        XCTAssertNil(client.systemAuthorizationPromptBanner?.actionTitle, "no second switch while one runs")

        try await completeSwitch(harness, channel: channel, changeID: 1)
        let zoom = client.zoomTransform
        XCTAssertTrue(zoom.isZoomed)
        XCTAssertEqual(client.systemAuthorizationPromptZoom, zoom)
        assertZoomShowsPrompt(zoom, configuration: configuration(for: .physicalDisplay(displayIdentifier: Self.mainDisplayIdentifier)))
        XCTAssertEqual(client.systemAuthorizationPromptBanner?.message, "Mac 正在等你输入密码，已放大到授权框")
        XCTAssertEqual(client.systemAuthorizationPromptBanner?.action, SystemAuthorizationPromptBanner.Action.none)
        XCTAssertEqual(client.systemAuthorizationPromptBanner?.id, banner.id, "same prompt, same banner")
    }

    func testClosingAfterTheSwitchOffersToSwitchBackAndTheOfferExpiresWithoutSwitching() async throws {
        let harness = try PromptHarness()
        defer { harness.cleanup() }
        let channel = try await connect(harness)
        let client = harness.client
        try await sendPrompt(Self.promptOnMain, on: channel, harness: harness) {
            client.systemAuthorizationPromptBanner != nil
        }
        XCTAssertTrue(client.showSystemAuthorizationPromptDisplay())
        try await completeSwitch(harness, channel: channel, changeID: 1)
        XCTAssertTrue(client.zoomTransform.isZoomed)

        try await sendPrompt(.closed, on: channel, harness: harness) {
            client.systemAuthorizationPromptBanner?.action == .returnToPreviousSource(.virtualDisplay)
        }
        XCTAssertEqual(client.systemAuthorizationPromptBanner?.message, "授权框已关闭")
        XCTAssertEqual(client.systemAuthorizationPromptBanner?.actionTitle, "切回原来的显示内容")
        XCTAssertEqual(client.zoomTransform, .identity, "the zoom set for the prompt is undone")
        XCTAssertNil(client.systemAuthorizationPromptZoom)
        XCTAssertEqual(harness.timers.scheduled.map(\.seconds), [KoalaSessionClient.systemAuthorizationPromptReturnOfferSeconds])
        XCTAssertEqual(KoalaSessionClient.systemAuthorizationPromptReturnOfferSeconds, 6)

        try XCTUnwrap(harness.timers.scheduled.last).handler()
        XCTAssertNil(client.systemAuthorizationPromptBanner, "the offer goes away by itself")
        XCTAssertEqual(selectionRequests(channel).count, 1, "the phone never switches back by itself")
        XCTAssertEqual(client.currentDisplaySourceTarget, .physicalDisplay(displayIdentifier: Self.mainDisplayIdentifier))
        XCTAssertFalse(client.returnToDisplaySourceBeforeSystemAuthorizationPrompt())
    }

    func testReturnButtonSwitchesBackToWhereTheUserWas() async throws {
        let harness = try PromptHarness()
        defer { harness.cleanup() }
        let channel = try await connect(harness)
        let client = harness.client
        try await sendPrompt(Self.promptOnMain, on: channel, harness: harness) {
            client.systemAuthorizationPromptBanner != nil
        }
        XCTAssertTrue(client.showSystemAuthorizationPromptDisplay())
        try await completeSwitch(harness, channel: channel, changeID: 1)
        try await sendPrompt(.closed, on: channel, harness: harness) {
            client.systemAuthorizationPromptBanner?.action == .returnToPreviousSource(.virtualDisplay)
        }

        XCTAssertTrue(client.returnToDisplaySourceBeforeSystemAuthorizationPrompt())
        XCTAssertEqual(selectionRequests(channel).last?.requestedTarget, .virtualDisplay)
        XCTAssertNil(client.systemAuthorizationPromptBanner)
        XCTAssertEqual(harness.timers.cancelledCount, 1, "the expiry timer is cancelled")
        try await completeSwitch(harness, channel: channel, changeID: 2)
        XCTAssertNil(client.systemAuthorizationPromptBanner)
        XCTAssertEqual(client.currentDisplaySourceTarget, .virtualDisplay)
    }

    func testPromptOnTheDisplayAlreadyShownOnlyZoomsAndClosingPutsTheZoomBack() async throws {
        let harness = try PromptHarness()
        defer { harness.cleanup() }
        let channel = try await connect(harness)
        let client = harness.client
        let side = DisplaySourceTarget.physicalDisplay(displayIdentifier: Self.sideDisplayIdentifier)
        XCTAssertTrue(client.selectDisplaySource(side))
        try await completeSwitch(harness, channel: channel, changeID: 1)
        let userZoom = ViewportZoomTransform(scale: 1.5, offset: CGPoint(x: 20, y: 0))
        client.zoomTransform = userZoom

        let prompt = SystemAuthorizationPromptPayload.present(on: side, isOnMainDisplay: false, frameInDisplay: Self.promptFrame)
        try await sendPrompt(prompt, on: channel, harness: harness) {
            client.systemAuthorizationPromptBanner != nil
        }
        XCTAssertEqual(client.systemAuthorizationPromptBanner?.action, SystemAuthorizationPromptBanner.Action.none)
        XCTAssertNil(client.systemAuthorizationPromptBanner?.actionTitle, "no switch button for the display already shown")
        XCTAssertEqual(client.systemAuthorizationPromptBanner?.message, "Mac 正在等你输入密码，已放大到授权框")
        assertZoomShowsPrompt(client.zoomTransform, configuration: configuration(for: side))
        XCTAssertFalse(client.showSystemAuthorizationPromptDisplay())

        try await sendPrompt(.closed, on: channel, harness: harness) {
            client.systemAuthorizationPromptBanner == nil
        }
        XCTAssertEqual(client.zoomTransform, userZoom, "the zoom the user had comes back")
        XCTAssertTrue(harness.timers.scheduled.isEmpty, "nothing to switch back to")
        XCTAssertEqual(selectionRequests(channel).count, 1)

        // A zoom the user changed while the prompt was open is left alone.
        try await sendPrompt(prompt, on: channel, harness: harness) {
            client.systemAuthorizationPromptZoom != nil
        }
        let ownZoom = ViewportZoomTransform(scale: 3, offset: .zero)
        client.zoomTransform = ownZoom
        try await sendPrompt(.closed, on: channel, harness: harness) {
            client.systemAuthorizationPromptBanner == nil
        }
        XCTAssertEqual(client.zoomTransform, ownZoom)
    }

    func testViewOnlyModeShowsTheBannerAndAllowsTheSwitch() async throws {
        let harness = try PromptHarness()
        defer { harness.cleanup() }
        let channel = try await connect(harness)
        let client = harness.client
        client.isViewOnlyModeEnabled = true

        try await sendPrompt(Self.promptOnMain, on: channel, harness: harness) {
            client.systemAuthorizationPromptBanner != nil
        }
        XCTAssertEqual(client.systemAuthorizationPromptBanner?.actionTitle, "切到主屏查看")
        XCTAssertTrue(client.showSystemAuthorizationPromptDisplay(), "switching the display source is allowed in view-only mode")
        try await completeSwitch(harness, channel: channel, changeID: 1)
        XCTAssertTrue(client.zoomTransform.isZoomed)
        XCTAssertFalse(channel.sentMessages.contains { $0.messageType == .inputEvent }, "nothing is typed or clicked")
    }

    func testSwitchTitleNamesTheDisplayAndBannerFollowsThePrompt() async throws {
        let harness = try PromptHarness()
        defer { harness.cleanup() }
        let channel = try await connect(harness)
        let client = harness.client

        try await sendPrompt(
            .present(on: .physicalDisplay(displayIdentifier: Self.sideDisplayIdentifier), isOnMainDisplay: false, frameInDisplay: Self.promptFrame),
            on: channel, harness: harness
        ) { client.systemAuthorizationPromptBanner != nil }
        let first = try XCTUnwrap(client.systemAuthorizationPromptBanner)
        XCTAssertEqual(first.actionTitle, "切到「Sample Side」查看")

        // The same prompt reported again keeps the banner; a dismissed banner stays hidden.
        client.dismissSystemAuthorizationPromptBanner()
        XCTAssertNil(client.systemAuthorizationPromptBanner)
        let movedWithinDisplay = CGRect(x: 10, y: 10, width: 260, height: 375)
        channel.onMessage?(.systemAuthorizationPrompt(.present(
            on: .physicalDisplay(displayIdentifier: Self.sideDisplayIdentifier),
            isOnMainDisplay: false,
            frameInDisplay: movedWithinDisplay
        )))
        try await waitForEarlierMessages(on: channel, client: client)
        XCTAssertEqual(client.systemAuthorizationPromptTracking.prompt.frameInDisplay, movedWithinDisplay)
        XCTAssertNil(client.systemAuthorizationPromptBanner)

        // Moving to a display the phone does not know: a banner, but nothing to switch to.
        try await sendPrompt(
            .present(on: .physicalDisplay(displayIdentifier: 77), isOnMainDisplay: false, frameInDisplay: Self.promptFrame),
            on: channel, harness: harness
        ) { client.systemAuthorizationPromptBanner != nil }
        let moved = try XCTUnwrap(client.systemAuthorizationPromptBanner)
        XCTAssertNotEqual(moved.id, first.id)
        XCTAssertEqual(moved.action, SystemAuthorizationPromptBanner.Action.none)
        XCTAssertFalse(client.showSystemAuthorizationPromptDisplay())

        // On Koala's virtual display while a physical display is shown.
        XCTAssertTrue(client.selectDisplaySource(.physicalDisplay(displayIdentifier: Self.sideDisplayIdentifier)))
        try await completeSwitch(harness, channel: channel, changeID: 1)
        try await sendPrompt(
            .present(on: .virtualDisplay, isOnMainDisplay: false, frameInDisplay: CGRect(x: 100, y: 50, width: 260, height: 300)),
            on: channel, harness: harness
        ) { client.systemAuthorizationPromptBanner?.actionTitle == "切到手机比例虚拟屏查看" }

        client.disconnect()
        XCTAssertNil(client.systemAuthorizationPromptBanner, "a new session starts without a banner")
    }

    func testPhoneOnAnOlderProtocolIgnoresThePrompt() async throws {
        let harness = try PromptHarness()
        defer { harness.cleanup() }
        harness.client.maximumProtocolVersionByMacIdentifier[
            harness.client.protocolVersionMemoryIdentifier(for: harness.credentials)
        ] = 9
        let channel = try await connect(harness)
        guard case .hello(let hello) = try XCTUnwrap(channel.sentMessages.first { $0.messageType == .hello }) else {
            return XCTFail("expected a hello")
        }
        XCTAssertEqual(hello.protocolVersion, 9)
        channel.onMessage?(.systemAuthorizationPrompt(Self.promptOnMain))
        try await waitForEarlierMessages(on: channel, client: harness.client)
        XCTAssertFalse(harness.client.systemAuthorizationPromptTracking.prompt.isPresent)
        XCTAssertNil(harness.client.systemAuthorizationPromptBanner)
        XCTAssertTrue(harness.client.connectionState.isConnected, "the session stays up")
    }

    func testZoomScaleStaysBetweenTwoAndFourAndKeepsThePromptOnScreen() throws {
        let config = configuration(for: .physicalDisplay(displayIdentifier: 1))
        let tiny = try XCTUnwrap(SystemAuthorizationPromptZoom.transform(
            focusing: CGRect(x: 1200, y: 700, width: 20, height: 20), displayConfig: config, viewSize: Self.canvas
        ))
        XCTAssertEqual(tiny.scale, 4)
        let large = try XCTUnwrap(SystemAuthorizationPromptZoom.transform(
            focusing: CGRect(x: 200, y: 100, width: 2000, height: 1200), displayConfig: config, viewSize: Self.canvas
        ))
        XCTAssertEqual(large.scale, 2)
        let corner = CGRect(x: 2300, y: 1065, width: 260, height: 375)
        let atCorner = try XCTUnwrap(SystemAuthorizationPromptZoom.transform(
            focusing: corner, displayConfig: config, viewSize: Self.canvas
        ))
        assertZoomShowsPrompt(atCorner, configuration: config, frame: corner)
        var clamped = atCorner
        clamped.clampOffset(for: Self.canvas)
        XCTAssertEqual(clamped, atCorner, "the offset never shows beyond the edge of the stream")
        XCTAssertNil(SystemAuthorizationPromptZoom.transform(
            focusing: Self.promptFrame, displayConfig: config, viewSize: .zero
        ))
    }
}
