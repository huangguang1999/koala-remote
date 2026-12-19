import CoreGraphics
import XCTest
@testable import KoalaMacKit
@testable import KoalaShared

final class DisplaySourceSwitchTests: XCTestCase {
    func testInitialPhysicalDisplayStartsDirectCaptureWithoutVirtualDisplayOrWindowRestore() throws {
        let fixture = Fixture()
        fixture.catalog.displays = [Self.physicalDisplay()]
        let channel = try fixture.authenticate(initialTarget: .physicalDisplay(displayIdentifier: 5))

        XCTAssertEqual(fixture.virtualRebuildViewports.count, 0)
        XCTAssertEqual(fixture.capture.starts.map(\.displayIdentifier), [5])
        XCTAssertEqual(fixture.capture.starts.map(\.width), [2880])
        XCTAssertEqual(fixture.capture.starts.map(\.height), [1620])
        XCTAssertFalse(fixture.operations.contains("restoreWindowsWithoutReconnectRecord"))
        guard case .awaitingReady(let changeID, .physicalDisplay(let identifier), _, _) = fixture.server.displaySourceStateForTesting() else {
            return XCTFail("初始物理屏应等待 ready")
        }
        XCTAssertEqual(identifier, 5)

        let configuration = try XCTUnwrap(channel.messages.compactMap { message -> DisplayConfigurationPayload? in
            guard case .displayConfiguration(let configuration) = message else { return nil }
            return configuration
        }.last)
        XCTAssertEqual(configuration.displayIdentifier, 5)
        XCTAssertEqual(configuration.logicalWidth, 1920)
        XCTAssertEqual(configuration.logicalHeight, 1080)
        XCTAssertEqual(configuration.pixelWidth, 2880)
        XCTAssertEqual(configuration.pixelHeight, 1620)
        let result = try XCTUnwrap(channel.displaySourceResults.last)
        XCTAssertNil(result.requestID)
        XCTAssertEqual(result.changeID, changeID)
        XCTAssertEqual(result.outcome, .success)

        let videoCountBefore = channel.messages.filter { $0.messageType == .videoFrame }.count
        fixture.capture.emitFrame(sequenceNumber: 1)
        fixture.capture.emitParameterSets()
        XCTAssertEqual(channel.messages.filter { $0.messageType == .videoFrame }.count, videoCountBefore)
        XCTAssertFalse(channel.messages.contains { $0.messageType == .videoParameterSets })

        channel.onMessage?(.displaySourceReady(.init(changeID: changeID)))
        fixture.server.flushSessionSetupQueueForTesting()
        XCTAssertEqual(fixture.server.displaySourceStateForTesting(), .idle(current: .physicalDisplay(displayIdentifier: 5)))
        XCTAssertEqual(fixture.capture.keyframeRequestCount, 1)
        fixture.capture.emitFrame(sequenceNumber: 2)
        fixture.capture.emitParameterSets()
        XCTAssertEqual(channel.messages.filter { $0.messageType == .videoFrame }.count, videoCountBefore + 1)
        XCTAssertTrue(channel.messages.contains { $0.messageType == .videoParameterSets })
    }

    func testInitialVirtualDisplayUsesExistingPathWithoutReadyOrSelectionResult() throws {
        let fixture = Fixture()
        let channel = try fixture.authenticate(initialTarget: .virtualDisplay)

        XCTAssertEqual(fixture.virtualRebuildViewports.count, 1)
        XCTAssertTrue(fixture.capture.starts.isEmpty)
        XCTAssertTrue(channel.displaySourceResults.isEmpty)
        XCTAssertTrue(fixture.clock.scheduled.isEmpty)
        XCTAssertEqual(fixture.server.displaySourceStateForTesting(), .idle(current: .virtualDisplay))
        XCTAssertEqual(fixture.server.displaySourceSnapshotForTesting()?.displayIdentifier, 77)
        fixture.capture.emitParameterSets()
        fixture.capture.emitFrame(sequenceNumber: 1)
        XCTAssertTrue(channel.messages.contains { $0.messageType == .videoParameterSets })
        XCTAssertTrue(channel.messages.contains { $0.messageType == .videoFrame })
    }

    func testInitialVirtualDisplayForwardsParameterSetsEmittedBeforeSnapshot() throws {
        let fixture = Fixture()
        fixture.server.displayStreamRebuildHookForTesting = { [weak fixture] _, _, _ in
            XCTAssertNil(fixture?.server.displaySourceSnapshotForTesting())
            fixture?.capture.emitParameterSets()
        }

        let channel = try fixture.authenticate(initialTarget: .virtualDisplay)
        let parameterSetMessages = channel.messages.filter { $0.messageType == .videoParameterSets }
        XCTAssertEqual(parameterSetMessages.count, 1)
        XCTAssertEqual(fixture.server.displaySourceSnapshotForTesting()?.displayIdentifier, 77)
    }

    func testSwitchAfterWideningRestoresLiveVirtualDisplayIdentifier() throws {
        let fixture = Fixture()
        fixture.catalog.displays = [Self.physicalDisplay()]
        let channel = try fixture.authenticate(initialTarget: .virtualDisplay)
        var widenedConfiguration = try XCTUnwrap(fixture.server.displayConfigurationForTesting)
        widenedConfiguration.displayIdentifier = 99
        widenedConfiguration.logicalWidth = 700
        widenedConfiguration.logicalHeight = 1200
        widenedConfiguration.pixelWidth = 1400
        widenedConfiguration.pixelHeight = 2400
        fixture.server.displayConfigurationForTesting = widenedConfiguration
        var viewport = Self.makeHello().viewport
        viewport.availableWidthPoints = 700
        viewport.availableHeightPoints = 1200
        channel.onMessage?(.updateViewport(viewport))
        fixture.server.flushSessionSetupQueueForTesting()
        XCTAssertEqual(fixture.server.displaySourceSnapshotForTesting()?.displayIdentifier, 99)
        let liveWidenedSnapshot = fixture.server.displaySourceSnapshotForTesting()
        fixture.server.liveVirtualDisplaySnapshotProviderForTesting = { liveWidenedSnapshot }

        channel.onMessage?(.displaySourceSelectionRequest(.init(
            requestID: 39,
            requestedTarget: .physicalDisplay(displayIdentifier: 5)
        )))
        fixture.server.flushSessionSetupQueueForTesting()
        XCTAssertTrue(fixture.operations.contains("restoreVirtualDisplayID:99"))
        XCTAssertFalse(fixture.operations.contains("restoreVirtualDisplayID:77"))
    }

    func testListSelectionInputBarrierReadyAndNegativeOriginInjection() throws {
        let fixture = Fixture()
        fixture.catalog.displays = [
            Self.physicalDisplay(identifier: 9, name: "次屏", isMain: false),
            Self.physicalDisplay(identifier: 5, name: "主屏", isMain: true)
        ]
        let channel = try fixture.authenticate(initialTarget: .virtualDisplay)

        channel.onMessage?(.displaySourceListRequest(.init(requestID: 40)))
        fixture.server.flushSessionSetupQueueForTesting()
        let list = try XCTUnwrap(channel.messages.compactMap { message -> DisplaySourceListResultPayload? in
            guard case .displaySourceListResult(let result) = message else { return nil }
            return result
        }.last)
        XCTAssertEqual(list.requestID, 40)
        XCTAssertEqual(list.entries.map(\.displayIdentifier), [5, 9])
        XCTAssertEqual(list.entries.map(\.name), ["主屏", "次屏"])
        XCTAssertEqual(list.entries[0].logicalWidth, 1920)
        XCTAssertEqual(list.entries[0].renderedPixelWidth, 3840)
        XCTAssertEqual(list.currentTarget, .virtualDisplay)
        XCTAssertFalse(list.isSwitching)

        channel.onMessage?(.displaySourceSelectionRequest(.init(
            requestID: 41,
            requestedTarget: .physicalDisplay(displayIdentifier: 5)
        )))
        fixture.server.flushSessionSetupQueueForTesting()
        guard case .awaitingReady(let changeID, _, _, _) = fixture.server.displaySourceStateForTesting() else {
            return XCTFail("选择物理屏后应等待 ready")
        }
        XCTAssertEqual(channel.displaySourceResults.last?.requestID, 41)
        XCTAssertEqual(channel.displaySourceResults.last?.changeID, changeID)
        let disableIndex = fixture.operations.firstIndex(of: "disableInput")
        let restoreIndex = fixture.operations.firstIndex(of: "restoreWindowsWithoutReconnectRecord")
        let destroyIndex = fixture.operations.firstIndex(of: "destroyVirtualDisplay")
        let startIndex = fixture.operations.firstIndex(of: "startPhysicalCapture")
        XCTAssertNotNil(disableIndex)
        XCTAssertNotNil(restoreIndex)
        XCTAssertNotNil(destroyIndex)
        XCTAssertNotNil(startIndex)
        XCTAssertLessThan(disableIndex!, restoreIndex!)
        XCTAssertLessThan(restoreIndex!, destroyIndex!)
        XCTAssertLessThan(destroyIndex!, startIndex!)

        channel.onMessage?(.displaySourceSelectionRequest(.init(requestID: 42, requestedTarget: .virtualDisplay)))
        fixture.server.flushSessionSetupQueueForTesting()
        XCTAssertEqual(channel.displaySourceResults.last?.requestID, 42)
        XCTAssertEqual(channel.displaySourceResults.last?.outcome, .failure)
        XCTAssertEqual(channel.displaySourceResults.last?.changeID, 0)
        XCTAssertEqual(channel.displaySourceResults.last?.message, "正在切换显示内容，请稍候")

        channel.onMessage?(.clipboardPasteRequest(.init(text: "不应写入", sequenceNumber: 9)))
        guard case .clipboardPasteResult(let pasteResult) = channel.messages.last else {
            return XCTFail("切换中应立即拒绝原子粘贴")
        }
        XCTAssertFalse(pasteResult.succeeded)
        XCTAssertEqual(pasteResult.message, "正在切换显示内容")
        let posterCount = fixture.postedEvents.count
        channel.onMessage?(.inputEvent(.tap(button: .left, x: 10, y: 10, modifierFlags: [])))
        XCTAssertEqual(fixture.postedEvents.count, posterCount)

        channel.onMessage?(.displaySourceReady(.init(changeID: changeID + 1)))
        fixture.server.flushSessionSetupQueueForTesting()
        XCTAssertTrue(fixture.server.displaySourceStateForTesting().isSwitching)
        channel.onMessage?(.displaySourceReady(.init(changeID: changeID)))
        fixture.server.flushSessionSetupQueueForTesting()
        XCTAssertEqual(fixture.server.displaySourceStateForTesting(), .idle(current: .physicalDisplay(displayIdentifier: 5)))

        channel.onMessage?(.inputEvent(.pointerMove(x: 960, y: 540, modifierFlags: [])))
        XCTAssertEqual(fixture.postedEvents.last?.location, CGPoint(x: 987, y: -510))
        channel.onMessage?(.inputEvent(.scroll(
            x: 0,
            y: 0,
            deltaX: 0,
            deltaY: 1,
            phase: .began,
            momentumPhase: .none
        )))
        XCTAssertEqual(fixture.postedEvents.last?.location, CGPoint(x: 27.5, y: -1049.5))

        let startCount = fixture.capture.starts.count
        channel.onMessage?(.displaySourceSelectionRequest(.init(
            requestID: 43,
            requestedTarget: .physicalDisplay(displayIdentifier: 5)
        )))
        fixture.server.flushSessionSetupQueueForTesting()
        XCTAssertEqual(channel.displaySourceResults.last?.outcome, .success)
        XCTAssertEqual(channel.displaySourceResults.last?.changeID, 0)
        XCTAssertEqual(fixture.capture.starts.count, startCount)
    }

    func testSwitchBackToVirtualUsesLatestViewportAndDoesNotRestoreWindows() throws {
        let fixture = Fixture()
        fixture.catalog.displays = [Self.physicalDisplay()]
        let channel = try fixture.authenticate(initialTarget: .physicalDisplay(displayIdentifier: 5))
        let initialChangeID = try XCTUnwrap(channel.displaySourceResults.last?.changeID)
        channel.onMessage?(.displaySourceReady(.init(changeID: initialChangeID)))
        fixture.server.flushSessionSetupQueueForTesting()

        var viewport = Self.makeHello().viewport
        viewport.availableWidthPoints = 700
        viewport.availableHeightPoints = 1200
        channel.onMessage?(.updateViewport(viewport))
        channel.onMessage?(.displaySourceSelectionRequest(.init(requestID: 50, requestedTarget: .virtualDisplay)))
        fixture.server.flushSessionSetupQueueForTesting()

        XCTAssertEqual(fixture.virtualRebuildViewports.last?.availableWidthPoints, 700)
        XCTAssertEqual(fixture.virtualRebuildViewports.last?.availableHeightPoints, 1200)
        XCTAssertFalse(fixture.operations.contains("restoreWindowsWithoutReconnectRecord"))
        XCTAssertEqual(channel.displaySourceResults.last?.outcome, .success)
        XCTAssertEqual(channel.displaySourceResults.last?.actualTarget, .virtualDisplay)
        guard case .awaitingReady(let changeID, .virtualDisplay, _, _) = fixture.server.displaySourceStateForTesting() else {
            return XCTFail("切回虚拟屏后应等待 ready")
        }
        XCTAssertGreaterThan(changeID, initialChangeID)
    }

    func testCaptureFailureFallsBackAndFiveSecondTimeoutEndsSession() throws {
        let fixture = Fixture()
        fixture.catalog.displays = [Self.physicalDisplay()]
        fixture.capture.startError = DisplaySourceCatalogError.unavailable
        let channel = try fixture.authenticate(initialTarget: .physicalDisplay(displayIdentifier: 5))

        XCTAssertEqual(fixture.virtualRebuildViewports.count, 1)
        XCTAssertEqual(channel.displaySourceResults.last?.outcome, .failure)
        XCTAssertEqual(channel.displaySourceResults.last?.actualTarget, .virtualDisplay)
        XCTAssertEqual(channel.displaySourceResults.last?.message, "物理屏采集失败，已切回手机比例虚拟屏")
        XCTAssertEqual(fixture.clock.scheduled.map(\.delay), [5])
        guard case .awaitingReady(let changeID, _, _, _) = fixture.server.displaySourceStateForTesting() else {
            return XCTFail("回退后应等待 ready")
        }
        fixture.clock.fireLatest()
        fixture.server.flushSessionSetupQueueForTesting()
        XCTAssertTrue(channel.isClosed)
        XCTAssertEqual(channel.displaySourceResults.last?.message, "等待手机确认显示内容超时")
        XCTAssertEqual(fixture.server.displaySourceStateForTesting(), .idle(current: .virtualDisplay))
        let keyframeCount = fixture.capture.keyframeRequestCount
        channel.onMessage?(.displaySourceReady(.init(changeID: changeID)))
        fixture.server.flushSessionSetupQueueForTesting()
        XCTAssertEqual(fixture.capture.keyframeRequestCount, keyframeCount)
    }

    func testPhysicalDisplayDisconnectFallsBackOnlyOnce() throws {
        let fixture = Fixture()
        fixture.catalog.displays = [Self.physicalDisplay()]
        let channel = try fixture.authenticate(initialTarget: .physicalDisplay(displayIdentifier: 5))
        let initialChangeID = try XCTUnwrap(channel.displaySourceResults.last?.changeID)
        channel.onMessage?(.displaySourceReady(.init(changeID: initialChangeID)))
        fixture.server.flushSessionSetupQueueForTesting()

        var statesWhenCaptureStopped: [DisplaySourceState] = []
        fixture.capture.onStop = { [weak server = fixture.server] in
            if let state = server?.displaySourceStateForTesting() {
                statesWhenCaptureStopped.append(state)
            }
        }
        fixture.catalog.displays = []
        fixture.catalog.emitChange()
        fixture.server.flushSessionSetupQueueForTesting()
        XCTAssertFalse(statesWhenCaptureStopped.isEmpty)
        XCTAssertTrue(statesWhenCaptureStopped.allSatisfy(\.isSwitching))
        XCTAssertEqual(channel.displaySourceResults.last?.outcome, .physicalDisplayDisconnected)
        XCTAssertEqual(channel.displaySourceResults.last?.message, "那块屏幕已断开，已切回手机比例虚拟屏")
        let resultCount = channel.displaySourceResults.count
        fixture.catalog.emitChange()
        fixture.server.flushSessionSetupQueueForTesting()
        XCTAssertEqual(channel.displaySourceResults.count, resultCount)
    }

    func testOriginMoveDoesNotRestartCaptureButModeChangeUsesNewChangeID() throws {
        let fixture = Fixture()
        fixture.catalog.displays = [Self.physicalDisplay()]
        let channel = try fixture.authenticate(initialTarget: .physicalDisplay(displayIdentifier: 5))
        let firstChangeID = try XCTUnwrap(channel.displaySourceResults.last?.changeID)
        channel.onMessage?(.displaySourceReady(.init(changeID: firstChangeID)))
        fixture.server.flushSessionSetupQueueForTesting()
        XCTAssertEqual(fixture.capture.starts.count, 1)

        var moved = Self.physicalDisplay()
        moved.globalBounds = CGRect(x: -1920, y: 0, width: 1920, height: 1080)
        fixture.catalog.displays = [moved]
        fixture.catalog.emitChange()
        fixture.server.flushSessionSetupQueueForTesting()
        XCTAssertEqual(fixture.capture.starts.count, 1)
        XCTAssertEqual(fixture.server.displaySourceSnapshotForTesting()?.globalBounds, moved.globalBounds)
        XCTAssertEqual(fixture.server.displaySourceStateForTesting(), .idle(current: .physicalDisplay(displayIdentifier: 5)))

        var resized = moved
        resized.logicalWidth = 2560
        resized.logicalHeight = 1440
        resized.globalBounds = CGRect(x: -2560, y: 0, width: 2560, height: 1440)
        fixture.catalog.displays = [resized]
        fixture.catalog.emitChange()
        fixture.server.flushSessionSetupQueueForTesting()
        XCTAssertEqual(fixture.capture.starts.count, 2)
        guard case .awaitingReady(let secondChangeID, _, _, _) = fixture.server.displaySourceStateForTesting() else {
            return XCTFail("模式变化应等待新 ready")
        }
        XCTAssertNotEqual(secondChangeID, firstChangeID)
        channel.onMessage?(.displaySourceReady(.init(changeID: firstChangeID)))
        fixture.server.flushSessionSetupQueueForTesting()
        XCTAssertTrue(fixture.server.displaySourceStateForTesting().isSwitching)
        channel.onMessage?(.displaySourceReady(.init(changeID: secondChangeID)))
        fixture.server.flushSessionSetupQueueForTesting()
        XCTAssertEqual(fixture.server.displaySourceStateForTesting(), .idle(current: .physicalDisplay(displayIdentifier: 5)))
    }

    func testReadyCancelsTimeoutAndWrongDirectionMessagesAreIgnored() throws {
        let fixture = Fixture()
        fixture.catalog.displays = [Self.physicalDisplay()]
        let channel = try fixture.authenticate(initialTarget: .physicalDisplay(displayIdentifier: 5))
        let changeID = try XCTUnwrap(channel.displaySourceResults.last?.changeID)
        let resultCount = channel.displaySourceResults.count
        let startCount = fixture.capture.starts.count

        channel.onMessage?(.displaySourceListResult(.init(
            requestID: 90,
            entries: [],
            currentTarget: .virtualDisplay,
            isSwitching: false
        )))
        channel.onMessage?(.displaySourceSelectionResult(.init(
            requestID: 91,
            changeID: changeID,
            outcome: .success,
            actualTarget: .virtualDisplay
        )))
        fixture.server.flushSessionSetupQueueForTesting()
        XCTAssertEqual(channel.displaySourceResults.count, resultCount)
        XCTAssertEqual(fixture.capture.starts.count, startCount)
        XCTAssertTrue(fixture.server.displaySourceStateForTesting().isSwitching)

        channel.onMessage?(.displaySourceReady(.init(changeID: changeID)))
        fixture.server.flushSessionSetupQueueForTesting()
        XCTAssertEqual(fixture.clock.scheduled.count, 1)
        XCTAssertTrue(fixture.clock.scheduled[0].isCancelled())
        fixture.clock.fireLatest()
        fixture.server.flushSessionSetupQueueForTesting()
        XCTAssertFalse(channel.isClosed)
        XCTAssertEqual(fixture.capture.keyframeRequestCount, 1)
        XCTAssertEqual(
            fixture.server.displaySourceStateForTesting(),
            .idle(current: .physicalDisplay(displayIdentifier: 5))
        )
    }

    func testCaptureGenerationGateRejectsEveryInvalidatedCallbackToken() {
        let gate = CaptureGenerationGate()
        let first = gate.currentToken
        let second = gate.invalidate()
        XCTAssertNotEqual(first, second)
        XCTAssertFalse(gate.isCurrent(first))
        XCTAssertTrue(gate.isCurrent(second))

        let third = gate.invalidate()
        XCTAssertFalse(gate.isCurrent(first))
        XCTAssertFalse(gate.isCurrent(second))
        XCTAssertTrue(gate.isCurrent(third))
        XCTAssertEqual(gate.currentToken, third)
    }

    func testPhysicalDisplayRejectsWindowPullAndActivationOnlyUsesTestDouble() throws {
        let fixture = Fixture()
        fixture.catalog.displays = [Self.physicalDisplay()]
        let channel = try fixture.authenticate(initialTarget: .physicalDisplay(displayIdentifier: 5))
        let changeID = try XCTUnwrap(channel.displaySourceResults.last?.changeID)
        channel.onMessage?(.displaySourceReady(.init(changeID: changeID)))
        fixture.server.flushSessionSetupQueueForTesting()

        var activationRequests: [ActivateApplicationRequestPayload] = []
        fixture.server.activateApplicationOnlyForTesting = { request in
            activationRequests.append(request)
            return ActivateApplicationResponsePayload(
                processIdentifier: request.processIdentifier,
                succeeded: true,
                message: "仅激活"
            )
        }
        channel.onMessage?(.moveWindowRequest(.init(
            windowIdentifier: 123,
            ownerProcessIdentifier: 123_456,
            target: .toVirtualDisplay
        )))
        channel.onMessage?(.activateApplicationRequest(.init(
            processIdentifier: 123_456,
            bundleIdentifier: "com.example.fake"
        )))
        fixture.server.flushSessionSetupQueueForTesting()

        let moveResponse = try XCTUnwrap(channel.messages.compactMap { message -> MoveWindowResponsePayload? in
            guard case .moveWindowResponse(let response) = message else { return nil }
            return response
        }.last)
        XCTAssertFalse(moveResponse.succeeded)
        XCTAssertEqual(moveResponse.message, "物理屏模式下不需要拉窗口，切回手机比例虚拟屏后再拉")
        let activationResponse = try XCTUnwrap(channel.messages.compactMap { message -> ActivateApplicationResponsePayload? in
            guard case .activateApplicationResponse(let response) = message else { return nil }
            return response
        }.last)
        XCTAssertTrue(activationResponse.succeeded)
        XCTAssertEqual(activationResponse.message, "仅激活")
        XCTAssertEqual(activationRequests.map(\.processIdentifier), [123_456])
        XCTAssertTrue(fixture.virtualRebuildViewports.isEmpty)
    }

    func testReplacementDuringPhysicalCaptureStartStopsOldCaptureWithoutOldMessages() throws {
        let fixture = Fixture()
        fixture.catalog.displays = [Self.physicalDisplay()]
        var replacement: Channel?
        var didReplace = false
        fixture.capture.onStart = {
            guard !didReplace else { return }
            didReplace = true
            replacement = try? fixture.authenticate(initialTarget: .virtualDisplay, flush: false)
        }

        let oldChannel = try fixture.authenticate(initialTarget: .physicalDisplay(displayIdentifier: 5))
        // 替换会话是在旧会话的 setup 块执行期间（FakeCapture.start 回调里）认证的：
        // 它的 setup 块排在 authenticate 的排空屏障之后，需要再排空一次队列才能确定它已执行。
        fixture.server.flushSessionSetupQueueForTesting()
        let newChannel = try XCTUnwrap(replacement)
        XCTAssertTrue(didReplace)
        XCTAssertTrue(oldChannel.isClosed)
        XCTAssertTrue(oldChannel.displaySourceResults.isEmpty)
        XCTAssertFalse(oldChannel.messages.contains { $0.messageType == .displayConfiguration })
        XCTAssertEqual(fixture.capture.starts.count, 1)
        XCTAssertGreaterThanOrEqual(fixture.capture.stopCount, 2)
        XCTAssertFalse(newChannel.isClosed)
        XCTAssertEqual(fixture.server.displaySourceStateForTesting(), .idle(current: .virtualDisplay))
        XCTAssertEqual(fixture.virtualRebuildViewports.count, 1)
    }

    func testInitialPhysicalReplacementDestroysExistingVirtualDisplayWithoutRebuildingOrRepulling() throws {
        let fixture = Fixture()
        fixture.catalog.displays = [Self.physicalDisplay()]
        _ = try fixture.authenticate(initialTarget: .virtualDisplay)
        fixture.operations.removeAll()

        _ = try fixture.authenticate(initialTarget: .physicalDisplay(displayIdentifier: 5))
        XCTAssertEqual(fixture.virtualRebuildViewports.count, 1)
        XCTAssertEqual(fixture.capture.starts.map(\.displayIdentifier), [5])
        XCTAssertTrue(fixture.operations.contains("restoreWindowsWithoutReconnectRecord"))
        XCTAssertTrue(fixture.operations.contains("destroyVirtualDisplay"))
    }

    func testReplacedSessionCannotReadyOrInjectIntoNewSession() throws {
        let fixture = Fixture()
        fixture.catalog.displays = [Self.physicalDisplay()]
        let oldChannel = try fixture.authenticate(initialTarget: .physicalDisplay(displayIdentifier: 5))
        let oldChangeID = try XCTUnwrap(oldChannel.displaySourceResults.last?.changeID)
        let newChannel = try fixture.authenticate(initialTarget: .physicalDisplay(displayIdentifier: 5))
        let newChangeID = try XCTUnwrap(newChannel.displaySourceResults.last?.changeID)
        XCTAssertNotEqual(oldChangeID, newChangeID)
        let newMessageCount = newChannel.messages.count
        let postedEventCount = fixture.postedEvents.count

        oldChannel.onMessage?(.displaySourceReady(.init(changeID: oldChangeID)))
        oldChannel.onMessage?(.inputEvent(.tap(button: .left, x: 10, y: 10, modifierFlags: [])))
        fixture.server.flushSessionSetupQueueForTesting()
        XCTAssertEqual(newChannel.messages.count, newMessageCount)
        XCTAssertEqual(fixture.postedEvents.count, postedEventCount)
        XCTAssertEqual(fixture.capture.keyframeRequestCount, 0)
        guard case .awaitingReady(let awaitingChangeID, _, _, _) = fixture.server.displaySourceStateForTesting() else {
            return XCTFail("旧会话 ready 不得完成新会话切换")
        }
        XCTAssertEqual(awaitingChangeID, newChangeID)

        newChannel.onMessage?(.displaySourceReady(.init(changeID: newChangeID)))
        fixture.server.flushSessionSetupQueueForTesting()
        XCTAssertEqual(fixture.capture.keyframeRequestCount, 1)
    }

    func testDisplayCatalogPushDebouncesChangesAndUsesPostReconfigurationState() throws {
        let fixture = Fixture()
        fixture.catalog.displays = [Self.physicalDisplay()]
        let channel = try fixture.authenticate(initialTarget: .physicalDisplay(displayIdentifier: 5))
        let firstChangeID = try XCTUnwrap(channel.displaySourceResults.last?.changeID)
        channel.onMessage?(.displaySourceReady(.init(changeID: firstChangeID)))
        fixture.server.flushSessionSetupQueueForTesting()

        var resized = Self.physicalDisplay()
        resized.logicalWidth = 2560
        resized.logicalHeight = 1440
        resized.globalBounds = CGRect(x: 27, y: -1050, width: 2560, height: 1440)
        fixture.catalog.displays = [resized]
        fixture.catalog.emitChange()
        fixture.server.flushSessionSetupQueueForTesting()
        XCTAssertEqual(fixture.catalogClock.scheduled.map(\.delay), [0.5])
        XCTAssertTrue(channel.displaySourceLists.isEmpty, "去抖计时前不应推送目录")
        let secondChangeID = try XCTUnwrap(channel.displaySourceResults.last?.changeID)
        XCTAssertNotEqual(secondChangeID, firstChangeID)

        fixture.catalog.displays = [
            resized,
            Self.physicalDisplay(identifier: 9, name: "新接入", isMain: false)
        ]
        fixture.catalog.emitChange()
        fixture.server.flushSessionSetupQueueForTesting()
        XCTAssertEqual(fixture.catalogClock.scheduled.count, 2)
        XCTAssertTrue(fixture.catalogClock.scheduled[0].isCancelled(), "连续变化应取消前一次推送")
        channel.onMessage?(.displaySourceReady(.init(changeID: secondChangeID)))
        fixture.server.flushSessionSetupQueueForTesting()
        fixture.catalogClock.fireLatest()
        fixture.server.flushSessionSetupQueueForTesting()

        let pushed = try XCTUnwrap(channel.displaySourceLists.last)
        XCTAssertEqual(channel.displaySourceLists.count, 1)
        XCTAssertEqual(pushed.requestID, 0)
        XCTAssertEqual(pushed.entries.map(\.displayIdentifier), [5, 9])
        XCTAssertEqual(pushed.entries.first?.logicalWidth, 2560)
        XCTAssertEqual(pushed.currentTarget, .physicalDisplay(displayIdentifier: 5))
        XCTAssertFalse(pushed.isSwitching)
        XCTAssertEqual(
            fixture.server.displaySourceStateForTesting(),
            .idle(current: .physicalDisplay(displayIdentifier: 5))
        )
    }

    func testSelectionFromStaleCatalogRemapsSwappedDisplayIdentifierAndReturnsActualTarget() throws {
        let fixture = Fixture()
        let samsung = Self.physicalDisplay(
            identifier: 3,
            name: "Samsung",
            vendorNumber: 11,
            modelNumber: 22,
            serialNumber: 33
        )
        let dell = Self.physicalDisplay(
            identifier: 2,
            name: "DELL",
            isMain: false,
            vendorNumber: 44,
            modelNumber: 55,
            serialNumber: 66
        )
        fixture.catalog.displays = [samsung, dell]
        let channel = try fixture.authenticate(initialTarget: .virtualDisplay)
        channel.onMessage?(.displaySourceListRequest(.init(requestID: 40)))
        fixture.server.flushSessionSetupQueueForTesting()

        fixture.catalog.displays = [
            Self.physicalDisplay(
                identifier: 2,
                name: "Samsung",
                vendorNumber: 11,
                modelNumber: 22,
                serialNumber: 33
            ),
            Self.physicalDisplay(
                identifier: 3,
                name: "DELL",
                isMain: false,
                vendorNumber: 44,
                modelNumber: 55,
                serialNumber: 66
            )
        ]
        channel.onMessage?(.displaySourceSelectionRequest(.init(
            requestID: 41,
            requestedTarget: .physicalDisplay(displayIdentifier: 3)
        )))
        fixture.server.flushSessionSetupQueueForTesting()

        XCTAssertEqual(fixture.capture.starts.map(\.displayIdentifier), [2])
        let result = try XCTUnwrap(channel.displaySourceResults.last)
        XCTAssertEqual(result.actualTarget, .physicalDisplay(displayIdentifier: 2))
        XCTAssertEqual(result.outcome, .success)
        let configuration = try XCTUnwrap(channel.messages.compactMap { message -> DisplayConfigurationPayload? in
            guard case .displayConfiguration(let configuration) = message else { return nil }
            return configuration
        }.last)
        XCTAssertEqual(configuration.displayIdentifier, 2)
        channel.onMessage?(.displaySourceReady(.init(changeID: result.changeID)))
        fixture.server.flushSessionSetupQueueForTesting()
        XCTAssertEqual(
            fixture.server.displaySourceStateForTesting(),
            .idle(current: .physicalDisplay(displayIdentifier: 2))
        )
    }

    func testMismatchedRequestedIdentifierWithoutOriginalDoesNotCaptureReplacement() throws {
        let fixture = Fixture()
        fixture.catalog.displays = [
            Self.physicalDisplay(
                identifier: 3,
                name: "Samsung",
                vendorNumber: 11,
                modelNumber: 22,
                serialNumber: 33
            ),
            Self.physicalDisplay(
                identifier: 2,
                name: "DELL",
                isMain: false,
                vendorNumber: 44,
                modelNumber: 55,
                serialNumber: 66
            )
        ]
        let channel = try fixture.authenticate(initialTarget: .virtualDisplay)
        channel.onMessage?(.displaySourceListRequest(.init(requestID: 40)))
        fixture.server.flushSessionSetupQueueForTesting()

        fixture.catalog.displays = [Self.physicalDisplay(
            identifier: 3,
            name: "DELL",
            vendorNumber: 44,
            modelNumber: 55,
            serialNumber: 66
        )]
        channel.onMessage?(.displaySourceSelectionRequest(.init(
            requestID: 41,
            requestedTarget: .physicalDisplay(displayIdentifier: 3)
        )))
        fixture.server.flushSessionSetupQueueForTesting()

        XCTAssertTrue(fixture.capture.starts.isEmpty)
        let result = try XCTUnwrap(channel.displaySourceResults.last)
        XCTAssertEqual(result.outcome, .physicalDisplayDisconnected)
        XCTAssertEqual(result.actualTarget, .virtualDisplay)
        guard case .awaitingReady(_, .virtualDisplay, _, _) = fixture.server.displaySourceStateForTesting() else {
            return XCTFail("原屏不存在时必须回退虚拟屏，不能采集占用旧编号的另一块屏")
        }
    }

    func testInitialRestoreUsesLastReadyIdentityAfterIdentifiersSwap() throws {
        let fixture = Fixture()
        fixture.catalog.displays = [Self.physicalDisplay(
            identifier: 3,
            name: "Samsung",
            vendorNumber: 11,
            modelNumber: 22,
            serialNumber: 33
        )]
        let firstChannel = try fixture.authenticate(initialTarget: .physicalDisplay(displayIdentifier: 3))
        let firstChangeID = try XCTUnwrap(firstChannel.displaySourceResults.last?.changeID)
        firstChannel.onMessage?(.displaySourceReady(.init(changeID: firstChangeID)))
        fixture.server.flushSessionSetupQueueForTesting()

        fixture.catalog.displays = [
            Self.physicalDisplay(
                identifier: 2,
                name: "Samsung",
                vendorNumber: 11,
                modelNumber: 22,
                serialNumber: 33
            ),
            Self.physicalDisplay(
                identifier: 3,
                name: "DELL",
                isMain: false,
                vendorNumber: 44,
                modelNumber: 55,
                serialNumber: 66
            )
        ]
        let reconnected = try fixture.authenticate(initialTarget: .physicalDisplay(displayIdentifier: 3))

        XCTAssertEqual(fixture.capture.starts.map(\.displayIdentifier), [3, 2])
        XCTAssertEqual(
            reconnected.displaySourceResults.last?.actualTarget,
            .physicalDisplay(displayIdentifier: 2)
        )
        guard case .awaitingReady(_, .physicalDisplay(let identifier), _, _) =
                fixture.server.displaySourceStateForTesting() else {
            return XCTFail("重连应等待新编号的物理屏 ready")
        }
        XCTAssertEqual(identifier, 2)
    }

    func testReconfigurationTracksSameHardwareWhenDisplayIdentifiersSwap() throws {
        let fixture = Fixture()
        fixture.catalog.displays = [Self.physicalDisplay(
            identifier: 3,
            name: "Samsung",
            vendorNumber: 11,
            modelNumber: 22,
            serialNumber: 33
        )]
        let channel = try fixture.authenticate(initialTarget: .physicalDisplay(displayIdentifier: 3))
        let firstChangeID = try XCTUnwrap(channel.displaySourceResults.last?.changeID)
        channel.onMessage?(.displaySourceReady(.init(changeID: firstChangeID)))
        fixture.server.flushSessionSetupQueueForTesting()

        fixture.catalog.displays = [
            Self.physicalDisplay(
                identifier: 2,
                name: "Samsung",
                vendorNumber: 11,
                modelNumber: 22,
                serialNumber: 33
            ),
            Self.physicalDisplay(
                identifier: 3,
                name: "DELL",
                isMain: false,
                vendorNumber: 44,
                modelNumber: 55,
                serialNumber: 66
            )
        ]
        fixture.catalog.emitChange()
        fixture.server.flushSessionSetupQueueForTesting()

        XCTAssertEqual(fixture.capture.starts.map(\.displayIdentifier), [3, 2])
        let result = try XCTUnwrap(channel.displaySourceResults.last)
        XCTAssertEqual(result.actualTarget, .physicalDisplay(displayIdentifier: 2))
        channel.onMessage?(.displaySourceReady(.init(changeID: result.changeID)))
        fixture.server.flushSessionSetupQueueForTesting()
        XCTAssertEqual(
            fixture.server.displaySourceStateForTesting(),
            .idle(current: .physicalDisplay(displayIdentifier: 2))
        )
        fixture.catalogClock.fireLatest()
        fixture.server.flushSessionSetupQueueForTesting()
        XCTAssertEqual(channel.displaySourceLists.last?.currentTarget, .physicalDisplay(displayIdentifier: 2))
    }

    func testWeakIdentityUsesNameAndSizeWhenSerialIsMissingOrDuplicated() {
        for serialNumber in [UInt32(0), 99] {
            let expected = Self.physicalDisplay(
                identifier: 3,
                name: "Samsung",
                vendorNumber: 11,
                modelNumber: 22,
                serialNumber: serialNumber
            )
            let replacement = Self.physicalDisplay(
                identifier: 3,
                name: "DELL",
                vendorNumber: 11,
                modelNumber: 22,
                serialNumber: serialNumber
            )
            var wrongSize = Self.physicalDisplay(
                identifier: 4,
                name: "Samsung",
                vendorNumber: 11,
                modelNumber: 22,
                serialNumber: serialNumber
            )
            wrongSize.logicalWidth = 1280
            wrongSize.logicalHeight = 720
            let original = Self.physicalDisplay(
                identifier: 2,
                name: "Samsung",
                vendorNumber: 11,
                modelNumber: 22,
                serialNumber: serialNumber
            )

            let resolved = PhysicalDisplayIdentityResolver.resolve(
                expected: expected,
                requestedDisplayIdentifier: 3,
                in: [replacement, wrongSize, original]
            )
            XCTAssertEqual(resolved?.displayIdentifier, 2)
        }

        var previouslyDuplicated = Self.physicalDisplay(
            identifier: 3,
            name: "Samsung",
            vendorNumber: 11,
            modelNumber: 22,
            serialNumber: 99
        )
        previouslyDuplicated.serialNumberIsDuplicated = true
        var remainingWrongSize = Self.physicalDisplay(
            identifier: 3,
            name: "Samsung",
            vendorNumber: 11,
            modelNumber: 22,
            serialNumber: 99
        )
        remainingWrongSize.logicalWidth = 1280
        remainingWrongSize.logicalHeight = 720
        XCTAssertNil(PhysicalDisplayIdentityResolver.resolve(
            expected: previouslyDuplicated,
            requestedDisplayIdentifier: 3,
            in: [remainingWrongSize]
        ), "旧目录里已经重复的序列号，不能因当前只剩一块就跳过尺寸核对")
    }

    func testDisplaySourceLogContainsGeometryAndResultButNeverDisplayName() {
        let snapshot = Self.physicalDisplay(name: "不应进入日志的屏幕名称")
        let line = MacStreamServer.displaySourceLogLine(snapshot: snapshot, result: "awaiting_ready")
        XCTAssertFalse(line.contains(snapshot.displayName))
        XCTAssertTrue(line.contains("mode=physical"))
        XCTAssertTrue(line.contains("id=5"))
        XCTAssertTrue(line.contains("points=1920x1080"))
        XCTAssertTrue(line.contains("rendered=3840x2160"))
        XCTAssertTrue(line.contains("encoded=2880x1620"))
        XCTAssertTrue(line.contains("result=awaiting_ready"))
    }

    func testInputResetReleasesHeldButtonAtOldLocationAndRefusesMissingProvider() {
        var events: [PostedEvent] = []
        let injector = InputInjector(
            virtualDisplayBoundsProvider: { CGRect(x: -526, y: 0, width: 526, height: 1068) },
            eventPoster: { event in
                events.append(PostedEvent(type: event.type, location: event.location))
            }
        )
        XCTAssertTrue(injector.inject(.mouseDown(button: .left, x: 100, y: 200, modifierFlags: [])))
        injector.resetForDisplaySourceChange()
        XCTAssertEqual(events.last?.type, .leftMouseUp)
        XCTAssertEqual(events.last?.location, CGPoint(x: -426, y: 200))
        injector.displayBoundsProvider = nil
        XCTAssertFalse(injector.inject(.scroll(
            x: 10,
            y: 10,
            deltaX: 0,
            deltaY: 1,
            phase: .began,
            momentumPhase: .none
        )))
    }

    func testWindowRestoreRecordIsConditionalAndOrdinaryDisconnectStillRecords() {
        let manager = WindowAndApplicationManager()
        var frame = CGRect(x: 100, y: 100, width: 600, height: 500)
        let operations = WindowFrameOperations(
            readFrame: { frame },
            setSize: { size in frame.size = size; return true },
            setPosition: { origin in frame.origin = origin; return true },
            sleep: { _ in }
        )
        func restore(recordForReconnect: Bool) {
            manager.seedPulledWindowForTesting(
                windowIdentifier: 1,
                ownerProcessIdentifier: 2,
                windowTitle: "不进入日志",
                originalQuartzFrame: CGRect(x: 900, y: 100, width: 600, height: 500)
            )
            _ = manager.restorePulledWindowsForTesting(
                virtualBounds: CGRect(x: 0, y: 0, width: 526, height: 1068),
                recordForReconnect: recordForReconnect,
                pass1OperationsProvider: { _ in operations },
                fallbackFrameProvider: { size in CGRect(x: 0, y: 0, width: size.width, height: size.height) },
                candidateWindows: [],
                pass2OperationsProvider: { _ in nil }
            )
        }

        restore(recordForReconnect: true)
        XCTAssertEqual(manager.recentlyRestoredWindowIdentifiersForTesting(), [1])
        restore(recordForReconnect: false)
        XCTAssertTrue(manager.recentlyRestoredWindowIdentifiersForTesting().isEmpty)
        restore(recordForReconnect: true)
        XCTAssertEqual(manager.recentlyRestoredWindowIdentifiersForTesting(), [1])
    }

    func testDisplayNameTruncationPreservesUTF8AndLongNamesStayListed() {
        let value = String(repeating: "显示器🖥️", count: 40)
        let truncated = DisplaySourceNameTruncator.truncate(value)
        XCTAssertLessThanOrEqual(truncated.utf8.count, 128)
        XCTAssertFalse(truncated.isEmpty)
        XCTAssertEqual(String(truncated.utf8), truncated)
        XCTAssertEqual(DisplaySourceNameTruncator.truncate("短名称"), "短名称")
    }

    private struct PostedEvent {
        let type: CGEventType
        let location: CGPoint
    }

    private final class FakeCapture: DisplayCaptureControlling {
        struct Start {
            let displayIdentifier: CGDirectDisplayID
            let width: Int
            let height: Int
        }
        var activeCodec: VideoCodecKind = .hevc
        var inFlightSendCountProvider: (() -> Int)?
        var onParameterSets: ((VideoParameterSetsPayload) -> Void)?
        var onEncodedFrame: ((VideoFramePayload) -> Void)?
        var onFrameStageTiming: ((UInt64, UInt64, UInt64, UInt64) -> Void)?
        var onRateAdaptation: ((AdaptiveStreamRateDecision) -> Void)?
        var onDiagnosticLog: ((String) -> Void)?
        var starts: [Start] = []
        var startError: Error?
        var stopCount = 0
        var keyframeRequestCount = 0
        var onStart: (() -> Void)?
        var onStop: (() -> Void)?

        func start(
            displayID: CGDirectDisplayID,
            pixelWidth: Int,
            pixelHeight: Int,
            preferredCodec: VideoCodecKind,
            qualityPreset: VideoQualityPreset,
            maxFPS: Int
        ) throws {
            if let startError { throw startError }
            activeCodec = preferredCodec
            starts.append(Start(displayIdentifier: displayID, width: pixelWidth, height: pixelHeight))
            onStart?()
        }
        func stop() {
            stopCount += 1
            onStop?()
        }
        func requestImmediateKeyframe() { keyframeRequestCount += 1 }
        func updateQualityPreset(_ preset: VideoQualityPreset) {}
        func handleClientReceiverStatistics(_ statistics: ReceiverStatisticsPayload) {}

        func emitFrame(sequenceNumber: UInt64) {
            onEncodedFrame?(VideoFramePayload(
                codec: .hevc,
                frameSequenceNumber: sequenceNumber,
                captureTimestampNanoseconds: 1,
                presentationTimestampMicroseconds: 1,
                isKeyframe: true,
                isRefinementFrame: false,
                avccOrHvccData: Data([1])
            ))
        }
        func emitParameterSets() {
            onParameterSets?(VideoParameterSetsPayload(
                codec: .hevc,
                parameterSets: [Data([1])],
                nalUnitHeaderLength: 4
            ))
        }
    }

    private final class FakeCatalog: PhysicalDisplayCataloging {
        var onDisplaysChanged: (() -> Void)?
        var displays: [DisplaySourceSnapshot] = []
        func startMonitoring() {}
        func stopMonitoring() {}
        func physicalDisplays() throws -> [DisplaySourceSnapshot] { displays }
        func emitChange() { onDisplaysChanged?() }
    }

    private final class FakeClock {
        struct Scheduled {
            let delay: TimeInterval
            let handler: () -> Void
            let isCancelled: () -> Bool
        }
        private(set) var scheduled: [Scheduled] = []
        func schedule(delay: TimeInterval, handler: @escaping () -> Void) -> () -> Void {
            var cancelled = false
            scheduled.append(Scheduled(delay: delay, handler: handler, isCancelled: { cancelled }))
            return { cancelled = true }
        }
        func fireLatest() {
            guard let latest = scheduled.last, !latest.isCancelled() else { return }
            latest.handler()
        }
    }

    private final class Channel: MessageTransportChannel {
        let remoteDescription = "display-source-test"
        var onMessage: ((ProtocolMessage) -> Void)?
        var onDisconnect: ((Error?) -> Void)?
        private(set) var messages: [ProtocolMessage] = []
        private(set) var isClosed = false
        func start() {}
        func send(_ message: ProtocolMessage, completion: ((Error?) -> Void)?) {
            messages.append(message)
            completion?(nil)
        }
        func close() { isClosed = true }
        var displaySourceResults: [DisplaySourceSelectionResultPayload] {
            messages.compactMap {
                guard case .displaySourceSelectionResult(let result) = $0 else { return nil }
                return result
            }
        }
        var displaySourceLists: [DisplaySourceListResultPayload] {
            messages.compactMap {
                guard case .displaySourceListResult(let result) = $0 else { return nil }
                return result
            }
        }
    }

    private final class FakeLifecycle: MacSystemLifecycleMonitoring {
        var onWillSleep: (() -> Void)?
        var onWillPowerOff: (() -> Void)?
        var onDidWake: (() -> Void)?
        func start() {}
        func stop() {}
    }

    private final class FakeSignals: MacTerminationSignalSource {
        var onSignal: ((MacTerminationSignal) -> Void)?
        func start() {}
        func stop() {}
    }

    private final class EventBox {
        var events: [PostedEvent] = []
    }

    private final class Fixture {
        let capture = FakeCapture()
        let catalog = FakeCatalog()
        let clock = FakeClock()
        let catalogClock = FakeClock()
        let eventBox = EventBox()
        let server: MacStreamServer
        var virtualRebuildViewports: [ViewportConfigurationPayload] = []
        var operations: [String] = []
        var postedEvents: [PostedEvent] { eventBox.events }
        private let secret = Data(repeating: 0x42, count: 32)

        init() {
            let eventBox = eventBox
            let injector = InputInjector(eventPoster: { event in
                eventBox.events.append(PostedEvent(type: event.type, location: event.location))
            })
            server = MacStreamServer(
                options: MacServerOptions(enableTestWindow: true, enableAudio: false, enableFiles: false),
                systemLifecycleMonitor: FakeLifecycle(),
                terminationSignalSource: FakeSignals(),
                screenCaptureAccessProvider: { true },
                processTerminationHandler: {},
                captureController: capture,
                physicalDisplayCatalog: catalog,
                inputInjector: injector
            )
            server.displayStreamRebuildHookForTesting = { [weak self] viewport, _, _ in
                self?.virtualRebuildViewports.append(viewport)
            }
            server.displayConfigurationForTesting = DisplayConfigurationPayload(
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
            )
            server.displaySourceOperationRecorderForTesting = { [weak self] in
                self?.operations.append($0)
            }
            server.readyTimeoutSchedulerForTesting = { [weak self] delay, handler in
                self?.clock.schedule(delay: delay, handler: handler) ?? {}
            }
            server.displayCatalogRefreshSchedulerForTesting = { [weak self] delay, handler in
                self?.catalogClock.schedule(delay: delay, handler: handler) ?? {}
            }
            server.wireDisplaySourceCallbacksForTesting()
        }

        func authenticate(initialTarget: DisplaySourceTarget, flush: Bool = true) throws -> Channel {
            let channel = Channel()
            server.attachTestChannel(channel, masterSecret: secret)
            let hello = DisplaySourceSwitchTests.makeHello()
            channel.onMessage?(.hello(hello))
            guard case .authenticationChallenge(let challenge) = channel.messages.first(where: {
                $0.messageType == .authenticationChallenge
            }) else {
                throw PairingSecurityError.authenticationFailed
            }
            let response = try PairingCrypto.makeClientAuthenticationResponse(
                masterSecret: secret,
                protocolVersion: hello.protocolVersion,
                serverNonce: challenge.serverNonce,
                clientNonce: Data(repeating: 0x24, count: 32),
                initialDisplaySource: initialTarget
            )
            channel.onMessage?(response)
            if flush {
                server.flushSessionSetupQueueForTesting()
            }
            return channel
        }
    }

    private static func makeHello() -> HelloPayload {
        HelloPayload(
            protocolVersion: 7,
            deviceModel: "FakePhone",
            screenWidthPoints: 440,
            screenHeightPoints: 956,
            screenScale: 3,
            safeAreaInsets: SafeAreaInsetsPayload(top: 0, bottom: 0),
            viewport: ViewportConfigurationPayload(
                availableWidthPoints: 526,
                availableHeightPoints: 1068,
                screenScale: 2,
                orientation: .portrait,
                displaySizeTier: .standard,
                preferredRefreshRate: 60
            )
        )
    }

    private static func physicalDisplay(
        identifier: CGDirectDisplayID = 5,
        name: String = "主屏",
        isMain: Bool = true,
        vendorNumber: UInt32 = 0,
        modelNumber: UInt32 = 0,
        serialNumber: UInt32 = 0
    ) -> DisplaySourceSnapshot {
        DisplaySourceSnapshot(
            target: .physicalDisplay(displayIdentifier: identifier),
            displayIdentifier: identifier,
            displayName: name,
            isMain: isMain,
            globalBounds: CGRect(x: 27, y: -1050, width: 1920, height: 1080),
            logicalWidth: 1920,
            logicalHeight: 1080,
            renderedPixelWidth: 3840,
            renderedPixelHeight: 2160,
            encodedPixelWidth: 2880,
            encodedPixelHeight: 1620,
            refreshRate: 120,
            orientation: .landscape,
            vendorNumber: vendorNumber,
            modelNumber: modelNumber,
            serialNumber: serialNumber
        )
    }
}
