import Foundation
import UIKit
import KoalaShared

@MainActor
extension KoalaSessionClient {
    internal func handleIncomingMessage(
        _ message: ProtocolMessage,
        on channel: MessageTransportChannel,
        attemptState: ChannelAttemptState,
        protocolVersion: UInt16,
        initialDisplaySourceTarget: DisplaySourceTarget,
        secretKey: Data,
        saveOnSuccess: PairingCredentials?,
        isDirectOutbound: Bool,
        isTLS: Bool,
        isAutoReconnect: Bool,
        connectionPath: SessionConnectionPath? = nil
    ) {
        switch message {
        case .videoParameterSets(let ps):
            let receiveGate = receiveGateStore.snapshot()
            // 只有已核对服务端 HMAC 的通道才把视频交给解码器；认证前到达的视频由通道的晋升闸门暂存，认证后按顺序排空。
            guard attemptState.promotionGate.isPromoted,
                  receiveGate.channel === channel,
                  let decoder = receiveGate.decoder else { return }
            onVideoMessageReachingDecoderForTesting?(message)
            // 参数集到过一次，这一代解码器就不再处于「等第一组参数集」的状态；即使下面创建失败，之后的失败也照常计数。
            recordVideoParameterSetsArrived(generation: receiveGate.decoderGeneration)
            do {
                try decoder.updateParameterSets(ps)
            } catch {
                Self.sessionLogger.notice(
                    "decoderSessionCreateFailed generation=\(receiveGate.decoderGeneration, privacy: .public) status=\(self.videoCodecOSStatus(from: error), privacy: .public)"
                )
                channel.send(.requestKeyframe)
            }

        case .videoFrame(let frame):
            let receiveGate = receiveGateStore.snapshot()
            // 只有已核对服务端 HMAC 的通道才把视频交给解码器；认证前到达的视频由通道的晋升闸门暂存，认证后按顺序排空。
            guard attemptState.promotionGate.isPromoted,
                  receiveGate.channel === channel,
                  let decoder = receiveGate.decoder else { return }
            onVideoMessageReachingDecoderForTesting?(message)
            statsLock.lock()
            receivedVideoBitrateMeter.recordVideoBytes(frame.avccOrHvccData.count)
            if let attemptIdentifier = receiveGate.diagnosticAttemptIdentifier {
                if diagnosticFrameAttempts.count >= 128,
                   let oldestSequence = diagnosticFrameAttempts.keys.min() {
                    diagnosticFrameAttempts.removeValue(forKey: oldestSequence)
                }
                diagnosticFrameAttempts[frame.frameSequenceNumber] = attemptIdentifier
            }
            statsLock.unlock()
            do {
                try decoder.decode(frame)
            } catch {
                onVideoFrameDecodeErrorBeforeHandlingForTesting?()
                guard receiveGateStore.snapshot().decoderGeneration == receiveGate.decoderGeneration else {
                    return
                }
                // 新解码器收到第一组参数集之前，缺参数集的帧静默丢弃：Mac 随后发带参数集的关键帧。
                // 等太久（帧数或时间到上限）才请求一次关键帧，见 `VideoParameterSetWait`。
                if case .missingFormatDescription? = error as? VideoCodecError {
                    switch decideForFrameMissingParameterSets(generation: receiveGate.decoderGeneration) {
                    case .dropSilently:
                        return
                    case .dropAndRequestKeyframe:
                        channel.send(.requestKeyframe)
                        return
                    case .reportDecodeFailure:
                        break
                    }
                }
                recordDecodeFailure(error, generation: receiveGate.decoderGeneration)
                channel.send(.requestKeyframe)
            }

        case .authenticationChallenge(let challenge):
            do {
                let sNonce = challenge.serverNonce
                let cNonce = try PairingCrypto.generateRandomBytes(count: 32)
                let authenticationResponse = try PairingCrypto.makeClientAuthenticationResponse(
                    masterSecret: secretKey,
                    protocolVersion: protocolVersion,
                    serverNonce: sNonce,
                    clientNonce: cNonce,
                    initialDisplaySource: initialDisplaySourceTarget,
                    installationIdentifier: self.installationIdentifier
                )
                Task { @MainActor [weak self, weak channel] in
                    guard let self = self,
                          self.activeChannel === channel,
                          !attemptState.hasResolvedTerminalFailure else { return }
                    attemptState.hasReachedReady = true
                    self.serverNonce = sNonce
                    self.clientNonce = cNonce
                }
                channel.send(authenticationResponse)
            } catch {
                Task { @MainActor [weak self, weak channel] in
                    guard let self = self,
                          self.activeChannel === channel,
                          !attemptState.hasResolvedTerminalFailure else { return }
                    attemptState.hasResolvedTerminalFailure = true
                    if isDirectOutbound {
                        self.handleDirectConnectionFailure(
                            error: error,
                            isTLS: isTLS,
                            duringAuthentication: true,
                            hasReachedReady: attemptState.hasReachedReady,
                            wasAuthenticated: false,
                            isAutoReconnect: isAutoReconnect
                        )
                    } else {
                        self.closeActiveChannelOnly()
                        let message = ConnectionErrorFormatter.localizedText(
                            error,
                            isTLS: false,
                            duringAuthentication: true,
                            hasReachedReady: attemptState.hasReachedReady,
                            wasAuthenticated: false
                        )
                        self.presentDiagnosticFailure(path: .usb, reason: message)
                        self.lastConnectionError = DirectConnectionFailure(message: message, canRetry: false)
                        if let port = self.usbListenerPort {
                            self.connectionState = .listeningUSB(port)
                        } else {
                            self.connectionState = .failed(message)
                        }
                    }
                }
            }

        case .authenticationResult(let result):
            Task { @MainActor [weak self, weak channel] in
                guard let self = self,
                      let channel = channel,
                      self.activeChannel === channel,
                      !attemptState.hasResolvedTerminalFailure else {
                    // 通道已被替换或已失败：它暂存的消息不再交付。
                    attemptState.promotionGate.rejectAndClear()
                    return
                }
                attemptState.hasReachedReady = true
                guard result.isAuthenticated else {
                    attemptState.hasResolvedTerminalFailure = true
                    if !isDirectOutbound, let candidate = attemptState.usbAutoCandidate {
                        // 自动选 Mac 的 USB 握手被拒：keyHint 精确命中说明插着的就是这台但密钥不对（可能已重新配对），
                        // 放弃至回前台；无 keyHint 轮换则继续试下一台，全部失败后提示一次并停止。
                        // 先关闭通道（closeActiveChannelOnly 会清空 toast）再发布提示。
                        self.closeActiveChannelOnly()
                        self.handleUSBAutoCandidateRejected(
                            attemptState: attemptState,
                            candidate: candidate,
                            rejection: result
                        )
                        self.lastConnectionError = nil
                        if let port = self.usbListenerPort {
                            self.connectionState = .listeningUSB(port)
                        }
                        return
                    }
                    if let credentials = self.activeCredentials ?? saveOnSuccess {
                        if isDirectOutbound,
                           self.retryWithLowerProtocolIfNeeded(
                               rejection: result,
                               credentials: credentials,
                               isAutoReconnect: isAutoReconnect
                           ) {
                            return
                        }
                        if !isDirectOutbound,
                           self.prepareLowerProtocolFallbackForUSBIfNeeded(
                               rejection: result,
                               credentials: credentials
                           ) {
                            return
                        }
                    }
                    let message = result.localizedRejectionText
                    if isDirectOutbound {
                        self.handleDirectConnectionFailure(
                            message: message,
                            canRetry: self.lastRetryTarget != nil,
                            isAutoReconnect: false
                        )
                    } else if attemptState.usbAutoCandidate != nil {
                        self.closeActiveChannelOnly()
                        self.lastConnectionError = nil
                        if let port = self.usbListenerPort {
                            self.connectionState = .listeningUSB(port)
                        }
                    } else {
                        self.closeActiveChannelOnly()
                        self.presentDiagnosticFailure(path: .usb, reason: message)
                        self.lastConnectionError = DirectConnectionFailure(message: message, canRetry: false)
                        if let port = self.usbListenerPort {
                            self.connectionState = .listeningUSB(port)
                        } else {
                            self.connectionState = .failed(message)
                        }
                    }
                    return
                }
                let okServer = (try? PairingCrypto.verifyServerHMAC(
                    result.serverHMAC,
                    masterSecret: secretKey,
                    serverNonce: self.serverNonce,
                    clientNonce: self.clientNonce
                )) ?? false
                guard okServer else {
                    attemptState.hasResolvedTerminalFailure = true
                    let message = ConnectionErrorFormatter.localizedText(
                        PairingSecurityError.serverAuthenticationFailed,
                        isTLS: isTLS,
                        duringAuthentication: true,
                        hasReachedReady: true,
                        wasAuthenticated: false
                    )
                    if !isDirectOutbound, attemptState.usbAutoCandidate != nil {
                        self.closeActiveChannelOnly()
                        self.usbKeySelection.markAbandonedUntilReplug()
                        self.publishUSBSelectionNotice(.unpaired)
                        self.lastConnectionError = nil
                        if let port = self.usbListenerPort {
                            self.connectionState = .listeningUSB(port)
                        }
                        return
                    }
                    if isDirectOutbound {
                        self.handleDirectConnectionFailure(
                            message: message,
                            canRetry: self.lastRetryTarget != nil,
                            isAutoReconnect: false
                        )
                    } else {
                        self.closeActiveChannelOnly()
                        self.presentDiagnosticFailure(path: .usb, reason: message)
                        self.lastConnectionError = DirectConnectionFailure(message: message, canRetry: false)
                        if let port = self.usbListenerPort {
                            self.connectionState = .listeningUSB(port)
                        } else {
                            self.connectionState = .failed(message)
                        }
                    }
                    return
                }
                attemptState.isAuthenticated = true
                self.isCurrentChannelAuthenticated = true
                self.usbKeySelection.reset()
                self.usbAutoHelloProtocolVersionCeiling = nil
                if let autoCandidate = attemptState.usbAutoCandidate {
                    self.adoptAutoSelectedMac(autoCandidate)
                }
                if let credentials = self.activeCredentials ?? saveOnSuccess {
                    self.activeSessionSupportsAtomicClipboardPaste = self.outboundProtocolVersion(
                        for: credentials
                    ) >= ProtocolConstants.atomicClipboardPasteMinimumProtocolVersion
                    self.activeSessionSupportsAudio = self.outboundProtocolVersion(
                        for: credentials
                    ) >= ProtocolConstants.audioMinimumProtocolVersion
                    self.activeSessionSupportsFiles = self.outboundProtocolVersion(
                        for: credentials
                    ) >= ProtocolConstants.fileTransferMinimumProtocolVersion
                    self.clearLastKnownMacState(afterAuthenticationWith: credentials)
                }
                if let connectionPath = connectionPath {
                    self.activeConnectionPath = connectionPath
                    self.advanceDiagnostic(path: connectionPath, to: .waitingForFirstFrame)
                }
                self.configureAudioAfterAuthentication(path: connectionPath ?? .usb)
                self.configureFilesAfterAuthentication(path: connectionPath ?? .usb)
                self.configureDisplaySourcesAfterAuthentication(
                    protocolVersion: protocolVersion,
                    initialTarget: initialDisplaySourceTarget,
                    on: channel
                )
                self.activeSessionSecretKey = secretKey
                self.hasMeasuredRTT = false
                self.latestRTTMilliseconds = 0
                self.lastInboundTrafficUptimeNs = DispatchTime.now().uptimeNanoseconds
                self.lastFailureRetryPolicy = .standard
                self.cancelAuthenticationTimeout()
                self.reconnectTask?.cancel()
                self.reconnectTask = nil
                self.liveSessionReconnectAttempts = 0
                self.lanBackoffAttemptCount = 0
                self.isLANBackoffReconnectActive = false
                self.isFallbackToUSBFromDirectConnect = false
                self.isSilentBackoffAttemptInFlight = false
                self.lastConnectionError = nil
                self.sendPendingViewportAfterAuthenticationIfNeeded(
                    on: channel,
                    helloViewport: attemptState.helloViewport
                )
                if let creds = saveOnSuccess {
                    self.hostStore.upsert(from: creds)
                }
                self.startSessionTimers()
                // 服务端 HMAC 已核对：在通道的接收队列上按到达顺序交付暂存的消息，之后接收队列直接投递。
                self.drainHeldMessagesOnReceiveQueue(
                    attemptState: attemptState,
                    channel: channel
                ) { [weak self, weak channel] buffered in
                    guard let self, let channel else { return }
                    self.handleIncomingMessage(
                        buffered,
                        on: channel,
                        attemptState: attemptState,
                        protocolVersion: protocolVersion,
                        initialDisplaySourceTarget: initialDisplaySourceTarget,
                        secretKey: secretKey,
                        saveOnSuccess: saveOnSuccess,
                        isDirectOutbound: isDirectOutbound,
                        isTLS: isTLS,
                        isAutoReconnect: isAutoReconnect,
                        connectionPath: connectionPath
                    )
                }
            }

        case .displayConfiguration(let config):
            Task { @MainActor [weak self, weak channel] in
                guard let self = self, let channel = channel, self.activeChannel === channel else { return }
                self.lastInboundTrafficUptimeNs = DispatchTime.now().uptimeNanoseconds
                self.receiveDisplayConfiguration(config, on: channel)
            }

        case .displaySourceListResult(let result):
            guard protocolVersion >= ProtocolConstants.displaySourceMinimumProtocolVersion else { break }
            Task { @MainActor [weak self, weak channel] in
                guard let self = self,
                      self.activeChannel === channel,
                      self.activeSessionSupportsDisplaySources else { return }
                self.applyDisplaySourceListResult(result)
            }

        case .displaySourceSelectionResult(let result):
            guard protocolVersion >= ProtocolConstants.displaySourceMinimumProtocolVersion else { break }
            Task { @MainActor [weak self, weak channel] in
                guard let self = self,
                      let channel = channel,
                      self.activeChannel === channel,
                      self.activeSessionSupportsDisplaySources else { return }
                self.applyDisplaySourceSelectionResult(result, on: channel)
            }

        case .displaySourceListRequest, .displaySourceSelectionRequest, .displaySourceReady,
             .authenticationResponseWithInitialDisplaySource:
            break

        case .relayConfiguration(let payload):
            guard let newConfiguration = try? RelayConfiguration(url: payload.url, token: payload.token) else {
                return
            }
            Task { @MainActor [weak self, weak channel] in
                guard let self = self,
                      self.activeChannel === channel,
                      self.isCurrentChannelAuthenticated,
                      attemptState.isAuthenticated else {
                    return
                }
                self.lastInboundTrafficUptimeNs = DispatchTime.now().uptimeNanoseconds
                self.lastRelayConnectionError = nil
                if var current = self.activeCredentials {
                    current.relayConfiguration = newConfiguration
                    self.activeCredentials = current
                }
                if case .credentials(var retryCreds) = self.lastRetryTarget {
                    retryCreds.relayConfiguration = newConfiguration
                    self.lastRetryTarget = .credentials(retryCreds)
                }
                let hostID = self.activeCredentials.map { SavedHostStore.hostIdentifier(for: $0) } ?? self.hostStore.lastActiveHostID
                self.hostStore.updateRelayConfiguration(
                    newConfiguration,
                    forHostID: hostID,
                    matchingSecretKey: secretKey
                )
            }

        case .cursorShape(let shape):
            Task { @MainActor [weak self] in
                guard let self = self else { return }
                self.cursorShape = shape
                self.surfaceView?.updateCursorShape(shape)
            }

        case .cursorPosition(let pos):
            Task { @MainActor [weak self] in
                guard let self = self, pos.isInsideVirtualDisplay else { return }
                self.pointerPositionInDisplay = CGPoint(x: pos.x, y: pos.y)
                self.surfaceView?.updatePointerPosition(self.pointerPositionInDisplay)
            }

        case .windowListResponse(let windows):
            Task { @MainActor [weak self] in
                self?.remoteWindows = windows
            }

        case .applicationListResponse(let apps):
            Task { @MainActor [weak self] in
                self?.runningApplications = apps
            }

        case .activateApplicationResponse(let response):
            publishWindowActionNoticeIfNeeded(succeeded: response.succeeded, message: response.message, reason: response.reason)

        case .moveWindowResponse(let response):
            publishWindowActionNoticeIfNeeded(succeeded: response.succeeded, message: response.message, reason: response.reason)

        case .clipboardText(let payload):
            Task { @MainActor [weak self, weak channel] in
                guard let self = self,
                      let channel = channel,
                      self.activeChannel === channel,
                      self.isCurrentChannelAuthenticated else { return }
                self.lastAppliedRemoteClipboardText = payload.text
                self.pasteboard.string = payload.text
                self.lastLocalPasteboardCount = self.pasteboard.changeCount
            }

        case .clipboardPasteRequest:
            break

        case .clipboardPasteResult(let payload):
            Task { @MainActor [weak self, weak channel] in
                guard let self,
                      self.activeChannel === channel,
                      self.pendingClipboardPasteSequence == payload.sequenceNumber else { return }
                self.pendingClipboardPasteSequence = nil
                self.clipboardPasteTimeoutTask?.cancel()
                self.clipboardPasteTimeoutTask = nil
                if payload.succeeded {
                    self.windowActionNotice = WindowActionNotice(text: String(localized: "已粘贴到 Mac"))
                } else {
                    self.windowActionNotice = WindowActionNotice(
                        text: payload.localizedMessage.isEmpty ? String(localized: "Mac 粘贴失败") : payload.localizedMessage
                    )
                }
            }

        case .audioStreamRequest:
            break

        case .audioConfiguration(let configuration):
            let receiveGate = receiveGateStore.snapshot()
            guard receiveGate.allowsAudio(on: channel) else { return }
            audioPlaybackController.configure(
                configuration,
                path: receiveGate.audioPath ?? connectionPath ?? .lan
            )
            audioPlaybackController.setEnabled(configuration.isAvailable)
            let statistics = audioPlaybackController.statistics
            Task { @MainActor [weak self, weak channel] in
                guard let self,
                      self.activeChannel === channel,
                      self.isCurrentChannelAuthenticated,
                      self.activeSessionSupportsAudio else { return }
                self.macAudioStatistics = statistics
            }

        case .audioFrame(let frame):
            let receiveGate = receiveGateStore.snapshot()
            guard receiveGate.allowsAudio(on: channel) else { return }
            audioPlaybackController.receive(frame)

        case .fileTransferListRequest, .fileTransferDownloadRequest:
            break

        case .fileTransferListResult, .fileTransferStart, .fileTransferData,
             .fileTransferAcknowledgment, .fileTransferEnd, .fileTransferResult,
             .fileTransferCancel:
            let receiveGate = receiveGateStore.snapshot()
            guard receiveGate.allowsFiles(on: channel) else { return }
            fileTransferController.handle(message)

        case .sessionEnding(let payload):
            Task { @MainActor [weak self, weak channel] in
                guard let self = self, self.activeChannel === channel else { return }
                self.recordLastKnownMacState(reason: payload.reason)
            }

        case .sessionTakenOver:
            guard protocolVersion >= ProtocolConstants.sessionTakeoverMinimumProtocolVersion else { break }
            // Recorded here, on the receive queue, before the Mac closes the channel: the disconnect handler checks
            // it, so the phone does not reconnect even when the disconnect runs on the main actor before this task.
            attemptState.sessionTakenOverReceived.withLock { $0 = true }
            Task { @MainActor [weak self, weak channel] in
                guard let self else { return }
                let delay = self.sessionTakenOverNoticeDelayNanosecondsForTesting
                if delay > 0 {
                    try? await Task.sleep(nanoseconds: delay)
                }
                guard let channel else { return }
                self.applySessionTakenOver(on: channel)
            }

        case .pong(let pong):
            let nowNs = DispatchTime.now().uptimeNanoseconds
            Task { @MainActor [weak self, weak channel] in
                guard let self = self,
                      self.activeChannel === channel,
                      pong.sequenceNumber == self.pingSequence else { return }
                self.lastInboundTrafficUptimeNs = nowNs
                if nowNs >= self.pendingPingTimestampNs {
                    self.latestRTTMilliseconds = Double(nowNs - self.pendingPingTimestampNs) / 1_000_000.0
                    self.hasMeasuredRTT = true
                }
            }

        case .macStatus(let status):
            Task { @MainActor [weak self, weak channel] in
                guard let self = self, self.activeChannel === channel else { return }
                self.applyMacStatusUpdate(status)
            }

        case .unlockMacResponse(let response):
            Task { @MainActor [weak self, weak channel] in
                guard let self = self, self.activeChannel === channel else { return }
                self.applyUnlockMacResponse(response)
            }

        case .systemAuthorizationPrompt(let payload):
            guard protocolVersion >= ProtocolConstants.systemAuthorizationPromptMinimumProtocolVersion else { break }
            Task { @MainActor [weak self, weak channel] in
                guard let self = self, self.activeChannel === channel else { return }
                self.applySystemAuthorizationPrompt(payload)
            }

        default:
            break
        }
    }

    internal func recordLastKnownMacState(reason: SessionEndingReason) {
        guard let credentials = activeCredentials ?? hostStore.mostRecentCredentials else { return }
        lastKnownMacState = hostStore.recordLastKnownMacState(reason: reason, for: credentials)
    }

    internal func clearLastKnownMacState(afterAuthenticationWith credentials: PairingCredentials) {
        hostStore.clearLastKnownMacState(for: credentials)
        lastKnownMacState = nil
    }

    internal func applyDisplaySourceListResult(_ result: DisplaySourceListResultPayload) {
        // 目录可能是选择结果之前生成的旧快照，只刷新候选并参与目标消失判断；
        // currentTarget 和 isSwitching 均不能覆盖本机已确认目标或本地切换屏障。
        availablePhysicalDisplays = result.entries

        if pendingDisplaySourceConfirmation == nil,
           case .virtualDisplay = result.currentTarget,
           let initialTarget = initialDisplaySourceTargetForActiveSession,
           case .physicalDisplay(let displayIdentifier) = initialTarget,
           !result.entries.contains(where: { $0.displayIdentifier == displayIdentifier }) {
            if let secretKey = activeSessionSecretKey {
                displaySourceMemoryStore.resetToVirtualAfterDisconnect(
                    secretKey: secretKey,
                    displayIdentifier: displayIdentifier
                )
            }
            initialDisplaySourceTargetForActiveSession = nil
            pendingDisplaySourceConfiguration = nil
            deferredDisplayConfigurationTask?.cancel()
            deferredDisplayConfigurationTask = nil
            presentPhysicalDisplayDisconnectNotice(String(localized: "所选物理屏已断开，已切回手机比例虚拟屏"))
        }

        let isAwaitingInitialPhysicalConfirmation: Bool
        if let initialTarget = initialDisplaySourceTargetForActiveSession,
           case .physicalDisplay = initialTarget {
            isAwaitingInitialPhysicalConfirmation = true
        } else {
            isAwaitingInitialPhysicalConfirmation = false
        }
        isDisplaySourceSwitching = pendingDisplaySourceConfirmation != nil
            || displaySourceSelectionRequestIdentifier != nil
            || awaitingDisplaySourceChangeID != nil
            || isAwaitingInitialPhysicalConfirmation
        // The catalog decides whether the banner can offer a switch to the prompt's display.
        refreshSystemAuthorizationPromptBanner()
    }

    internal func presentPhysicalDisplayDisconnectNotice(_ text: String) {
        guard !hasPresentedPhysicalDisplayDisconnectNotice else { return }
        hasPresentedPhysicalDisplayDisconnectNotice = true
        displaySourceNotice = DisplaySourceNotice(text: text)
    }

    internal func failureDisplayIdentifier(
        for result: DisplaySourceSelectionResultPayload
    ) -> UInt32? {
        if let pendingConfirmation = pendingDisplaySourceConfirmation,
           pendingConfirmation.result.changeID == result.changeID,
           let displayIdentifier = pendingConfirmation.failureDisplayIdentifier {
            return displayIdentifier
        }
        if result.requestID != nil,
           let selectionTarget = displaySourceSelectionTarget,
           case .physicalDisplay(let displayIdentifier) = selectionTarget {
            return displayIdentifier
        }
        if let initialTarget = initialDisplaySourceTargetForActiveSession,
           case .physicalDisplay(let displayIdentifier) = initialTarget {
            return displayIdentifier
        }
        if case .physicalDisplay(let displayIdentifier) = currentDisplaySourceTarget {
            return displayIdentifier
        }
        return nil
    }

    internal func applyDisplaySourceSelectionResult(
        _ result: DisplaySourceSelectionResultPayload,
        on channel: MessageTransportChannel
    ) {
        guard activeSessionSupportsDisplaySources else { return }
        if let requestIdentifier = result.requestID,
           requestIdentifier != displaySourceSelectionRequestIdentifier { return }

        if result.changeID == 0 {
            if !result.localizedMessage.isEmpty {
                displaySourceNotice = DisplaySourceNotice(text: result.localizedMessage)
            }
            if result.outcome == .success {
                currentDisplaySourceTarget = result.actualTarget
                displaySourceNotice = nil
                hasPresentedPhysicalDisplayDisconnectNotice = false
            }
            if awaitingDisplaySourceChangeID == nil {
                pendingDisplaySourceConfiguration = nil
                deferredDisplayConfigurationTask?.cancel()
                deferredDisplayConfigurationTask = nil
                initialDisplaySourceTargetForActiveSession = nil
                isDisplaySourceSwitching = false
                displaySourceSelectionRequestIdentifier = nil
                displaySourceSelectionTarget = nil
            }
            return
        }

        // ready 超时会在同一 changeID 的 success 后补一条 failure；只接受这个尚未确认的序列。
        let isReadyTimeoutFailure = result.outcome == .failure
            && result.changeID == awaitingDisplaySourceChangeID
            && pendingDisplaySourceConfirmation?.result.outcome == .success
        guard result.changeID > lastHandledDisplaySourceChangeID || isReadyTimeoutFailure else { return }
        if awaitingDisplaySourceChangeID != result.changeID {
            if awaitingDisplaySourceChangeID != nil {
                pendingDisplaySourceConfiguration = nil
            }
            lastHandledDisplaySourceChangeID = result.changeID
            awaitingDisplaySourceChangeID = result.changeID
            isDisplaySourceSwitching = true
            recordDisplaySourceCleanupStage("disableInput")
        }

        var confirmation = PendingDisplaySourceConfirmation(
            result: result,
            failureDisplayIdentifier: failureDisplayIdentifier(for: result)
        )
        if result.outcome == .physicalDisplayDisconnected {
            if let displayIdentifier = confirmation.failureDisplayIdentifier,
               let secretKey = activeSessionSecretKey {
                displaySourceMemoryStore.resetToVirtualAfterDisconnect(
                    secretKey: secretKey,
                    displayIdentifier: displayIdentifier
                )
            }
            confirmation.hasHandledFailure = true
            presentPhysicalDisplayDisconnectNotice(result.localizedMessage)
        } else if result.outcome == .failure {
            recordDisplaySourceFailure(
                displayIdentifier: confirmation.failureDisplayIdentifier,
                reason: result.localizedMessage
            )
            confirmation.hasHandledFailure = true
        } else {
            displaySourceNotice = nil
        }
        pendingDisplaySourceConfirmation = confirmation
        if isReadyTimeoutFailure {
            // 超时后 Mac 会关闭会话，不能应用先前暂存的配置或补发 ready。
            pendingDisplaySourceConfiguration = nil
            deferredDisplayConfigurationTask?.cancel()
            deferredDisplayConfigurationTask = nil
            return
        }
        processPendingDisplaySourceConfirmation(on: channel)
    }

    internal func recordDisplaySourceFailure(displayIdentifier: UInt32?, reason: String) {
        guard let displayIdentifier, let secretKey = activeSessionSecretKey else { return }
        _ = displaySourceMemoryStore.recordFailure(
            secretKey: secretKey,
            displayIdentifier: displayIdentifier,
            reason: reason
        )
        displaySourceNotice = DisplaySourceNotice(text: reason)
    }

    internal func receiveDisplayConfiguration(
        _ configuration: DisplayConfigurationPayload,
        on channel: MessageTransportChannel
    ) {
        pendingDisplaySourceConfiguration = configuration
        deferredDisplayConfigurationTask?.cancel()
        if pendingDisplaySourceConfirmation != nil {
            processPendingDisplaySourceConfirmation(on: channel)
            return
        }
        // 用户切换或初始物理屏的显示配置必须等匹配的结果到齐；不能让旧虚拟屏配置抢先发布。
        guard !isDisplaySourceSwitching else { return }
        deferredDisplayConfigurationTask = Task { @MainActor [weak self, weak channel] in
            await Task.yield()
            guard let self = self,
                  let channel = channel,
                  self.activeChannel === channel,
                  self.pendingDisplaySourceConfiguration == configuration else { return }
            self.deferredDisplayConfigurationTask = nil
            if self.pendingDisplaySourceConfirmation != nil {
                self.processPendingDisplaySourceConfirmation(on: channel)
            } else {
                self.pendingDisplaySourceConfiguration = nil
                self.applyDisplayConfiguration(configuration, recenterPointer: false)
            }
        }
    }

    internal func processPendingDisplaySourceConfirmation(on channel: MessageTransportChannel) {
        guard let confirmation = pendingDisplaySourceConfirmation,
              let configuration = pendingDisplaySourceConfiguration,
              awaitingDisplaySourceChangeID == confirmation.result.changeID,
              activeChannel === channel else { return }

        discardPendingPointerInputForDisplaySourceChange(recordStage: true)
        recordDisplaySourceCleanupStage("stopMomentumScroll")
        recordDisplaySourceCleanupStage("cancelGestures")
        displaySourceInteractionResetHandler?()
        discardPendingPointerInputForDisplaySourceChange(recordStage: false)
        recordDisplaySourceCleanupStage("discardOtherPendingInput")

        recordDisplaySourceCleanupStage("applyDisplayConfiguration")
        replaceDecoder()
        displayConfiguration = nil
        setPictureInPictureDisplayableContent(false)
        zoomTransform = .identity
        surfaceView?.updateZoomTransform(.identity)
        surfaceView?.clearForDisplaySourceChange()
        applyDisplayConfiguration(configuration, recenterPointer: true)
        currentDisplaySourceTarget = confirmation.result.actualTarget

        channel.send(.displaySourceReady(DisplaySourceReadyPayload(
            changeID: confirmation.result.changeID
        )))
        recordDisplaySourceCleanupStage("ready")
        if confirmation.result.outcome == .success {
            hasPresentedPhysicalDisplayDisconnectNotice = false
            if let secretKey = activeSessionSecretKey {
                displaySourceMemoryStore.confirmReady(
                    secretKey: secretKey,
                    target: confirmation.result.actualTarget
                )
            }
        }
        initialDisplaySourceTargetForActiveSession = nil
        pendingDisplaySourceConfirmation = nil
        pendingDisplaySourceConfiguration = nil
        awaitingDisplaySourceChangeID = nil
        displaySourceSelectionRequestIdentifier = nil
        displaySourceSelectionTarget = nil
        isDisplaySourceSwitching = false
        startPointerDisplayLinkIfNeeded()
    }
}
