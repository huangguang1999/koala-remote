import Foundation
import CoreGraphics
import KoalaShared

extension MacStreamServer {
    func isDisplaySourceInputAllowed() -> Bool {
        selectedDisplayBoundsForInput() != nil
    }

    private func handleDisplaySourceReady(
        _ ready: DisplaySourceReadyPayload,
        for context: ClientSessionContext
    ) {
        guard isActiveSession(context) else { return }
        displaySourceStateLock.lock()
        let state = displaySourceState
        let snapshot = currentDisplaySourceSnapshot
        displaySourceStateLock.unlock()
        guard case .awaitingReady(let changeID, let current, _, _) = state,
              changeID == ready.changeID,
              let snapshot else {
            return
        }
        cancelReadyTimeout()
        setDisplaySourceState(
            .idle(current: current),
            snapshot: snapshot,
            sessionIdentifier: context.identifier
        )
        reconcileOverflowingPanelMonitor()
        let deviceModel = context.securityGate.authenticatedHello?.deviceModel ?? ""
        if case .physicalDisplay = current {
            lastReadyPhysicalDisplay = (deviceModel: deviceModel, snapshot: snapshot)
        } else if lastReadyPhysicalDisplay?.deviceModel == deviceModel {
            lastReadyPhysicalDisplay = nil
        }
        recordDisplaySourceOperation("ready")
        recordDisplaySourceOperation("enableInput")
        cursorMonitor.resetCachedState()
        if displayStreamRebuildHookForTesting == nil {
            cursorMonitor.start()
        }
        captureAndEncoder.requestImmediateKeyframe()
        recordDisplaySourceOperation("requestKeyframe")
    }

    private func handleDisplaySourceListRequest(
        _ request: DisplaySourceListRequestPayload,
        for context: ClientSessionContext
    ) {
        guard isActiveSession(context) else { return }
        sendDisplaySourceCatalog(
            requestID: request.requestID,
            to: context,
            requiresActiveSession: true
        )
    }

    func handleAuthenticatedMessage(_ message: ProtocolMessage, from context: ClientSessionContext) {
        // A session that another one replaced, or that was torn down, is closed shortly after
        // (`endReplacedSession` waits up to a second for the takeover notice). Nothing it still sends may change
        // the display, the stream, the clipboard or the windows of the session that replaced it.
        guard isActiveSession(context) else { return }
        switch message {
        case .displaySourceListRequest(let request):
            sessionSetupQueue.async { [weak self, weak context] in
                guard let self, let context else { return }
                self.handleDisplaySourceListRequest(request, for: context)
            }

        case .displaySourceSelectionRequest(let request):
            sessionSetupQueue.async { [weak self, weak context] in
                guard let self, let context else { return }
                self.beginDisplaySourceSelection(request, for: context)
            }

        case .displaySourceReady(let ready):
            sessionSetupQueue.async { [weak self, weak context] in
                guard let self, let context else { return }
                self.handleDisplaySourceReady(ready, for: context)
            }

        case .displaySourceListResult, .displaySourceSelectionResult:
            break

        case .ping(let ping):
            let nowNs = DispatchTime.now().uptimeNanoseconds
            context.channel.send(
                .pong(
                    PingPongPayload(
                        sequenceNumber: ping.sequenceNumber,
                        clientTimestampNanoseconds: ping.clientTimestampNanoseconds,
                        serverTimestampNanoseconds: nowNs
                    )
                )
            )

        case .inputEvent(let input):
            guard isActiveSession(context), isDisplaySourceInputAllowed() else { return }
            if let inputEventLogger {
                inputEventLogger.log("[INPUT] \(Self.describeForLog(input))")
            }
            switch input {
            case .tap(let btn, let x, let y, _):
                testWindowController?.logger.log(String(format: "[RECV_TAP] button=%d x=%.1f y=%.1f", btn.rawValue, x, y))
            case .unicodeText(let text):
                testWindowController?.logger.log("[RECV_TEXT] text=\(text)")
            default:
                break
            }
            if inputInjector.inject(input) {
                windowManager.noteRemoteInputInjected()
            }

        case .requestKeyframe:
            captureAndEncoder.requestImmediateKeyframe()

        case .updateViewport(let newViewport):
            sessionLock.lock()
            activeViewport = newViewport
            sessionLock.unlock()
            displaySourceStateLock.lock()
            let displayState = displaySourceState
            displaySourceStateLock.unlock()
            if displayState.isSwitching { return }
            if case .physicalDisplay = displayState.currentTarget { return }
            let newSpec = VirtualDisplayManager.computeDisplaySpec(
                for: newViewport,
                minimumLogicalWidth: max(
                    windowManager.requiredMinimumLogicalWidth(),
                    currentTemporaryPanelMinimumLogicalWidth()
                )
            )
            if newSpec == virtualDisplayManager.activeSpec {
                // Identical rounded virtual display spec: just send current DisplayConfiguration + fresh keyframe without tearing down SCStream!
                let cfg = virtualDisplayManager.currentConfigurationPayload(activeCodec: captureAndEncoder.activeCodec)
                context.channel.send(.displayConfiguration(cfg))
                captureAndEncoder.requestImmediateKeyframe()
                return
            }
            let codec = captureAndEncoder.activeCodec
            sessionSetupQueue.async { [weak self] in
                guard let self = self else { return }
                let currentPreset = context.currentQualityPreset
                do {
                    try self.setupOrUpdateDisplayAndStream(
                        viewport: newViewport,
                        qualityPreset: currentPreset,
                        preferredCodec: codec,
                        for: context
                    )
                } catch {
                    fputs("[Display] 视口重配失败：\(error.localizedDescription)\n", stderr)
                }
            }

        case .updateQualityPreset(let preset):
            context.currentQualityPreset = preset
            captureAndEncoder.updateQualityPreset(preset)

        case .receiverStatistics(let stats):
            captureAndEncoder.handleClientReceiverStatistics(stats)

        case .windowListRequest:
            let windows = windowManager.listNormalWindows(
                virtualDisplayID: virtualDisplayManager.activeDisplayID
            )
            context.channel.send(.windowListResponse(windows))

        case .moveWindowRequest(let request):
            // Serialized with display setup: pulling a window may require widening the display.
            sessionSetupQueue.async { [weak self] in
                guard let self = self else { return }
                self.displaySourceStateLock.lock()
                let requestedDisplayTarget = self.displaySourceState.requestedTarget
                self.displaySourceStateLock.unlock()
                if case .physicalDisplay = requestedDisplayTarget, request.target == .toVirtualDisplay {
                    context.channel.send(.moveWindowResponse(MoveWindowResponsePayload(
                        windowIdentifier: request.windowIdentifier,
                        succeeded: false,
                        reason: ProtocolReason(.windowPullNotNeededOnPhysicalDisplay)
                    )))
                    return
                }
                let outcome = self.windowManager.moveWindowWithPullInfo(
                    request,
                    virtualDisplayID: self.virtualDisplayManager.activeDisplayID
                )
                var response = outcome.response
                if response.succeeded, request.target == .toVirtualDisplay,
                   let feedbackReason = self.widenDisplayIfWindowsNeedIt(
                       for: context,
                       pulledWindowMinimumWidth: outcome.pulledMinimumWidth
                   ) {
                    response = MoveWindowResponsePayload(
                        windowIdentifier: response.windowIdentifier,
                        succeeded: true,
                        reason: feedbackReason
                    )
                }
                self.reconcileOverflowingPanelMonitor(restoreDisplayIfNoPulledWindowsFor: context)
                context.channel.send(.moveWindowResponse(response))
            }

        case .applicationListRequest:
            let apps = windowManager.listRunningGUIApplications(
                virtualDisplayID: virtualDisplayManager.activeDisplayID
            )
            context.channel.send(.applicationListResponse(apps))

        case .activateApplicationRequest(let request):
            sessionSetupQueue.async { [weak self] in
                guard let self = self else { return }
                self.displaySourceStateLock.lock()
                let requestedDisplayTarget = self.displaySourceState.requestedTarget
                self.displaySourceStateLock.unlock()
                if case .physicalDisplay = requestedDisplayTarget {
                    let response = self.activateApplicationOnlyForTesting?(request)
                        ?? self.windowManager.activateApplicationOnly(request)
                    context.channel.send(.activateApplicationResponse(response))
                    return
                }
                let outcome = self.windowManager.activateAndPullApplicationWithPullInfo(
                    request,
                    virtualDisplayID: self.virtualDisplayManager.activeDisplayID
                )
                var response = outcome.response
                if response.succeeded,
                   let feedbackReason = self.widenDisplayIfWindowsNeedIt(
                       for: context,
                       pulledWindowMinimumWidth: outcome.pulledMinimumWidth
                   ) {
                    response = ActivateApplicationResponsePayload(
                        processIdentifier: response.processIdentifier,
                        succeeded: true,
                        reason: feedbackReason
                    )
                }
                print("[Window] 手机请求拉取应用：\(request.bundleIdentifier) pid=\(request.processIdentifier) 结果=\(response.succeeded ? "成功" : "失败")（\(response.message)）")
                fflush(stdout)
                self.reconcileOverflowingPanelMonitor()
                context.channel.send(.activateApplicationResponse(response))
            }

        case .clipboardText(let payload):
            clipboardManager.applyRemoteClipboard(payload)

        case .clipboardPasteRequest(let payload):
            guard (context.securityGate.authenticatedHello?.protocolVersion ?? 0) >=
                    ProtocolConstants.atomicClipboardPasteMinimumProtocolVersion else {
                return
            }
            displaySourceStateLock.lock()
            let isSwitchingDisplaySource = displaySourceState.isSwitching
            displaySourceStateLock.unlock()
            if isSwitchingDisplaySource {
                context.channel.send(.clipboardPasteResult(ClipboardPasteResultPayload(
                    sequenceNumber: payload.sequenceNumber,
                    succeeded: false,
                    reason: ProtocolReason(.pasteDisplaySourceSwitching)
                )))
                return
            }
            clipboardManager.pasteRemoteClipboard(
                payload,
                preflight: { [weak self, weak context] in
                    guard let self, let context, self.isActiveSession(context) else {
                        return ProtocolReason(.pasteSessionEnded)
                    }
                    self.displaySourceStateLock.lock()
                    let isSwitching = self.displaySourceState.isSwitching
                    self.displaySourceStateLock.unlock()
                    return isSwitching ? ProtocolReason(.pasteDisplaySourceSwitching) : nil
                },
                injectPasteCommand: { [weak self] in
                    guard let self else { return false }
                    let didInject = self.inputInjector.inject(
                        .modifiedCharacter(character: "v", modifierFlags: [.command])
                    )
                    guard didInject else { return false }
                    self.inputEventLogger?.log(
                        "[INPUT] ⌘V（原子粘贴） sequence=\(payload.sequenceNumber) bytes=\(payload.text.utf8.count)"
                    )
                    self.windowManager.noteRemoteInputInjected()
                    return true
                },
                completion: { [weak context] result in
                    context?.channel.send(.clipboardPasteResult(result))
                }
            )

        case .audioStreamRequest(let request):
            guard (context.securityGate.authenticatedHello?.protocolVersion ?? 0) >=
                    ProtocolConstants.audioMinimumProtocolVersion else {
                return
            }
            context.isAudioRequested = request.isEnabled
            audioSessionController.setAudioRequested(request.isEnabled, for: context.identifier)

        case .fileTransferListRequest, .fileTransferDownloadRequest, .fileTransferStart,
             .fileTransferData, .fileTransferAcknowledgment, .fileTransferEnd,
             .fileTransferResult, .fileTransferCancel:
            guard (context.securityGate.authenticatedHello?.protocolVersion ?? 0) >=
                    ProtocolConstants.fileTransferMinimumProtocolVersion else { return }
            fileTransferController.handle(message, for: context.identifier)

        case .unlockMacRequest(let request):
            print("[Unlock] 收到解锁请求")
            fflush(stdout)
            guard let nonces = context.securityGate.authenticatedNonces else {
                let response = UnlockMacResponsePayload(
                    status: .decryptionFailed,
                    reason: ProtocolReason(.unlockSessionNonceMissing)
                )
                print("[Unlock] 结果：\(response.status.logLabel)")
                fflush(stdout)
                context.channel.send(.unlockMacResponse(response))
                return
            }
            let secret = masterSecret
            unlockQueue.async { [weak self, weak context] in
                guard let self = self, let context = context else { return }
                let response = self.unlockManager.handleUnlockRequest(
                    request,
                    masterSecret: secret,
                    serverNonce: nonces.serverNonce,
                    clientNonce: nonces.clientNonce
                )
                print("[Unlock] 结果：\(response.status.logLabel)")
                fflush(stdout)
                context.channel.send(.unlockMacResponse(response))
                if response.status == .succeeded || response.status == .notLocked {
                    let refreshed = self.macStatusMonitor.refreshNow()
                    context.channel.send(.macStatus(refreshed))
                }
            }

        default:
            break
        }
    }

    /// One-line description of an input event for the debugging log; typed text is reduced to its length.
    private static func describeForLog(_ input: InputEventPayload) -> String {
        switch input {
        case .pointerMove(let x, let y, _):
            return String(format: "pointerMove x=%.1f y=%.1f", x, y)
        case .tap(let button, let x, let y, _):
            return String(format: "tap button=%d x=%.1f y=%.1f", button.rawValue, x, y)
        case .mouseDown(let button, let x, let y, _):
            return String(format: "mouseDown button=%d x=%.1f y=%.1f", button.rawValue, x, y)
        case .mouseDragged(let button, let x, let y, _):
            return String(format: "mouseDragged button=%d x=%.1f y=%.1f", button.rawValue, x, y)
        case .mouseUp(let button, let x, let y, _):
            return String(format: "mouseUp button=%d x=%.1f y=%.1f", button.rawValue, x, y)
        case .scroll(let x, let y, let deltaX, let deltaY, let phase, let momentumPhase):
            return String(
                format: "scroll x=%.1f y=%.1f dx=%.1f dy=%.1f phase=%@ momentum=%@",
                x, y, deltaX, deltaY, "\(phase)", "\(momentumPhase)"
            )
        case .unicodeText(let text):
            return "unicodeText length=\(text.count)"
        case .specialKey(let key, let modifiers):
            return "specialKey key=\(key) modifiers=\(modifiers.rawValue)"
        case .modifiedCharacter(_, let modifiers):
            return "modifiedCharacter modifiers=\(modifiers.rawValue)"
        case .desktopSwipeGesture(let direction):
            return "desktopSwipe direction=\(direction)"
        default:
            return "\(input)".prefix(80).description
        }
    }
}
