import Foundation
import AppKit
import CoreGraphics
import KoalaShared

extension MacStreamServer {
    @discardableResult
    func setupOrUpdateDisplayAndStream(
        viewport: ViewportConfigurationPayload,
        qualityPreset: VideoQualityPreset,
        preferredCodec: VideoCodecKind,
        for context: ClientSessionContext,
        bringBackRecentlyRestoredWindows: Bool = false,
        isWideningPass: Bool = false,
        overflowingPanelPass: OverflowingPanelPassKind = .none,
        requiresActiveSessionDuringSetup: Bool = false
    ) throws -> DisplayConfigurationPayload {
        let baseRequiredMinimumWidth = windowManager.requiredMinimumLogicalWidth()
        let temporaryPanelMinimumWidth = reconciledTemporaryPanelMinimumLogicalWidth(
            baseRequiredMinimumWidth: baseRequiredMinimumWidth
        )
        let effectiveMinimumLogicalWidth = max(baseRequiredMinimumWidth, temporaryPanelMinimumWidth)
        let shouldUpdatePulledWindowMinimumWidth = !(overflowingPanelPass == .temporaryWiden || temporaryPanelMinimumWidth > 0)

        if let rebuildHook = displayStreamRebuildHookForTesting {
            try rebuildHook(viewport, qualityPreset, preferredCodec)
            let configuration: DisplayConfigurationPayload
            if overflowingPanelPass != .none || isWideningPass {
                let spec = VirtualDisplayManager.computeDisplaySpec(
                    for: viewport,
                    minimumLogicalWidth: effectiveMinimumLogicalWidth
                )
                let identifier = displayConfigurationForTesting?.displayIdentifier
                    ?? displaySourceSnapshotForTesting()?.displayIdentifier
                    ?? 1
                configuration = DisplayConfigurationPayload(
                    displayIdentifier: identifier,
                    logicalWidth: Double(spec.logicalWidth),
                    logicalHeight: Double(spec.logicalHeight),
                    pixelWidth: spec.pixelWidth,
                    pixelHeight: spec.pixelHeight,
                    backingScaleFactor: 2,
                    refreshRate: spec.refreshRate,
                    orientation: spec.orientation,
                    displaySizeTier: spec.displaySizeTier,
                    activeCodec: preferredCodec
                )
                let previousOrigin = currentVirtualDisplayGlobalBoundsOnSetupQueue()?.origin ?? .zero
                let updatedBounds = CGRect(
                    origin: previousOrigin,
                    size: CGSize(width: configuration.logicalWidth, height: configuration.logicalHeight)
                )
                lastTestHookDisplayConfiguration = configuration
                context.channel.send(.displayConfiguration(configuration))
                updateVirtualDisplaySnapshotIfIdle(configuration, bounds: updatedBounds, for: context)
                windowManager.refitPulledWindowsForTesting(
                    targetRect: updatedBounds,
                    retryDelay: 0,
                    updateMinimumWidth: shouldUpdatePulledWindowMinimumWidth
                )
                if !isWideningPass && overflowingPanelPass != .temporaryWiden && temporaryPanelMinimumWidth <= 0 {
                    widenDisplayIfWindowsNeedIt(for: context, preferredCodec: preferredCodec)
                }
            } else {
                configuration = displayConfigurationForTesting ?? DisplayConfigurationPayload(
                    displayIdentifier: 1,
                    logicalWidth: viewport.availableWidthPoints,
                    logicalHeight: viewport.availableHeightPoints,
                    pixelWidth: UInt32(max(2, Int(viewport.availableWidthPoints.rounded()) * 2)),
                    pixelHeight: UInt32(max(2, Int(viewport.availableHeightPoints.rounded()) * 2)),
                    backingScaleFactor: 2,
                    refreshRate: viewport.preferredRefreshRate,
                    orientation: viewport.orientation,
                    displaySizeTier: viewport.displaySizeTier,
                    activeCodec: preferredCodec
                )
                lastTestHookDisplayConfiguration = configuration
                updateVirtualDisplaySnapshotIfIdle(configuration, for: context)
            }
            let latestTestConfiguration = lastTestHookDisplayConfiguration ?? configuration
            reconcileOverflowingPanelMonitor()
            return latestTestConfiguration
        }

        captureAndEncoder.stop()

        let provisionalConfig = try virtualDisplayManager.configure(
            for: viewport,
            activeCodec: preferredCodec,
            displayName: VirtualDisplayManager.defaultDisplayName,
            minimumLogicalWidth: effectiveMinimumLogicalWidth
        )

        // Wait briefly for WindowServer to attach Space & menu bar and report the new size, so windows laid out
        // below use the real usable area of the virtual display.
        let spaceDeadline = Date().addingTimeInterval(0.8)
        while Date() < spaceDeadline {
            var screenSettled = false
            let checkScreen = {
                if let screen = NSScreen.screens.first(where: {
                    ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? UInt32) == provisionalConfig.displayIdentifier
                }) {
                    screenSettled = screen.visibleFrame.height < screen.frame.height
                        && abs(Double(screen.frame.width) - provisionalConfig.logicalWidth) < 1
                }
            }
            if Thread.isMainThread { checkScreen() } else { DispatchQueue.main.sync(execute: checkScreen) }
            if screenSettled { break }
            VirtualDisplayManager.wakeMainApplicationEventLoop()
            Thread.sleep(forTimeInterval: 0.03)
        }

        if let testWin = testWindowController {
            testWin.presentOnVirtualDisplay(displayID: provisionalConfig.displayIdentifier)
            let onScreenDeadline = Date().addingTimeInterval(0.6)
            while !testWin.isWindowOnScreen() && Date() < onScreenDeadline {
                VirtualDisplayManager.wakeMainApplicationEventLoop()
                Thread.sleep(forTimeInterval: 0.03)
                testWin.refreshFrameAndForceRedraw()
            }
        }

        // When `--test-window-min-width <pt>` exceeds the provisional virtual display width, immediately
        // run the same own-process pull + `widenDisplayIfWindowsNeedIt` path right after building the
        // test window so it never lingers spilled onto the main display, and still notifies the phone.
        var deferredStartupWideningReason: ProtocolReason?
        if !isWideningPass,
           overflowingPanelPass == .none,
           let testWin = testWindowController,
           Self.shouldAutoWidenForTestWindowOnSetup(
               configuredMinimumWidth: testWin.minimumContentWidth,
               currentDisplayWidth: provisionalConfig.logicalWidth,
               alreadyTrackedMinimumWidth: windowManager.requiredMinimumLogicalWidth()
           ),
           let configuredMinWidth = testWin.minimumContentWidth {
            let ownPID = ProcessInfo.processInfo.processIdentifier
            let pullOutcome = windowManager.activateAndPullApplicationWithPullInfo(
                ActivateApplicationRequestPayload(
                    processIdentifier: ownPID,
                    bundleIdentifier: Bundle.main.bundleIdentifier ?? "pid.\(ownPID)"
                ),
                virtualDisplayID: provisionalConfig.displayIdentifier,
                recordOriginalFrameIfOffVirtual: false
            )
            if pullOutcome.response.succeeded,
               let wideningResult = widenDisplayIfWindowsNeedItDetailed(
                   for: context,
                   pulledWindowMinimumWidth: max(pullOutcome.pulledMinimumWidth, configuredMinWidth),
                   preferredCodec: preferredCodec,
                   bringBackRecentlyRestoredWindows: bringBackRecentlyRestoredWindows
               ) {
                if wideningResult.didWiden {
                    if let feedbackReason = wideningResult.feedbackReason {
                        context.channel.send(
                            .activateApplicationResponse(
                                ActivateApplicationResponsePayload(
                                    processIdentifier: ownPID,
                                    succeeded: true,
                                    reason: feedbackReason
                                )
                            )
                        )
                    }
                    return self.virtualDisplayManager.currentConfigurationPayload(
                        activeCodec: self.captureAndEncoder.activeCodec
                    )
                }
                deferredStartupWideningReason = wideningResult.feedbackReason
            }
        }

        let maxFPS = Int(provisionalConfig.refreshRate.rounded())
        try captureAndEncoder.start(
            displayID: provisionalConfig.displayIdentifier,
            pixelWidth: Int(provisionalConfig.pixelWidth),
            pixelHeight: Int(provisionalConfig.pixelHeight),
            preferredCodec: preferredCodec,
            qualityPreset: qualityPreset,
            maxFPS: maxFPS
        )

        let finalConfig = virtualDisplayManager.currentConfigurationPayload(
            activeCodec: captureAndEncoder.activeCodec
        )
        if requiresActiveSessionDuringSetup, !isActiveSession(context) {
            captureAndEncoder.stop()
            return finalConfig
        }
        let resolvedMenuBarHeight = WindowAndApplicationManager.menuBarHeightInQuartzCoordinates(
            for: finalConfig.displayIdentifier
        )
        overflowingPanelLock.lock()
        cachedVirtualDisplayMenuBarHeight = resolvedMenuBarHeight
        overflowingPanelLock.unlock()

        context.channel.send(.displayConfiguration(finalConfig))
        updateVirtualDisplaySnapshotIfIdle(finalConfig, for: context)
        if let deferredStartupWideningReason {
            let ownPID = ProcessInfo.processInfo.processIdentifier
            context.channel.send(
                .activateApplicationResponse(
                    ActivateApplicationResponsePayload(
                        processIdentifier: ownPID,
                        succeeded: true,
                        reason: deferredStartupWideningReason
                    )
                )
            )
        }
        cursorMonitor.resetCachedState()

        if let testWin = testWindowController {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.22) { [weak self, weak testWin] in
                testWin?.refreshFrameAndForceRedraw()
                self?.captureAndEncoder.requestImmediateKeyframe()
            }
        }

        print(
            String(
                format: "[Display] 虚拟显示器就绪 id=%u %.0fx%.0f pt (%ux%u px @%.1fx, %.0fHz, %@, %@)",
                finalConfig.displayIdentifier,
                finalConfig.logicalWidth,
                finalConfig.logicalHeight,
                finalConfig.pixelWidth,
                finalConfig.pixelHeight,
                finalConfig.backingScaleFactor,
                finalConfig.refreshRate,
                finalConfig.orientation == .landscape ? "横屏" : "竖屏",
                finalConfig.activeCodec.displayName
            )
        )
        fflush(stdout)

        // Windows we pulled earlier keep their old size after a display change; fill the new area again.
        windowManager.refitPulledWindows(
            virtualDisplayID: finalConfig.displayIdentifier,
            updateMinimumWidth: shouldUpdatePulledWindowMinimumWidth
        )
        if bringBackRecentlyRestoredWindows {
            let broughtBack = windowManager.repullRecentlyRestoredWindows(virtualDisplayID: finalConfig.displayIdentifier)
            if broughtBack > 0 {
                print("[Window] 重连后已把 \(broughtBack) 个上次断开时送回 Mac 的窗口拉回手机屏")
                fflush(stdout)
            }
        }
        if !isWideningPass && overflowingPanelPass != .temporaryWiden && temporaryPanelMinimumWidth <= 0 {
            widenDisplayIfWindowsNeedIt(for: context, preferredCodec: preferredCodec)
        }
        // widenDisplayIfWindowsNeedIt 可能会把虚拟屏重建为更宽规格；此处重新读取并返回最新配置，
        // 确保更新快照以及后续从实体屏切回虚拟屏时使用的是放宽后的尺寸，而不是旧的 finalConfig。
        let latestConfiguration = virtualDisplayManager.currentConfigurationPayload(
            activeCodec: captureAndEncoder.activeCodec
        )
        updateVirtualDisplaySnapshotIfIdle(latestConfiguration, for: context)
        reconcileOverflowingPanelMonitor()
        return latestConfiguration
    }

    private func updateVirtualDisplaySnapshotIfIdle(
        _ configuration: DisplayConfigurationPayload,
        bounds overrideBounds: CGRect? = nil,
        for context: ClientSessionContext
    ) {
        guard let snapshot = makeVirtualDisplaySnapshot(configuration: configuration, bounds: overrideBounds) else { return }
        displaySourceStateLock.lock()
        if case .idle(.virtualDisplay) = displaySourceState,
           displaySourceSessionIdentifier == context.identifier {
            currentDisplaySourceSnapshot = snapshot
        }
        displaySourceStateLock.unlock()
    }

    func beginDisplaySourceSelection(
        _ request: DisplaySourceSelectionRequestPayload,
        for context: ClientSessionContext
    ) {
        guard isActiveSession(context) else { return }
        displaySourceStateLock.lock()
        let state = displaySourceState
        let previousSnapshot = currentDisplaySourceSnapshot
        displaySourceStateLock.unlock()
        if state.isSwitching {
            sendDisplaySourceSelectionResult(
                requestID: request.requestID,
                changeID: 0,
                outcome: .failure,
                actualTarget: state.currentTarget,
                reason: ProtocolReason(.displaySourceSwitchInProgress),
                to: context
            )
            return
        }
        guard state.currentTarget != request.requestedTarget else {
            sendDisplaySourceSelectionResult(
                requestID: request.requestID,
                changeID: 0,
                outcome: .success,
                actualTarget: state.currentTarget,
                to: context
            )
            return
        }

        let changeID = nextDisplaySourceChangeID()
        setDisplaySourceState(
            .switching(
                changeID: changeID,
                requestID: request.requestID,
                from: state.currentTarget,
                to: request.requestedTarget,
                reason: .userSelection
            ),
            snapshot: previousSnapshot,
            sessionIdentifier: context.identifier
        )
        recordDisplaySourceOperation("disableInput")
        stopAndResetOverflowingPanelMonitor()
        inputInjector.resetForDisplaySourceChange()
        cursorMonitor.stop()
        captureAndEncoder.stop()
        recordDisplaySourceOperation("stopCapture")

        if case .virtualDisplay = state.currentTarget {
            restoreAndDestroyVirtualDisplayForSwitch()
        }
        switch request.requestedTarget {
        case .virtualDisplay:
            finishSwitchToVirtualDisplay(
                changeID: changeID,
                requestID: request.requestID,
                outcome: .success,
                reason: nil,
                for: context
            )
        case .physicalDisplay(let displayIdentifier):
            startPhysicalDisplayAndStream(
                displayIdentifier: displayIdentifier,
                changeID: changeID,
                requestID: request.requestID,
                reason: .userSelection,
                viewport: currentViewport(for: context),
                preferredCodec: captureAndEncoder.activeCodec,
                for: context
            )
        }
    }

    func currentViewport(for context: ClientSessionContext) -> ViewportConfigurationPayload {
        sessionLock.lock()
        let viewport = activeViewport
        sessionLock.unlock()
        return viewport ?? context.securityGate.authenticatedHello?.viewport ?? ViewportConfigurationPayload(
            availableWidthPoints: 526,
            availableHeightPoints: 1068,
            screenScale: 2,
            orientation: .portrait
        )
    }

    private func resolvePhysicalDisplaySnapshot(
        requestedDisplayIdentifier: CGDirectDisplayID,
        reason: DisplaySourceSwitchReason,
        for context: ClientSessionContext,
        in displays: [DisplaySourceSnapshot]
    ) -> DisplaySourceSnapshot? {
        if reason == .initialRestore,
           let lastReady = lastReadyPhysicalDisplay,
           lastReady.deviceModel == context.securityGate.authenticatedHello?.deviceModel,
           lastReady.snapshot.displayIdentifier == requestedDisplayIdentifier {
            return PhysicalDisplayIdentityResolver.resolve(
                expected: lastReady.snapshot,
                requestedDisplayIdentifier: requestedDisplayIdentifier,
                in: displays
            )
        }
        if let expected = context.displaySourceCatalogSnapshotsByIdentifier[requestedDisplayIdentifier] {
            return PhysicalDisplayIdentityResolver.resolve(
                expected: expected,
                requestedDisplayIdentifier: requestedDisplayIdentifier,
                in: displays
            )
        }
        // 没有历史特征的首次连接保持旧协议 7 行为，不能凭空推断另一块屏。
        return displays.first { $0.displayIdentifier == requestedDisplayIdentifier }
    }

    func startPhysicalDisplayAndStream(
        displayIdentifier: CGDirectDisplayID,
        changeID: UInt64,
        requestID: UInt64?,
        reason: DisplaySourceSwitchReason,
        viewport: ViewportConfigurationPayload,
        preferredCodec: VideoCodecKind,
        for context: ClientSessionContext,
        resolvedSnapshot: DisplaySourceSnapshot? = nil
    ) {
        guard isActiveSession(context) else { return }
        let displays: [DisplaySourceSnapshot]
        do {
            displays = try physicalDisplayCatalog.physicalDisplays()
        } catch {
            finishSwitchToVirtualDisplay(
                changeID: changeID,
                requestID: requestID,
                outcome: .failure,
                reason: ProtocolReason(.physicalCaptureFailed),
                for: context
            )
            return
        }
        guard isActiveSession(context) else { return }
        let requestedDisplayIdentifier = displayIdentifier
        let snapshot = resolvedSnapshot ?? resolvePhysicalDisplaySnapshot(
            requestedDisplayIdentifier: requestedDisplayIdentifier,
            reason: reason,
            for: context,
            in: displays
        )
        guard let snapshot else {
            finishSwitchToVirtualDisplay(
                changeID: changeID,
                requestID: requestID,
                outcome: .physicalDisplayDisconnected,
                reason: ProtocolReason(.selectedPhysicalDisplayDisconnected),
                for: context
            )
            return
        }
        let displayIdentifier = snapshot.displayIdentifier

        do {
            recordDisplaySourceOperation("startPhysicalCapture")
            try captureAndEncoder.start(
                displayID: displayIdentifier,
                pixelWidth: Int(snapshot.encodedPixelWidth),
                pixelHeight: Int(snapshot.encodedPixelHeight),
                preferredCodec: preferredCodec,
                qualityPreset: context.currentQualityPreset,
                maxFPS: Int(snapshot.refreshRate.rounded())
            )
        } catch {
            logPhysicalDisplay(snapshot, result: "capture_failed")
            finishSwitchToVirtualDisplay(
                changeID: changeID,
                requestID: requestID,
                outcome: .failure,
                reason: ProtocolReason(.physicalCaptureFailed),
                for: context
            )
            return
        }
        guard isActiveSession(context) else {
            captureAndEncoder.stop()
            return
        }

        let configuration = snapshot.configuration(
            activeCodec: captureAndEncoder.activeCodec,
            displaySizeTier: viewport.displaySizeTier
        )
        setDisplaySourceState(
            .awaitingReady(
                changeID: changeID,
                current: .physicalDisplay(displayIdentifier: displayIdentifier),
                requestID: requestID,
                noticeReason: nil
            ),
            snapshot: snapshot,
            sessionIdentifier: context.identifier
        )
        recordDisplaySourceOperation("sendDisplayConfiguration")
        context.channel.send(.displayConfiguration(configuration))
        sendDisplaySourceSelectionResult(
            requestID: requestID,
            changeID: changeID,
            outcome: .success,
            actualTarget: .physicalDisplay(displayIdentifier: displayIdentifier),
            to: context
        )
        logPhysicalDisplay(snapshot, result: "awaiting_ready")
        scheduleReadyTimeout(changeID: changeID, for: context)
    }

    private func finishSwitchToVirtualDisplay(
        changeID: UInt64,
        requestID: UInt64?,
        outcome: DisplaySourceSelectionOutcome,
        reason: ProtocolReason?,
        for context: ClientSessionContext
    ) {
        cancelReadyTimeout()
        guard isActiveSession(context) else {
            captureAndEncoder.stop()
            return
        }
        displaySourceStateLock.lock()
        let previousState = displaySourceState
        let previousSnapshot = currentDisplaySourceSnapshot
        displaySourceStateLock.unlock()
        setDisplaySourceState(
            .switching(
                changeID: changeID,
                requestID: requestID,
                from: previousState.requestedTarget,
                to: .virtualDisplay,
                reason: outcome == .physicalDisplayDisconnected ? .physicalDisplayDisconnected : .userSelection
            ),
            snapshot: previousSnapshot,
            sessionIdentifier: context.identifier
        )
        captureAndEncoder.stop()
        do {
            let configuration = try setupOrUpdateDisplayAndStream(
                viewport: currentViewport(for: context),
                qualityPreset: context.currentQualityPreset,
                preferredCodec: captureAndEncoder.activeCodec,
                for: context,
                bringBackRecentlyRestoredWindows: false,
                requiresActiveSessionDuringSetup: true
            )
            guard let snapshot = makeVirtualDisplaySnapshot(configuration: configuration) else {
                throw DisplaySourceSwitchError.virtualDisplayCreationFailed
            }
            guard isActiveSession(context) else {
                captureAndEncoder.stop()
                restoreAndDestroyVirtualDisplayForSwitch(snapshot: snapshot)
                return
            }
            if displayStreamRebuildHookForTesting != nil {
                context.channel.send(.displayConfiguration(configuration))
            }
            setDisplaySourceState(
                .awaitingReady(
                    changeID: changeID,
                    current: .virtualDisplay,
                    requestID: requestID,
                    noticeReason: reason?.chineseText
                ),
                snapshot: snapshot,
                sessionIdentifier: context.identifier
            )
            sendDisplaySourceSelectionResult(
                requestID: requestID,
                changeID: changeID,
                outcome: outcome,
                actualTarget: .virtualDisplay,
                reason: reason,
                to: context
            )
            scheduleReadyTimeout(changeID: changeID, for: context)
        } catch {
            guard isActiveSession(context) else {
                captureAndEncoder.stop()
                if displayStreamRebuildHookForTesting == nil,
                   virtualDisplayManager.activeDisplayID != kCGNullDirectDisplay {
                    let configuration = virtualDisplayManager.currentConfigurationPayload(
                        activeCodec: captureAndEncoder.activeCodec
                    )
                    if let snapshot = makeVirtualDisplaySnapshot(configuration: configuration) {
                        restoreAndDestroyVirtualDisplayForSwitch(snapshot: snapshot)
                    }
                }
                return
            }
            displaySourceStateLock.lock()
            let identifier = currentDisplaySourceSnapshot?.displayIdentifier ?? 0
            displaySourceStateLock.unlock()
            print("[Display] mode=virtual id=\(identifier) result=virtual_creation_failed")
            fflush(stdout)
            context.channel.close()
            teardownActiveSession(expected: context)
        }
    }

    private func sendDisplaySourceSelectionResult(
        requestID: UInt64?,
        changeID: UInt64,
        outcome: DisplaySourceSelectionOutcome,
        actualTarget: DisplaySourceTarget,
        reason: ProtocolReason? = nil,
        to context: ClientSessionContext
    ) {
        recordDisplaySourceOperation("sendSelectionResult")
        context.channel.send(.displaySourceSelectionResult(DisplaySourceSelectionResultPayload(
            requestID: requestID,
            changeID: changeID,
            outcome: outcome,
            actualTarget: actualTarget,
            reason: reason
        )))
    }

    private func scheduleReadyTimeout(changeID: UInt64, for context: ClientSessionContext) {
        cancelReadyTimeout()
        let handler: () -> Void = { [weak self, weak context] in
            guard let self, let context else { return }
            if DispatchQueue.getSpecific(key: self.sessionSetupQueueKey) == nil {
                self.sessionSetupQueue.async { [weak self, weak context] in
                    guard let self, let context else { return }
                    self.handleReadyTimeout(changeID: changeID, for: context)
                }
            } else {
                self.handleReadyTimeout(changeID: changeID, for: context)
            }
        }
        if let scheduler = readyTimeoutSchedulerForTesting {
            readyTimeoutCancellation = scheduler(5, handler)
        } else {
            let workItem = DispatchWorkItem(block: handler)
            readyTimeoutCancellation = { workItem.cancel() }
            sessionSetupQueue.asyncAfter(deadline: .now() + 5, execute: workItem)
        }
    }

    private func handleReadyTimeout(changeID: UInt64, for context: ClientSessionContext) {
        guard isActiveSession(context) else { return }
        displaySourceStateLock.lock()
        let state = displaySourceState
        let snapshot = currentDisplaySourceSnapshot
        displaySourceStateLock.unlock()
        guard case .awaitingReady(let awaitingChangeID, let current, _, _) = state,
              awaitingChangeID == changeID else {
            return
        }
        if let snapshot {
            logPhysicalDisplay(snapshot, result: "ready_timeout")
        }
        sendDisplaySourceSelectionResult(
            requestID: nil,
            changeID: changeID,
            outcome: .failure,
            actualTarget: current,
            reason: ProtocolReason(.displaySourceReadyTimedOut),
            to: context
        )
        context.channel.close()
        teardownActiveSession(expected: context)
    }

    func checkPhysicalDisplayReconfiguration() {
        sessionLock.lock()
        let context = activeSession
        sessionLock.unlock()
        guard let context else { return }
        displaySourceStateLock.lock()
        let state = displaySourceState
        let previousSnapshot = currentDisplaySourceSnapshot
        displaySourceStateLock.unlock()
        guard case .physicalDisplay(let displayIdentifier) = state.requestedTarget else { return }
        guard let displays = try? physicalDisplayCatalog.physicalDisplays() else { return }
        guard isActiveSession(context) else { return }
        let newSnapshot: DisplaySourceSnapshot?
        if let previousSnapshot {
            newSnapshot = PhysicalDisplayIdentityResolver.directSnapshotWithMatchingHardware(
                expected: previousSnapshot,
                requestedDisplayIdentifier: displayIdentifier,
                in: displays
            ) ?? PhysicalDisplayIdentityResolver.resolve(
                expected: previousSnapshot,
                requestedDisplayIdentifier: displayIdentifier,
                in: displays
            )
        } else {
            newSnapshot = displays.first { $0.displayIdentifier == displayIdentifier }
        }
        guard let newSnapshot else {
            cancelReadyTimeout()
            let changeID = nextDisplaySourceChangeID()
            setDisplaySourceState(
                .switching(
                    changeID: changeID,
                    requestID: nil,
                    from: .physicalDisplay(displayIdentifier: displayIdentifier),
                    to: .virtualDisplay,
                    reason: .physicalDisplayDisconnected
                ),
                snapshot: previousSnapshot,
                sessionIdentifier: context.identifier
            )
            recordDisplaySourceOperation("disableInput")
            inputInjector.resetForDisplaySourceChange()
            cursorMonitor.stop()
            captureAndEncoder.stop()
            finishSwitchToVirtualDisplay(
                changeID: changeID,
                requestID: nil,
                outcome: .physicalDisplayDisconnected,
                reason: ProtocolReason(.physicalDisplayDisconnected),
                for: context
            )
            return
        }
        guard let previousSnapshot,
              previousSnapshot.hasSameCaptureGeometry(as: newSnapshot),
              previousSnapshot.refreshRate == newSnapshot.refreshRate else {
            cancelReadyTimeout()
            let changeID = nextDisplaySourceChangeID()
            setDisplaySourceState(
                .switching(
                    changeID: changeID,
                    requestID: nil,
                    from: .physicalDisplay(displayIdentifier: displayIdentifier),
                    to: .physicalDisplay(displayIdentifier: newSnapshot.displayIdentifier),
                    reason: .displayModeChanged
                ),
                snapshot: previousSnapshot,
                sessionIdentifier: context.identifier
            )
            inputInjector.resetForDisplaySourceChange()
            cursorMonitor.stop()
            captureAndEncoder.stop()
            startPhysicalDisplayAndStream(
                displayIdentifier: newSnapshot.displayIdentifier,
                changeID: changeID,
                requestID: nil,
                reason: .displayModeChanged,
                viewport: currentViewport(for: context),
                preferredCodec: captureAndEncoder.activeCodec,
                for: context,
                resolvedSnapshot: newSnapshot
            )
            return
        }
        if previousSnapshot.globalBounds != newSnapshot.globalBounds {
            setDisplaySourceState(state, snapshot: newSnapshot, sessionIdentifier: context.identifier)
            cursorMonitor.resetCachedState()
        }
    }

    private func logPhysicalDisplay(_ snapshot: DisplaySourceSnapshot, result: String) {
        print(Self.displaySourceLogLine(snapshot: snapshot, result: result))
        fflush(stdout)
    }
}
