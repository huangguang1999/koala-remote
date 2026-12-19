import Foundation
import CoreGraphics
import KoalaShared

extension MacStreamServer {
    // MARK: - Overflowing Child Sheet / Standalone Panel Temporary Widening

    public static func temporaryPanelWideningFeedbackMessage(
        panelWidth: Double,
        widenedDisplayWidth: Double
    ) -> String {
        let panelInt = Int(panelWidth.rounded())
        let widenedInt = Int(widenedDisplayWidth.rounded())
        return "弹出的面板宽 \(panelInt) pt，手机屏已临时放宽到 \(widenedInt) pt，面板关闭后恢复"
    }

    public static func temporaryPanelCeilingFeedbackMessage(panelWidth: Double) -> String {
        let panelInt = Int(panelWidth.rounded())
        return "弹出的面板宽 \(panelInt) pt，超过手机屏上限，右侧仍有部分超出"
    }

    public static func overflowingPanelWideningLogLine(
        panelWidth: Double,
        panelWindowID: CGWindowID,
        previousWidth: Double,
        widenedWidth: Double
    ) -> String {
        let panelInt = Int(panelWidth.rounded())
        let beforeInt = Int(previousWidth.rounded())
        let afterInt = Int(widenedWidth.rounded())
        return "[Display] 弹出面板临时放宽：面板宽 \(panelInt) pt (windowID=\(panelWindowID))，手机屏逻辑宽度 \(beforeInt) -> \(afterInt) pt"
    }

    public static func overflowingPanelRestoreLogLine(
        panelWidth: Double,
        panelWindowID: CGWindowID,
        previousWidth: Double,
        restoredWidth: Double
    ) -> String {
        let panelInt = Int(panelWidth.rounded())
        let beforeInt = Int(previousWidth.rounded())
        let afterInt = Int(restoredWidth.rounded())
        return "[Display] 弹出面板已关闭，恢复手机屏逻辑宽度：触发面板宽 \(panelInt) pt (windowID=\(panelWindowID))，手机屏逻辑宽度 \(beforeInt) -> \(afterInt) pt"
    }

    public static func standalonePanelRepositionLogLine(
        windowID: CGWindowID,
        previousOrigin: CGPoint,
        updatedOrigin: CGPoint,
        succeeded: Bool = true
    ) -> String {
        if succeeded {
            return String(
                format: "[Window] 独立弹出面板超出手机屏，已移回可视范围：windowID=%u 位置 (%.0f, %.0f) -> (%.0f, %.0f)",
                windowID,
                previousOrigin.x,
                previousOrigin.y,
                updatedOrigin.x,
                updatedOrigin.y
            )
        } else {
            return String(
                format: "[Window] 独立弹出面板超出手机屏，尝试移回未生效：windowID=%u 位置 (%.0f, %.0f) -> (%.0f, %.0f)",
                windowID,
                previousOrigin.x,
                previousOrigin.y,
                updatedOrigin.x,
                updatedOrigin.y
            )
        }
    }

    public static func overflowingPanelCursorRelocationLogLine(
        previousLocation: CGPoint,
        relocatedLocation: CGPoint,
        targetDisplayBounds: CGRect
    ) -> String {
        String(
            format: "[Display] 手机屏缩回前已将光标移入新范围安全区：(%.0f, %.0f) -> (%.0f, %.0f)（新范围 %.0fx%.0f pt）",
            previousLocation.x,
            previousLocation.y,
            relocatedLocation.x,
            relocatedLocation.y,
            targetDisplayBounds.width,
            targetDisplayBounds.height
        )
    }

    /// Computes a safe Quartz cursor position inside `newDisplayBounds` before the virtual display shrinks
    /// from `oldDisplayBounds` to `newDisplayBounds`, preventing macOS from clamping the cursor onto the
    /// bottom/right edge of the shrunk virtual display and summoning the Dock onto Koala.
    ///
    /// Returns `nil` when the cursor is on another display (outside `oldDisplayBounds`) or is already within
    /// the safe interior rect `[minX + 40, minX + newWidth - 40] x [minY + 60, minY + newHeight - 120]`.
    public static func safeCursorPositionBeforeVirtualDisplayShrink(
        cursorLocation: CGPoint,
        oldDisplayBounds: CGRect,
        newDisplayBounds: CGRect
    ) -> CGPoint? {
        guard !oldDisplayBounds.isNull,
              !newDisplayBounds.isNull,
              oldDisplayBounds.width > 0,
              oldDisplayBounds.height > 0,
              newDisplayBounds.width > 0,
              newDisplayBounds.height > 0 else {
            return nil
        }

        guard cursorLocation.x >= oldDisplayBounds.minX,
              cursorLocation.x <= oldDisplayBounds.maxX,
              cursorLocation.y >= oldDisplayBounds.minY,
              cursorLocation.y <= oldDisplayBounds.maxY else {
            return nil
        }

        let minSafeX = newDisplayBounds.minX + shrinkCursorSafeHorizontalInsetPoints
        let maxSafeX = newDisplayBounds.maxX - shrinkCursorSafeHorizontalInsetPoints
        let clampedX: CGFloat
        if minSafeX <= maxSafeX {
            clampedX = min(max(cursorLocation.x, minSafeX), maxSafeX)
        } else {
            clampedX = newDisplayBounds.midX
        }

        let minSafeY = newDisplayBounds.minY + shrinkCursorSafeTopInsetPoints
        let maxSafeY = newDisplayBounds.maxY - shrinkCursorSafeBottomInsetPoints
        let clampedY: CGFloat
        if minSafeY <= maxSafeY {
            clampedY = min(max(cursorLocation.y, minSafeY), maxSafeY)
        } else {
            clampedY = newDisplayBounds.midY
        }

        if abs(clampedX - cursorLocation.x) <= 0.5 && abs(clampedY - cursorLocation.y) <= 0.5 {
            return nil
        }
        return CGPoint(x: clampedX, y: clampedY)
    }

    private func emitOverflowingPanelLog(_ line: String) {
        if let sink = overflowingPanelLogSinkForTesting {
            sink(line)
        } else {
            print(line)
            fflush(stdout)
        }
    }

    func currentTemporaryPanelMinimumLogicalWidth() -> Double {
        overflowingPanelLock.lock()
        defer { overflowingPanelLock.unlock() }
        return temporaryPanelMinimumLogicalWidth
    }

    func reconciledTemporaryPanelMinimumLogicalWidth(baseRequiredMinimumWidth: Double) -> Double {
        overflowingPanelLock.lock()
        defer { overflowingPanelLock.unlock() }
        if temporaryPanelMinimumLogicalWidth > 0,
           baseRequiredMinimumWidth >= temporaryPanelMinimumLogicalWidth {
            temporaryPanelMinimumLogicalWidth = 0
        }
        return temporaryPanelMinimumLogicalWidth
    }

    @discardableResult
    func stopAndResetOverflowingPanelMonitor() -> Double {
        overflowingPanelLock.lock()
        let oldTimer = overflowingPanelMonitorTimer
        let oldTestingCancel = overflowingPanelMonitorTestingCancellation
        let previousTemporaryWidth = temporaryPanelMinimumLogicalWidth
        overflowingPanelMonitorTimer = nil
        overflowingPanelMonitorTestingCancellation = nil
        overflowingPanelMonitorSessionID = nil
        overflowingPanelMonitorGeneration &+= 1
        if overflowingPanelMonitorGeneration == 0 {
            overflowingPanelMonitorGeneration = 1
        }
        overflowingPanelActionInFlight = false
        temporaryPanelMinimumLogicalWidth = 0
        standalonePanelRepositionAttemptsByWindowID.removeAll()
        overflowingPanelPlanner.reset()
        overflowingPanelLock.unlock()

        oldTimer?.setEventHandler {}
        oldTimer?.cancel()
        oldTestingCancel?()
        return previousTemporaryWidth
    }

    func reconcileOverflowingPanelMonitor(
        restoreDisplayIfNoPulledWindowsFor restoreContext: ClientSessionContext? = nil
    ) {
        sessionLock.lock()
        let activeContext = activeSession
        sessionLock.unlock()

        guard let context = activeContext,
              context.securityGate.isAuthenticated else {
            stopAndResetOverflowingPanelMonitor()
            return
        }

        displaySourceStateLock.lock()
        let dsState = displaySourceState
        let dsSessionID = displaySourceSessionIdentifier
        displaySourceStateLock.unlock()

        guard dsSessionID == context.identifier,
              case .idle(.virtualDisplay) = dsState else {
            stopAndResetOverflowingPanelMonitor()
            return
        }

        let pulledSummary = windowManager.pulledWindowsMonitoringSummary()
        guard pulledSummary.hasPulledWindows else {
            let previousTemporaryWidth = stopAndResetOverflowingPanelMonitor()
            if previousTemporaryWidth > 0,
               let restoreContext,
               restoreContext.identifier == context.identifier {
                restoreVirtualDisplayAfterAllPulledWindowsLeft(for: context)
            }
            return
        }

        overflowingPanelLock.lock()
        let alreadyRunning = (overflowingPanelMonitorTimer != nil || overflowingPanelMonitorTestingCancellation != nil)
            && overflowingPanelMonitorSessionID == context.identifier
        if alreadyRunning {
            overflowingPanelLock.unlock()
            return
        }

        let oldTimer = overflowingPanelMonitorTimer
        let oldTestingCancel = overflowingPanelMonitorTestingCancellation
        overflowingPanelMonitorTimer = nil
        overflowingPanelMonitorTestingCancellation = nil
        overflowingPanelMonitorGeneration &+= 1
        if overflowingPanelMonitorGeneration == 0 {
            overflowingPanelMonitorGeneration = 1
        }
        let generation = overflowingPanelMonitorGeneration
        overflowingPanelMonitorSessionID = context.identifier
        overflowingPanelActionInFlight = false
        temporaryPanelMinimumLogicalWidth = 0
        standalonePanelRepositionAttemptsByWindowID.removeAll()
        overflowingPanelPlanner.reset()

        if let scheduler = overflowingPanelTimerSchedulerForTesting {
            let cancel = scheduler(Self.overflowingPanelPollIntervalSeconds) { [weak self] in
                guard let self else { return }
                if DispatchQueue.getSpecific(key: self.overflowingPanelMonitorQueueKey) != nil {
                    self.pollOverflowingPanelSnapshot(generation: generation)
                } else {
                    self.overflowingPanelMonitorQueue.async { [weak self] in
                        self?.pollOverflowingPanelSnapshot(generation: generation)
                    }
                }
            }
            overflowingPanelMonitorTestingCancellation = cancel
            overflowingPanelLock.unlock()
            oldTimer?.setEventHandler {}
            oldTimer?.cancel()
            oldTestingCancel?()
        } else {
            let timer = DispatchSource.makeTimerSource(queue: overflowingPanelMonitorQueue)
            timer.schedule(
                deadline: .now() + Self.overflowingPanelPollIntervalSeconds,
                repeating: Self.overflowingPanelPollIntervalSeconds,
                leeway: .milliseconds(50)
            )
            timer.setEventHandler { [weak self] in
                self?.pollOverflowingPanelSnapshot(generation: generation)
            }
            overflowingPanelMonitorTimer = timer
            overflowingPanelLock.unlock()
            oldTimer?.setEventHandler {}
            oldTimer?.cancel()
            oldTestingCancel?()
            timer.resume()
        }
    }

    private func restoreVirtualDisplayAfterAllPulledWindowsLeft(for context: ClientSessionContext) {
        let performRestore = { [weak self, weak context] in
            guard let self, let context, self.isActiveSession(context) else { return }
            self.displaySourceStateLock.lock()
            let state = self.displaySourceState
            let sessionID = self.displaySourceSessionIdentifier
            self.displaySourceStateLock.unlock()
            guard sessionID == context.identifier,
                  case .idle(.virtualDisplay) = state else { return }
            let viewport = self.currentViewport(for: context)
            self.relocateCursorBeforeVirtualDisplayShrinkIfNeeded(viewport: viewport)
            do {
                try self.setupOrUpdateDisplayAndStream(
                    viewport: viewport,
                    qualityPreset: context.currentQualityPreset,
                    preferredCodec: self.captureAndEncoder.activeCodec,
                    for: context,
                    overflowingPanelPass: .restore
                )
            } catch {
                fputs("[Display] 面板临时放宽退出后恢复默认宽度失败：\(error.localizedDescription)\n", stderr)
            }
        }
        if DispatchQueue.getSpecific(key: sessionSetupQueueKey) != nil {
            performRestore()
        } else {
            sessionSetupQueue.async(execute: performRestore)
        }
    }

    private func pollOverflowingPanelSnapshot(generation: UInt64) {
        overflowingPanelLock.lock()
        let isCurrentAndIdle = (overflowingPanelMonitorGeneration == generation) && !overflowingPanelActionInFlight
        let expectedSessionID = overflowingPanelMonitorSessionID
        overflowingPanelLock.unlock()
        guard isCurrentAndIdle, let expectedSessionID else { return }

        sessionLock.lock()
        let activeContext = activeSession
        let activeViewportSnapshot = activeViewport
        sessionLock.unlock()

        guard let context = activeContext,
              context.identifier == expectedSessionID,
              context.securityGate.isAuthenticated else {
            stopAndResetOverflowingPanelMonitor()
            return
        }

        displaySourceStateLock.lock()
        let dsState = displaySourceState
        let dsSnapshot = currentDisplaySourceSnapshot
        let dsSessionID = displaySourceSessionIdentifier
        displaySourceStateLock.unlock()

        guard dsSessionID == context.identifier,
              case .idle(.virtualDisplay) = dsState,
              let displaySnapshot = dsSnapshot else {
            stopAndResetOverflowingPanelMonitor()
            return
        }

        let pulledSummary = windowManager.pulledWindowsMonitoringSummary()
        guard pulledSummary.hasPulledWindows else {
            let previousTemporaryWidth = stopAndResetOverflowingPanelMonitor()
            if previousTemporaryWidth > 0 {
                restoreVirtualDisplayAfterAllPulledWindowsLeft(for: context)
            }
            return
        }

        let resolvedBounds: CGRect
        let resolvedLogicalWidth: Double
        if let overrideSnapshot = liveVirtualDisplaySnapshotProviderForTesting?() {
            resolvedBounds = overrideSnapshot.globalBounds
            resolvedLogicalWidth = overrideSnapshot.logicalWidth
        } else if displayStreamRebuildHookForTesting == nil,
                  displaySnapshot.displayIdentifier != kCGNullDirectDisplay {
            let cgBounds = CGDisplayBounds(displaySnapshot.displayIdentifier)
            if !cgBounds.isNull, cgBounds.width > 0, cgBounds.height > 0 {
                resolvedBounds = cgBounds
                resolvedLogicalWidth = Double(cgBounds.width)
            } else {
                resolvedBounds = displaySnapshot.globalBounds
                resolvedLogicalWidth = displaySnapshot.logicalWidth
            }
        } else {
            resolvedBounds = displaySnapshot.globalBounds
            resolvedLogicalWidth = displaySnapshot.logicalWidth
        }

        let viewport = activeViewportSnapshot
            ?? context.securityGate.authenticatedHello?.viewport
            ?? ViewportConfigurationPayload(
                availableWidthPoints: 526,
                availableHeightPoints: 1068,
                screenScale: 2,
                orientation: .portrait
            )
        let viewportBaseWidth = Double(
            VirtualDisplayManager.computeDisplaySpec(for: viewport, minimumLogicalWidth: 0).logicalWidth
        )
        let windows = overflowingPanelWindowSnapshotProviderForTesting?()
            ?? OverflowingPanelPlanner.captureOnScreenLayerZeroWindows()

        overflowingPanelLock.lock()
        guard overflowingPanelMonitorGeneration == generation,
              overflowingPanelMonitorSessionID == context.identifier,
              !overflowingPanelActionInFlight else {
            overflowingPanelLock.unlock()
            return
        }
        let plannerSnapshot = OverflowingPanelPlanner.Snapshot(
            virtualDisplayBounds: resolvedBounds,
            currentDisplayLogicalWidth: resolvedLogicalWidth,
            requiredMinimumLogicalWidth: pulledSummary.requiredMinimumLogicalWidth,
            viewportBaseLogicalWidth: viewportBaseWidth,
            pulledApplicationPIDs: pulledSummary.pulledApplicationPIDs,
            pulledWindowIdentifiers: pulledSummary.pulledWindowIdentifiers,
            windows: windows
        )
        let decision = overflowingPanelPlanner.evaluate(plannerSnapshot)
        switch decision {
        case .none, .notifyCeilingExceeded:
            overflowingPanelLock.unlock()
        case .widen, .restore:
            overflowingPanelActionInFlight = true
            overflowingPanelLock.unlock()
        }

        switch decision {
        case .none:
            repositionOverflowingStandalonePanelsIfNeeded(
                in: plannerSnapshot,
                onlyWhenFittingOrAtCeiling: true
            )
            return

        case .notifyCeilingExceeded(let notice):
            guard isActiveSession(context) else { return }
            displaySourceStateLock.lock()
            let stillVirtualIdle: Bool
            if case .idle(.virtualDisplay) = displaySourceState,
               displaySourceSessionIdentifier == context.identifier {
                stillVirtualIdle = true
            } else {
                stillVirtualIdle = false
            }
            displaySourceStateLock.unlock()
            guard stillVirtualIdle else { return }
            let feedback = Self.temporaryPanelCeilingFeedbackMessage(panelWidth: notice.panelWidth)
            context.channel.send(
                .activateApplicationResponse(
                    ActivateApplicationResponsePayload(
                        processIdentifier: notice.panelOwnerPID,
                        succeeded: false,
                        message: feedback
                    )
                )
            )
            repositionOverflowingStandalonePanelsIfNeeded(
                in: plannerSnapshot,
                onlyWhenFittingOrAtCeiling: true
            )

        case .widen(let request):
            sessionSetupQueue.async { [weak self, weak context] in
                guard let self else { return }
                guard let context else {
                    self.clearOverflowingPanelActionInFlight(generation: generation)
                    return
                }
                self.executeOverflowingPanelWiden(request, generation: generation, for: context)
            }

        case .restore(let request):
            sessionSetupQueue.async { [weak self, weak context] in
                guard let self else { return }
                guard let context else {
                    self.clearOverflowingPanelActionInFlight(generation: generation)
                    return
                }
                self.executeOverflowingPanelRestore(request, generation: generation, for: context)
            }
        }
    }

    private func clearOverflowingPanelActionInFlight(generation: UInt64) {
        overflowingPanelLock.lock()
        if overflowingPanelMonitorGeneration == generation {
            overflowingPanelActionInFlight = false
        }
        overflowingPanelLock.unlock()
    }

    func currentVirtualDisplayLogicalWidthOnSetupQueue() -> Double? {
        if let overrideSnapshot = liveVirtualDisplaySnapshotProviderForTesting?() {
            return overrideSnapshot.logicalWidth
        }
        if displayStreamRebuildHookForTesting == nil,
           let specWidth = virtualDisplayManager.activeSpec.map({ Double($0.logicalWidth) }) {
            return specWidth
        }
        displaySourceStateLock.lock()
        let snapshotWidth = currentDisplaySourceSnapshot?.logicalWidth
        displaySourceStateLock.unlock()
        return snapshotWidth
    }

    func currentVirtualDisplayGlobalBoundsOnSetupQueue(
        fallbackDisplayID: CGDirectDisplayID? = nil
    ) -> CGRect? {
        if let overrideSnapshot = liveVirtualDisplaySnapshotProviderForTesting?() {
            return overrideSnapshot.globalBounds
        }
        displaySourceStateLock.lock()
        let snapshot = currentDisplaySourceSnapshot
        displaySourceStateLock.unlock()

        if displayStreamRebuildHookForTesting == nil {
            let displayID = fallbackDisplayID ?? snapshot?.displayIdentifier ?? kCGNullDirectDisplay
            if displayID != kCGNullDirectDisplay {
                let cgBounds = CGDisplayBounds(displayID)
                if !cgBounds.isNull, cgBounds.width > 0, cgBounds.height > 0 {
                    return cgBounds
                }
            }
        }
        return snapshot?.globalBounds
    }

    private func relocateCursorBeforeVirtualDisplayShrinkIfNeeded(
        viewport: ViewportConfigurationPayload
    ) {
        guard let oldDisplayBounds = currentVirtualDisplayGlobalBoundsOnSetupQueue(),
              !oldDisplayBounds.isNull,
              oldDisplayBounds.width > 0,
              oldDisplayBounds.height > 0 else {
            return
        }

        let baseRequiredMinimumWidth = windowManager.requiredMinimumLogicalWidth()
        let targetSpec = VirtualDisplayManager.computeDisplaySpec(
            for: viewport,
            minimumLogicalWidth: baseRequiredMinimumWidth
        )
        let newDisplayBounds = CGRect(
            origin: oldDisplayBounds.origin,
            size: CGSize(width: Double(targetSpec.logicalWidth), height: Double(targetSpec.logicalHeight))
        )
        let willShrink = newDisplayBounds.width < oldDisplayBounds.width - 0.5
            || newDisplayBounds.height < oldDisplayBounds.height - 0.5
        guard willShrink else { return }

        let currentCursorLocation: CGPoint?
        if let provider = cursorLocationProviderForTesting {
            currentCursorLocation = provider()
        } else if displayStreamRebuildHookForTesting == nil {
            currentCursorLocation = CGEvent(source: nil)?.location
        } else {
            currentCursorLocation = nil
        }

        guard let cursorLocation = currentCursorLocation,
              let safePoint = Self.safeCursorPositionBeforeVirtualDisplayShrink(
                  cursorLocation: cursorLocation,
                  oldDisplayBounds: oldDisplayBounds,
                  newDisplayBounds: newDisplayBounds
              ) else {
            return
        }

        if let warpHandler = cursorWarpHandlerForTesting {
            warpHandler(safePoint)
        } else if displayStreamRebuildHookForTesting == nil {
            _ = CGWarpMouseCursorPosition(safePoint)
            _ = CGAssociateMouseAndMouseCursorPosition(1)
        }

        emitOverflowingPanelLog(
            Self.overflowingPanelCursorRelocationLogLine(
                previousLocation: cursorLocation,
                relocatedLocation: safePoint,
                targetDisplayBounds: newDisplayBounds
            )
        )
    }

    private func repositionOverflowingStandalonePanelsIfNeeded(
        in snapshot: OverflowingPanelPlanner.Snapshot,
        onlyWhenFittingOrAtCeiling: Bool
    ) {
        if displayStreamRebuildHookForTesting != nil && windowManager.standalonePanelAXLookupForTesting == nil {
            return
        }

        let overflowingCandidates = OverflowingPanelPlanner.horizontallyOverflowingCandidateWindows(in: snapshot)
        guard !overflowingCandidates.isEmpty else { return }

        let displayBounds = snapshot.virtualDisplayBounds
        let isAtCeiling = Double(displayBounds.width) >= Double(OverflowingPanelPlanner.maximumLogicalWidth) - 0.5
        let menuBarHeight: CGFloat
        if let overrideHeight = standalonePanelMenuBarHeightForTesting {
            menuBarHeight = overrideHeight
        } else {
            overflowingPanelLock.lock()
            menuBarHeight = cachedVirtualDisplayMenuBarHeight
            overflowingPanelLock.unlock()
        }

        for candidate in overflowingCandidates {
            if onlyWhenFittingOrAtCeiling {
                let fitsCurrentDisplayWidth = Double(candidate.bounds.width) <= Double(displayBounds.width) + 0.5
                guard fitsCurrentDisplayWidth || isAtCeiling else {
                    continue
                }
            }

            overflowingPanelLock.lock()
            let previousAttempts = standalonePanelRepositionAttemptsByWindowID[candidate.windowID] ?? 0
            overflowingPanelLock.unlock()
            guard previousAttempts < Self.maxStandalonePanelRepositionAttempts else {
                continue
            }

            guard let handle = windowManager.lookupStandalonePanelAXHandle(
                ownerPID: candidate.ownerPID,
                targetWindowID: candidate.windowID,
                fallbackApplicationPIDs: snapshot.pulledApplicationPIDs
            ),
            handle.isStandaloneTopLevelWindow else {
                continue
            }

            let liveOrigin = handle.readPosition() ?? candidate.bounds.origin
            let effectivePanelFrame = CGRect(origin: liveOrigin, size: candidate.bounds.size)
            let targetOrigin = WindowAndApplicationManager.standalonePanelTargetOrigin(
                panelFrame: effectivePanelFrame,
                displayBounds: displayBounds,
                menuBarHeight: menuBarHeight
            )

            if abs(liveOrigin.x - targetOrigin.x) <= 1.0 && abs(liveOrigin.y - targetOrigin.y) <= 1.0 {
                continue
            }

            overflowingPanelLock.lock()
            let latestAttempts = standalonePanelRepositionAttemptsByWindowID[candidate.windowID] ?? 0
            guard latestAttempts < Self.maxStandalonePanelRepositionAttempts else {
                overflowingPanelLock.unlock()
                continue
            }
            standalonePanelRepositionAttemptsByWindowID[candidate.windowID] = latestAttempts + 1
            overflowingPanelLock.unlock()

            let didSet = handle.setPosition(targetOrigin)
            let reportedAfterOrigin = didSet
                ? (handle.readPosition() ?? targetOrigin)
                : (handle.readPosition() ?? liveOrigin)
            emitOverflowingPanelLog(
                Self.standalonePanelRepositionLogLine(
                    windowID: candidate.windowID,
                    previousOrigin: liveOrigin,
                    updatedOrigin: reportedAfterOrigin,
                    succeeded: didSet
                )
            )
        }
    }

    private func executeOverflowingPanelWiden(
        _ request: OverflowingPanelPlanner.WidenRequest,
        generation: UInt64,
        for context: ClientSessionContext
    ) {
        overflowingPanelLock.lock()
        guard overflowingPanelMonitorGeneration == generation,
              overflowingPanelMonitorSessionID == context.identifier else {
            overflowingPanelLock.unlock()
            return
        }
        let previousTemporaryWidth = temporaryPanelMinimumLogicalWidth
        overflowingPanelLock.unlock()

        defer {
            overflowingPanelLock.lock()
            if overflowingPanelMonitorGeneration == generation {
                overflowingPanelActionInFlight = false
            }
            overflowingPanelLock.unlock()
        }

        guard isActiveSession(context) else {
            stopAndResetOverflowingPanelMonitor()
            return
        }
        displaySourceStateLock.lock()
        let dsState = displaySourceState
        let dsSessionID = displaySourceSessionIdentifier
        displaySourceStateLock.unlock()
        guard dsSessionID == context.identifier,
              case .idle(.virtualDisplay) = dsState,
              windowManager.pulledWindowsMonitoringSummary().hasPulledWindows,
              let beforeWidth = currentVirtualDisplayLogicalWidthOnSetupQueue() else {
            stopAndResetOverflowingPanelMonitor()
            return
        }

        overflowingPanelLock.lock()
        temporaryPanelMinimumLogicalWidth = Double(request.targetLogicalWidth)
        overflowingPanelLock.unlock()

        do {
            let viewport = currentViewport(for: context)
            let updatedConfig = try setupOrUpdateDisplayAndStream(
                viewport: viewport,
                qualityPreset: context.currentQualityPreset,
                preferredCodec: captureAndEncoder.activeCodec,
                for: context,
                overflowingPanelPass: .temporaryWiden
            )
            let actualWidenedWidth = updatedConfig.logicalWidth
            emitOverflowingPanelLog(
                Self.overflowingPanelWideningLogLine(
                    panelWidth: request.panelWidth,
                    panelWindowID: request.panelWindowID,
                    previousWidth: beforeWidth,
                    widenedWidth: actualWidenedWidth
                )
            )
            let feedback = Self.temporaryPanelWideningFeedbackMessage(
                panelWidth: request.panelWidth,
                widenedDisplayWidth: actualWidenedWidth
            )
            context.channel.send(
                .activateApplicationResponse(
                    ActivateApplicationResponsePayload(
                        processIdentifier: request.panelOwnerPID,
                        succeeded: true,
                        message: feedback
                    )
                )
            )

            if let postWidenBounds = currentVirtualDisplayGlobalBoundsOnSetupQueue(
                fallbackDisplayID: updatedConfig.displayIdentifier
            ) {
                let latestPulledSummary = windowManager.pulledWindowsMonitoringSummary()
                let viewportBaseWidth = Double(
                    VirtualDisplayManager.computeDisplaySpec(for: viewport, minimumLogicalWidth: 0).logicalWidth
                )
                let latestWindows = overflowingPanelWindowSnapshotProviderForTesting?()
                    ?? OverflowingPanelPlanner.captureOnScreenLayerZeroWindows()
                let postWidenSnapshot = OverflowingPanelPlanner.Snapshot(
                    virtualDisplayBounds: postWidenBounds,
                    currentDisplayLogicalWidth: actualWidenedWidth,
                    requiredMinimumLogicalWidth: latestPulledSummary.requiredMinimumLogicalWidth,
                    viewportBaseLogicalWidth: viewportBaseWidth,
                    pulledApplicationPIDs: latestPulledSummary.pulledApplicationPIDs,
                    pulledWindowIdentifiers: latestPulledSummary.pulledWindowIdentifiers,
                    windows: latestWindows
                )
                repositionOverflowingStandalonePanelsIfNeeded(
                    in: postWidenSnapshot,
                    onlyWhenFittingOrAtCeiling: false
                )
            }
        } catch {
            overflowingPanelLock.lock()
            if overflowingPanelMonitorGeneration == generation {
                temporaryPanelMinimumLogicalWidth = previousTemporaryWidth
                if previousTemporaryWidth <= 0 {
                    overflowingPanelPlanner.reset()
                }
            }
            overflowingPanelLock.unlock()
            fputs("[Display] 弹出面板临时放宽失败：\(error.localizedDescription)\n", stderr)
        }
    }

    private func executeOverflowingPanelRestore(
        _ request: OverflowingPanelPlanner.RestoreRequest,
        generation: UInt64,
        for context: ClientSessionContext
    ) {
        overflowingPanelLock.lock()
        guard overflowingPanelMonitorGeneration == generation,
              overflowingPanelMonitorSessionID == context.identifier else {
            overflowingPanelLock.unlock()
            return
        }
        let previousTemporaryWidth = temporaryPanelMinimumLogicalWidth
        overflowingPanelLock.unlock()

        defer {
            overflowingPanelLock.lock()
            if overflowingPanelMonitorGeneration == generation {
                overflowingPanelActionInFlight = false
            }
            overflowingPanelLock.unlock()
        }

        guard isActiveSession(context) else {
            stopAndResetOverflowingPanelMonitor()
            return
        }
        displaySourceStateLock.lock()
        let dsState = displaySourceState
        let dsSessionID = displaySourceSessionIdentifier
        displaySourceStateLock.unlock()
        guard dsSessionID == context.identifier,
              case .idle(.virtualDisplay) = dsState,
              let beforeWidth = currentVirtualDisplayLogicalWidthOnSetupQueue() else {
            stopAndResetOverflowingPanelMonitor()
            return
        }

        overflowingPanelLock.lock()
        temporaryPanelMinimumLogicalWidth = 0
        overflowingPanelLock.unlock()

        let viewport = currentViewport(for: context)
        relocateCursorBeforeVirtualDisplayShrinkIfNeeded(viewport: viewport)

        do {
            let updatedConfig = try setupOrUpdateDisplayAndStream(
                viewport: viewport,
                qualityPreset: context.currentQualityPreset,
                preferredCodec: captureAndEncoder.activeCodec,
                for: context,
                overflowingPanelPass: .restore
            )
            let actualRestoredWidth = updatedConfig.logicalWidth
            emitOverflowingPanelLog(
                Self.overflowingPanelRestoreLogLine(
                    panelWidth: request.triggeringPanelWidth,
                    panelWindowID: request.triggeringPanelWindowID,
                    previousWidth: beforeWidth,
                    restoredWidth: actualRestoredWidth
                )
            )
        } catch {
            overflowingPanelLock.lock()
            if overflowingPanelMonitorGeneration == generation {
                temporaryPanelMinimumLogicalWidth = previousTemporaryWidth
            }
            overflowingPanelLock.unlock()
            fputs("[Display] 弹出面板关闭后恢复手机屏宽度失败：\(error.localizedDescription)\n", stderr)
        }
    }
}
