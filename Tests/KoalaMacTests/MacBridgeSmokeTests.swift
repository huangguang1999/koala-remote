import XCTest
import CoreGraphics
import Network
import Darwin
import KoalaShared
import CVirtualDisplay
@testable import KoalaMacKit

private final class T25FakeLifecycleMonitor: MacSystemLifecycleMonitoring {
    var onWillSleep: (() -> Void)?
    var onWillPowerOff: (() -> Void)?
    var onDidWake: (() -> Void)?
    private(set) var startCount = 0
    private(set) var stopCount = 0
    var onStop: (() -> Void)?

    func start() { startCount += 1 }
    func stop() {
        stopCount += 1
        onStop?()
    }
}

private final class T25FakeSignalSource: MacTerminationSignalSource, @unchecked Sendable {
    var onSignal: ((MacTerminationSignal) -> Void)?
    private(set) var startCount = 0
    private(set) var stopCount = 0

    func start() { startCount += 1 }
    func stop() { stopCount += 1 }
}

private final class T25MacTestChannel: MessageTransportChannel {
    let remoteDescription: String
    var onMessage: ((ProtocolMessage) -> Void)?
    var onDisconnect: ((Error?) -> Void)?
    private(set) var sentMessages: [ProtocolMessage] = []
    private(set) var isClosed = false
    var completesSendsImmediately = true
    var pendingSendCompletions: [((Error?) -> Void)] = []

    init(remoteDescription: String) {
        self.remoteDescription = remoteDescription
    }

    func start() {}

    func send(_ message: ProtocolMessage, completion: ((Error?) -> Void)?) {
        sentMessages.append(message)
        if completesSendsImmediately {
            completion?(nil)
        } else if let completion {
            pendingSendCompletions.append(completion)
        }
    }

    func close() {
        guard !isClosed else { return }
        isClosed = true
        onDisconnect?(nil)
    }
}

private enum T25TestError: Error {
    case capturePermissionDenied
}

final class MacBridgeSmokeTests: XCTestCase {
    func testCGVirtualDisplayRuntimeAvailability() {
        XCTAssertTrue(PSVirtualDisplayHandle.isRuntimeSupported())
    }

    func testVirtualDisplaySpecComputationPortraitAndLandscapeThreeTiers() {
        // Portrait iPhone 17 Pro Max (440 x 894 after top safe area)
        let portraitAspect = 440.0 / 894.0
        var lastPortraitWidth: UInt32 = 0
        for tier in DisplaySizeTier.allCases {
            let vp = ViewportConfigurationPayload(
                availableWidthPoints: 440,
                availableHeightPoints: 894,
                screenScale: 3.0,
                orientation: .portrait,
                displaySizeTier: tier,
                preferredRefreshRate: 60.0
            )
            let spec = VirtualDisplayManager.computeDisplaySpec(for: vp)
            XCTAssertEqual(spec.orientation, .portrait)
            XCTAssertGreaterThanOrEqual(spec.logicalWidth, 526)
            XCTAssertGreaterThanOrEqual(spec.logicalHeight, 526)
            XCTAssertEqual(spec.logicalWidth % 2, 0)
            XCTAssertEqual(spec.logicalHeight % 2, 0)
            XCTAssertEqual(spec.pixelWidth, spec.logicalWidth * 2)
            XCTAssertEqual(spec.pixelHeight, spec.logicalHeight * 2)
            XCTAssertGreaterThan(spec.logicalWidth, lastPortraitWidth)
            lastPortraitWidth = spec.logicalWidth

            let actualAspect = Double(spec.logicalWidth) / Double(spec.logicalHeight)
            XCTAssertLessThan(abs(actualAspect - portraitAspect), 0.005)
        }

        // Landscape iPhone 17 Pro Max (832 x 440 after side safe areas)
        let landscapeAspect = 832.0 / 440.0
        var lastLandscapeHeight: UInt32 = 0
        for tier in DisplaySizeTier.allCases {
            let vp = ViewportConfigurationPayload(
                availableWidthPoints: 832,
                availableHeightPoints: 440,
                screenScale: 3.0,
                orientation: .landscape,
                displaySizeTier: tier,
                preferredRefreshRate: 120.0
            )
            let spec = VirtualDisplayManager.computeDisplaySpec(for: vp)
            XCTAssertEqual(spec.orientation, .landscape)
            XCTAssertEqual(spec.refreshRate, 120.0)
            XCTAssertGreaterThanOrEqual(spec.logicalWidth, 526)
            XCTAssertGreaterThanOrEqual(spec.logicalHeight, 526)
            XCTAssertGreaterThan(spec.logicalHeight, lastLandscapeHeight)
            lastLandscapeHeight = spec.logicalHeight

            let actualAspect = Double(spec.logicalWidth) / Double(spec.logicalHeight)
            XCTAssertLessThan(abs(actualAspect - landscapeAspect), 0.005)
        }
    }

    func testInputInjectorClampingNeverLeavesVirtualDisplayBounds() {
        let virtualBounds = CGRect(x: -526.0, y: 45.0, width: 526.0, height: 1068.0)

        let farLeftTop = InputInjector.clampToDisplayBounds(localX: -9999, localY: -9999, displayBounds: virtualBounds)
        XCTAssertNotNil(farLeftTop)
        XCTAssertTrue(virtualBounds.contains(farLeftTop!))
        XCTAssertEqual(farLeftTop!.x, -525.5, accuracy: 0.001)
        XCTAssertEqual(farLeftTop!.y, 45.5, accuracy: 0.001)

        let farRightBottom = InputInjector.clampToDisplayBounds(localX: 99999, localY: 99999, displayBounds: virtualBounds)
        XCTAssertNotNil(farRightBottom)
        XCTAssertTrue(virtualBounds.contains(farRightBottom!))
        XCTAssertEqual(farRightBottom!.x, -0.5, accuracy: 0.001)
        XCTAssertEqual(farRightBottom!.y, 45.0 + 1067.5, accuracy: 0.001)

        XCTAssertNil(InputInjector.clampToDisplayBounds(localX: .nan, localY: 10, displayBounds: virtualBounds))
        XCTAssertNil(InputInjector.clampToDisplayBounds(localX: 10, localY: .infinity, displayBounds: virtualBounds))
        XCTAssertNil(InputInjector.clampToDisplayBounds(localX: 10, localY: 10, displayBounds: .zero))

        // When virtualDisplayBoundsProvider returns nil, inject must return false without posting
        let disconnectedInjector = InputInjector(virtualDisplayBoundsProvider: { nil })
        XCTAssertFalse(disconnectedInjector.inject(.tap(button: .left, x: 100, y: 100, modifierFlags: [])))
    }

    func testInputInjectorZeroWaitClickStateComputation() {
        let injector = InputInjector()
        let c1 = injector.computeNextClickState(button: .left, localPoint: CGPoint(x: 100, y: 200), timestamp: 10.0)
        XCTAssertEqual(c1, 1)

        // Rapid second tap within 0.2s and 4pt -> double click (2)
        let c2 = injector.computeNextClickState(button: .left, localPoint: CGPoint(x: 103, y: 202), timestamp: 10.2)
        XCTAssertEqual(c2, 2)

        // Rapid third tap -> triple click (3)
        let c3 = injector.computeNextClickState(button: .left, localPoint: CGPoint(x: 102, y: 201), timestamp: 10.35)
        XCTAssertEqual(c3, 3)

        // Far away tap -> resets to single click (1)
        let cFar = injector.computeNextClickState(button: .left, localPoint: CGPoint(x: 200, y: 201), timestamp: 10.45)
        XCTAssertEqual(cFar, 1)

        // Slow second tap (> 0.45s) -> single click (1)
        let cSlow = injector.computeNextClickState(button: .left, localPoint: CGPoint(x: 200, y: 201), timestamp: 11.2)
        XCTAssertEqual(cSlow, 1)
    }

    func testPowerAssertionLifecycle() {
        let power = PowerAssertionManager()
        XCTAssertFalse(power.hasActiveAssertion)
        power.acquireAssertion(reason: "Koala XCTest")
        XCTAssertTrue(power.hasActiveAssertion)
        power.releaseAssertion()
        XCTAssertFalse(power.hasActiveAssertion)
    }

    func testServerPreservesUpdatedQualityPresetAcrossViewportRebuilds() throws {
        final class MockServerTransportChannel: MessageTransportChannel {
            let remoteDescription = "mock-client"
            var onMessage: ((ProtocolMessage) -> Void)?
            var onDisconnect: ((Error?) -> Void)?
            private(set) var sentMessages: [ProtocolMessage] = []
            private(set) var didStart = false
            private(set) var didClose = false

            func start() {
                didStart = true
            }

            func send(_ message: ProtocolMessage, completion: ((Error?) -> Void)?) {
                sentMessages.append(message)
                completion?(nil)
            }

            func close() {
                didClose = true
            }
        }

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("KoalaMacTests.\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let server = MacStreamServer(options: MacServerOptions(dataDirectoryPath: tempDir.path))
        var rebuildRecords: [(viewport: ViewportConfigurationPayload, preset: VideoQualityPreset, codec: VideoCodecKind)] = []
        server.displayStreamRebuildHookForTesting = { viewport, preset, codec in
            rebuildRecords.append((viewport, preset, codec))
        }

        let masterSecret = try PairingCrypto.generateRandomBytes(count: 32)
        let channel = MockServerTransportChannel()
        server.attachTestChannel(channel, masterSecret: masterSecret)
        XCTAssertTrue(channel.didStart)

        let initialViewport = ViewportConfigurationPayload(
            availableWidthPoints: 440,
            availableHeightPoints: 894,
            screenScale: 3.0,
            orientation: .portrait,
            displaySizeTier: .largeText,
            preferredRefreshRate: 60.0
        )
        let hello = HelloPayload(
            deviceModel: "iPhone-Test",
            screenWidthPoints: 440,
            screenHeightPoints: 956,
            screenScale: 3.0,
            safeAreaInsets: SafeAreaInsetsPayload(top: 59, bottom: 34, left: 0, right: 0),
            viewport: initialViewport,
            qualityPreset: .automatic,
            supportsHEVC: true
        )

        // Complete mutual HMAC authentication
        channel.onMessage?(.hello(hello))
        guard case .authenticationChallenge(let challenge) = channel.sentMessages.last else {
            return XCTFail("服务端应返回认证挑战")
        }
        let clientNonce = try PairingCrypto.generateRandomBytes(count: 32)
        let response = try PairingCrypto.makeClientAuthenticationResponse(
            masterSecret: masterSecret,
            protocolVersion: hello.protocolVersion,
            serverNonce: challenge.serverNonce,
            clientNonce: clientNonce
        )
        channel.onMessage?(response)
        server.flushSessionSetupQueueForTesting()

        XCTAssertEqual(server.activeSessionQualityPresetForTesting(), .automatic)
        XCTAssertEqual(rebuildRecords.count, 1)
        XCTAssertEqual(rebuildRecords[0].preset, .automatic)

        // 1. Switch quality preset to crispText, then trigger a viewport change (landscape)
        channel.onMessage?(.updateQualityPreset(.crispText))
        XCTAssertEqual(server.activeSessionQualityPresetForTesting(), .crispText)

        let landscapeViewport = ViewportConfigurationPayload(
            availableWidthPoints: 832,
            availableHeightPoints: 440,
            screenScale: 3.0,
            orientation: .landscape,
            displaySizeTier: .standard,
            preferredRefreshRate: 120.0
        )
        channel.onMessage?(.updateViewport(landscapeViewport))
        server.flushSessionSetupQueueForTesting()

        XCTAssertEqual(rebuildRecords.count, 2)
        XCTAssertEqual(rebuildRecords[1].viewport, landscapeViewport)
        XCTAssertEqual(rebuildRecords[1].preset, .crispText, "视口变化重建显示器后必须沿用更新后的画质档位，不能回退到 hello 里的初始档位")

        let landscapeSpec = VirtualDisplayManager.computeDisplaySpec(for: landscapeViewport)
        let rebuiltCrispParams = ScreenCaptureAndEncoder.targetParameters(
            preset: rebuildRecords[1].preset,
            pixelWidth: Int(landscapeSpec.pixelWidth),
            pixelHeight: Int(landscapeSpec.pixelHeight),
            maxFPS: Int(landscapeSpec.refreshRate.rounded())
        )
        let expectedCrispParams = ScreenCaptureAndEncoder.targetParameters(
            preset: .crispText,
            pixelWidth: Int(landscapeSpec.pixelWidth),
            pixelHeight: Int(landscapeSpec.pixelHeight),
            maxFPS: Int(landscapeSpec.refreshRate.rounded())
        )
        let staleAutomaticParams = ScreenCaptureAndEncoder.targetParameters(
            preset: .automatic,
            pixelWidth: Int(landscapeSpec.pixelWidth),
            pixelHeight: Int(landscapeSpec.pixelHeight),
            maxFPS: Int(landscapeSpec.refreshRate.rounded())
        )
        XCTAssertEqual(rebuiltCrispParams.motionBps, expectedCrispParams.motionBps)
        XCTAssertEqual(rebuiltCrispParams.refinementBps, expectedCrispParams.refinementBps)
        XCTAssertEqual(rebuiltCrispParams.fps, expectedCrispParams.fps)
        XCTAssertNotEqual(rebuiltCrispParams.motionBps, staleAutomaticParams.motionBps)
        XCTAssertNotEqual(rebuiltCrispParams.fps, staleAutomaticParams.fps)

        // 2. Switch quality preset to dataSaver, then trigger a displaySizeTier change
        channel.onMessage?(.updateQualityPreset(.dataSaver))
        XCTAssertEqual(server.activeSessionQualityPresetForTesting(), .dataSaver)

        let moreSpaceViewport = ViewportConfigurationPayload(
            availableWidthPoints: 440,
            availableHeightPoints: 894,
            screenScale: 3.0,
            orientation: .portrait,
            displaySizeTier: .moreSpace,
            preferredRefreshRate: 120.0
        )
        channel.onMessage?(.updateViewport(moreSpaceViewport))
        server.flushSessionSetupQueueForTesting()

        XCTAssertEqual(rebuildRecords.count, 3)
        XCTAssertEqual(rebuildRecords[2].viewport, moreSpaceViewport)
        XCTAssertEqual(rebuildRecords[2].preset, .dataSaver)

        let moreSpaceSpec = VirtualDisplayManager.computeDisplaySpec(for: moreSpaceViewport)
        let rebuiltDataSaverParams = ScreenCaptureAndEncoder.targetParameters(
            preset: rebuildRecords[2].preset,
            pixelWidth: Int(moreSpaceSpec.pixelWidth),
            pixelHeight: Int(moreSpaceSpec.pixelHeight),
            maxFPS: Int(moreSpaceSpec.refreshRate.rounded())
        )
        let expectedDataSaverParams = ScreenCaptureAndEncoder.targetParameters(
            preset: .dataSaver,
            pixelWidth: Int(moreSpaceSpec.pixelWidth),
            pixelHeight: Int(moreSpaceSpec.pixelHeight),
            maxFPS: Int(moreSpaceSpec.refreshRate.rounded())
        )
        XCTAssertEqual(rebuiltDataSaverParams.motionBps, expectedDataSaverParams.motionBps)
        XCTAssertEqual(rebuiltDataSaverParams.refinementBps, expectedDataSaverParams.refinementBps)
        XCTAssertEqual(rebuiltDataSaverParams.fps, 30)

        // Clean disconnect with hook active
        channel.onDisconnect?(nil)
    }

    // MARK: - T12 Modifier Key Balancing & Explicit CGEvent Flags Tests

    func testKeyPressEventSequenceBalancesModifiersAndEndsWithEmptyFlags() {
        func assertModifierPairsAndFinalEmpty(
            _ events: [SynthesizedKeyboardEvent],
            expectedModifierPressOrder: [CGKeyCode],
            file: StaticString = #filePath,
            line: UInt = #line
        ) {
            guard let last = events.last else {
                XCTFail("Event sequence must not be empty", file: file, line: line)
                return
            }
            XCTAssertTrue(last.flags.isEmpty, "Final event flags must be empty", file: file, line: line)

            let keyDownIndex = events.firstIndex { $0.kind == .keyDown }
            let keyUpIndex = events.firstIndex { $0.kind == .keyUp }
            XCTAssertNotNil(keyDownIndex, file: file, line: line)
            XCTAssertNotNil(keyUpIndex, file: file, line: line)
            guard let downIdx = keyDownIndex, let upIdx = keyUpIndex else { return }
            XCTAssertEqual(upIdx, downIdx + 1, "Primary keyUp must immediately follow keyDown", file: file, line: line)

            let preEvents = Array(events[..<downIdx])
            let postEvents = Array(events[(upIdx + 1)...])
            XCTAssertTrue(preEvents.allSatisfy { $0.kind == .flagsChanged }, file: file, line: line)
            XCTAssertTrue(postEvents.allSatisfy { $0.kind == .flagsChanged }, file: file, line: line)
            XCTAssertEqual(preEvents.map(\.keyCode), expectedModifierPressOrder, file: file, line: line)
            XCTAssertEqual(postEvents.map(\.keyCode), expectedModifierPressOrder.reversed(), file: file, line: line)
        }

        // 1. No modifiers (regular key: Return = 36)
        let plainEvents = InputInjector.buildKeyPressEventSequence(keyCode: 36, modifiers: [])
        XCTAssertEqual(plainEvents, [
            SynthesizedKeyboardEvent(kind: .keyDown, keyCode: 36, flags: []),
            SynthesizedKeyboardEvent(kind: .keyUp, keyCode: 36, flags: [])
        ])
        assertModifierPairsAndFinalEmpty(plainEvents, expectedModifierPressOrder: [])

        // 2. Single Command (⌘C: keyCode 8)
        let cmdEvents = InputInjector.buildKeyPressEventSequence(keyCode: 8, modifiers: [.command])
        XCTAssertEqual(cmdEvents, [
            SynthesizedKeyboardEvent(kind: .flagsChanged, keyCode: 55, flags: [.maskCommand]),
            SynthesizedKeyboardEvent(kind: .keyDown, keyCode: 8, flags: [.maskCommand]),
            SynthesizedKeyboardEvent(kind: .keyUp, keyCode: 8, flags: [.maskCommand]),
            SynthesizedKeyboardEvent(kind: .flagsChanged, keyCode: 55, flags: [])
        ])
        assertModifierPairsAndFinalEmpty(cmdEvents, expectedModifierPressOrder: [55])

        // 3. Shift + Command (⇧⌘Z: keyCode 6)
        let shiftCmdEvents = InputInjector.buildKeyPressEventSequence(keyCode: 6, modifiers: [.shift, .command])
        XCTAssertEqual(shiftCmdEvents, [
            SynthesizedKeyboardEvent(kind: .flagsChanged, keyCode: 56, flags: [.maskShift]),
            SynthesizedKeyboardEvent(kind: .flagsChanged, keyCode: 55, flags: [.maskShift, .maskCommand]),
            SynthesizedKeyboardEvent(kind: .keyDown, keyCode: 6, flags: [.maskShift, .maskCommand]),
            SynthesizedKeyboardEvent(kind: .keyUp, keyCode: 6, flags: [.maskShift, .maskCommand]),
            SynthesizedKeyboardEvent(kind: .flagsChanged, keyCode: 55, flags: [.maskShift]),
            SynthesizedKeyboardEvent(kind: .flagsChanged, keyCode: 56, flags: [])
        ])
        assertModifierPairsAndFinalEmpty(shiftCmdEvents, expectedModifierPressOrder: [56, 55])

        // 4. Arrow key with Command (⌘←: keyCode 123)
        let cmdLeftArrow = InputInjector.buildKeyPressEventSequence(keyCode: 123, modifiers: [.command])
        XCTAssertEqual(cmdLeftArrow, [
            SynthesizedKeyboardEvent(kind: .flagsChanged, keyCode: 55, flags: [.maskCommand]),
            SynthesizedKeyboardEvent(
                kind: .keyDown,
                keyCode: 123,
                flags: [.maskCommand, .maskNumericPad, .maskSecondaryFn]
            ),
            SynthesizedKeyboardEvent(
                kind: .keyUp,
                keyCode: 123,
                flags: [.maskCommand, .maskNumericPad, .maskSecondaryFn]
            ),
            SynthesizedKeyboardEvent(kind: .flagsChanged, keyCode: 55, flags: [])
        ])
        assertModifierPairsAndFinalEmpty(cmdLeftArrow, expectedModifierPressOrder: [55])

        // 5. All four modifiers (⌃⌥⇧⌘ + A: keyCode 0)
        let allFourEvents = InputInjector.buildKeyPressEventSequence(
            keyCode: 0,
            modifiers: [.control, .option, .shift, .command]
        )
        XCTAssertEqual(allFourEvents, [
            SynthesizedKeyboardEvent(kind: .flagsChanged, keyCode: 59, flags: [.maskControl]),
            SynthesizedKeyboardEvent(kind: .flagsChanged, keyCode: 58, flags: [.maskControl, .maskAlternate]),
            SynthesizedKeyboardEvent(
                kind: .flagsChanged,
                keyCode: 56,
                flags: [.maskControl, .maskAlternate, .maskShift]
            ),
            SynthesizedKeyboardEvent(
                kind: .flagsChanged,
                keyCode: 55,
                flags: [.maskControl, .maskAlternate, .maskShift, .maskCommand]
            ),
            SynthesizedKeyboardEvent(
                kind: .keyDown,
                keyCode: 0,
                flags: [.maskControl, .maskAlternate, .maskShift, .maskCommand]
            ),
            SynthesizedKeyboardEvent(
                kind: .keyUp,
                keyCode: 0,
                flags: [.maskControl, .maskAlternate, .maskShift, .maskCommand]
            ),
            SynthesizedKeyboardEvent(
                kind: .flagsChanged,
                keyCode: 55,
                flags: [.maskControl, .maskAlternate, .maskShift]
            ),
            SynthesizedKeyboardEvent(kind: .flagsChanged, keyCode: 56, flags: [.maskControl, .maskAlternate]),
            SynthesizedKeyboardEvent(kind: .flagsChanged, keyCode: 58, flags: [.maskControl]),
            SynthesizedKeyboardEvent(kind: .flagsChanged, keyCode: 59, flags: [])
        ])
        assertModifierPairsAndFinalEmpty(allFourEvents, expectedModifierPressOrder: [59, 58, 56, 55])

        // 6. Bare arrow key clears NumericPad + SecondaryFn via trailing empty flagsChanged
        let bareDownArrow = InputInjector.buildKeyPressEventSequence(keyCode: 125, modifiers: [])
        XCTAssertEqual(bareDownArrow, [
            SynthesizedKeyboardEvent(kind: .keyDown, keyCode: 125, flags: [.maskNumericPad, .maskSecondaryFn]),
            SynthesizedKeyboardEvent(kind: .keyUp, keyCode: 125, flags: [.maskNumericPad, .maskSecondaryFn]),
            SynthesizedKeyboardEvent(kind: .flagsChanged, keyCode: 0, flags: [])
        ])
        XCTAssertTrue(bareDownArrow.last?.flags.isEmpty == true)
    }

    func testInputInjectorUnicodeScrollMouseAndReleaseSafetyNetExplicitFlags() {
        XCTAssertEqual(InputInjector.eventSourceStateID, .privateState)

        let modifierMask: CGEventFlags = [
            .maskCommand,
            .maskShift,
            .maskAlternate,
            .maskControl,
            .maskNumericPad,
            .maskSecondaryFn
        ]
        let virtualBounds = CGRect(x: -604, y: 0, width: 604, height: 1220)
        var captured: [CGEvent] = []
        let injector = InputInjector(
            virtualDisplayBoundsProvider: { virtualBounds },
            eventPoster: { event in
                captured.append(event)
            }
        )

        // 1. Unicode text events must carry empty modifier flags
        XCTAssertTrue(injector.inject(.unicodeText("z")))
        XCTAssertEqual(captured.count, 2)
        XCTAssertEqual(captured[0].type, .keyDown)
        XCTAssertEqual(captured[1].type, .keyUp)
        for event in captured {
            XCTAssertTrue(event.flags.intersection(modifierMask).isEmpty, "Unicode text event must not inherit modifiers")
        }

        // 2. Scroll events (including reposition mouseMoved + began + changed) must carry empty modifier flags
        captured.removeAll()
        XCTAssertTrue(injector.inject(.scroll(
            x: 120,
            y: 240,
            deltaX: 0,
            deltaY: -45,
            phase: .began,
            momentumPhase: .none
        )))
        XCTAssertEqual(captured.count, 3)
        XCTAssertEqual(captured[0].type, .mouseMoved)
        XCTAssertEqual(captured[1].type, .scrollWheel)
        XCTAssertEqual(captured[2].type, .scrollWheel)
        for event in captured {
            XCTAssertTrue(event.flags.intersection(modifierMask).isEmpty, "Scroll events must not inherit modifiers")
        }

        // 3. Unmodified mouse move / tap / drag must carry empty modifier flags
        captured.removeAll()
        XCTAssertTrue(injector.inject(.pointerMove(x: 140, y: 260, modifierFlags: [])))
        XCTAssertTrue(injector.inject(.tap(button: .left, x: 140, y: 260, modifierFlags: [])))
        XCTAssertTrue(injector.inject(.mouseDown(button: .left, x: 140, y: 260, modifierFlags: [])))
        XCTAssertTrue(injector.inject(.mouseDragged(button: .left, x: 160, y: 280, modifierFlags: [])))
        XCTAssertTrue(injector.inject(.mouseUp(button: .left, x: 160, y: 280, modifierFlags: [])))
        XCTAssertEqual(captured.count, 7)
        for event in captured {
            XCTAssertTrue(event.flags.intersection(modifierMask).isEmpty, "Unmodified mouse events must have empty flags")
        }

        // 4. Safety net is a no-op when session has never posted modifiers
        captured.removeAll()
        XCTAssertFalse(injector.releaseModifiersIfNeeded())
        XCTAssertTrue(captured.isEmpty)

        // 5. Modified arrow key emits paired flagsChanged CGEvent objects ending in empty flags
        captured.removeAll()
        XCTAssertTrue(injector.inject(.specialKey(key: .leftArrow, modifierFlags: [.command])))
        XCTAssertEqual(captured.count, 4)
        XCTAssertEqual(captured[0].type, .flagsChanged)
        XCTAssertEqual(captured[0].getIntegerValueField(.keyboardEventKeycode), 55)
        XCTAssertEqual(captured[0].flags.intersection(modifierMask), [.maskCommand])
        XCTAssertEqual(captured[1].type, .keyDown)
        XCTAssertEqual(captured[1].getIntegerValueField(.keyboardEventKeycode), 123)
        XCTAssertEqual(captured[1].flags.intersection(modifierMask), [.maskCommand, .maskNumericPad, .maskSecondaryFn])
        XCTAssertEqual(captured[2].type, .keyUp)
        XCTAssertEqual(captured[2].getIntegerValueField(.keyboardEventKeycode), 123)
        XCTAssertEqual(captured[2].flags.intersection(modifierMask), [.maskCommand, .maskNumericPad, .maskSecondaryFn])
        XCTAssertEqual(captured[3].type, .flagsChanged)
        XCTAssertEqual(captured[3].getIntegerValueField(.keyboardEventKeycode), 55)
        XCTAssertTrue(captured[3].flags.intersection(modifierMask).isEmpty)

        // 6. Safety net releases all modifiers once on disconnect / shutdown and resets state
        captured.removeAll()
        XCTAssertTrue(injector.releaseModifiersIfNeeded())
        XCTAssertEqual(captured.count, 4)
        XCTAssertEqual(captured.map(\.type), [.flagsChanged, .flagsChanged, .flagsChanged, .flagsChanged])
        XCTAssertEqual(captured.map { $0.getIntegerValueField(.keyboardEventKeycode) }, [55, 56, 58, 59])
        for event in captured {
            XCTAssertTrue(event.flags.intersection(modifierMask).isEmpty)
        }
        captured.removeAll()
        XCTAssertFalse(injector.releaseModifiersIfNeeded())
        XCTAssertTrue(captured.isEmpty)
    }

    // MARK: - T13 Wide Fixed-Min-Width Widening, Test-Window Flag & Size-First Window Restore Tests

    func testVirtualDisplayWideningPreservesAspectThenRelaxesAtCapAndFeedbackMatchesReality() {
        let portraitStandard = ViewportConfigurationPayload(
            availableWidthPoints: 440,
            availableHeightPoints: 894,
            screenScale: 3.0,
            orientation: .portrait,
            displaySizeTier: .standard,
            preferredRefreshRate: 120.0
        )
        let portraitLargeText = ViewportConfigurationPayload(
            availableWidthPoints: 440,
            availableHeightPoints: 894,
            screenScale: 3.0,
            orientation: .portrait,
            displaySizeTier: .largeText,
            preferredRefreshRate: 60.0
        )
        let landscapeStandard = ViewportConfigurationPayload(
            availableWidthPoints: 832,
            availableHeightPoints: 440,
            screenScale: 3.0,
            orientation: .landscape,
            displaySizeTier: .standard,
            preferredRefreshRate: 120.0
        )
        let portraitAspect = 440.0 / 894.0
        let landscapeAspect = 832.0 / 440.0

        // 1. Normal path & minimumLogicalWidth <= base width: unchanged
        let baseSpec = VirtualDisplayManager.computeDisplaySpec(for: portraitStandard, minimumLogicalWidth: 0)
        let fittingSpec = VirtualDisplayManager.computeDisplaySpec(for: portraitStandard, minimumLogicalWidth: 500)
        XCTAssertEqual(baseSpec, fittingSpec)

        // 2. Proportional widening within 1420pt long-edge cap preserves phone aspect ratio (<1% diff)
        let electronSpec = VirtualDisplayManager.computeDisplaySpec(for: portraitLargeText, minimumLogicalWidth: 550)
        XCTAssertEqual(electronSpec.logicalWidth, 550)
        XCTAssertLessThanOrEqual(electronSpec.pixelWidth, VirtualDisplayManager.maximumFramebufferEdgePixels)
        XCTAssertLessThanOrEqual(electronSpec.pixelHeight, VirtualDisplayManager.maximumFramebufferEdgePixels)
        let electronAspect = Double(electronSpec.logicalWidth) / Double(electronSpec.logicalHeight)
        XCTAssertLessThan(abs(electronAspect - portraitAspect) / max(electronAspect, portraitAspect), 0.01)

        // 3. System Settings (740pt) in portrait standard: hits 1420pt height cap, relaxes aspect ratio to 740x1420
        let settingsSpec = VirtualDisplayManager.computeDisplaySpec(for: portraitStandard, minimumLogicalWidth: 740)
        XCTAssertEqual(settingsSpec.logicalWidth, 740)
        XCTAssertEqual(settingsSpec.logicalHeight, 1420)
        XCTAssertEqual(settingsSpec.pixelWidth, 1480)
        XCTAssertEqual(settingsSpec.pixelHeight, 2840)
        XCTAssertEqual(settingsSpec.orientation, .portrait)

        // 4. 900pt and fractional 741.2pt windows round up to even logical width within 2840px cap
        let wide900Spec = VirtualDisplayManager.computeDisplaySpec(for: portraitStandard, minimumLogicalWidth: 900)
        XCTAssertEqual(wide900Spec.logicalWidth, 900)
        XCTAssertEqual(wide900Spec.logicalHeight, 1420)
        let fractionalSpec = VirtualDisplayManager.computeDisplaySpec(for: portraitStandard, minimumLogicalWidth: 741.2)
        XCTAssertEqual(fractionalSpec.logicalWidth, 742)
        XCTAssertEqual(fractionalSpec.logicalHeight, 1420)

        // 5. Window wider than 1420pt hard ceiling caps at 1420x1420 (2840x2840 px)
        let ultraWideSpec = VirtualDisplayManager.computeDisplaySpec(for: portraitStandard, minimumLogicalWidth: 1500)
        XCTAssertEqual(ultraWideSpec.logicalWidth, 1420)
        XCTAssertEqual(ultraWideSpec.logicalHeight, 1420)
        XCTAssertEqual(ultraWideSpec.pixelWidth, VirtualDisplayManager.maximumFramebufferEdgePixels)
        XCTAssertEqual(ultraWideSpec.pixelHeight, VirtualDisplayManager.maximumFramebufferEdgePixels)

        // 6. Landscape widening stays proportional up to 1420pt width cap and never exceeds 2840px
        let landscape1300 = VirtualDisplayManager.computeDisplaySpec(for: landscapeStandard, minimumLogicalWidth: 1300)
        XCTAssertEqual(landscape1300.logicalWidth, 1300)
        let landscape1300Aspect = Double(landscape1300.logicalWidth) / Double(landscape1300.logicalHeight)
        XCTAssertLessThan(abs(landscape1300Aspect - landscapeAspect) / max(landscape1300Aspect, landscapeAspect), 0.01)

        let landscape1500 = VirtualDisplayManager.computeDisplaySpec(for: landscapeStandard, minimumLogicalWidth: 1500)
        XCTAssertEqual(landscape1500.logicalWidth, 1420)
        XCTAssertLessThanOrEqual(landscape1500.pixelWidth, VirtualDisplayManager.maximumFramebufferEdgePixels)
        XCTAssertLessThanOrEqual(landscape1500.pixelHeight, VirtualDisplayManager.maximumFramebufferEdgePixels)

        // 7. Toast feedback copy matches actual outcome
        XCTAssertEqual(
            MacStreamServer.wideningFeedbackReason(requiredMinimumWidth: 740, finalDisplayWidth: 740, didWiden: true)?.chineseText,
            "这个窗口最窄 740 pt，手机屏已放宽到 740 pt 以完整显示"
        )
        XCTAssertEqual(
            MacStreamServer.wideningFeedbackReason(requiredMinimumWidth: 1500, finalDisplayWidth: 1420, didWiden: true)?.chineseText,
            "这个窗口最窄 1500 pt，手机屏已放宽到上限 1420 pt，右侧仍超出约 80 pt"
        )
        XCTAssertEqual(
            MacStreamServer.wideningFeedbackReason(requiredMinimumWidth: 1600, finalDisplayWidth: 1420, didWiden: false)?.chineseText,
            "这个窗口最窄 1600 pt，手机屏已达上限 1420 pt，右侧仍超出约 180 pt"
        )
        XCTAssertNil(
            MacStreamServer.wideningFeedbackReason(requiredMinimumWidth: 500, finalDisplayWidth: 604, didWiden: false)
        )
    }

    func testServeArgumentsParsingTestWindowMinWidthAndFrameConstraint() throws {
        // 1. Omitted -> nil, behavior unchanged
        let defaultResult = try MacServerOptions.parseServeArguments(["--test-window"])
        guard case .options(let defaultOptions) = defaultResult else {
            return XCTFail("预期解析出 MacServerOptions")
        }
        XCTAssertTrue(defaultOptions.enableTestWindow)
        XCTAssertNil(defaultOptions.testWindowMinimumWidth)

        // 2. Valid integer & decimal widths
        let parsed740 = try MacServerOptions.parseServeArguments([
            "--test-window", "--test-window-min-width", "740", "--lan", "--port", "47812"
        ])
        guard case .options(let options740) = parsed740 else {
            return XCTFail("预期解析出 MacServerOptions")
        }
        XCTAssertTrue(options740.enableTestWindow)
        XCTAssertEqual(options740.testWindowMinimumWidth, 740.0)
        XCTAssertTrue(options740.allowLAN)
        XCTAssertEqual(options740.port, 47812)

        let parsed900 = try MacServerOptions.parseServeArguments(["--test-window", "--test-window-min-width", "900.5"])
        guard case .options(let options900) = parsed900 else {
            return XCTFail("预期解析出 MacServerOptions")
        }
        XCTAssertEqual(options900.testWindowMinimumWidth, 900.5)

        // 3. Missing / invalid values throw clear parse errors
        XCTAssertThrowsError(try MacServerOptions.parseServeArguments(["--test-window", "--test-window-min-width"])) { error in
            XCTAssertEqual(error as? MacServerOptions.ServeArgumentsParseError, .missingValue("--test-window-min-width"))
        }
        for badValue in ["0", "-100", "abc", "nan", "inf"] {
            XCTAssertThrowsError(
                try MacServerOptions.parseServeArguments(["--test-window", "--test-window-min-width", badValue])
            ) { error in
                XCTAssertEqual(
                    error as? MacServerOptions.ServeArgumentsParseError,
                    .invalidValue(flag: "--test-window-min-width", value: badValue)
                )
            }
        }

        // 4. TestPatternWindowController frame constraint & NSWindow contentMinSize (offscreen, never shown)
        let narrowVirtualFrame = NSRect(x: -604, y: 210, width: 604, height: 1200)
        XCTAssertEqual(
            TestPatternWindowController.constrainedWindowFrame(for: narrowVirtualFrame, minimumContentWidth: nil),
            narrowVirtualFrame
        )
        let widenedFrame = TestPatternWindowController.constrainedWindowFrame(
            for: narrowVirtualFrame,
            minimumContentWidth: 740
        )
        XCTAssertEqual(widenedFrame.origin, narrowVirtualFrame.origin, "必须贴紧手机屏左上角，不能向左移到负坐标")
        XCTAssertEqual(widenedFrame.width, 740)
        XCTAssertEqual(widenedFrame.height, narrowVirtualFrame.height)

        let wideVirtualFrame = NSRect(x: -900, y: 210, width: 900, height: 1200)
        XCTAssertEqual(
            TestPatternWindowController.constrainedWindowFrame(for: wideVirtualFrame, minimumContentWidth: 740),
            wideVirtualFrame
        )

        let checkWindowOnMain = {
            let win = NSWindow(
                contentRect: widenedFrame,
                styleMask: [.titled, .resizable],
                backing: .buffered,
                defer: true
            )
            let originalMinSize = win.contentMinSize
            TestPatternWindowController.applyMinimumContentWidth(nil, to: win)
            XCTAssertEqual(win.contentMinSize, originalMinSize)

            TestPatternWindowController.applyMinimumContentWidth(740, to: win)
            XCTAssertEqual(win.contentMinSize.width, 740, accuracy: 0.01)
            XCTAssertGreaterThanOrEqual(win.frame.width, 740)
        }
        if Thread.isMainThread { checkWindowOnMain() } else { DispatchQueue.main.sync(execute: checkWindowOnMain) }
    }

    func testWindowRestoreSetsSizeBeforePositionRetriesOnceAndLogsMismatch() {
        let target = CGRect(x: 1709, y: 618, width: 740, height: 625)

        // 1. First-attempt success: simulates System Settings returning from a tall portrait virtual display
        //    (740x1390) to a 1440pt-tall main screen. Setting position BEFORE shrinking height would trigger
        //    WindowServer clamping to y=30, whereas size-first lands cleanly at (1709, 618, 740x625).
        var callLog: [String] = []
        var simulatedFrame = CGRect(x: -740, y: 30, width: 740, height: 1390)
        var emittedLogs: [String] = []
        let firstTryOps = WindowFrameOperations(
            readFrame: {
                callLog.append("readFrame")
                return simulatedFrame
            },
            setSize: { size in
                callLog.append("setSize")
                simulatedFrame.size = size
                return true
            },
            setPosition: { origin in
                callLog.append("setPosition")
                // Mimic WindowServer clamping when still taller than target y + height > 1440
                if origin.y + simulatedFrame.height > 1440 {
                    simulatedFrame.origin = CGPoint(x: 910, y: 30)
                    simulatedFrame.size.height = 1319
                } else {
                    simulatedFrame.origin = origin
                }
                return true
            },
            sleep: { _ in callLog.append("sleep") }
        )

        let firstResult = WindowAndApplicationManager.restoreWindowFrame(
            windowIdentifier: 4201,
            windowTitle: "系统设置",
            targetRect: target,
            operations: firstTryOps,
            retryDelay: 0.01,
            logSink: { emittedLogs.append($0) }
        )
        XCTAssertEqual(callLog, ["setSize", "setPosition", "readFrame"])
        XCTAssertTrue(firstResult.succeeded)
        XCTAssertTrue(firstResult.matchedExactly)
        XCTAssertEqual(firstResult.attempts, 1)
        XCTAssertEqual(firstResult.actualFrame, target)
        XCTAssertNil(firstResult.failureLogMessage)
        XCTAssertTrue(emittedLogs.isEmpty)

        // 2. First attempt mismatches -> retries once (still size-first then position) -> second attempt matches
        callLog.removeAll()
        emittedLogs.removeAll()
        var retryReadCount = 0
        let retrySuccessOps = WindowFrameOperations(
            readFrame: {
                callLog.append("readFrame")
                retryReadCount += 1
                if retryReadCount == 1 {
                    return CGRect(x: 1709, y: 618, width: 604, height: 625)
                }
                return target
            },
            setSize: { _ in
                callLog.append("setSize")
                return true
            },
            setPosition: { _ in
                callLog.append("setPosition")
                return true
            },
            sleep: { _ in callLog.append("sleep") }
        )

        let retryResult = WindowAndApplicationManager.restoreWindowFrame(
            windowIdentifier: 4202,
            windowTitle: "访达",
            targetRect: target,
            operations: retrySuccessOps,
            retryDelay: 0.01,
            logSink: { emittedLogs.append($0) }
        )
        XCTAssertEqual(
            callLog,
            ["setSize", "setPosition", "readFrame", "sleep", "setSize", "setPosition", "readFrame"]
        )
        XCTAssertTrue(retryResult.succeeded)
        XCTAssertTrue(retryResult.matchedExactly)
        XCTAssertEqual(retryResult.attempts, 2)
        XCTAssertEqual(retryResult.actualFrame, target)
        XCTAssertNil(retryResult.failureLogMessage)
        XCTAssertTrue(emittedLogs.isEmpty)

        // 3. Both attempts mismatch -> stops after 1 retry and logs window, expected frame, and actual frame
        callLog.removeAll()
        emittedLogs.removeAll()
        let stuckFrame = CGRect(x: 910, y: 30, width: 740, height: 1319)
        let mismatchOps = WindowFrameOperations(
            readFrame: {
                callLog.append("readFrame")
                return stuckFrame
            },
            setSize: { _ in
                callLog.append("setSize")
                return true
            },
            setPosition: { _ in
                callLog.append("setPosition")
                return true
            },
            sleep: { _ in callLog.append("sleep") }
        )

        let mismatchResult = WindowAndApplicationManager.restoreWindowFrame(
            windowIdentifier: 4203,
            windowTitle: "系统设置",
            targetRect: target,
            operations: mismatchOps,
            retryDelay: 0.01,
            logSink: { emittedLogs.append($0) }
        )
        XCTAssertEqual(
            callLog,
            ["setSize", "setPosition", "readFrame", "sleep", "setSize", "setPosition", "readFrame"]
        )
        XCTAssertFalse(mismatchResult.matchedExactly)
        XCTAssertEqual(mismatchResult.attempts, 2)
        XCTAssertEqual(mismatchResult.expectedFrame, target)
        XCTAssertEqual(mismatchResult.actualFrame, stuckFrame)
        XCTAssertEqual(emittedLogs.count, 1)
        let logLine = emittedLogs[0]
        XCTAssertEqual(mismatchResult.failureLogMessage, logLine)
        XCTAssertTrue(logLine.contains("系统设置"), "日志应包含窗口标题")
        XCTAssertTrue(logLine.contains("id=4203"), "日志应包含窗口编号")
        XCTAssertTrue(logLine.contains("(x=1709, y=618, w=740, h=625)"), "日志应包含预期位置尺寸")
        XCTAssertTrue(logLine.contains("(x=910, y=30, w=740, h=1319)"), "日志应包含实际位置尺寸")
    }

    // MARK: - T13b CGWindowList-Lag Guard & Test-Window Startup Auto-Widen Tests

    func testEvacuateLingeringWindowsSkipsPass1HandledAndStaleCGWindowListWhileMovingGenuineLingeringWindow() {
        let virtualBounds = CGRect(x: -740, y: 0, width: 740, height: 1420)
        let ownPID: Int32 = 9001

        // Simulate CGWindowListCopyWindowInfo lagging ~100-150ms behind Accessibility updates:
        // - Window 5001 (System Settings) was JUST restored by Pass 1 to (1709, 618, 740, 625),
        //   but CGWindowList still reports stale origin (-740, 30) with updated size 740x625.
        // - Window 5002 (not in Pass 1 handled set) ALSO has stale CGWindowList (-740, 80, 640, 480)
        //   while authoritative AX frame already sits on the main display at (1200, 320, 640, 480).
        // - Window 5003 (Notes) genuinely lingers on the virtual display in both CGWindowList and AX.
        // - Window 5004 belongs to ownPID and must be skipped.
        let staleCandidates: [WindowInformation] = [
            WindowInformation(
                windowIdentifier: 5001,
                ownerProcessIdentifier: 2001,
                applicationName: "System Settings",
                windowTitle: "系统设置",
                frameX: -740,
                frameY: 30,
                frameWidth: 740,
                frameHeight: 625,
                isOnVirtualDisplay: true
            ),
            WindowInformation(
                windowIdentifier: 5002,
                ownerProcessIdentifier: 2002,
                applicationName: "TextEdit",
                windowTitle: "未命名",
                frameX: -740,
                frameY: 80,
                frameWidth: 640,
                frameHeight: 480,
                isOnVirtualDisplay: true
            ),
            WindowInformation(
                windowIdentifier: 5003,
                ownerProcessIdentifier: 2003,
                applicationName: "Notes",
                windowTitle: "备忘录",
                frameX: -740,
                frameY: 120,
                frameWidth: 600,
                frameHeight: 500,
                isOnVirtualDisplay: true
            ),
            WindowInformation(
                windowIdentifier: 5004,
                ownerProcessIdentifier: ownPID,
                applicationName: "koala-mac",
                windowTitle: "Koala 测试窗口",
                frameX: -740,
                frameY: 30,
                frameWidth: 740,
                frameHeight: 1390,
                isOnVirtualDisplay: true
            )
        ]

        var authoritativeFrames: [CGWindowID: CGRect] = [
            5001: CGRect(x: 1709, y: 618, width: 740, height: 625),
            5002: CGRect(x: 1200, y: 320, width: 640, height: 480),
            5003: CGRect(x: -740, y: 120, width: 600, height: 500),
            5004: CGRect(x: -740, y: 30, width: 740, height: 1390)
        ]
        var queriedWindowIDs: [CGWindowID] = []
        var mutatedWindowIDs: [CGWindowID] = []
        var mutationStepsByWindow: [CGWindowID: [String]] = [:]
        var emittedLogs: [String] = []

        let evacuated = WindowAndApplicationManager.evacuateLingeringWindows(
            candidateWindows: staleCandidates,
            virtualBounds: virtualBounds,
            handledWindowIDs: [5001],
            excludedOwnerPID: ownPID,
            restrictMutations: false,
            operationsProvider: { window in
                queriedWindowIDs.append(window.windowIdentifier)
                return WindowFrameOperations(
                    readFrame: { authoritativeFrames[window.windowIdentifier] },
                    setSize: { size in
                        mutatedWindowIDs.append(window.windowIdentifier)
                        mutationStepsByWindow[window.windowIdentifier, default: []].append("setSize")
                        if var frame = authoritativeFrames[window.windowIdentifier] {
                            frame.size = size
                            authoritativeFrames[window.windowIdentifier] = frame
                        }
                        return true
                    },
                    setPosition: { origin in
                        mutatedWindowIDs.append(window.windowIdentifier)
                        mutationStepsByWindow[window.windowIdentifier, default: []].append("setPosition")
                        if var frame = authoritativeFrames[window.windowIdentifier] {
                            frame.origin = origin
                            authoritativeFrames[window.windowIdentifier] = frame
                        }
                        return true
                    },
                    sleep: { _ in }
                )
            },
            targetFrameForSize: { size in
                CGRect(x: 980, y: 470, width: size.width, height: size.height)
            },
            retryDelay: 0,
            logSink: { emittedLogs.append($0) }
        )

        // 1. Pass-1-handled window 5001 is skipped immediately without even querying AX or moving it.
        XCTAssertFalse(queriedWindowIDs.contains(5001), "第一段已处理的窗口不应进入第二段扫描")
        XCTAssertEqual(authoritativeFrames[5001], CGRect(x: 1709, y: 618, width: 740, height: 625))

        // 2. Window 5002 has stale CGWindowList coords on virtual display, but AX shows it on main display -> untouched.
        XCTAssertTrue(queriedWindowIDs.contains(5002))
        XCTAssertFalse(mutatedWindowIDs.contains(5002), "辅助功能读回已在主屏上的窗口不应被误挪")
        XCTAssertEqual(authoritativeFrames[5002], CGRect(x: 1200, y: 320, width: 640, height: 480))

        // 3. Own-process window 5004 is skipped.
        XCTAssertFalse(queriedWindowIDs.contains(5004))

        // 4. Genuinely lingering window 5003 IS evacuated size-first to main center and logs title, ID, old & new frame.
        XCTAssertEqual(evacuated.count, 1)
        XCTAssertEqual(evacuated[0].windowIdentifier, 5003)
        XCTAssertEqual(evacuated[0].windowTitle, "备忘录")
        XCTAssertEqual(evacuated[0].originalFrame, CGRect(x: -740, y: 120, width: 600, height: 500))
        XCTAssertEqual(evacuated[0].newFrame, CGRect(x: 980, y: 470, width: 600, height: 500))
        XCTAssertEqual(authoritativeFrames[5003], CGRect(x: 980, y: 470, width: 600, height: 500))
        XCTAssertEqual(mutationStepsByWindow[5003], ["setSize", "setPosition"])
        XCTAssertEqual(emittedLogs.count, 1)
        XCTAssertEqual(emittedLogs[0], evacuated[0].logMessage)
        XCTAssertTrue(emittedLogs[0].contains("备忘录"))
        XCTAssertTrue(emittedLogs[0].contains("id=5003"))
        XCTAssertTrue(emittedLogs[0].contains("(x=-740, y=120, w=600, h=500)"))
        XCTAssertTrue(emittedLogs[0].contains("(x=980, y=470, w=600, h=500)"))
    }

    func testEvacuateLingeringWindowsSkipsNonstandardOverlayAndMovesOrdinaryWindow() {
        let virtualBounds = CGRect(x: 0, y: 0, width: 526, height: 1048)
        let candidates = [
            WindowInformation(
                windowIdentifier: 5101,
                ownerProcessIdentifier: 2101,
                applicationName: "Cua Driver",
                windowTitle: "全屏覆盖层",
                frameX: 0,
                frameY: 0,
                frameWidth: 526,
                frameHeight: 1048,
                isOnVirtualDisplay: true
            ),
            WindowInformation(
                windowIdentifier: 5102,
                ownerProcessIdentifier: 2102,
                applicationName: "TextEdit",
                windowTitle: "普通文稿",
                frameX: 0,
                frameY: 0,
                frameWidth: 526,
                frameHeight: 1048,
                isOnVirtualDisplay: true
            )
        ]
        var ordinaryFrame = virtualBounds
        var mutatedWindowIdentifiers: [CGWindowID] = []
        var readWindowIdentifiers: [CGWindowID] = []

        let evacuated = WindowAndApplicationManager.evacuateLingeringWindows(
            candidateWindows: candidates,
            virtualBounds: virtualBounds,
            handledWindowIDs: [],
            excludedOwnerPID: 9999,
            restrictMutations: false,
            operationsProvider: { window in
                WindowFrameOperations(
                    readFrame: {
                        readWindowIdentifiers.append(window.windowIdentifier)
                        return window.windowIdentifier == 5102 ? ordinaryFrame : virtualBounds
                    },
                    setSize: { _ in
                        mutatedWindowIdentifiers.append(window.windowIdentifier)
                        return true
                    },
                    setPosition: { origin in
                        mutatedWindowIdentifiers.append(window.windowIdentifier)
                        ordinaryFrame.origin = origin
                        return true
                    },
                    sleep: { _ in },
                    isOrdinaryApplicationWindow: { window.windowIdentifier == 5102 }
                )
            },
            targetFrameForSize: { size in CGRect(x: 800, y: 200, width: size.width, height: size.height) },
            retryDelay: 0,
            logSink: { _ in }
        )

        XCTAssertEqual(evacuated.map(\.windowIdentifier), [5102])
        XCTAssertEqual(ordinaryFrame, CGRect(x: 800, y: 200, width: 526, height: 1048))
        XCTAssertFalse(readWindowIdentifiers.contains(5101), "非标准覆盖层不应继续读取或移动")
        XCTAssertFalse(mutatedWindowIdentifiers.contains(5101))
        XCTAssertEqual(mutatedWindowIdentifiers, [5102, 5102])
    }

    func testAccessibilityApplicationLocatorFindsNearestParentAppAndStops() {
        let parents: [pid_t: pid_t] = [100: 200, 200: 300, 300: 1]
        let paths: [pid_t: String] = [
            100: "/tmp/koala-mac",
            200: "/Applications/SampleHost.app/Contents/PlugIns/Sample Helper (Plugin).app/Contents/MacOS/Sample Helper (Plugin)",
            300: "/Applications/SampleHost.app/Contents/MacOS/SampleHost"
        ]
        var queriedIdentifiers: [pid_t] = []

        let name = AccessibilityApplicationLocator.applicationName(
            startingProcessIdentifier: 100,
            parentProcessIdentifierProvider: { parents[$0] },
            executablePathProvider: {
                queriedIdentifiers.append($0)
                return paths[$0]
            }
        )

        XCTAssertEqual(name, "Sample Helper (Plugin)")
        XCTAssertEqual(queriedIdentifiers, [100, 200], "找到最近的应用包后不应继续误选外层 SampleHost")
        XCTAssertNil(AccessibilityApplicationLocator.applicationName(
            startingProcessIdentifier: 100,
            parentProcessIdentifierProvider: { _ in nil },
            executablePathProvider: { _ in "/usr/local/bin/koala-mac" }
        ))
    }

    func testTestWindowStartupAutoWidenEvaluatesSameWideningPathAndNotice() {
        let portraitLargeText = ViewportConfigurationPayload(
            availableWidthPoints: 393,
            availableHeightPoints: 793,
            screenScale: 3.0,
            orientation: .portrait,
            displaySizeTier: .largeText,
            preferredRefreshRate: 120.0
        )
        let landscapeStandard = ViewportConfigurationPayload(
            availableWidthPoints: 832,
            availableHeightPoints: 440,
            screenScale: 3.0,
            orientation: .landscape,
            displaySizeTier: .standard,
            preferredRefreshRate: 120.0
        )

        // 1. No `--test-window-min-width` flag -> never triggers startup auto-widen
        XCTAssertFalse(
            MacStreamServer.shouldAutoWidenForTestWindowOnSetup(
                configuredMinimumWidth: nil,
                currentDisplayWidth: 526,
                alreadyTrackedMinimumWidth: 0
            )
        )

        // 2. 740 pt test window on 526 pt virtual display -> triggers widening to 740x1420 + full-fit toast
        XCTAssertTrue(
            MacStreamServer.shouldAutoWidenForTestWindowOnSetup(
                configuredMinimumWidth: 740,
                currentDisplayWidth: 526,
                alreadyTrackedMinimumWidth: 0
            )
        )
        var rebuiltSpecs: [ComputedVirtualDisplaySpec] = []
        let widen740 = MacStreamServer.evaluateAndPerformDisplayWidening(
            viewport: portraitLargeText,
            currentDisplayWidth: 526,
            requiredMinimumWidth: 740,
            pulledWindowMinimumWidth: 740,
            performRebuild: { spec in
                rebuiltSpecs.append(spec)
                return Double(spec.logicalWidth)
            }
        )
        XCTAssertEqual(rebuiltSpecs.count, 1)
        XCTAssertEqual(rebuiltSpecs[0].logicalWidth, 740)
        XCTAssertEqual(rebuiltSpecs[0].logicalHeight, 1420)
        XCTAssertEqual(widen740?.didWiden, true)
        XCTAssertEqual(widen740?.finalDisplayWidth, 740)
        XCTAssertEqual(widen740?.feedbackMessage, "这个窗口最窄 740 pt，手机屏已放宽到 740 pt 以完整显示")

        // 3. 1500 pt test window on 526 pt virtual display -> widens to 1420x1420 + accurate 80 pt overflow toast
        rebuiltSpecs.removeAll()
        let widen1500 = MacStreamServer.evaluateAndPerformDisplayWidening(
            viewport: portraitLargeText,
            currentDisplayWidth: 526,
            requiredMinimumWidth: 1500,
            pulledWindowMinimumWidth: 1500,
            performRebuild: { spec in
                rebuiltSpecs.append(spec)
                return Double(spec.logicalWidth)
            }
        )
        XCTAssertEqual(rebuiltSpecs.count, 1)
        XCTAssertEqual(rebuiltSpecs[0].logicalWidth, 1420)
        XCTAssertEqual(rebuiltSpecs[0].logicalHeight, 1420)
        XCTAssertEqual(widen1500?.didWiden, true)
        XCTAssertEqual(widen1500?.finalDisplayWidth, 1420)
        XCTAssertEqual(
            widen1500?.feedbackMessage,
            "这个窗口最窄 1500 pt，手机屏已放宽到上限 1420 pt，右侧仍超出约 80 pt"
        )

        // 4. 1500 pt on already-at-ceiling 1420 pt display -> no rebuild, still produces ceiling notice
        rebuiltSpecs.removeAll()
        let atCeiling1500 = MacStreamServer.evaluateAndPerformDisplayWidening(
            viewport: landscapeStandard,
            currentDisplayWidth: 1420,
            requiredMinimumWidth: 1500,
            pulledWindowMinimumWidth: 1500,
            performRebuild: { spec in
                rebuiltSpecs.append(spec)
                return Double(spec.logicalWidth)
            }
        )
        XCTAssertTrue(rebuiltSpecs.isEmpty)
        XCTAssertEqual(atCeiling1500?.didWiden, false)
        XCTAssertEqual(
            atCeiling1500?.feedbackMessage,
            "这个窗口最窄 1500 pt，手机屏已达上限 1420 pt，右侧仍超出约 80 pt"
        )

        // 5. Already tracked 1500 pt (subsequent tier change) or 740 pt on wide landscape (1144 pt) -> no re-trigger
        XCTAssertFalse(
            MacStreamServer.shouldAutoWidenForTestWindowOnSetup(
                configuredMinimumWidth: 1500,
                currentDisplayWidth: 1420,
                alreadyTrackedMinimumWidth: 1500
            )
        )
        XCTAssertFalse(
            MacStreamServer.shouldAutoWidenForTestWindowOnSetup(
                configuredMinimumWidth: 740,
                currentDisplayWidth: 1144,
                alreadyTrackedMinimumWidth: 0
            )
        )
    }

    // MARK: - T13c Wait-For-Window-Departure Before Display Destroy & Restore Return Value Tests

    func testWaitForWindowsToLeaveVirtualDisplayAllFiveScenarios() {
        let virtualBounds = CGRect(x: -740, y: 0, width: 740, height: 1420)
        let onVirtualRect = CGRect(x: -740, y: 30, width: 740, height: 625)
        let onMainRect = CGRect(x: 1709, y: 618, width: 740, height: 625)

        // 1. 空列表不等待
        do {
            var providerCalls = 0
            var sleeps: [TimeInterval] = []
            var logs: [String] = []
            let result = WindowAndApplicationManager.waitForWindowsToLeaveVirtualDisplay(
                windowIDs: [],
                virtualBounds: virtualBounds,
                frameProvider: { _ in
                    providerCalls += 1
                    return [:]
                },
                timeout: 1.0,
                pollInterval: 0.05,
                settleMargin: 0.2,
                sleep: { sleeps.append($0) },
                logSink: { logs.append($0) }
            )
            XCTAssertFalse(result.timedOut)
            XCTAssertEqual(result.elapsed, 0, accuracy: 0.0001)
            XCTAssertEqual(result.pollCount, 0)
            XCTAssertTrue(result.remainingWindowIDs.isEmpty)
            XCTAssertEqual(providerCalls, 0, "空窗口列表不应查询 CGWindowList")
            XCTAssertTrue(sleeps.isEmpty, "空窗口列表不应产生任何等待")
            XCTAssertTrue(logs.isEmpty)
        }

        // 2. 立即离开（首次轮询即不在虚拟显示器上，仅额外等待 settleMargin）
        do {
            var sleeps: [TimeInterval] = []
            var logs: [String] = []
            let result = WindowAndApplicationManager.waitForWindowsToLeaveVirtualDisplay(
                windowIDs: [6001, 6002],
                virtualBounds: virtualBounds,
                frameProvider: { _ in
                    [
                        6001: onMainRect,
                        6002: CGRect(x: 0, y: 30, width: 600, height: 500) // 与虚拟显示器仅共边不相交
                    ]
                },
                timeout: 1.0,
                pollInterval: 0.05,
                settleMargin: 0.2,
                sleep: { sleeps.append($0) },
                logSink: { logs.append($0) }
            )
            XCTAssertFalse(result.timedOut)
            XCTAssertEqual(result.pollCount, 1)
            XCTAssertTrue(result.remainingWindowIDs.isEmpty)
            XCTAssertEqual(sleeps.count, 1)
            XCTAssertEqual(sleeps[0], 0.2, accuracy: 0.01)
            XCTAssertEqual(result.elapsed, 0.2, accuracy: 0.05)
            XCTAssertTrue(logs.isEmpty)
        }

        // 3. 滞后若干次轮询后离开（前 3 次仍滞留在虚拟屏，第 4 次离开后再等 settleMargin）
        do {
            var pollIndex = 0
            var sleeps: [TimeInterval] = []
            var logs: [String] = []
            let result = WindowAndApplicationManager.waitForWindowsToLeaveVirtualDisplay(
                windowIDs: [6001, 6002],
                virtualBounds: virtualBounds,
                frameProvider: { _ in
                    pollIndex += 1
                    if pollIndex <= 3 {
                        return [6001: onVirtualRect, 6002: onMainRect]
                    }
                    return [6001: onMainRect, 6002: onMainRect]
                },
                timeout: 1.0,
                pollInterval: 0.05,
                settleMargin: 0.2,
                sleep: { sleeps.append($0) },
                logSink: { logs.append($0) }
            )
            XCTAssertFalse(result.timedOut)
            XCTAssertEqual(result.pollCount, 4)
            XCTAssertTrue(result.remainingWindowIDs.isEmpty)
            XCTAssertEqual(sleeps.count, 4)
            XCTAssertEqual(sleeps[0], 0.05, accuracy: 0.001)
            XCTAssertEqual(sleeps[1], 0.05, accuracy: 0.001)
            XCTAssertEqual(sleeps[2], 0.05, accuracy: 0.001)
            XCTAssertEqual(sleeps[3], 0.2, accuracy: 0.01)
            XCTAssertEqual(result.elapsed, 0.35, accuracy: 0.05)
            XCTAssertTrue(logs.isEmpty)
        }

        // 4. 窗口从列表消失视为离开（关闭/最小化导致不在 CGWindowList 中）
        do {
            var pollIndex = 0
            var sleeps: [TimeInterval] = []
            var logs: [String] = []
            let result = WindowAndApplicationManager.waitForWindowsToLeaveVirtualDisplay(
                windowIDs: [6001, 6002],
                virtualBounds: virtualBounds,
                frameProvider: { _ in
                    pollIndex += 1
                    if pollIndex == 1 {
                        // 6002 已不在列表中，仅 6001 还在虚拟屏
                        return [6001: onVirtualRect]
                    }
                    // 第 2 次 6001 也消失，视为全部离开
                    return [:]
                },
                timeout: 1.0,
                pollInterval: 0.05,
                settleMargin: 0.2,
                sleep: { sleeps.append($0) },
                logSink: { logs.append($0) }
            )
            XCTAssertFalse(result.timedOut)
            XCTAssertEqual(result.pollCount, 2)
            XCTAssertTrue(result.remainingWindowIDs.isEmpty)
            XCTAssertEqual(sleeps.count, 2)
            XCTAssertEqual(sleeps[0], 0.05, accuracy: 0.001)
            XCTAssertEqual(sleeps[1], 0.2, accuracy: 0.01)
            XCTAssertEqual(result.elapsed, 0.25, accuracy: 0.05)
            XCTAssertTrue(logs.isEmpty)
        }

        // 5. 超时（达到 1.0s 上限，打印含剩余窗口 ID 的中文日志，不再额外等待 settleMargin）
        do {
            var sleeps: [TimeInterval] = []
            var logs: [String] = []
            let result = WindowAndApplicationManager.waitForWindowsToLeaveVirtualDisplay(
                windowIDs: [6001, 6002, 6003],
                virtualBounds: virtualBounds,
                frameProvider: { _ in
                    [
                        6001: onMainRect,
                        6002: onVirtualRect,
                        6003: CGRect(x: -500, y: 200, width: 600, height: 400)
                    ]
                },
                timeout: 1.0,
                pollInterval: 0.05,
                settleMargin: 0.2,
                sleep: { sleeps.append($0) },
                logSink: { logs.append($0) }
            )
            XCTAssertTrue(result.timedOut)
            XCTAssertEqual(result.remainingWindowIDs, [6002, 6003])
            XCTAssertEqual(result.elapsed, 1.0, accuracy: 0.05)
            XCTAssertEqual(sleeps.reduce(0, +), 1.0, accuracy: 0.02, "超时总睡眠时长不应超过 timeout")
            XCTAssertEqual(logs.count, 1)
            XCTAssertTrue(logs[0].contains("超时"))
            XCTAssertTrue(logs[0].contains("6002"))
            XCTAssertTrue(logs[0].contains("6003"))
            XCTAssertFalse(logs[0].contains("6001"))
        }
    }

    func testRestorePulledWindowsReturnsMovedWindowIDsFromPass1AndPass2() {
        let virtualBounds = CGRect(x: -740, y: 0, width: 740, height: 1420)
        let ownPID: Int32 = 9501

        // 场景 A：混合第一段成功/失败、无原位置记录的残留窗口、第二段滞后与真实残留窗口
        let manager = WindowAndApplicationManager()
        manager.seedPulledWindowForTesting(
            windowIdentifier: 7001,
            ownerProcessIdentifier: 3001,
            windowTitle: "系统设置",
            originalQuartzFrame: CGRect(x: 1709, y: 618, width: 740, height: 625)
        )
        manager.seedPulledWindowForTesting(
            windowIdentifier: 7002,
            ownerProcessIdentifier: 3002,
            windowTitle: "已关闭窗口",
            originalQuartzFrame: CGRect(x: 400, y: 300, width: 600, height: 480)
        )
        manager.seedPulledWindowForTesting(
            windowIdentifier: 7003,
            ownerProcessIdentifier: 3003,
            windowTitle: "虚拟屏新开窗口",
            originalQuartzFrame: nil
        )

        var frames: [CGWindowID: CGRect] = [
            7001: CGRect(x: -740, y: 30, width: 740, height: 1390),
            7003: CGRect(x: -700, y: 80, width: 600, height: 500),
            7004: CGRect(x: 1200, y: 300, width: 640, height: 480),
            7005: CGRect(x: -720, y: 120, width: 620, height: 520)
        ]

        let candidates: [WindowInformation] = [
            // 7001 在 CGWindowList 滞后仍显示在手机屏，但已被第一段处理
            WindowInformation(
                windowIdentifier: 7001,
                ownerProcessIdentifier: 3001,
                applicationName: "System Settings",
                windowTitle: "系统设置",
                frameX: -740,
                frameY: 30,
                frameWidth: 740,
                frameHeight: 625,
                isOnVirtualDisplay: true
            ),
            // 7003 没有原位置记录，仍在手机屏，应由第二段移走并计入返回值
            WindowInformation(
                windowIdentifier: 7003,
                ownerProcessIdentifier: 3003,
                applicationName: "TextEdit",
                windowTitle: "虚拟屏新开窗口",
                frameX: -700,
                frameY: 80,
                frameWidth: 600,
                frameHeight: 500,
                isOnVirtualDisplay: true
            ),
            // 7004 在 CGWindowList 滞后，但 AX 权威位置已在主屏，不应移动也不计入返回值
            WindowInformation(
                windowIdentifier: 7004,
                ownerProcessIdentifier: 3004,
                applicationName: "Notes",
                windowTitle: "已在主屏",
                frameX: -700,
                frameY: 100,
                frameWidth: 640,
                frameHeight: 480,
                isOnVirtualDisplay: true
            ),
            // 7005 手动拖入的真实残留窗口，应由第二段移走并计入返回值
            WindowInformation(
                windowIdentifier: 7005,
                ownerProcessIdentifier: 3005,
                applicationName: "Safari",
                windowTitle: "残留窗口",
                frameX: -720,
                frameY: 120,
                frameWidth: 620,
                frameHeight: 520,
                isOnVirtualDisplay: true
            )
        ]

        func makeMutableOps(for windowID: CGWindowID) -> WindowFrameOperations {
            WindowFrameOperations(
                readFrame: { frames[windowID] },
                setSize: { size in
                    guard var rect = frames[windowID] else { return false }
                    rect.size = size
                    frames[windowID] = rect
                    return true
                },
                setPosition: { origin in
                    guard var rect = frames[windowID] else { return false }
                    rect.origin = origin
                    frames[windowID] = rect
                    return true
                },
                sleep: { _ in }
            )
        }

        let movedIDs = manager.restorePulledWindowsForTesting(
            virtualBounds: virtualBounds,
            pass1OperationsProvider: { windowID in
                if windowID == 7002 {
                    return WindowFrameOperations(
                        readFrame: { nil },
                        setSize: { _ in false },
                        setPosition: { _ in false },
                        sleep: { _ in }
                    )
                }
                return makeMutableOps(for: windowID)
            },
            fallbackFrameProvider: { size in
                CGRect(x: 900, y: 400, width: size.width, height: size.height)
            },
            candidateWindows: candidates,
            pass2OperationsProvider: { window in
                makeMutableOps(for: window.windowIdentifier)
            },
            excludedOwnerPID: ownPID
        )

        XCTAssertEqual(movedIDs, [7001, 7003, 7005], "返回值应包含第一段归还成功及第二段移走的窗口 ID，不含失败或未移动的窗口")
        XCTAssertEqual(frames[7001], CGRect(x: 1709, y: 618, width: 740, height: 625))
        XCTAssertEqual(frames[7003], CGRect(x: 900, y: 400, width: 600, height: 500))
        XCTAssertEqual(frames[7004], CGRect(x: 1200, y: 300, width: 640, height: 480))
        XCTAssertEqual(frames[7005], CGRect(x: 900, y: 400, width: 620, height: 520))

        // 场景 B：没有任何被拉入或残留窗口时返回空数组
        let idleManager = WindowAndApplicationManager()
        let idleMovedIDs = idleManager.restorePulledWindowsForTesting(
            virtualBounds: virtualBounds,
            pass1OperationsProvider: { makeMutableOps(for: $0) },
            fallbackFrameProvider: { size in CGRect(x: 900, y: 400, width: size.width, height: size.height) },
            candidateWindows: [],
            pass2OperationsProvider: { _ in nil },
            excludedOwnerPID: ownPID
        )
        XCTAssertTrue(idleMovedIDs.isEmpty, "未移动任何窗口时应返回空数组")
    }

    // MARK: - T14 Three-Finger Desktop Swipe Shortcut Mapping & Isolated Injection Tests

    func testDesktopSwipeShortcutMappingCoversAllFourDirections() {
        let expectedArrowFlags: CGEventFlags = [.maskControl, .maskNumericPad, .maskSecondaryFn]

        let previous = InputInjector.shortcut(for: .previousSpace)
        XCTAssertEqual(previous.specialKey, .leftArrow)
        XCTAssertEqual(previous.keyCode, 123)
        XCTAssertEqual(previous.modifiers, [.control])
        XCTAssertEqual(previous.eventFlags, expectedArrowFlags)

        let next = InputInjector.shortcut(for: .nextSpace)
        XCTAssertEqual(next.specialKey, .rightArrow)
        XCTAssertEqual(next.keyCode, 124)
        XCTAssertEqual(next.modifiers, [.control])
        XCTAssertEqual(next.eventFlags, expectedArrowFlags)

        let missionControl = InputInjector.shortcut(for: .missionControl)
        XCTAssertEqual(missionControl.specialKey, .upArrow)
        XCTAssertEqual(missionControl.keyCode, 126)
        XCTAssertEqual(missionControl.modifiers, [.control])
        XCTAssertEqual(missionControl.eventFlags, expectedArrowFlags)

        let expose = InputInjector.shortcut(for: .applicationExpose)
        XCTAssertEqual(expose.specialKey, .downArrow)
        XCTAssertEqual(expose.keyCode, 125)
        XCTAssertEqual(expose.modifiers, [.control])
        XCTAssertEqual(expose.eventFlags, expectedArrowFlags)
    }

    func testDesktopSwipeInjectionEmitsBalancedPrivateStateSequenceWithoutStickingControl() {
        XCTAssertEqual(InputInjector.eventSourceStateID, .privateState)

        let modifierMask: CGEventFlags = [
            .maskCommand,
            .maskAlternate,
            .maskControl,
            .maskShift,
            .maskNumericPad,
            .maskSecondaryFn
        ]

        var captured: [CGEvent] = []
        let injector = InputInjector(
            virtualDisplayBoundsProvider: { CGRect(x: -526, y: 0, width: 526, height: 1068) },
            eventPoster: { captured.append($0) }
        )

        let cases: [(direction: DesktopSwipeDirection, expectedKeyCode: Int64)] = [
            (.previousSpace, 123),
            (.nextSpace, 124),
            (.missionControl, 126),
            (.applicationExpose, 125)
        ]

        for testCase in cases {
            captured.removeAll()
            XCTAssertTrue(injector.inject(.desktopSwipeGesture(direction: testCase.direction)))
            XCTAssertEqual(captured.count, 4, "每次桌面手势应发出 ⌃按下、方向键按下、方向键抬起、⌃抬起 共 4 条事件")

            XCTAssertEqual(captured[0].type, .flagsChanged)
            XCTAssertEqual(captured[0].getIntegerValueField(.keyboardEventKeycode), Int64(ModifierVirtualKeyCode.control))
            XCTAssertEqual(captured[0].flags.intersection(modifierMask), [.maskControl])

            XCTAssertEqual(captured[1].type, .keyDown)
            XCTAssertEqual(captured[1].getIntegerValueField(.keyboardEventKeycode), testCase.expectedKeyCode)
            XCTAssertEqual(
                captured[1].flags.intersection(modifierMask),
                [.maskControl, .maskNumericPad, .maskSecondaryFn]
            )

            XCTAssertEqual(captured[2].type, .keyUp)
            XCTAssertEqual(captured[2].getIntegerValueField(.keyboardEventKeycode), testCase.expectedKeyCode)
            XCTAssertEqual(
                captured[2].flags.intersection(modifierMask),
                [.maskControl, .maskNumericPad, .maskSecondaryFn]
            )

            XCTAssertEqual(captured[3].type, .flagsChanged)
            XCTAssertEqual(captured[3].getIntegerValueField(.keyboardEventKeycode), Int64(ModifierVirtualKeyCode.control))
            XCTAssertTrue(
                captured[3].flags.intersection(modifierMask).isEmpty,
                "最后一条 flagsChanged 必须清零 flags，防止 ⌃ 粘滞"
            )
        }

        // Disconnect safety net still sees modifier activity once and resets cleanly.
        captured.removeAll()
        XCTAssertTrue(injector.releaseModifiersIfNeeded())
        XCTAssertEqual(captured.count, 4)
        XCTAssertTrue(captured.allSatisfy { $0.type == .flagsChanged && $0.flags.intersection(modifierMask).isEmpty })
        captured.removeAll()
        XCTAssertFalse(injector.releaseModifiersIfNeeded())
        XCTAssertTrue(captured.isEmpty)
    }

    // MARK: - T14b Probe --send-desktop-swipe Direction Parser Tests

    func testProbeDesktopSwipeDirectionParserHandlesValidAndInvalidValues() throws {
        XCTAssertEqual(try ProbeOptions.parseDesktopSwipeDirection("previous-space"), .previousSpace)
        XCTAssertEqual(try ProbeOptions.parseDesktopSwipeDirection("next-space"), .nextSpace)
        XCTAssertEqual(try ProbeOptions.parseDesktopSwipeDirection("mission-control"), .missionControl)
        XCTAssertEqual(try ProbeOptions.parseDesktopSwipeDirection("app-expose"), .applicationExpose)

        XCTAssertEqual(ProbeOptions.cliName(for: .previousSpace), "previous-space")
        XCTAssertEqual(ProbeOptions.cliName(for: .nextSpace), "next-space")
        XCTAssertEqual(ProbeOptions.cliName(for: .missionControl), "mission-control")
        XCTAssertEqual(ProbeOptions.cliName(for: .applicationExpose), "app-expose")

        let invalidInputs = [
            "",
            "left",
            "right",
            "application-expose",
            "mission_control",
            "PREVIOUS-SPACE",
            " next-space "
        ]
        for invalid in invalidInputs {
            XCTAssertThrowsError(try ProbeOptions.parseDesktopSwipeDirection(invalid)) { error in
                XCTAssertEqual(error as? ProbeDesktopSwipeParseError, .invalidDirection(invalid))
                let description = error.localizedDescription
                XCTAssertTrue(description.contains("--send-desktop-swipe"))
                XCTAssertTrue(description.contains("previous-space"))
            }
        }
    }

    // MARK: - T17a Probe --send-right-hold-menu Parser & Layout Tests

    func testProbeRightHoldMenuConfigurationParserHandlesValidAndInvalidValues() throws {
        XCTAssertEqual(
            try ProbeOptions.parseRightHoldMenuConfiguration("1000:0"),
            ProbeRightHoldMenuConfiguration(holdDurationMilliseconds: 1000, downwardDragPoints: 0)
        )
        XCTAssertEqual(
            try ProbeOptions.parseRightHoldMenuConfiguration("600:45"),
            ProbeRightHoldMenuConfiguration(holdDurationMilliseconds: 600, downwardDragPoints: 45)
        )
        XCTAssertEqual(
            try ProbeOptions.parseRightHoldMenuConfiguration("0:0"),
            ProbeRightHoldMenuConfiguration(holdDurationMilliseconds: 0, downwardDragPoints: 0)
        )
        XCTAssertEqual(
            try ProbeOptions.parseRightHoldMenuConfiguration("600:45.5"),
            ProbeRightHoldMenuConfiguration(holdDurationMilliseconds: 600, downwardDragPoints: 45.5)
        )

        let missingColonInputs = ["", "1000", "abc", "-100"]
        for raw in missingColonInputs {
            XCTAssertThrowsError(try ProbeOptions.parseRightHoldMenuConfiguration(raw)) { error in
                XCTAssertEqual(error as? ProbeRightHoldMenuParseError, .missingColon(raw))
                let description = error.localizedDescription
                XCTAssertTrue(description.contains("--send-right-hold-menu"))
                XCTAssertTrue(description.contains("冒号"))
            }
        }

        let extraColonInputs = ["1000:45:1", "::", "1000:0:0"]
        for raw in extraColonInputs {
            XCTAssertThrowsError(try ProbeOptions.parseRightHoldMenuConfiguration(raw)) { error in
                XCTAssertEqual(error as? ProbeRightHoldMenuParseError, .invalidFormat(raw))
                XCTAssertTrue(error.localizedDescription.contains("--send-right-hold-menu"))
            }
        }

        let negativeInputs = ["-100:0", "1000:-45", "-1:-1", "600:-0.5", "-0:10", "100:-0.0"]
        for raw in negativeInputs {
            XCTAssertThrowsError(try ProbeOptions.parseRightHoldMenuConfiguration(raw)) { error in
                XCTAssertEqual(error as? ProbeRightHoldMenuParseError, .negativeValue(raw))
                let description = error.localizedDescription
                XCTAssertTrue(description.contains("--send-right-hold-menu"))
                XCTAssertTrue(description.contains("负数"))
            }
        }

        let nonNumericInputs = [
            "abc:0",
            "1000:xyz",
            "100.5:0",
            ":45",
            "1000:",
            ":",
            " 1000:0",
            "1000:0 ",
            "1000:nan",
            "1000:inf",
            "-abc:0"
        ]
        for raw in nonNumericInputs {
            XCTAssertThrowsError(try ProbeOptions.parseRightHoldMenuConfiguration(raw)) { error in
                XCTAssertEqual(error as? ProbeRightHoldMenuParseError, .invalidNumber(raw))
                let description = error.localizedDescription
                XCTAssertTrue(description.contains("--send-right-hold-menu"))
                XCTAssertTrue(description.contains("非数字"))
            }
        }
    }

    func testProbeLayoutParserReadsContextMenuCoordinatesAndFallsBackWhenMissing() throws {
        XCTAssertEqual(
            TestPatternWindowController.contextMenuItemTitles,
            ["菜单项 A", "菜单项 B", "菜单项 C", "菜单项 D"]
        )

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("koala-layout-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let logWithContextMenu = tempDir.appendingPathComponent("with-context-menu.log")
        let logContent = """
        [1765310000.100] [LAYOUT] displayID=5 vBounds=(1920,0,526,1068) winNum=42 winAppKitFrame=(1920,0,526,1040) activeSpace=true cg=(onScreen=true) width=526.0 height=1068.0 button=(111.0,185.0) textField=(263.0,227.0) scrollList=(263.0,656.0) contextMenu=(263.0,280.5)
        """
        try logContent.write(to: logWithContextMenu, atomically: true, encoding: .utf8)

        let parsed = ProbeClient.parseLayoutFromTestLog(
            logPath: logWithContextMenu.path,
            fallbackWidth: 526.0,
            fallbackHeight: 1068.0
        )
        XCTAssertTrue(parsed.hasContextMenuFromTestLog)
        XCTAssertEqual(parsed.contextMenuCenter.x, 263.0, accuracy: 0.001)
        XCTAssertEqual(parsed.contextMenuCenter.y, 280.5, accuracy: 0.001)
        XCTAssertEqual(parsed.buttonCenter.x, 111.0, accuracy: 0.001)
        XCTAssertEqual(parsed.textFieldCenter.y, 227.0, accuracy: 0.001)
        XCTAssertEqual(parsed.scrollListCenter.y, 656.0, accuracy: 0.001)

        let legacyLog = tempDir.appendingPathComponent("legacy-no-context-menu.log")
        let legacyContent = """
        [1765310000.200] [LAYOUT] displayID=5 width=526.0 height=1068.0 button=(111.0,185.0) textField=(263.0,227.0) scrollList=(263.0,620.0)
        """
        try legacyContent.write(to: legacyLog, atomically: true, encoding: .utf8)

        let fallback = ProbeClient.parseLayoutFromTestLog(
            logPath: legacyLog.path,
            fallbackWidth: 526.0,
            fallbackHeight: 1068.0
        )
        XCTAssertFalse(fallback.hasContextMenuFromTestLog)
        XCTAssertEqual(fallback.contextMenuCenter.x, 263.0, accuracy: 0.001)
        XCTAssertEqual(fallback.contextMenuCenter.y, 280.0, accuracy: 0.001)
    }

    // MARK: - T19 Scroll Delta Sub-Point Remainder Accumulation Tests

    func testScrollDeltaAccumulatorPositiveAndNegativeFractionalSequencesKeepSubPointError() {
        var positiveAccumulator = ScrollDeltaAccumulator()
        var positivePlannedSum = 0.0
        var positiveEmittedSum: Int32 = 0

        for step in 0..<10 {
            let phase: ScrollPhase = (step == 0) ? .began : .changed
            let emitted = positiveAccumulator.accumulate(deltaX: 0.0, deltaY: 0.4, phase: phase)
            XCTAssertEqual(emitted.deltaX, 0)
            positivePlannedSum += 0.4
            positiveEmittedSum += emitted.deltaY
            XCTAssertLessThan(
                abs(Double(positiveEmittedSum) - positivePlannedSum),
                1.0,
                "正向第 \(step + 1) 步累计误差应严格小于 1 pt"
            )
        }
        XCTAssertEqual(positiveEmittedSum, 4, "连续 10 次 dy = +0.4 累计发出总和应为 4")
        XCTAssertLessThan(abs(positiveAccumulator.remainderY), 1e-9)

        var negativeAccumulator = ScrollDeltaAccumulator()
        var negativePlannedSum = 0.0
        var negativeEmittedSum: Int32 = 0

        for step in 0..<10 {
            let phase: ScrollPhase = (step == 0) ? .began : .changed
            let emitted = negativeAccumulator.accumulate(deltaX: 0.0, deltaY: -0.4, phase: phase)
            XCTAssertEqual(emitted.deltaX, 0)
            negativePlannedSum += -0.4
            negativeEmittedSum += emitted.deltaY
            XCTAssertLessThan(
                abs(Double(negativeEmittedSum) - negativePlannedSum),
                1.0,
                "负向第 \(step + 1) 步累计误差应严格小于 1 pt"
            )
        }
        XCTAssertEqual(negativeEmittedSum, -4, "连续 10 次 dy = -0.4 累计发出总和应为 -4")
        XCTAssertLessThan(abs(negativeAccumulator.remainderY), 1e-9)
    }

    func testScrollDeltaAccumulatorAlternatingSignsAndExactIntegers() {
        var accumulator = ScrollDeltaAccumulator()

        // 正负交替序列（同时覆盖 X、Y 两轴独立累积）
        let alternatingSequence: [(dx: Double, dy: Double)] = [
            (0.6, 0.7),
            (-0.2, -0.3),
            (0.8, 0.9),
            (-1.5, -1.6),
            (0.4, 0.4),
            (-0.9, -0.8),
            (1.3, 0.5),
            (-0.7, -0.2),
            (0.3, 0.6)
        ]

        var plannedX = 0.0
        var plannedY = 0.0
        var emittedX: Int32 = 0
        var emittedY: Int32 = 0

        for (index, item) in alternatingSequence.enumerated() {
            let phase: ScrollPhase = (index == 0) ? .began : .changed
            let emitted = accumulator.accumulate(deltaX: item.dx, deltaY: item.dy, phase: phase)
            plannedX += item.dx
            plannedY += item.dy
            emittedX += emitted.deltaX
            emittedY += emitted.deltaY

            XCTAssertLessThan(
                abs(Double(emittedX) - plannedX),
                1.0,
                "正负交替序列第 \(index + 1) 步 X 轴累计误差应严格小于 1 pt"
            )
            XCTAssertLessThan(
                abs(Double(emittedY) - plannedY),
                1.0,
                "正负交替序列第 \(index + 1) 步 Y 轴累计误差应严格小于 1 pt"
            )
        }

        // 整数序列应原样发出且不引入余量
        var integerAccumulator = ScrollDeltaAccumulator()
        let exactIntegers: [(dx: Double, dy: Double, expectedX: Int32, expectedY: Int32)] = [
            (5.0, -12.0, 5, -12),
            (-3.0, 8.0, -3, 8),
            (0.0, 0.0, 0, 0),
            (17.0, -1.0, 17, -1)
        ]
        for (index, item) in exactIntegers.enumerated() {
            let phase: ScrollPhase = (index == 0) ? .began : .changed
            let emitted = integerAccumulator.accumulate(deltaX: item.dx, deltaY: item.dy, phase: phase)
            XCTAssertEqual(emitted.deltaX, item.expectedX)
            XCTAssertEqual(emitted.deltaY, item.expectedY)
            XCTAssertEqual(integerAccumulator.remainderX, 0.0, accuracy: 1e-12)
            XCTAssertEqual(integerAccumulator.remainderY, 0.0, accuracy: 1e-12)
        }
    }

    func testScrollDeltaAccumulatorResetsOnlyOnFingerBeganAndPreservesAcrossMomentum() {
        var accumulator = ScrollDeltaAccumulator()

        // 手指阶段结束时留有 X=+0.7、Y=-0.8 的小数余量
        let beganEmitted = accumulator.accumulate(deltaX: 0.7, deltaY: -0.8, phase: .began)
        XCTAssertEqual(beganEmitted, AccumulatedScrollDelta(deltaX: 0, deltaY: 0))

        // 手指抬起（.ended）不丢弃余量
        let endedEmitted = accumulator.accumulate(deltaX: 0.0, deltaY: 0.0, phase: .ended)
        XCTAssertEqual(endedEmitted, AccumulatedScrollDelta(deltaX: 0, deltaY: 0))
        XCTAssertEqual(accumulator.remainderX, 0.7, accuracy: 1e-9)
        XCTAssertEqual(accumulator.remainderY, -0.8, accuracy: 1e-9)

        // 惯性阶段（phase == .none，对应 momentumPhase = .began/.changed/.ended）继续沿用余量
        let momentumFirst = accumulator.accumulate(deltaX: 0.4, deltaY: -0.4, phase: .none)
        XCTAssertEqual(momentumFirst, AccumulatedScrollDelta(deltaX: 1, deltaY: -1))
        XCTAssertEqual(accumulator.remainderX, 0.1, accuracy: 1e-9)
        XCTAssertEqual(accumulator.remainderY, -0.2, accuracy: 1e-9)

        // 再攒一笔不足 1 pt 的惯性末段余量（此时 remainderX=0.8, remainderY=-0.9）
        let momentumTail = accumulator.accumulate(deltaX: 0.7, deltaY: -0.7, phase: .none)
        XCTAssertEqual(momentumTail, AccumulatedScrollDelta(deltaX: 0, deltaY: 0))
        XCTAssertEqual(accumulator.remainderX, 0.8, accuracy: 1e-9)
        XCTAssertEqual(accumulator.remainderY, -0.9, accuracy: 1e-9)

        // 新一次手指按下（phase == .began）清零上一手势余量，0.4 与 -0.4 不应被旧余量顶过 1
        let nextGestureBegan = accumulator.accumulate(deltaX: 0.4, deltaY: -0.4, phase: .began)
        XCTAssertEqual(nextGestureBegan, AccumulatedScrollDelta(deltaX: 0, deltaY: 0))
        XCTAssertEqual(accumulator.remainderX, 0.4, accuracy: 1e-9)
        XCTAssertEqual(accumulator.remainderY, -0.4, accuracy: 1e-9)
    }

    func testInputInjectorScrollPostsAccumulatedIntegerPointDeltaAndResetsOnBegan() {
        var capturedEvents: [CGEvent] = []
        let injector = InputInjector(
            virtualDisplayBoundsProvider: { CGRect(x: -526, y: 0, width: 526, height: 1068) },
            eventPoster: { capturedEvents.append($0) }
        )

        // 手势 1：5 次手指滚动 + 5 次惯性滚动，每次 dx = +0.4, dy = -0.4（累计应正好 +4 / -4）
        for step in 0..<10 {
            let phase: ScrollPhase
            let momentumPhase: ScrollPhase
            if step == 0 {
                phase = .began
                momentumPhase = .none
            } else if step < 4 {
                phase = .changed
                momentumPhase = .none
            } else if step == 4 {
                phase = .ended
                momentumPhase = .none
            } else if step == 5 {
                phase = .none
                momentumPhase = .began
            } else if step < 9 {
                phase = .none
                momentumPhase = .changed
            } else {
                phase = .none
                momentumPhase = .ended
            }

            let injected = injector.inject(
                .scroll(
                    x: 200,
                    y: 400,
                    deltaX: 0.4,
                    deltaY: -0.4,
                    phase: phase,
                    momentumPhase: momentumPhase
                )
            )
            XCTAssertTrue(injected)
        }

        let scrollEventsGesture1 = capturedEvents.filter { $0.type == .scrollWheel }
        // 第 1 次 .began 且 |delta| > 0.01 会先发 1 条零 delta 的 beganEvent，再发 10 条实际滚动事件，共 11 条
        XCTAssertEqual(scrollEventsGesture1.count, 11)
        XCTAssertEqual(scrollEventsGesture1[0].getIntegerValueField(.scrollWheelEventPointDeltaAxis1), 0)
        XCTAssertEqual(scrollEventsGesture1[0].getIntegerValueField(.scrollWheelEventPointDeltaAxis2), 0)
        XCTAssertEqual(scrollEventsGesture1[0].getIntegerValueField(.scrollWheelEventScrollPhase), 1) // .began

        let dataEventsGesture1 = Array(scrollEventsGesture1.dropFirst())
        let totalPointDeltaY = dataEventsGesture1.reduce(Int64(0)) {
            $0 + $1.getIntegerValueField(.scrollWheelEventPointDeltaAxis1)
        }
        let totalPointDeltaX = dataEventsGesture1.reduce(Int64(0)) {
            $0 + $1.getIntegerValueField(.scrollWheelEventPointDeltaAxis2)
        }
        XCTAssertEqual(totalPointDeltaY, -4, "10 次 dy = -0.4 经 CGEvent PointDeltaAxis1 累计应为 -4")
        XCTAssertEqual(totalPointDeltaX, 4, "10 次 dx = +0.4 经 CGEvent PointDeltaAxis2 累计应为 +4")

        for event in dataEventsGesture1 {
            XCTAssertEqual(event.getIntegerValueField(.scrollWheelEventIsContinuous), 1)
            let pointDeltaY = event.getIntegerValueField(.scrollWheelEventPointDeltaAxis1)
            let pointDeltaX = event.getIntegerValueField(.scrollWheelEventPointDeltaAxis2)
            XCTAssertTrue(pointDeltaY == 0 || pointDeltaY == -1)
            XCTAssertTrue(pointDeltaX == 0 || pointDeltaX == 1)
        }

        // 先攒一笔不足 1 pt 的惯性尾段余量（+0.8 / -0.8），此时 PointDelta 应为 0
        capturedEvents.removeAll()
        XCTAssertTrue(
            injector.inject(.scroll(x: 200, y: 400, deltaX: 0.8, deltaY: -0.8, phase: .none, momentumPhase: .changed))
        )
        let tailEvents = capturedEvents.filter { $0.type == .scrollWheel }
        XCTAssertEqual(tailEvents.count, 1)
        XCTAssertEqual(tailEvents[0].getIntegerValueField(.scrollWheelEventPointDeltaAxis1), 0)
        XCTAssertEqual(tailEvents[0].getIntegerValueField(.scrollWheelEventPointDeltaAxis2), 0)

        // 手势 2 以 phase == .began 开始，若未清零则 0.8 + 0.4 = 1.2 会立刻发出 +1/-1；清零后应发出 0
        capturedEvents.removeAll()
        XCTAssertTrue(
            injector.inject(.scroll(x: 200, y: 400, deltaX: 0.4, deltaY: -0.4, phase: .began, momentumPhase: .none))
        )
        let gesture2Events = capturedEvents.filter { $0.type == .scrollWheel }
        XCTAssertEqual(gesture2Events.count, 2, "带非零 delta 的 .began 应发出 1 条零 delta beganEvent 与 1 条数据事件")
        XCTAssertEqual(gesture2Events[0].getIntegerValueField(.scrollWheelEventPointDeltaAxis1), 0)
        XCTAssertEqual(gesture2Events[1].getIntegerValueField(.scrollWheelEventPointDeltaAxis1), 0)
        XCTAssertEqual(gesture2Events[1].getIntegerValueField(.scrollWheelEventPointDeltaAxis2), 0)
        XCTAssertEqual(gesture2Events[1].getIntegerValueField(.scrollWheelEventScrollPhase), 2) // .changed
    }

    // MARK: - T21 Mac Relay Tests

    func testServeRelayConfigArgumentParsingAndTokenRedaction() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("koala-relay-cli-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let dummyToken = "example-test-relay-token-99"
        let validConfigURL = tempDir.appendingPathComponent("valid-relay.json")
        let validJSON = #"{"url": "wss://relay.example.com/koala-relay/", "token": "\#(dummyToken)"}"#
        try validJSON.write(to: validConfigURL, atomically: true, encoding: .utf8)

        let parsed = try MacServerOptions.parseServeArguments(["--lan", "--relay-config", validConfigURL.path])
        guard case .options(let options) = parsed else {
            return XCTFail("Expected parsed options")
        }
        XCTAssertTrue(options.allowLAN)
        XCTAssertEqual(options.relayConfigPath, validConfigURL.path)
        XCTAssertEqual(options.relayConfiguration?.url, "wss://relay.example.com/koala-relay")
        XCTAssertEqual(options.relayConfiguration?.token, dummyToken)
        XCTAssertFalse(String(describing: options).contains(dummyToken), "MacServerOptions 字符串描述绝不能暴露令牌")

        // Missing value after --relay-config
        XCTAssertThrowsError(try MacServerOptions.parseServeArguments(["--relay-config"])) { error in
            XCTAssertEqual(error as? MacServerOptions.ServeArgumentsParseError, .missingValue("--relay-config"))
        }

        // Malformed JSON containing a token must never echo the token in error messages
        let brokenConfigURL = tempDir.appendingPathComponent("broken-relay.json")
        try #"{"token": "\#(dummyToken)", "not_valid_json":"#.write(to: brokenConfigURL, atomically: true, encoding: .utf8)
        XCTAssertThrowsError(try MacServerOptions.parseServeArguments(["--relay-config", brokenConfigURL.path])) { error in
            XCTAssertFalse(error.localizedDescription.contains(dummyToken), "解析错误绝不能回显配置文件中的令牌")
        }

        // Unsupported URL scheme
        let badSchemeURL = tempDir.appendingPathComponent("bad-scheme.json")
        try #"{"url": "https://relay.example.com/koala-relay", "token": "\#(dummyToken)"}"#.write(
            to: badSchemeURL,
            atomically: true,
            encoding: .utf8
        )
        XCTAssertThrowsError(try MacServerOptions.parseServeArguments(["--relay-config", badSchemeURL.path])) { error in
            XCTAssertFalse(error.localizedDescription.contains(dummyToken))
            XCTAssertTrue(error.localizedDescription.contains("wss://"))
        }
    }

    private func authenticateT25Channel(
        server: MacStreamServer,
        secret: Data,
        protocolVersion: UInt16
    ) throws -> T25MacTestChannel {
        let channel = T25MacTestChannel(remoteDescription: "t25-v\(protocolVersion)")
        server.attachTestChannel(channel, masterSecret: secret, connectionPath: .lan)
        channel.onMessage?(
            .hello(
                HelloPayload(
                    protocolVersion: protocolVersion,
                    deviceModel: "T25 iPhone",
                    screenWidthPoints: 440,
                    screenHeightPoints: 956,
                    screenScale: 3,
                    safeAreaInsets: SafeAreaInsetsPayload(top: 0, bottom: 0)
                )
            )
        )
        let challengeMessage = try XCTUnwrap(channel.sentMessages.first)
        guard case .authenticationChallenge(let challenge) = challengeMessage else {
            XCTFail("预期认证挑战")
            return channel
        }
        let nonce = try PairingCrypto.generateRandomBytes(count: 32)
        let response = try PairingCrypto.makeClientAuthenticationResponse(
            masterSecret: secret,
            protocolVersion: protocolVersion,
            serverNonce: challenge.serverNonce,
            clientNonce: nonce
        )
        channel.onMessage?(response)
        server.flushSessionSetupQueueForTesting()
        return channel
    }

    func testSessionEndingIsOnlySentToAuthenticatedProtocolV3PhoneAndSleepWaitIsBounded() throws {
        let lifecycle = T25FakeLifecycleMonitor()
        let signals = T25FakeSignalSource()
        let server = MacStreamServer(
            options: MacServerOptions(),
            systemLifecycleMonitor: lifecycle,
            terminationSignalSource: signals,
            screenCaptureAccessProvider: { true },
            processTerminationHandler: {}
        )
        server.displayStreamRebuildHookForTesting = { _, _, _ in }
        server.startLifecycleSourcesForTesting()
        let secret = Data(repeating: 0x35, count: 32)
        let unauthenticatedPhone = T25MacTestChannel(remoteDescription: "t25-unauthenticated")
        server.attachTestChannel(unauthenticatedPhone, masterSecret: secret, connectionPath: .lan)

        let oldPhone = try authenticateT25Channel(server: server, secret: secret, protocolVersion: 2)
        lifecycle.onWillSleep?()
        XCTAssertFalse(unauthenticatedPhone.sentMessages.contains { $0.messageType == .sessionEnding })
        XCTAssertFalse(oldPhone.sentMessages.contains { $0.messageType == .sessionEnding })

        let newPhone = try authenticateT25Channel(server: server, secret: secret, protocolVersion: 3)
        newPhone.completesSendsImmediately = false
        let start = Date()
        lifecycle.onWillSleep?()
        let elapsed = Date().timeIntervalSince(start)
        let ending = newPhone.sentMessages.compactMap { message -> SessionEndingPayload? in
            guard case .sessionEnding(let payload) = message else { return nil }
            return payload
        }
        XCTAssertEqual(ending.map(\.reason), [.systemSleep])
        XCTAssertLessThan(elapsed, 0.6, "发送回执不回来时最多等待约 300 ms")
        XCTAssertEqual(lifecycle.startCount, 1)
        XCTAssertEqual(signals.startCount, 1)
    }

    func testStopFromMainQueueAllowsSetupTeardownToSynchronouslyEnterMainAndTerminatesOnce() async {
        let lifecycle = T25FakeLifecycleMonitor()
        let signals = T25FakeSignalSource()
        let termination = expectation(description: "正常清理结束后只退出一次")
        var terminationCount = 0
        let server = MacStreamServer(
            options: MacServerOptions(enableTestWindow: true),
            systemLifecycleMonitor: lifecycle,
            terminationSignalSource: signals,
            screenCaptureAccessProvider: { true },
            processTerminationHandler: {
                terminationCount += 1
                termination.fulfill()
            }
        )
        server.displayStreamRebuildHookForTesting = { _, _, _ in }
        server.sessionTeardownHookForTesting = {
            XCTAssertFalse(Thread.isMainThread)
            DispatchQueue.main.sync {}
        }
        server.startLifecycleSourcesForTesting()

        DispatchQueue.main.async {
            signals.onSignal?(.terminate)
            signals.onSignal?(.terminate)
        }
        await fulfillment(of: [termination], timeout: 2)
        XCTAssertEqual(terminationCount, 1)
        XCTAssertEqual(signals.stopCount, 1)
    }

    func testStopCleanupTimeoutTerminatesOnceAndLateCompletionDoesNotRepeat() async {
        let lifecycle = T25FakeLifecycleMonitor()
        let signals = T25FakeSignalSource()
        let teardownEntered = expectation(description: "setup 队列已开始拆除")
        let termination = expectation(description: "超时兜底只退出一次")
        let allowTeardownToFinish = DispatchSemaphore(value: 0)
        var terminationCount = 0
        let server = MacStreamServer(
            options: MacServerOptions(enableTestWindow: true),
            systemLifecycleMonitor: lifecycle,
            terminationSignalSource: signals,
            screenCaptureAccessProvider: { true },
            processTerminationHandler: {
                terminationCount += 1
                termination.fulfill()
            },
            stopCleanupTimeoutSeconds: 0.1
        )
        server.displayStreamRebuildHookForTesting = { _, _, _ in }
        server.sessionTeardownHookForTesting = {
            XCTAssertFalse(Thread.isMainThread)
            teardownEntered.fulfill()
            _ = allowTeardownToFinish.wait(timeout: .now() + 1)
        }
        server.startLifecycleSourcesForTesting()

        DispatchQueue.main.async {
            signals.onSignal?(.terminate)
        }
        await fulfillment(of: [teardownEntered], timeout: 1)
        await fulfillment(of: [termination], timeout: 1)
        XCTAssertEqual(terminationCount, 1)

        // 停止中的重复信号直接忽略；放行正常清理后，迟到完成不能再次退出。
        DispatchQueue.main.async {
            signals.onSignal?(.interrupt)
        }
        allowTeardownToFinish.signal()
        try? await Task.sleep(nanoseconds: 400_000_000)
        XCTAssertEqual(terminationCount, 1)
        XCTAssertEqual(signals.stopCount, 1)
    }

    func testSessionEndingPowerOffAndSignalServiceStoppingUseInjectedSources() async throws {
        let powerOffLifecycle = T25FakeLifecycleMonitor()
        let powerOffStopped = expectation(description: "电源关闭已开始异步清理")
        powerOffLifecycle.onStop = { powerOffStopped.fulfill() }
        let powerOffSignals = T25FakeSignalSource()
        let powerOffServer = MacStreamServer(
            options: MacServerOptions(),
            systemLifecycleMonitor: powerOffLifecycle,
            terminationSignalSource: powerOffSignals,
            screenCaptureAccessProvider: { true },
            processTerminationHandler: {}
        )
        powerOffServer.displayStreamRebuildHookForTesting = { _, _, _ in }
        powerOffServer.startLifecycleSourcesForTesting()
        let powerOffPhone = try authenticateT25Channel(
            server: powerOffServer,
            secret: Data(repeating: 0x36, count: 32),
            protocolVersion: 3
        )
        powerOffLifecycle.onWillPowerOff?()
        await fulfillment(of: [powerOffStopped], timeout: 2)
        XCTAssertTrue(powerOffPhone.sentMessages.contains {
            $0 == .sessionEnding(SessionEndingPayload(reason: .systemPowerOff))
        })
        XCTAssertEqual(powerOffLifecycle.stopCount, 1)

        let stoppingLifecycle = T25FakeLifecycleMonitor()
        let stoppingSignals = T25FakeSignalSource()
        let termination = expectation(description: "服务停止清理完成后退出")
        var terminationCount = 0
        let stoppingServer = MacStreamServer(
            options: MacServerOptions(),
            systemLifecycleMonitor: stoppingLifecycle,
            terminationSignalSource: stoppingSignals,
            screenCaptureAccessProvider: { true },
            processTerminationHandler: {
                terminationCount += 1
                termination.fulfill()
            }
        )
        stoppingServer.displayStreamRebuildHookForTesting = { _, _, _ in }
        stoppingServer.startLifecycleSourcesForTesting()
        let stoppingPhone = try authenticateT25Channel(
            server: stoppingServer,
            secret: Data(repeating: 0x37, count: 32),
            protocolVersion: 3
        )
        stoppingSignals.onSignal?(.terminate)
        await fulfillment(of: [termination], timeout: 2)
        XCTAssertTrue(stoppingPhone.sentMessages.contains {
            $0 == .sessionEnding(SessionEndingPayload(reason: .serviceStopping))
        })
        XCTAssertEqual(terminationCount, 1)
        XCTAssertEqual(stoppingSignals.stopCount, 1)
    }

    func testSessionEndingReportsScreenCapturePermissionWhenCaptureStartFails() throws {
        let lifecycle = T25FakeLifecycleMonitor()
        let signals = T25FakeSignalSource()
        let server = MacStreamServer(
            options: MacServerOptions(),
            systemLifecycleMonitor: lifecycle,
            terminationSignalSource: signals,
            screenCaptureAccessProvider: { false },
            processTerminationHandler: {}
        )
        server.displayStreamRebuildHookForTesting = { _, _, _ in
            throw T25TestError.capturePermissionDenied
        }
        let phone = try authenticateT25Channel(
            server: server,
            secret: Data(repeating: 0x38, count: 32),
            protocolVersion: 3
        )
        XCTAssertTrue(phone.sentMessages.contains {
            $0 == .sessionEnding(SessionEndingPayload(reason: .screenCapturePermissionMissing))
        })
        XCTAssertTrue(phone.isClosed)
    }

    func testMacServerSendsRelayConfigurationOnlyToProtocolV2Clients() throws {
        final class InMemoryTransportChannel: MessageTransportChannel {
            let remoteDescription: String
            var onMessage: ((ProtocolMessage) -> Void)?
            var onDisconnect: ((Error?) -> Void)?
            private(set) var sentMessages: [ProtocolMessage] = []
            private(set) var isClosed = false

            init(remoteDescription: String) {
                self.remoteDescription = remoteDescription
            }

            func start() {}

            func send(_ message: ProtocolMessage, completion: ((Error?) -> Void)?) {
                sentMessages.append(message)
                completion?(nil)
            }

            func close() {
                guard !isClosed else { return }
                isClosed = true
                onDisconnect?(nil)
            }
        }

        let secret = try PairingCrypto.generateRandomBytes(count: 32)
        let relayConfig = try RelayConfiguration(url: "wss://relay.example.com/koala-relay", token: "v2-push-test-token")
        let server = MacStreamServer(options: MacServerOptions(relayConfiguration: relayConfig))
        server.displayStreamRebuildHookForTesting = { _, _, _ in }

        func performClientAuth(protocolVersion: UInt16, path: SessionConnectionPath) throws -> [ProtocolMessage] {
            let channel = InMemoryTransportChannel(remoteDescription: "mock-\(protocolVersion)")
            server.attachTestChannel(channel, masterSecret: secret, connectionPath: path)

            let hello = HelloPayload(
                protocolVersion: protocolVersion,
                deviceModel: "iPhone",
                screenWidthPoints: 440,
                screenHeightPoints: 956,
                screenScale: 3.0,
                safeAreaInsets: SafeAreaInsetsPayload(top: 0, bottom: 0)
            )
            channel.onMessage?(.hello(hello))

            guard let firstMsg = channel.sentMessages.first,
                  case .authenticationChallenge(let challenge) = firstMsg else {
                XCTFail("Expected authenticationChallenge for v\(protocolVersion)")
                return []
            }
            let clientNonce = try PairingCrypto.generateRandomBytes(count: 32)
            let response = try PairingCrypto.makeClientAuthenticationResponse(
                masterSecret: secret,
                protocolVersion: protocolVersion,
                serverNonce: challenge.serverNonce,
                clientNonce: clientNonce
            )
            channel.onMessage?(response)
            server.flushSessionSetupQueueForTesting()
            return channel.sentMessages
        }

        // 1. Legacy v1 client: succeeds auth, NEVER receives .relayConfiguration (v1 would fail decoding 0x70)
        let v1Messages = try performClientAuth(protocolVersion: 1, path: .usb)
        XCTAssertEqual(server.activeSessionConnectionPathForTesting(), .usb)
        XCTAssertTrue(v1Messages.contains(where: {
            if case .authenticationResult(let res) = $0 { return res.isAuthenticated }
            return false
        }))
        XCTAssertFalse(v1Messages.contains(where: {
            if case .relayConfiguration = $0 { return true }
            return false
        }), "绝对不能给 protocolVersion == 1 的旧版客户端下发中继配置消息")

        // 2. Protocol v2 client: succeeds auth AND receives .relayConfiguration right after .authenticationResult
        let v2Messages = try performClientAuth(protocolVersion: 2, path: .relay)
        XCTAssertEqual(server.activeSessionConnectionPathForTesting(), .relay)
        let authIndex = v2Messages.firstIndex(where: {
            if case .authenticationResult(let res) = $0 { return res.isAuthenticated }
            return false
        })
        let relayIndex = v2Messages.firstIndex(where: {
            if case .relayConfiguration(let payload) = $0 {
                return payload == RelayConfigurationPayload(
                    url: "wss://relay.example.com/koala-relay",
                    token: "v2-push-test-token"
                )
            }
            return false
        })
        XCTAssertNotNil(authIndex)
        XCTAssertNotNil(relayIndex)
        if let a = authIndex, let r = relayIndex {
            XCTAssertGreaterThan(r, a, "中继配置消息必须在 authenticationResult 之后下发")
        }
    }

    func testMacServerUSBAuthenticationTakesOverRelayWithoutTearingDownReplacement() throws {
        final class SwitchChannel: MessageTransportChannel {
            let remoteDescription: String
            var onMessage: ((ProtocolMessage) -> Void)?
            var onDisconnect: ((Error?) -> Void)?
            private(set) var sentMessages: [ProtocolMessage] = []
            private(set) var isClosed = false

            init(remoteDescription: String) {
                self.remoteDescription = remoteDescription
            }

            func start() {}
            func send(_ message: ProtocolMessage, completion: ((Error?) -> Void)?) {
                sentMessages.append(message)
                completion?(nil)
            }
            func close() {
                guard !isClosed else { return }
                isClosed = true
                onDisconnect?(nil)
            }
        }

        let secret = try PairingCrypto.generateRandomBytes(count: 32)
        let server = MacStreamServer(options: MacServerOptions())
        var displayRebuildCount = 0
        server.displayStreamRebuildHookForTesting = { _, _, _ in
            displayRebuildCount += 1
        }

        func authenticate(path: SessionConnectionPath) throws -> SwitchChannel {
            let channel = SwitchChannel(remoteDescription: path.rawValue)
            server.attachTestChannel(channel, masterSecret: secret, connectionPath: path)
            channel.onMessage?(
                .hello(
                    HelloPayload(
                        protocolVersion: 2,
                        deviceModel: "iPhone",
                        screenWidthPoints: 440,
                        screenHeightPoints: 956,
                        screenScale: 3,
                        safeAreaInsets: SafeAreaInsetsPayload(top: 0, bottom: 0)
                    )
                )
            )
            guard let first = channel.sentMessages.first,
                  case .authenticationChallenge(let challenge) = first else {
                XCTFail("未取得认证挑战")
                return channel
            }
            let nonce = try PairingCrypto.generateRandomBytes(count: 32)
            let hmac = try PairingCrypto.computeClientHMAC(
                masterSecret: secret,
                serverNonce: challenge.serverNonce,
                clientNonce: nonce
            )
            channel.onMessage?(
                .authenticationResponse(
                    AuthenticationResponsePayload(clientNonce: nonce, clientHMAC: hmac)
                )
            )
            server.flushSessionSetupQueueForTesting()
            return channel
        }

        let relayChannel = try authenticate(path: .relay)
        XCTAssertEqual(server.activeSessionConnectionPathForTesting(), .relay)
        XCTAssertEqual(displayRebuildCount, 1)

        _ = try authenticate(path: .usb)
        XCTAssertTrue(relayChannel.isClosed, "USB 认证成功后必须关闭旧中继通道")
        XCTAssertEqual(
            server.activeSessionConnectionPathForTesting(),
            .usb,
            "旧中继通道的断开回调不得清理刚接管的新 USB 会话"
        )
        XCTAssertEqual(displayRebuildCount, 2, "路径切换复用虚拟显示器并为新会话更新采集，不经过销毁重建")
    }

    func testRelayPumpStopAndOwnerReleaseCloseWebSocketAndLocalTCP() throws {
        final class ClosingTCPStream: RelayByteStreamConnection, @unchecked Sendable {
            private let lock = NSLock()
            private var closed = false
            var isClosed: Bool {
                lock.lock()
                defer { lock.unlock() }
                return closed
            }
            func receiveChunk(
                maximumLength: Int,
                completion: @escaping @Sendable (Result<Data?, Error>) -> Void
            ) {}
            func sendChunk(_ data: Data, completion: @escaping @Sendable (Error?) -> Void) {
                completion(nil)
            }
            func close() {
                lock.lock()
                closed = true
                lock.unlock()
            }
        }

        final class ClosingWebSocket: RelayWebSocketConnection, @unchecked Sendable {
            private let lock = NSLock()
            private var closed = false
            var isClosed: Bool {
                lock.lock()
                defer { lock.unlock() }
                return closed
            }
            func receiveMessage(
                completion: @escaping @Sendable (Result<RelayWebSocketMessage, Error>) -> Void
            ) {}
            func sendBinary(_ data: Data, completion: @escaping @Sendable (Error?) -> Void) {
                completion(nil)
            }
            func sendPing(completion: @escaping @Sendable (Error?) -> Void) {
                completion(nil)
            }
            func close() {
                lock.lock()
                closed = true
                lock.unlock()
            }
        }

        let tcp = ClosingTCPStream()
        let webSocket = ClosingWebSocket()
        var pump: RelayBidirectionalPump? = RelayBidirectionalPump(
            tcpConnection: tcp,
            webSocketConnection: webSocket,
            label: "test.mac.relaypump.stop-release"
        )
        pump?.start()
        pump?.stop()
        pump = nil

        let deadline = Date().addingTimeInterval(1.0)
        while (!tcp.isClosed || !webSocket.isClosed) && Date() < deadline {
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.01))
        }
        XCTAssertTrue(tcp.isClosed, "转发器释放后必须关闭本机 TCP")
        XCTAssertTrue(webSocket.isClosed, "转发器释放后必须关闭 WebSocket")
    }

    func testPosixTransportChannelReleaseClosesDescriptorThroughReadSourceCancellation() throws {
        var fileDescriptors: [Int32] = [-1, -1]
        XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &fileDescriptors), 0)
        let peerDescriptor = fileDescriptors[1]
        defer { Darwin.close(peerDescriptor) }

        var channel: PosixSocketTransportChannel? = PosixSocketTransportChannel(
            fileDescriptor: fileDescriptors[0],
            description: "test-posix-release"
        )
        channel?.start()
        Thread.sleep(forTimeInterval: 0.05)
        channel = nil

        let flags = fcntl(peerDescriptor, F_GETFL)
        _ = fcntl(peerDescriptor, F_SETFL, flags | O_NONBLOCK)
        var observedEOF = false
        for _ in 0..<100 {
            var byte: UInt8 = 0
            let count = Darwin.read(peerDescriptor, &byte, 1)
            if count == 0 {
                observedEOF = true
                break
            }
            if count < 0 && (errno == EAGAIN || errno == EWOULDBLOCK) {
                usleep(10_000)
                continue
            }
            break
        }
        XCTAssertTrue(observedEOF, "通道释放后读源取消处理器必须关闭描述符，对端应读到 EOF")
    }

    func testMacRelayBridgeExponentialBackoffAnd4429Eviction() throws {
        XCTAssertEqual(MacRelayBridge.computeBackoffDelaySeconds(failureCount: 1), 1.0, accuracy: 0.001)
        XCTAssertEqual(MacRelayBridge.computeBackoffDelaySeconds(failureCount: 2), 2.0, accuracy: 0.001)
        XCTAssertEqual(MacRelayBridge.computeBackoffDelaySeconds(failureCount: 3), 4.0, accuracy: 0.001)
        XCTAssertEqual(MacRelayBridge.computeBackoffDelaySeconds(failureCount: 4), 8.0, accuracy: 0.001)
        XCTAssertEqual(MacRelayBridge.computeBackoffDelaySeconds(failureCount: 5), 16.0, accuracy: 0.001)
        XCTAssertEqual(MacRelayBridge.computeBackoffDelaySeconds(failureCount: 6), 30.0, accuracy: 0.001)
        XCTAssertEqual(MacRelayBridge.computeBackoffDelaySeconds(failureCount: 9), 30.0, accuracy: 0.001)

        // Spin up a loopback WebSocket server that evicts the 1st standby with 4429 (`standby_replaced`)
        // and keeps the 2nd standby alive after backoff.
        let fakeRelay = LoopbackFakeWebSocketRelay(evictFirstMacStandbyWith4429: true, expectedBearerToken: "backoff-test-token")
        try fakeRelay.start()
        defer { fakeRelay.stop() }

        let secret = try PairingCrypto.generateRandomBytes(count: 32)
        let roomID = try PairingCrypto.deriveRelayRoomIdentifier(from: secret)
        let relayConfig = try RelayConfiguration(
            url: "ws://127.0.0.1:\(fakeRelay.port)/koala-relay",
            token: "backoff-test-token"
        )

        let logCollector = LockedLogCollector()
        let evictedLogged = expectation(description: "收到 4429 后记录不可达并进入退避，不立即紧密重试")
        evictedLogged.assertForOverFulfill = false
        let reconnectedAfterBackoff = expectation(description: "退避结束后成功建立第 2 条待命连接")

        let bridge = MacRelayBridge(
            relayConfiguration: relayConfig,
            roomIdentifier: roomID,
            localTLSListenerPortProvider: { 49999 },
            initialBackoffSeconds: 0.25,
            maximumBackoffSeconds: 1.0,
            stableStandbyResetSeconds: 2.0,
            enablePathMonitor: false
        ) { line in
            let count4429 = logCollector.appendAndCount(line, matchingSubstring: "4429")
            if count4429 == 1 {
                evictedLogged.fulfill()
            }
        }
        fakeRelay.onMacStandbyAccepted = { attemptNumber in
            if attemptNumber == 2 {
                reconnectedAfterBackoff.fulfill()
            }
        }

        let startTime = Date()
        bridge.start()
        defer { bridge.stop() }

        wait(for: [evictedLogged], timeout: 3.0)
        // Immediately after 4429, consecutiveFailureCount must be 1 (not reset to 0 by brief didOpen!)
        XCTAssertGreaterThanOrEqual(bridge.consecutiveFailureCountSnapshot, 1)

        wait(for: [reconnectedAfterBackoff], timeout: 3.0)
        let elapsed = Date().timeIntervalSince(startTime)
        XCTAssertGreaterThanOrEqual(elapsed, 0.20, "4429 关闭后必须按退避延迟重连，不能立即重试")

        let allLogs = logCollector.snapshot()
        for line in allLogs {
            XCTAssertFalse(line.contains("backoff-test-token"), "日志绝不能包含令牌: \(line)")
            XCTAssertFalse(line.contains(roomID), "日志绝不能包含完整 64 位房间号: \(line)")
        }
    }

    func testMacRelayBridgeWakeRebuildsStandbyImmediatelyAndResetsBackoff() throws {
        let fakeRelay = LoopbackFakeWebSocketRelay(
            evictFirstMacStandbyWith4429: true,
            expectedBearerToken: "{{SECRET_4zk8tbab}}"
        )
        try fakeRelay.start()
        defer { fakeRelay.stop() }
        let secret = Data(repeating: 0x49, count: 32)
        let roomID = try PairingCrypto.deriveRelayRoomIdentifier(from: secret)
        let relayConfig = try RelayConfiguration(
            url: "ws://127.0.0.1:\(fakeRelay.port)/koala-relay",
            token: "{{SECRET_4zk8tbab}}"
        )
        let enteredBackoff = expectation(description: "首条待命连接被关闭后进入长退避")
        let rebuiltAfterWake = expectation(description: "唤醒后立即建立第二条待命连接")
        let bridge = MacRelayBridge(
            relayConfiguration: relayConfig,
            roomIdentifier: roomID,
            localTLSListenerPortProvider: { 49999 },
            initialBackoffSeconds: 30,
            maximumBackoffSeconds: 30,
            stableStandbyResetSeconds: 5,
            enablePathMonitor: false
        ) { line in
            if line.contains("4429") {
                enteredBackoff.fulfill()
            }
        }
        fakeRelay.onMacStandbyAccepted = { attempt in
            if attempt == 2 {
                rebuiltAfterWake.fulfill()
            }
        }
        bridge.start()
        defer { bridge.stop() }
        wait(for: [enteredBackoff], timeout: 3)
        XCTAssertGreaterThanOrEqual(bridge.consecutiveFailureCountSnapshot, 1)

        let wakeStart = Date()
        bridge.recoverAfterWake()
        wait(for: [rebuiltAfterWake], timeout: 1)
        XCTAssertLessThan(Date().timeIntervalSince(wakeStart), 1.0, "不能等待 30 秒退避计时器")
        XCTAssertEqual(bridge.consecutiveFailureCountSnapshot, 0)
    }

    func testMacRelayBridgePairsViaFakeWebSocketRelayAndStreamsTLSPSKRoundTrip() throws {
        let dummyToken = "loopback-integration-token"
        let secret = try PairingCrypto.generateRandomBytes(count: 32)
        let roomID = try PairingCrypto.deriveRelayRoomIdentifier(from: secret)

        // 1. Start local 127.0.0.1 ephemeral TLS-PSK NWListener (mirroring MacStreamServer's relayLoopbackListener)
        let tlsListenerParams = try NetworkParametersBuilder.makeParameters(
            enableTLS: true,
            masterSecret: secret,
            loopbackOnlyPort: 0
        )
        let localTLSListener = try NWListener(using: tlsListenerParams)
        let listenerReady = expectation(description: "本机回环 TLS-PSK 监听器就绪")
        let localTLSPortBox = LockedValueBox<UInt16>(0)
        let acceptedServerChannelsBox = LockedValueBox<[NWConnectionTransportChannel]>([])
        let localListenerAcceptedCountBox = LockedValueBox<Int>(0)

        let serverAuthCompleted = expectation(description: "服务端经中继完成 TLS-PSK + HMAC 认证并回包 Pong")
        let serverGate = ServerSessionSecurityGate(masterSecret: secret)

        localTLSListener.stateUpdateHandler = { state in
            if case .ready = state {
                localTLSPortBox.set(localTLSListener.port?.rawValue ?? 0)
                listenerReady.fulfill()
            }
        }
        localTLSListener.newConnectionHandler = { incomingConn in
            localListenerAcceptedCountBox.mutate { $0 += 1 }

            let serverChannel = NWConnectionTransportChannel(connection: incomingConn)
            acceptedServerChannelsBox.mutate { $0.append(serverChannel) }

            serverChannel.onMessage = { msg in
                do {
                    let decision = try serverGate.processIncomingMessage(msg)
                    switch decision {
                    case .sendChallenge(let challenge):
                        serverChannel.send(.authenticationChallenge(challenge))
                    case .authenticationSucceeded(let okResult, _):
                        serverChannel.send(.authenticationResult(okResult))
                    case .allowAuthenticatedMessage(let verified):
                        if case .ping(let ping) = verified {
                            serverChannel.send(
                                .pong(
                                    PingPongPayload(
                                        sequenceNumber: ping.sequenceNumber,
                                        clientTimestampNanoseconds: ping.clientTimestampNanoseconds,
                                        serverTimestampNanoseconds: 123_456
                                    )
                                )
                            ) { _ in
                                serverAuthCompleted.fulfill()
                            }
                        }
                    case .authenticationRejected:
                        XCTFail("Unexpected auth rejection")
                    }
                } catch {
                    XCTFail("Server gate error: \(error)")
                }
            }
            serverChannel.start()
        }
        localTLSListener.start(queue: DispatchQueue(label: "test.local.tls.listener"))
        defer {
            localTLSListener.cancel()
            acceptedServerChannelsBox.get().forEach { $0.close() }
        }
        wait(for: [listenerReady], timeout: 3.0)
        let resolvedLocalTLSPort = localTLSPortBox.get()
        XCTAssertGreaterThan(resolvedLocalTLSPort, 0)

        // 2. Start Network.framework fake WebSocket relay (NWListener + NWProtocolWebSocket)
        let fakeRelay = LoopbackFakeWebSocketRelay(
            evictFirstMacStandbyWith4429: false,
            expectedBearerToken: dummyToken
        )
        try fakeRelay.start()
        defer { fakeRelay.stop() }

        let firstStandbyReady = expectation(description: "Mac 建立首条待命 WebSocket 连接")
        let replacementStandbyReady = expectation(description: "收到 paired 后立即补建第 2 条待命 WebSocket 连接")
        fakeRelay.onMacStandbyAccepted = { attempt in
            if attempt == 1 {
                firstStandbyReady.fulfill()
            } else if attempt == 2 {
                replacementStandbyReady.fulfill()
            }
        }

        let logCollector = LockedLogCollector()
        let relayConfig = try RelayConfiguration(
            url: "ws://127.0.0.1:\(fakeRelay.port)/koala-relay",
            token: dummyToken
        )
        let macBridge = MacRelayBridge(
            relayConfiguration: relayConfig,
            roomIdentifier: roomID,
            localTLSListenerPortProvider: { localTLSPortBox.get() },
            initialBackoffSeconds: 0.2,
            maximumBackoffSeconds: 1.0,
            enablePathMonitor: false
        ) { line in
            logCollector.append(line)
        }
        macBridge.start()
        defer { macBridge.stop() }

        wait(for: [firstStandbyReady], timeout: 3.0)

        // Verify Mac has NOT connected to local TLS-PSK listener before `paired`, and sent 0 pre-paired binary bytes!
        XCTAssertEqual(localListenerAcceptedCountBox.get(), 0, "Mac 桥接在收到 paired 之前绝不能连接本机 TLS-PSK 监听器")
        XCTAssertFalse(fakeRelay.didReceiveBinaryBeforePaired, "收到 paired 之前绝不能发送任何二进制 WebSocket 消息")

        // 3. Connect simulated phone side through a local TCP -> WebSocket bridge using PrePairedBufferingByteStream + RelayBidirectionalPump
        let phoneLocalListenerParams = try NetworkParametersBuilder.makeParameters(
            enableTLS: false,
            masterSecret: nil,
            loopbackOnlyPort: 0
        )
        let phoneLocalListener = try NWListener(using: phoneLocalListenerParams)
        let phoneListenerReady = expectation(description: "模拟手机端本地回环桥接监听就绪")
        let phoneLocalPortBox = LockedValueBox<UInt16>(0)
        let phonePumpBox = LockedValueBox<RelayBidirectionalPump?>(nil)
        let phoneWSBox = LockedValueBox<URLSessionRelayWebSocketConnection?>(nil)

        phoneLocalListener.stateUpdateHandler = { state in
            if case .ready = state {
                phoneLocalPortBox.set(phoneLocalListener.port?.rawValue ?? 0)
                phoneListenerReady.fulfill()
            }
        }
        phoneLocalListener.newConnectionHandler = { acceptedLocalConn in
            acceptedLocalConn.start(queue: DispatchQueue(label: "test.phone.local.accepted"))
            let prePairedStream = PrePairedBufferingByteStream(
                underlying: NWRelayByteStreamConnection(connection: acceptedLocalConn)
            )
            prePairedStream.startPrePairedBuffering()

            guard let phoneURL = try? relayConfig.endpointURL(role: .phone, roomIdentifier: roomID) else {
                XCTFail("Invalid phone relay URL")
                return
            }
            RelayWebSocketConnector.shared.connect(
                url: phoneURL,
                authorizationHeader: relayConfig.authorizationHeaderValue
            ) { result in
                guard case .success(let phoneWS) = result else {
                    XCTFail("Phone WebSocket handshake failed: \(result)")
                    return
                }
                phoneWSBox.set(phoneWS)
                phoneWS.waitForPairedControlFrame { pairedResult in
                    guard case .success = pairedResult else {
                        XCTFail("Phone waitForPairedControlFrame failed: \(pairedResult)")
                        return
                    }
                    let pump = RelayBidirectionalPump(
                        tcpConnection: prePairedStream,
                        webSocketConnection: phoneWS,
                        label: "test.phone.relaypump"
                    )
                    phonePumpBox.set(pump)
                    pump.start()
                }
            }
        }
        phoneLocalListener.start(queue: DispatchQueue(label: "test.phone.local.listener"))
        defer {
            phonePumpBox.get()?.stop()
            phoneWSBox.get()?.close()
            phoneLocalListener.cancel()
        }
        wait(for: [phoneListenerReady], timeout: 3.0)

        // 4. Launch real TLS-PSK client NWConnection -> phoneLocalPort -> FakeWebSocketRelay -> MacRelayBridge -> localTLSListener
        let clientTLSParams = try NetworkParametersBuilder.makeParameters(
            enableTLS: true,
            masterSecret: secret
        )
        let clientConn = NWConnection(
            host: .ipv4(.loopback),
            port: NWEndpoint.Port(rawValue: phoneLocalPortBox.get())!,
            using: clientTLSParams
        )
        let clientChannel = NWConnectionTransportChannel(connection: clientConn)
        defer { clientChannel.close() }

        let pongReceived = expectation(description: "客户端经假 WebSocket 中继完成 TLS-PSK + HMAC 双向认证并收到 Pong")
        var clientNonceUsed = Data()
        var challengeNonceReceived = Data()

        let hello = HelloPayload(
            deviceModel: "iPhone",
            screenWidthPoints: 440,
            screenHeightPoints: 956,
            screenScale: 3.0,
            safeAreaInsets: SafeAreaInsetsPayload(top: 0, bottom: 0)
        )
        clientChannel.onReady = {
            clientChannel.send(.hello(hello))
        }
        clientChannel.onMessage = { msg in
            switch msg {
            case .authenticationChallenge(let challenge):
                challengeNonceReceived = challenge.serverNonce
                if let cNonce = try? PairingCrypto.generateRandomBytes(count: 32),
                   let response = try? PairingCrypto.makeClientAuthenticationResponse(
                       masterSecret: secret,
                       protocolVersion: hello.protocolVersion,
                       serverNonce: challenge.serverNonce,
                       clientNonce: cNonce
                   ) {
                    clientNonceUsed = cNonce
                    clientChannel.send(response)
                }
            case .authenticationResult(let result):
                XCTAssertTrue(result.isAuthenticated)
                let validServer = (try? PairingCrypto.verifyServerHMAC(
                    result.serverHMAC,
                    masterSecret: secret,
                    serverNonce: challengeNonceReceived,
                    clientNonce: clientNonceUsed
                )) ?? false
                XCTAssertTrue(validServer)
                clientChannel.send(
                    .ping(
                        PingPongPayload(
                            sequenceNumber: 77,
                            clientTimestampNanoseconds: 987_654,
                            serverTimestampNanoseconds: 0
                        )
                    )
                )
            case .pong(let pong):
                XCTAssertEqual(pong.sequenceNumber, 77)
                XCTAssertEqual(pong.clientTimestampNanoseconds, 987_654)
                XCTAssertEqual(pong.serverTimestampNanoseconds, 123_456)
                pongReceived.fulfill()
            default:
                break
            }
        }
        clientChannel.start()

        wait(for: [replacementStandbyReady, serverAuthCompleted, pongReceived], timeout: 5.0)
        XCTAssertFalse(fakeRelay.didReceiveBinaryBeforePaired, "全流程中配对完成前两端均未发送二进制消息")
        XCTAssertTrue(fakeRelay.didVerifyAuthorizationHeader, "Mac 与手机连接中继均携带了正确的 Authorization Bearer 头")

        let finalLogs = logCollector.snapshot()
        XCTAssertTrue(finalLogs.contains(where: { $0.contains("[Relay] 已连上中继（127.0.0.1:\(fakeRelay.port)）") }), "缺少已连上中继日志: \(finalLogs)")
        XCTAssertTrue(finalLogs.contains("[Relay] 手机经中继连入"), "缺少手机经中继连入日志: \(finalLogs)")
        for line in finalLogs {
            XCTAssertFalse(line.contains(dummyToken), "日志绝不能泄露令牌: \(line)")
            XCTAssertFalse(line.contains(roomID), "日志绝不能泄露完整房间号: \(line)")
        }
    }
}

private final class LockedValueBox<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: Value

    init(_ initial: Value) {
        self.storage = initial
    }

    func get() -> Value {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }

    func set(_ newValue: Value) {
        lock.lock()
        storage = newValue
        lock.unlock()
    }

    func mutate(_ body: (inout Value) -> Void) {
        lock.lock()
        body(&storage)
        lock.unlock()
    }
}

private final class LockedLogCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var lines: [String] = []

    func append(_ line: String) {
        lock.lock()
        lines.append(line)
        lock.unlock()
    }

    func appendAndCount(_ line: String, matchingSubstring: String) -> Int {
        lock.lock()
        defer { lock.unlock() }
        lines.append(line)
        return lines.filter { $0.contains(matchingSubstring) }.count
    }

    func snapshot() -> [String] {
        lock.lock()
        defer { lock.unlock() }
        return lines
    }
}

/// 基于 `Network.framework`（`NWListener` + `NWProtocolWebSocket`）的本机回环假中继服务器，
/// 用于集成测试验证 `paired` 时序、配对前二进制违规检查（`1008`）、`4429` 待命挤出、补充待命与双向二进制转发。
private final class LoopbackFakeWebSocketRelay: @unchecked Sendable {
    private let evictFirstMacStandbyWith4429: Bool
    private let expectedBearerToken: String?
    private let queue = DispatchQueue(label: KoalaIdentifiers.queueLabel("tests.fakerelay"))
    private var listener: NWListener?
    private(set) var port: UInt16 = 0

    private var macStandbyConnections: [NWConnection] = []
    private var macStandbyAcceptCount = 0
    private var allConnections: [NWConnection] = []
    private var peerByConnectionID: [ObjectIdentifier: NWConnection] = [:]

    private let stateLock = NSLock()
    private var _didReceiveBinaryBeforePaired = false
    private var _didVerifyAuthorizationHeader = true

    var onMacStandbyAccepted: (@Sendable (Int) -> Void)?

    var didReceiveBinaryBeforePaired: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _didReceiveBinaryBeforePaired
    }

    var didVerifyAuthorizationHeader: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _didVerifyAuthorizationHeader
    }

    init(evictFirstMacStandbyWith4429: Bool, expectedBearerToken: String?) {
        self.evictFirstMacStandbyWith4429 = evictFirstMacStandbyWith4429
        self.expectedBearerToken = expectedBearerToken
    }

    func start() throws {
        let tcpOptions = NWProtocolTCP.Options()
        tcpOptions.noDelay = true
        let parameters = NWParameters(tls: nil, tcp: tcpOptions)
        let wsOptions = NWProtocolWebSocket.Options()
        wsOptions.autoReplyPing = true

        let pendingRolesBox = LockedValueBox<[RelayEndpointRole]>([])

        wsOptions.setClientRequestHandler(queue) { [weak self] _, headers in
            guard let self = self else {
                return NWProtocolWebSocket.Response(status: .reject, subprotocol: nil)
            }
            if let expected = self.expectedBearerToken {
                let expectedVal = "Bearer \(expected)"
                let matched = headers.contains { name, value in
                    name.caseInsensitiveCompare("Authorization") == .orderedSame && value == expectedVal
                }
                if !matched {
                    self.stateLock.lock()
                    self._didVerifyAuthorizationHeader = false
                    self.stateLock.unlock()
                    return NWProtocolWebSocket.Response(status: .reject, subprotocol: nil)
                }
            }
            // Also inspect role hint header or URI path if exposed; URLSession sends standard WebSocket upgrade.
            // Since Mac connects standby first and Phone connects when client starts, we also inspect `:path` or order if path isn't in additionalHeaders.
            var detectedRole: RelayEndpointRole?
            for (name, value) in headers {
                if value.contains("/v1/phone") {
                    detectedRole = .phone
                } else if value.contains("/v1/mac") {
                    detectedRole = .mac
                }
                _ = name
            }
            if let detectedRole = detectedRole {
                pendingRolesBox.mutate { $0.append(detectedRole) }
            }
            return NWProtocolWebSocket.Response(status: .accept, subprotocol: nil)
        }

        parameters.defaultProtocolStack.applicationProtocols.insert(wsOptions, at: 0)
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        parameters.acceptLocalOnly = true

        let nwListener = try NWListener(using: parameters)
        let readySemaphore = DispatchSemaphore(value: 0)

        nwListener.stateUpdateHandler = { [weak self, weak nwListener] state in
            if case .ready = state {
                self?.port = nwListener?.port?.rawValue ?? 0
                readySemaphore.signal()
            }
        }

        nwListener.newConnectionHandler = { [weak self] conn in
            guard let self = self else { return }
            self.allConnections.append(conn)
            conn.stateUpdateHandler = { [weak self] state in
                guard let self = self else { return }
                if case .ready = state {
                    var explicitRole: RelayEndpointRole?
                    pendingRolesBox.mutate { roles in
                        if !roles.isEmpty {
                            explicitRole = roles.removeFirst()
                        }
                    }
                    self.handleReadyWebSocketConnection(conn, explicitRole: explicitRole)
                }
            }
            conn.start(queue: self.queue)
        }

        self.listener = nwListener
        nwListener.start(queue: queue)
        _ = readySemaphore.wait(timeout: .now() + 3.0)
    }

    func stop() {
        queue.sync {
            listener?.cancel()
            listener = nil
            for conn in allConnections {
                conn.cancel()
            }
            allConnections.removeAll()
            macStandbyConnections.removeAll()
            peerByConnectionID.removeAll()
        }
    }

    private func handleReadyWebSocketConnection(_ conn: NWConnection, explicitRole: RelayEndpointRole?) {
        let role: RelayEndpointRole
        if let explicitRole = explicitRole {
            role = explicitRole
        } else if macStandbyConnections.isEmpty || (evictFirstMacStandbyWith4429 && macStandbyAcceptCount < 2) {
            role = .mac
        } else {
            role = .phone
        }

        switch role {
        case .mac:
            macStandbyAcceptCount += 1
            let currentAttempt = macStandbyAcceptCount
            if evictFirstMacStandbyWith4429 && currentAttempt == 1 {
                onMacStandbyAccepted?(currentAttempt)
                sendCloseFrame(on: conn, code: 4429, reason: "standby_replaced")
                return
            }
            macStandbyConnections.append(conn)
            armUnifiedReceiveLoop(on: conn)
            onMacStandbyAccepted?(currentAttempt)

        case .phone:
            guard let newestMacStandby = macStandbyConnections.popLast() else {
                sendCloseFrame(on: conn, code: 4404, reason: "mac_offline")
                return
            }
            peerByConnectionID[ObjectIdentifier(newestMacStandby)] = conn
            peerByConnectionID[ObjectIdentifier(conn)] = newestMacStandby
            armUnifiedReceiveLoop(on: conn)

            let pairedJSON = Data(#"{"type":"paired","v":1}"#.utf8)
            sendTextFrame(on: newestMacStandby, payload: pairedJSON) { [weak self] in
                self?.sendTextFrame(on: conn, payload: pairedJSON) {}
            }
        }
    }

    private func sendTextFrame(on conn: NWConnection, payload: Data, completion: @escaping @Sendable () -> Void) {
        let meta = NWProtocolWebSocket.Metadata(opcode: .text)
        let ctx = NWConnection.ContentContext(identifier: "paired", metadata: [meta])
        conn.send(content: payload, contentContext: ctx, isComplete: true, completion: .contentProcessed { _ in
            completion()
        })
    }

    private func sendCloseFrame(on conn: NWConnection, code: UInt16, reason: String) {
        let meta = NWProtocolWebSocket.Metadata(opcode: .close)
        if code >= 4000 {
            meta.closeCode = .privateCode(code)
        } else {
            meta.closeCode = .protocolCode(.policyViolation)
        }
        let ctx = NWConnection.ContentContext(identifier: "close", isFinal: true, metadata: [meta])
        conn.send(content: Data(reason.utf8), contentContext: ctx, isComplete: true, completion: .contentProcessed { _ in
            conn.cancel()
        })
    }

    private func armUnifiedReceiveLoop(on source: NWConnection) {
        source.receiveMessage { [weak self] content, context, _, error in
            guard let self = self else { return }
            let peer = self.peerByConnectionID[ObjectIdentifier(source)]
            if error != nil {
                peer?.cancel()
                return
            }
            guard let meta = context?.protocolMetadata(definition: NWProtocolWebSocket.definition) as? NWProtocolWebSocket.Metadata else {
                peer?.cancel()
                return
            }
            switch meta.opcode {
            case .binary:
                guard let destination = peer else {
                    self.stateLock.lock()
                    self._didReceiveBinaryBeforePaired = true
                    self.stateLock.unlock()
                    self.sendCloseFrame(on: source, code: 1008, reason: "data_before_paired")
                    return
                }
                let outMeta = NWProtocolWebSocket.Metadata(opcode: .binary)
                let outCtx = NWConnection.ContentContext(identifier: "relay-bin", metadata: [outMeta])
                destination.send(content: content, contentContext: outCtx, isComplete: true, completion: .contentProcessed { [weak self] sendErr in
                    if sendErr != nil {
                        source.cancel()
                        return
                    }
                    self?.armUnifiedReceiveLoop(on: source)
                })
            case .close:
                peer?.cancel()
            default:
                self.armUnifiedReceiveLoop(on: source)
            }
        }
    }
}
