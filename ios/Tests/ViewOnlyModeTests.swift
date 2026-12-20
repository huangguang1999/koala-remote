import CryptoKit
import Network
import SwiftUI
import UIKit
import XCTest
import KoalaShared
@testable import Koala

private final class ViewOnlyFakeChannel: ClientSessionTransportChannel {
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

    func clearSentMessages() {
        lock.lock()
        storedMessages.removeAll()
        lock.unlock()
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

private final class ViewOnlyFakePasteboard: SessionPasteboard {
    private var storedString: String?
    private(set) var changeCount = 0
    private(set) var readCount = 0

    var hasStrings: Bool {
        readCount += 1
        return storedString?.isEmpty == false
    }

    var string: String? {
        get {
            readCount += 1
            return storedString
        }
        set {
            storedString = newValue
            changeCount += 1
        }
    }
}

private final class ViewOnlyChannelBox {
    private(set) var channels: [ViewOnlyFakeChannel] = []

    func makeChannel() -> ViewOnlyFakeChannel {
        let channel = ViewOnlyFakeChannel(remoteDescription: "view-only-fake-\(channels.count + 1)")
        channels.append(channel)
        return channel
    }
}

@MainActor
private final class ViewOnlyHarness {
    let client: KoalaSessionClient
    let credentials: PairingCredentials
    let defaults: UserDefaults
    let store: SavedHostStore
    let pasteboard: ViewOnlyFakePasteboard
    let channelBox: ViewOnlyChannelBox
    let suiteName: String

    init(
        client: KoalaSessionClient,
        credentials: PairingCredentials,
        defaults: UserDefaults,
        store: SavedHostStore,
        pasteboard: ViewOnlyFakePasteboard,
        channelBox: ViewOnlyChannelBox,
        suiteName: String
    ) {
        self.client = client
        self.credentials = credentials
        self.defaults = defaults
        self.store = store
        self.pasteboard = pasteboard
        self.channelBox = channelBox
        self.suiteName = suiteName
    }

    func cleanup() {
        client.disconnect()
        defaults.removePersistentDomain(forName: suiteName)
    }
}

@MainActor
final class ViewOnlyModeTests: XCTestCase {
    private func waitUntil(
        timeoutSeconds: TimeInterval = 5.0,
        condition: @escaping @MainActor () -> Bool
    ) async throws {
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while !condition() {
            if Date() >= deadline {
                XCTFail("等待条件超时（\(timeoutSeconds)s）")
                return
            }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    private func makeClient(
        store: SavedHostStore,
        defaults: UserDefaults,
        pasteboard: ViewOnlyFakePasteboard,
        channelBox: ViewOnlyChannelBox
    ) -> KoalaSessionClient {
        KoalaSessionClient(
            hostStore: store,
            userDefaults: defaults,
            isSimulatorEnvironment: false,
            directConnectTimeoutSeconds: 30,
            fastReconnectDelaySeconds: 3_600,
            backoffReconnectIntervalsSeconds: [3_600],
            directChannelFactory: { _ in channelBox.makeChannel() },
            pasteboard: pasteboard,
            batteryStateProvider: { .unknown },
            enableNetworkPathMonitor: false,
            audioOutput: FakeMacAudioOutput()
        )
    }

    private func makeHarness(secretByte: UInt8 = 0x74) throws -> ViewOnlyHarness {
        let suiteName = "KoalaTestSuite.ViewOnly.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        let store = SavedHostStore(defaults: defaults)
        store.isUSBAutoListenEnabled = false
        let pasteboard = ViewOnlyFakePasteboard()
        let channelBox = ViewOnlyChannelBox()
        let credentials = try PairingCredentials(
            secretKey: Data(repeating: secretByte, count: 32),
            host: "192.0.2.88",
            port: 47800,
            useTLS: false,
            serverName: "ViewOnlyFakeMac"
        )
        let client = makeClient(
            store: store,
            defaults: defaults,
            pasteboard: pasteboard,
            channelBox: channelBox
        )
        return ViewOnlyHarness(
            client: client,
            credentials: credentials,
            defaults: defaults,
            store: store,
            pasteboard: pasteboard,
            channelBox: channelBox,
            suiteName: suiteName
        )
    }

    private func makeDisplayConfiguration(
        logicalWidth: Double = 390,
        logicalHeight: Double = 844
    ) -> DisplayConfigurationPayload {
        DisplayConfigurationPayload(
            displayIdentifier: 1,
            logicalWidth: logicalWidth,
            logicalHeight: logicalHeight,
            pixelWidth: UInt32((logicalWidth * 2).rounded()),
            pixelHeight: UInt32((logicalHeight * 2).rounded()),
            backingScaleFactor: 2,
            refreshRate: 60,
            orientation: logicalWidth > logicalHeight ? .landscape : .portrait,
            displaySizeTier: .standard,
            activeCodec: .hevc
        )
    }

    private func connectAndConfigure(_ harness: ViewOnlyHarness) async throws -> ViewOnlyFakeChannel {
        harness.client.applyPairingCredentials(harness.credentials)
        let channel = try XCTUnwrap(harness.channelBox.channels.last)
        channel.onReady?()
        try await waitUntil {
            channel.sentMessages.contains { $0.messageType == .hello }
        }
        let helloMessage = try XCTUnwrap(
            channel.sentMessages.first { $0.messageType == .hello }
        )
        guard case .hello(let hello) = helloMessage else {
            throw XCTSkip("预期收到 Hello")
        }
        let responseType: ProtocolMessageType = hello.protocolVersion >= 7
            ? .authenticationResponseWithInitialDisplaySource
            : .authenticationResponse
        let gate = ServerSessionSecurityGate(masterSecret: harness.credentials.secretKey)
        guard case .sendChallenge(let challenge) = try gate.processIncomingMessage(helloMessage) else {
            XCTFail("预期生成认证挑战")
            return channel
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
            return channel
        }
        channel.onMessage?(.authenticationResult(result))
        try await waitUntil { harness.client.activeConnectionPath != nil }
        channel.onMessage?(.displayConfiguration(makeDisplayConfiguration()))
        try await waitUntil { harness.client.connectionState.isConnected }
        return channel
    }

    /// 在已挂载的视图层级里找到触控覆盖层，返回它手势识别器的委托，即持有容器绑定的 Coordinator。
    private func touchOverlayCoordinator(in view: UIView) -> TouchGestureOverlayRepresentable.Coordinator? {
        if view is TouchGestureOverlayUIView {
            return view.gestureRecognizers?
                .lazy
                .compactMap { $0.delegate as? TouchGestureOverlayRepresentable.Coordinator }
                .first
        }
        for subview in view.subviews {
            if let coordinator = touchOverlayCoordinator(in: subview) {
                return coordinator
            }
        }
        return nil
    }

    private func sentInputs(_ channel: ViewOnlyFakeChannel) -> [InputEventPayload] {
        channel.sentMessages.compactMap { message in
            if case .inputEvent(let payload) = message {
                return payload
            }
            return nil
        }
    }

    func testViewOnlyModePersistsAcrossClientRestartsIndependentlyOfInteractionMode() throws {
        let harness = try makeHarness()
        defer { harness.cleanup() }

        XCTAssertFalse(harness.client.isViewOnlyModeEnabled)
        XCTAssertEqual(harness.client.interactionMode, .trackpad)

        harness.client.interactionMode = .directTouch
        harness.client.isViewOnlyModeEnabled = true

        let restoredClient = makeClient(
            store: harness.store,
            defaults: harness.defaults,
            pasteboard: harness.pasteboard,
            channelBox: harness.channelBox
        )
        defer { restoredClient.disconnect() }
        XCTAssertTrue(restoredClient.isViewOnlyModeEnabled)
        XCTAssertEqual(restoredClient.interactionMode, .directTouch)

        restoredClient.isViewOnlyModeEnabled = false
        XCTAssertEqual(restoredClient.interactionMode, .directTouch, "退出观看模式后应保持原有触控方式")

        let thirdClient = makeClient(
            store: harness.store,
            defaults: harness.defaults,
            pasteboard: harness.pasteboard,
            channelBox: harness.channelBox
        )
        defer { thirdClient.disconnect() }
        XCTAssertFalse(thirdClient.isViewOnlyModeEnabled)
        XCTAssertEqual(thirdClient.interactionMode, .directTouch)
    }

    func testSessionLayerBlocksAllMutatingInputsAndActionsWithNoticesWhileAllowingReadOnlyRequests() async throws {
        let harness = try makeHarness()
        defer { harness.cleanup() }
        let channel = try await connectAndConfigure(harness)
        let viewSize = CGSize(width: 390, height: 844)

        harness.pasteboard.string = "不应发送到 Mac 的剪贴板内容"
        let initialPasteboardReads = harness.pasteboard.readCount
        harness.client.isViewOnlyModeEnabled = true
        channel.clearSentMessages()

        // 1. 点击、滚动、指针移动、拖拽、切桌面、文字与按键
        harness.client.clickAtCurrentPointer(button: .left, modifiers: [.command])
        harness.client.clickAtViewPoint(CGPoint(x: 120, y: 240), in: viewSize, button: .right)
        harness.client.sendScroll(
            atViewPoint: CGPoint(x: 150, y: 300),
            in: viewSize,
            deltaX: 8,
            deltaY: -16,
            phase: .began
        )
        harness.client.movePointerByTrackpadDelta(CGVector(dx: 24, dy: 18), in: viewSize)
        _ = harness.client.setPointerFromDirectTouchViewPoint(CGPoint(x: 200, y: 300), in: viewSize)
        harness.client.beginDragAtCurrentPointer(button: .left)
        harness.client.endDragAtCurrentPointer()
        harness.client.beginDirectDrag(at: CGPoint(x: 100, y: 120), in: viewSize)
        harness.client.updateDirectDrag(at: CGPoint(x: 150, y: 180), in: viewSize)
        harness.client.endDirectDrag(at: CGPoint(x: 160, y: 190), in: viewSize)
        harness.client.sendDesktopSwipe(.nextSpace)
        harness.client.sendCommittedText("批准")
        harness.client.sendSpecialKey(.returnKey)
        harness.client.sendModifiedCharacter("v", modifiers: [.command])
        harness.client.sendMagnifyGesture(magnification: 0.4, phase: .changed)
        harness.client.syncLocalClipboardToMacIfNeeded(force: true)

        XCTAssertTrue(sentInputs(channel).isEmpty)
        XCTAssertFalse(harness.client.hasPendingPointerInputForTesting)

        // 2. 粘贴被拦截并给出观看模式提示（不读剪贴板、不提示“正在切换显示内容”）
        harness.client.pasteClipboardToMac()
        let pasteNotice = try XCTUnwrap(harness.client.windowActionNotice)
        XCTAssertEqual(pasteNotice.text, "观看模式下不发送到 Mac")
        XCTAssertEqual(harness.pasteboard.readCount, initialPasteboardReads)

        // 3. 激活应用与移动窗口被拦截并给出同样提示
        let sampleApp = RunningApplicationInfo(
            processIdentifier: 4242,
            bundleIdentifier: "com.apple.Terminal",
            applicationName: "终端",
            iconPNGData: Data(),
            isActive: false,
            hasWindowOnVirtualDisplay: false
        )
        harness.client.activateAndPullApplication(sampleApp)
        let activateNotice = try XCTUnwrap(harness.client.windowActionNotice)
        XCTAssertEqual(activateNotice.text, "观看模式下不发送到 Mac")
        XCTAssertNotEqual(activateNotice.identifier, pasteNotice.identifier)

        let sampleWindow = WindowInformation(
            windowIdentifier: 99,
            ownerProcessIdentifier: 4242,
            applicationName: "终端",
            windowTitle: "zsh",
            frameX: 0,
            frameY: 0,
            frameWidth: 800,
            frameHeight: 600,
            isOnVirtualDisplay: false
        )
        harness.client.moveWindow(sampleWindow, to: .toVirtualDisplay)
        let moveNotice = try XCTUnwrap(harness.client.windowActionNotice)
        XCTAssertEqual(moveNotice.text, "观看模式下不发送到 Mac")
        XCTAssertNotEqual(moveNotice.identifier, activateNotice.identifier)

        XCTAssertTrue(channel.sentMessages.isEmpty, "观看模式下所有输入与改变 Mac 状态的请求都不应发出")

        // 4. 只读请求仍可正常发出
        harness.client.requestWindowList()
        harness.client.requestApplicationList()
        XCTAssertEqual(
            channel.sentMessages.map(\.messageType),
            [.windowListRequest, .applicationListRequest]
        )
    }

    func testEnteringViewOnlyModeDuringActiveDragSendsSingleMouseUpAndDiscardsPendingPointerMove() async throws {
        let harness = try makeHarness()
        defer { harness.cleanup() }
        let channel = try await connectAndConfigure(harness)
        let viewSize = CGSize(width: 390, height: 844)

        // 场景 A：触控板拖拽进行中且存在尚未 flush 的指针位移
        channel.clearSentMessages()
        harness.client.beginDragAtCurrentPointer(button: .left, modifiers: [.shift])
        harness.client.movePointerByTrackpadDelta(CGVector(dx: 30, dy: 20), in: viewSize, modifiers: [.shift])
        XCTAssertEqual(sentInputs(channel).count, 1)
        guard case .mouseDown(let downButton, _, _, _) = sentInputs(channel)[0] else {
            return XCTFail("预期先发出 mouseDown")
        }
        XCTAssertEqual(downButton, .left)
        XCTAssertTrue(harness.client.hasPendingPointerInputForTesting)

        channel.clearSentMessages()
        harness.client.isViewOnlyModeEnabled = true

        let trackpadReleaseInputs = sentInputs(channel)
        XCTAssertEqual(trackpadReleaseInputs.count, 1, "进入观看模式时应且仅应补发一次 mouseUp，待发位移应被丢弃")
        guard case .mouseUp(let upButton, _, _, let upMods) = trackpadReleaseInputs[0] else {
            return XCTFail("预期收到单个 mouseUp")
        }
        XCTAssertEqual(upButton, .left)
        XCTAssertTrue(upMods.isEmpty)
        XCTAssertFalse(harness.client.hasPendingPointerInputForTesting)

        harness.client.endDragAtCurrentPointer()
        XCTAssertEqual(sentInputs(channel).count, 1, "阻断生效后再次调用结束拖拽不应重复发送 mouseUp")

        // 场景 B：退出后在直接触控拖拽进行中再次进入观看模式
        harness.client.isViewOnlyModeEnabled = false
        harness.client.interactionMode = .directTouch
        channel.clearSentMessages()

        harness.client.beginDirectDrag(at: CGPoint(x: 100, y: 200), in: viewSize, button: .left)
        harness.client.updateDirectDrag(at: CGPoint(x: 140, y: 260), in: viewSize)
        XCTAssertEqual(sentInputs(channel).count, 1)

        channel.clearSentMessages()
        harness.client.isViewOnlyModeEnabled = true

        let directReleaseInputs = sentInputs(channel)
        XCTAssertEqual(directReleaseInputs.count, 1)
        guard case .mouseUp(let directUpButton, _, _, _) = directReleaseInputs[0] else {
            return XCTFail("直接触控拖拽进入观看模式也应先发一次 mouseUp")
        }
        XCTAssertEqual(directUpButton, .left)
        harness.client.endDirectDrag(at: CGPoint(x: 150, y: 270), in: viewSize)
        XCTAssertEqual(sentInputs(channel).count, 1)
    }

    func testViewOnlyGestureLayerSingleAndTwoFingerPanLocalOnlyWhenZoomedAndPinchWorksInTrackpadMode() async throws {
        let harness = try makeHarness()
        defer { harness.cleanup() }
        let channel = try await connectAndConfigure(harness)
        let viewSize = CGSize(width: 390, height: 844)
        let overlay = TouchGestureOverlayUIView(frame: CGRect(origin: .zero, size: viewSize))

        var controlsHidden = false
        var localZoomActive = false
        var modifiers = OneShotModifierBarState()
        let coordinator = TouchGestureOverlayRepresentable.Coordinator(
            session: harness.client,
            areControlsHidden: Binding(get: { controlsHidden }, set: { controlsHidden = $0 }),
            isLocalZoomModeActive: Binding(get: { localZoomActive }, set: { localZoomActive = $0 }),
            modifierState: Binding(get: { modifiers }, set: { modifiers = $0 })
        )
        coordinator.installRecognizers(on: overlay)

        harness.client.interactionMode = .trackpad
        harness.client.isViewOnlyModeEnabled = true
        channel.clearSentMessages()

        // 1. 未放大时单指拖动、双指拖动什么都不做，也不启动惯性滚动
        coordinator.processSingleFingerPanState(
            .began,
            location: CGPoint(x: 180, y: 400),
            translation: .zero,
            velocity: .zero,
            in: viewSize
        )
        coordinator.processSingleFingerPanState(
            .changed,
            location: CGPoint(x: 210, y: 450),
            translation: CGPoint(x: 30, y: 50),
            velocity: CGPoint(x: 600, y: 900),
            in: viewSize
        )
        coordinator.processSingleFingerPanState(
            .ended,
            location: CGPoint(x: 210, y: 450),
            translation: CGPoint(x: 30, y: 50),
            velocity: CGPoint(x: 600, y: 900),
            in: viewSize
        )
        XCTAssertEqual(harness.client.zoomTransform, .identity)
        XCTAssertFalse(coordinator.hasMomentumScrollForTesting)

        coordinator.processTwoFingerPanState(
            .began,
            translation: .zero,
            velocity: .zero,
            in: viewSize
        )
        coordinator.processTwoFingerPanState(
            .changed,
            translation: CGPoint(x: -25, y: 40),
            velocity: CGPoint(x: -500, y: 1_000),
            in: viewSize
        )
        coordinator.processTwoFingerPanState(
            .ended,
            translation: CGPoint(x: -25, y: 40),
            velocity: CGPoint(x: -500, y: 1_000),
            in: viewSize
        )
        XCTAssertEqual(harness.client.zoomTransform, .identity)
        XCTAssertFalse(coordinator.hasMomentumScrollForTesting)
        XCTAssertTrue(channel.sentMessages.isEmpty)

        // 2. 触控板模式下双指捏合在观看模式中也能本地放大
        let pinch = try XCTUnwrap(coordinator.pinchRecognizerForTesting)
        let twoPan = try XCTUnwrap(coordinator.twoFingerPanRecognizerForTesting)
        XCTAssertTrue(
            coordinator.gestureRecognizer(pinch, shouldRecognizeSimultaneouslyWith: twoPan),
            "观看模式即使处于触控板模式也应允许捏合与双指平移同时识别"
        )

        coordinator.processPinchState(.began, scale: 1.0, in: viewSize)
        coordinator.processPinchState(.changed, scale: 2.0, in: viewSize)
        coordinator.processPinchState(.ended, scale: 2.0, in: viewSize)
        XCTAssertEqual(harness.client.zoomTransform.scale, 2.0, accuracy: 0.001)
        XCTAssertTrue(localZoomActive)
        XCTAssertTrue(channel.sentMessages.isEmpty)

        // 3. 已放大时单指拖动和双指拖动只更新本地 zoomTransform.offset，不发任何消息
        coordinator.processSingleFingerPanState(
            .began,
            location: CGPoint(x: 195, y: 422),
            translation: .zero,
            velocity: .zero,
            in: viewSize
        )
        coordinator.processSingleFingerPanState(
            .changed,
            location: CGPoint(x: 235, y: 452),
            translation: CGPoint(x: 40, y: 30),
            velocity: CGPoint(x: 800, y: 700),
            in: viewSize
        )
        coordinator.processSingleFingerPanState(
            .ended,
            location: CGPoint(x: 235, y: 452),
            translation: CGPoint(x: 40, y: 30),
            velocity: CGPoint(x: 800, y: 700),
            in: viewSize
        )
        XCTAssertEqual(harness.client.zoomTransform.offset.x, 40, accuracy: 0.001)
        XCTAssertEqual(harness.client.zoomTransform.offset.y, 30, accuracy: 0.001)
        XCTAssertFalse(coordinator.hasMomentumScrollForTesting)
        XCTAssertTrue(channel.sentMessages.isEmpty)

        coordinator.processTwoFingerPanState(.began, translation: .zero, velocity: .zero, in: viewSize)
        coordinator.processTwoFingerPanState(
            .changed,
            translation: CGPoint(x: -15, y: 20),
            velocity: CGPoint(x: -400, y: 800),
            in: viewSize
        )
        coordinator.processTwoFingerPanState(
            .ended,
            translation: CGPoint(x: -15, y: 20),
            velocity: CGPoint(x: -400, y: 800),
            in: viewSize
        )
        XCTAssertEqual(harness.client.zoomTransform.offset.x, 25, accuracy: 0.001)
        XCTAssertEqual(harness.client.zoomTransform.offset.y, 50, accuracy: 0.001)
        XCTAssertFalse(coordinator.hasMomentumScrollForTesting)
        XCTAssertTrue(channel.sentMessages.isEmpty)
    }

    func testViewOnlySingleTapRateLimitedNoticeAndOtherGesturesBehavior() async throws {
        let harness = try makeHarness()
        defer { harness.cleanup() }
        let channel = try await connectAndConfigure(harness)
        let viewSize = CGSize(width: 390, height: 844)
        let overlay = TouchGestureOverlayUIView(frame: CGRect(origin: .zero, size: viewSize))

        var controlsHidden = false
        var localZoomActive = false
        var modifiers = OneShotModifierBarState()
        var simulatedNow: TimeInterval = 100.0
        let coordinator = TouchGestureOverlayRepresentable.Coordinator(
            session: harness.client,
            areControlsHidden: Binding(get: { controlsHidden }, set: { controlsHidden = $0 }),
            isLocalZoomModeActive: Binding(get: { localZoomActive }, set: { localZoomActive = $0 }),
            modifierState: Binding(get: { modifiers }, set: { modifiers = $0 })
        )
        coordinator.viewOnlyTouchNoticeTimeProviderForTesting = { simulatedNow }
        coordinator.installRecognizers(on: overlay)

        harness.client.isViewOnlyModeEnabled = true
        channel.clearSentMessages()

        // 1. 单击不发消息，10 秒内最多提示一次
        coordinator.processSingleTap(at: CGPoint(x: 120, y: 200), in: viewSize)
        let firstNotice = try XCTUnwrap(harness.client.windowActionNotice)
        XCTAssertEqual(firstNotice.text, "观看模式：触摸不会发给 Mac")

        simulatedNow = 105.0
        coordinator.processSingleTap(at: CGPoint(x: 130, y: 210), in: viewSize)
        XCTAssertEqual(harness.client.windowActionNotice?.identifier, firstNotice.identifier, "10 秒内不应重复弹出同一触摸提示")

        simulatedNow = 109.9
        coordinator.processSingleTap(at: CGPoint(x: 140, y: 220), in: viewSize)
        XCTAssertEqual(harness.client.windowActionNotice?.identifier, firstNotice.identifier)

        simulatedNow = 110.0
        coordinator.processSingleTap(at: CGPoint(x: 150, y: 230), in: viewSize)
        let secondNotice = try XCTUnwrap(harness.client.windowActionNotice)
        XCTAssertEqual(secondNotice.text, "观看模式：触摸不会发给 Mac")
        XCTAssertNotEqual(secondNotice.identifier, firstNotice.identifier, "满 10 秒后应允许再次提示")

        // 2. 双指轻点、三指轻点、长按、三指滑动均不发送消息
        let longPress = try XCTUnwrap(coordinator.longPressRecognizerForTesting)
        XCTAssertFalse(coordinator.gestureRecognizerShouldBegin(longPress))
        coordinator.processTwoFingerSingleTap(at: CGPoint(x: 100, y: 200), in: viewSize)
        coordinator.processThreeFingerSingleTap(at: CGPoint(x: 100, y: 200), in: viewSize)
        coordinator.processLongPressState(.began, location: CGPoint(x: 100, y: 200), in: viewSize)
        coordinator.processLongPressState(.changed, location: CGPoint(x: 140, y: 250), in: viewSize)
        coordinator.processLongPressState(.ended, location: CGPoint(x: 140, y: 250), in: viewSize)
        coordinator.processThreeFingerPanState(.began, translation: .zero, velocity: .zero)
        coordinator.processThreeFingerPanState(.changed, translation: CGPoint(x: -100, y: 0), velocity: CGPoint(x: -400, y: 0))
        coordinator.processThreeFingerPanState(.ended, translation: CGPoint(x: -120, y: 0), velocity: CGPoint(x: -350, y: 0))
        XCTAssertTrue(channel.sentMessages.isEmpty)

        // 3. 四指轻点（隐藏/显示控制栏）和三指双击（本地放大切换）照常可用
        XCTAssertFalse(controlsHidden)
        coordinator.processFourFingerTap()
        XCTAssertTrue(controlsHidden)
        coordinator.processFourFingerTap()
        XCTAssertFalse(controlsHidden)

        coordinator.processThreeFingerDoubleTap(at: CGPoint(x: 100, y: 200), in: viewSize)
        XCTAssertEqual(harness.client.zoomTransform.scale, 2.0, accuracy: 0.001)
        coordinator.processThreeFingerDoubleTap(at: CGPoint(x: 100, y: 200), in: viewSize)
        XCTAssertEqual(harness.client.zoomTransform, .identity)
        XCTAssertTrue(channel.sentMessages.isEmpty)
    }

    func testSingleFingerDoubleTapTogglesZoomInViewOnlyAndAddsZeroDependencyOutsideViewOnly() throws {
        let harness = try makeHarness()
        defer { harness.cleanup() }
        let viewSize = CGSize(width: 400, height: 800)
        let overlay = TouchGestureOverlayUIView(frame: CGRect(origin: .zero, size: viewSize))

        var controlsHidden = false
        var localZoomActive = false
        var modifiers = OneShotModifierBarState()
        let coordinator = TouchGestureOverlayRepresentable.Coordinator(
            session: harness.client,
            areControlsHidden: Binding(get: { controlsHidden }, set: { controlsHidden = $0 }),
            isLocalZoomModeActive: Binding(get: { localZoomActive }, set: { localZoomActive = $0 }),
            modifierState: Binding(get: { modifiers }, set: { modifiers = $0 })
        )
        coordinator.installRecognizers(on: overlay)

        let singleTap = try XCTUnwrap(coordinator.singleTapRecognizerForTesting)
        let singleDoubleTap = try XCTUnwrap(coordinator.singleDoubleTapRecognizerForTesting)

        // 1. 非观看模式：双击识别器停用且不挂载到视图，单击不依赖双击失败
        XCTAssertFalse(harness.client.isViewOnlyModeEnabled)
        XCTAssertEqual(overlay.gestureRecognizers?.count, 10)
        XCTAssertFalse(singleDoubleTap.isEnabled)
        XCTAssertNil(singleDoubleTap.view)
        XCTAssertFalse(coordinator.gestureRecognizerShouldBegin(singleDoubleTap))
        XCTAssertFalse(
            coordinator.gestureRecognizer(singleTap, shouldRequireFailureOf: singleDoubleTap),
            "非观看模式下单击绝不能等待双击失败"
        )
        coordinator.processSingleFingerDoubleTap(at: CGPoint(x: 100, y: 200), in: viewSize)
        XCTAssertEqual(harness.client.zoomTransform, .identity)

        // 2. 进入观看模式：挂载并启用单指双击，在点击位置 2x 放大与 1x 还原之间切换
        harness.client.isViewOnlyModeEnabled = true
        XCTAssertEqual(overlay.gestureRecognizers?.count, 11)
        XCTAssertTrue(singleDoubleTap.isEnabled)
        XCTAssertTrue(singleDoubleTap.view === overlay)
        XCTAssertTrue(coordinator.gestureRecognizerShouldBegin(singleDoubleTap))
        XCTAssertTrue(coordinator.gestureRecognizer(singleTap, shouldRequireFailureOf: singleDoubleTap))

        let focusPoint = CGPoint(x: 120, y: 260)
        coordinator.processSingleFingerDoubleTap(at: focusPoint, in: viewSize)
        XCTAssertEqual(harness.client.zoomTransform.scale, 2.0, accuracy: 0.001)
        // center = (200, 400), rawOffset = (80, 140), maxOffset = (200, 400) -> 未越界，保持精确焦点偏移
        XCTAssertEqual(harness.client.zoomTransform.offset.x, 80, accuracy: 0.001)
        XCTAssertEqual(harness.client.zoomTransform.offset.y, 140, accuracy: 0.001)
        XCTAssertTrue(localZoomActive)

        coordinator.processSingleFingerDoubleTap(at: focusPoint, in: viewSize)
        XCTAssertEqual(harness.client.zoomTransform, .identity)
        XCTAssertFalse(localZoomActive)

        // 3. 退出观看模式：立即卸下并停用双击识别器，恢复零等待单击
        harness.client.isViewOnlyModeEnabled = false
        XCTAssertEqual(overlay.gestureRecognizers?.count, 10)
        XCTAssertFalse(singleDoubleTap.isEnabled)
        XCTAssertNil(singleDoubleTap.view)
        XCTAssertFalse(coordinator.gestureRecognizer(singleTap, shouldRequireFailureOf: singleDoubleTap))
    }

    func testEnteringViewOnlyModeCleansUpMomentumModifiersFloatingKeyboardAndActiveComposition() async throws {
        let harness = try makeHarness()
        defer { harness.cleanup() }
        let channel = try await connectAndConfigure(harness)
        let viewSize = CGSize(width: 390, height: 844)
        let overlay = TouchGestureOverlayUIView(frame: CGRect(origin: .zero, size: viewSize))

        var controlsHidden = false
        var localZoomActive = false
        var modifiers = OneShotModifierBarState()
        modifiers.toggle(.command)
        modifiers.toggle(.shift)
        var isKeyboardPresented = true

        let gestureCoordinator = TouchGestureOverlayRepresentable.Coordinator(
            session: harness.client,
            areControlsHidden: Binding(get: { controlsHidden }, set: { controlsHidden = $0 }),
            isLocalZoomModeActive: Binding(get: { localZoomActive }, set: { localZoomActive = $0 }),
            modifierState: Binding(get: { modifiers }, set: { modifiers = $0 })
        )
        gestureCoordinator.installRecognizers(on: overlay)
        gestureCoordinator.startMomentumScrollForTesting(
            velocity: CGPoint(x: 0, y: -900),
            anchor: CGPoint(x: 180, y: 400)
        )
        XCTAssertTrue(gestureCoordinator.hasMomentumScrollForTesting)

        let keyboardCoordinator = FloatingKeyboardResponderRepresentable.Coordinator(
            session: harness.client,
            isKeyboardPresented: Binding(get: { isKeyboardPresented }, set: { isKeyboardPresented = $0 }),
            modifierState: Binding(get: { modifiers }, set: { modifiers = $0 })
        )
        let textView = RemoteHardwareAndIMETextView(frame: CGRect(x: 0, y: 0, width: 20, height: 20))
        textView.coordinator = keyboardCoordinator
        textView.delegate = keyboardCoordinator
        textView.text = CommittedTextIMETracker.sentinelString
        keyboardCoordinator.attachTextView(textView)

        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.addSubview(textView)
        window.makeKeyAndVisible()
        defer { window.isHidden = true }

        _ = textView.becomeFirstResponder()
        textView.setMarkedText("正在听写的半句语音", selectedRange: NSRange(location: 9, length: 0))
        XCTAssertNotNil(textView.markedTextRange)

        channel.clearSentMessages()
        harness.client.isViewOnlyModeEnabled = true
        await Task.yield()

        XCTAssertFalse(gestureCoordinator.hasMomentumScrollForTesting, "进入观看模式应立即停止惯性滚动")
        XCTAssertFalse(modifiers.hasArmedModifiers, "进入观看模式应清空单次/锁定的修饰键状态")
        XCTAssertFalse(isKeyboardPresented, "进入观看模式应自动收起悬浮键盘")
        XCTAssertFalse(textView.isFirstResponder, "进入观看模式应辞去第一响应者以终止键盘与听写")
        XCTAssertFalse(textView.canBecomeFirstResponder)
        XCTAssertNil(textView.markedTextRange, "未提交的听写/拼音组字应被清除而非提交")
        XCTAssertEqual(textView.text, CommittedTextIMETracker.sentinelString)
        XCTAssertTrue(sentInputs(channel).isEmpty, "收起键盘与停止听写时不得向 Mac 补发任何未提交文本")
    }

    func testExitingViewOnlyModePreservesZoomTransformAndSyncsLocalZoomModeActive() async throws {
        let harness = try makeHarness()
        defer { harness.cleanup() }
        let channel = try await connectAndConfigure(harness)
        let viewSize = CGSize(width: 400, height: 800)
        let overlay = TouchGestureOverlayUIView(frame: CGRect(origin: .zero, size: viewSize))

        var controlsHidden = false
        var localZoomActive = false
        var modifiers = OneShotModifierBarState()
        let coordinator = TouchGestureOverlayRepresentable.Coordinator(
            session: harness.client,
            areControlsHidden: Binding(get: { controlsHidden }, set: { controlsHidden = $0 }),
            isLocalZoomModeActive: Binding(get: { localZoomActive }, set: { localZoomActive = $0 }),
            modifierState: Binding(get: { modifiers }, set: { modifiers = $0 })
        )
        coordinator.installRecognizers(on: overlay)

        // 1. 触控板模式下进入观看模式并放大到 2 倍，退出后保持 2 倍且 isLocalZoomModeActive == true
        harness.client.interactionMode = .trackpad
        harness.client.isViewOnlyModeEnabled = true
        coordinator.processSingleFingerDoubleTap(at: CGPoint(x: 200, y: 400), in: viewSize)
        XCTAssertEqual(harness.client.zoomTransform.scale, 2.0, accuracy: 0.001)

        // 即使外部曾把 localZoomActive 置为 false，退出观看模式也会与 zoomTransform.isZoomed 对齐
        localZoomActive = false
        harness.client.isViewOnlyModeEnabled = false
        XCTAssertEqual(harness.client.zoomTransform.scale, 2.0, accuracy: 0.001)
        XCTAssertTrue(localZoomActive, "触控板模式下保持放大退出观看模式时，isLocalZoomModeActive 必须为 true")

        // 退出后双指拖动继续在本地平移画面，而不是误发滚动给 Mac
        channel.clearSentMessages()
        coordinator.processTwoFingerPanState(.began, translation: .zero, velocity: .zero, in: viewSize)
        coordinator.processTwoFingerPanState(
            .changed,
            translation: CGPoint(x: 35, y: -25),
            velocity: .zero,
            in: viewSize
        )
        coordinator.processTwoFingerPanState(
            .ended,
            translation: CGPoint(x: 35, y: -25),
            velocity: .zero,
            in: viewSize
        )
        XCTAssertEqual(harness.client.zoomTransform.offset.x, 35, accuracy: 0.001)
        XCTAssertEqual(harness.client.zoomTransform.offset.y, -25, accuracy: 0.001)
        XCTAssertTrue(sentInputs(channel).isEmpty, "放大状态下退出观看模式后，双指拖动应继续平移画面而非向 Mac 滚动")

        // 2. 再次进入观看模式并恢复 1 倍，退出后 isLocalZoomModeActive 应同步为 false，双指拖动恢复为向 Mac 滚动
        harness.client.isViewOnlyModeEnabled = true
        coordinator.processSingleFingerDoubleTap(at: CGPoint(x: 200, y: 400), in: viewSize)
        XCTAssertEqual(harness.client.zoomTransform, .identity)
        harness.client.isViewOnlyModeEnabled = false
        XCTAssertFalse(localZoomActive)

        channel.clearSentMessages()
        coordinator.processTwoFingerPanState(.began, translation: .zero, velocity: .zero, in: viewSize)
        coordinator.processTwoFingerPanState(
            .changed,
            translation: CGPoint(x: 0, y: -20),
            velocity: .zero,
            in: viewSize
        )
        coordinator.processTwoFingerPanState(
            .ended,
            translation: CGPoint(x: 0, y: -20),
            velocity: .zero,
            in: viewSize
        )
        let scrollEvents = sentInputs(channel).filter {
            if case .scroll = $0 { return true }
            return false
        }
        XCTAssertFalse(scrollEvents.isEmpty, "恢复 1 倍退出观看模式后，触控板双指拖动应恢复向 Mac 发送滚动")
    }

    func testInstallRecognizersDoesNotMutateLocalZoomBindingDuringViewCreation() async throws {
        let harness = try makeHarness()
        defer { harness.cleanup() }
        _ = try await connectAndConfigure(harness)

        harness.client.interactionMode = .trackpad
        harness.client.isViewOnlyModeEnabled = true
        harness.client.zoomTransform = .init(scale: 2.0, offset: CGPoint(x: 16, y: -12))

        var controlsHidden = false
        var localZoomActive = false
        var localZoomWriteCount = 0
        var modifiers = OneShotModifierBarState()
        let overlay = TouchGestureOverlayUIView(frame: CGRect(x: 0, y: 0, width: 400, height: 800))
        let coordinator = TouchGestureOverlayRepresentable.Coordinator(
            session: harness.client,
            areControlsHidden: Binding(get: { controlsHidden }, set: { controlsHidden = $0 }),
            isLocalZoomModeActive: Binding(
                get: { localZoomActive },
                set: {
                    localZoomActive = $0
                    localZoomWriteCount += 1
                }
            ),
            modifierState: Binding(get: { modifiers }, set: { modifiers = $0 })
        )
        coordinator.installRecognizers(on: overlay)

        XCTAssertEqual(localZoomWriteCount, 0, "makeUIView / installRecognizers 期间不得写入 isLocalZoomModeActive")
        XCTAssertFalse(localZoomActive)
        XCTAssertTrue(overlay.gestureRecognizers?.contains(where: { $0 === coordinator.singleDoubleTapRecognizerForTesting }) == true)

        // 2. 不再由 installRecognizers 写入后，挂载 RemoteStreamContainerView 时由容器自己的 onChange(initial: true)
        //    把它的 isLocalZoomModeActive 同步为当前放大状态。容器状态经覆盖层 Coordinator 的绑定读取。
        let containerHost = UIHostingController(rootView: RemoteStreamContainerView(session: harness.client))
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 400, height: 800))
        window.rootViewController = containerHost
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        containerHost.view.frame = window.bounds
        func layoutContainer() {
            containerHost.view.setNeedsLayout()
            containerHost.view.layoutIfNeeded()
        }
        layoutContainer()
        try await waitUntil(timeoutSeconds: 1) { self.touchOverlayCoordinator(in: containerHost.view) != nil }
        let containerCoordinator = try XCTUnwrap(touchOverlayCoordinator(in: containerHost.view))
        func containerLocalZoomActive() -> Bool {
            containerCoordinator.isLocalZoomModeActive.wrappedValue
        }
        try await waitUntil(timeoutSeconds: 1) { containerLocalZoomActive() }
        XCTAssertTrue(
            containerLocalZoomActive(),
            "观看模式下以 2 倍挂载容器时，容器必须把 isLocalZoomModeActive 同步为 true"
        )

        // 3. 观看模式中恢复 1 倍：容器的 onChange(of: zoomTransform) 把它清为 false
        harness.client.zoomTransform = .identity
        layoutContainer()
        try await waitUntil(timeoutSeconds: 1) { !containerLocalZoomActive() }
        XCTAssertFalse(containerLocalZoomActive(), "缩放恢复 1 倍后，容器必须把 isLocalZoomModeActive 清为 false")

        // 4. 退出观看模式后放大，再次进入观看模式：Coordinator 进入观看模式时不写该值，只有容器的同步把它改为 true
        harness.client.isViewOnlyModeEnabled = false
        layoutContainer()
        harness.client.zoomTransform = .init(scale: 2.0, offset: .zero)
        layoutContainer()
        await Task.yield()
        XCTAssertFalse(containerLocalZoomActive(), "观看模式外直接改缩放不经过容器同步，应保持 false")
        harness.client.isViewOnlyModeEnabled = true
        layoutContainer()
        try await waitUntil(timeoutSeconds: 1) { containerLocalZoomActive() }
        XCTAssertTrue(
            containerLocalZoomActive(),
            "以 2 倍进入观看模式时，容器必须把 isLocalZoomModeActive 同步为 true"
        )

        // 5. StreamSettingsSheetView 在观看模式开启时正常挂载布局
        let settingsHost = UIHostingController(
            rootView: StreamSettingsSheetView(
                session: harness.client,
                currentCanvasSize: CGSize(width: 400, height: 800),
                isLocalZoomModeActive: .constant(true)
            )
        )
        window.rootViewController = settingsHost
        settingsHost.view.frame = window.bounds
        settingsHost.view.setNeedsLayout()
        settingsHost.view.layoutIfNeeded()
    }
}
