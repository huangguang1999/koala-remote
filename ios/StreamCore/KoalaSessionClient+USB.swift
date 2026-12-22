import Foundation
import Network
import KoalaShared

@MainActor
extension KoalaSessionClient {
    public func startUSBAutoListener(
        port: UInt16 = ProtocolConstants.defaultUSBDevicePort,
        secretKey: Data? = nil,
        preserveConnectionError: Bool = false,
        forceRestart: Bool = false
    ) {
        // After a takeover the listener stays off until the user acts (`clearSessionTakeover()`).
        guard sessionTakeover == nil else { return }
        let resolvedSecret = secretKey ?? activeCredentials?.secretKey ?? hostStore.mostRecentCredentials?.secretKey
        guard let masterSecret = resolvedSecret else {
            let message = String(localized: "开启 USB 模式前请先粘贴或扫描一次 Mac 配对串保存密钥")
            if !connectionState.isConnected {
                clearDisplayedDiagnosticFailure()
                lastConnectionError = DirectConnectionFailure(message: message, canRetry: false)
                connectionState = .failed(message)
            }
            return
        }

        isUserInitiatedDisconnect = false
        if !preserveConnectionError {
            // 用户主动发起的监听/配对：视为新的插线机会。
            usbKeySelection.prepareForForeground()
            usbAutoHelloProtocolVersionCeiling = nil
        }
        if !preserveConnectionError,
           connectionDiagnosticsSnapshot.displayPath != .usb
            || connectionDiagnosticsSnapshot.displayStage == nil
            || connectionDiagnosticsSnapshot.displayStage == .operational
            || connectionDiagnosticsSnapshot.displayedFailure != nil {
            beginDiagnosticAttempt(path: .usb)
        }
        if !preserveConnectionError {
            lastConnectionError = nil
            isFallbackToUSBFromDirectConnect = false
        }

        let request = USBListenerStartRequest(
            port: port,
            secretKey: masterSecret,
            preserveConnectionError: preserveConnectionError
        )

        // 幂等性保证：同端口、同密钥的监听器已处于 setup 或 ready 状态时，即使 forceRestart == true 也不重建；
        // 仅当旧监听器已 failed 或 cancelled，或端口/密钥发生变化时才重建。比较的是解析后的密钥：调用方显式给出
        // 还是沿用当前 Mac 的密钥不影响监听器的行为（它只决定自动选 Mac 时先试哪台），重建却会丢掉已经排队的 Mac 隧道。
        if usbListener != nil,
           usbListenerPort == port,
           usbListenerSecretKey == masterSecret,
           (usbListenerState == .setup || usbListenerState == .ready) {
            if !connectionState.isConnected && !connectionState.isConnecting {
                connectionState = .listeningUSB(port)
            }
            return
        }

        // 若同一端口与密钥已在等待旧监听器取消或 EADDRINUSE 退避重试中，保持当前等待流程，不重复拉起第二个监听器。
        if (cancellingUSBListener != nil || usbListenerRetryTask != nil),
           let pending = pendingUSBListenerRequest,
           pending.port == port,
           pending.secretKey == masterSecret {
            if !connectionState.isConnected && !connectionState.isConnecting {
                connectionState = .listeningUSB(port)
            }
            return
        }

        // 新请求（更换端口/密钥，或旧监听器已经 failed / cancelled）：清理旧退避任务。
        usbListenerRetryTask?.cancel()
        usbListenerRetryTask = nil
        pendingUSBListenerRetryContext = nil

        if !connectionState.isConnected && !connectionState.isConnecting {
            connectionState = .listeningUSB(port)
        }

        // 若旧监听器仍活跃（端口或密钥发生变化），先异步取消并等待其进入 .cancelled 后再新建监听器。
        if let existing = usbListener,
           (usbListenerState == .setup || usbListenerState == .ready) {
            pendingUSBListenerRequest = request
            beginCancellingActiveUSBListener(existing)
            return
        }

        // 若上一个监听器正在异步取消中，挂起本次请求，待 .cancelled 回调触发后再绑定端口。
        if cancellingUSBListener != nil {
            pendingUSBListenerRequest = request
            return
        }

        // 旧监听器已处于 idle / failed / cancelled：清理旧引用后立即新建。
        usbListener = nil
        usbListenerPort = nil
        usbListenerSecretKey = nil
        pendingUSBListenerRequest = nil
        createAndStartUSBListener(request: request, retryContext: nil)
    }

    private func beginCancellingActiveUSBListener(_ existing: NWListener) {
        usbListener = nil
        usbListenerPort = nil
        usbListenerSecretKey = nil
        cancellingUSBListener = existing
        usbListenerState = .cancelling
        existing.cancel()
    }

    private func createAndStartUSBListener(
        request: USBListenerStartRequest,
        retryContext: USBListenerRetryContext?
    ) {
        do {
            let params = try NetworkParametersBuilder.makeParameters(
                enableTLS: false,
                masterSecret: nil,
                loopbackOnlyPort: request.port
            )
            let listener = try NWListener(using: params)
            usbListenerCreationCount += 1
            listener.newConnectionHandler = { [weak self, weak listener] incomingConnection in
                Task { @MainActor [weak self, weak listener] in
                    guard let self else {
                        incomingConnection.cancel()
                        return
                    }
                    self.acceptUSBListenerConnection(
                        incomingConnection,
                        from: listener,
                        preferredSecretKey: request.secretKey
                    )
                }
            }
            listener.stateUpdateHandler = { [weak self, weak listener] state in
                Task { @MainActor [weak self, weak listener] in
                    guard let self = self, let listener = listener else { return }

                    // 正在等待取消的旧监听器完成释放端口后，再创建挂起的新监听器。
                    if self.cancellingUSBListener === listener {
                        if case .cancelled = state {
                            self.cancellingUSBListener = nil
                            if self.usbListener == nil {
                                self.usbListenerState = .cancelled
                            }
                            if let pending = self.pendingUSBListenerRequest, self.usbListenerRetryTask == nil {
                                let ctx = self.pendingUSBListenerRetryContext
                                self.pendingUSBListenerRequest = nil
                                self.pendingUSBListenerRetryContext = nil
                                self.createAndStartUSBListener(request: pending, retryContext: ctx)
                            }
                        }
                        return
                    }

                    guard self.usbListener === listener else { return }

                    switch state {
                    case .setup:
                        self.usbListenerState = .setup
                    case .ready:
                        self.usbListenerState = .ready
                        self.pendingUSBListenerRequest = nil
                        self.pendingUSBListenerRetryContext = nil
                        self.usbListenerRetryTask?.cancel()
                        self.usbListenerRetryTask = nil
                        if !self.connectionState.isConnected && !self.connectionState.isConnecting {
                            self.connectionState = .listeningUSB(request.port)
                        }
                    case .waiting(let error):
                        if ConnectionErrorFormatter.isAddressInUse(error) {
                            self.usbListener = nil
                            self.usbListenerPort = nil
                            self.usbListenerSecretKey = nil
                            self.usbListenerState = .failed
                            listener.cancel()
                            self.handleUSBListenerFailure(error, request: request, retryContext: retryContext)
                        }
                    case .failed(let error):
                        self.usbListener = nil
                        self.usbListenerPort = nil
                        self.usbListenerSecretKey = nil
                        self.usbListenerState = .failed
                        listener.cancel()
                        self.handleUSBListenerFailure(error, request: request, retryContext: retryContext)
                    case .cancelled:
                        self.usbListener = nil
                        self.usbListenerPort = nil
                        self.usbListenerSecretKey = nil
                        self.usbListenerState = .cancelled
                    default:
                        break
                    }
                }
            }
            self.usbListener = listener
            self.usbListenerPort = request.port
            self.usbListenerSecretKey = request.secretKey
            self.usbListenerState = .setup
            listener.start(queue: .main)
            if !connectionState.isConnected && !connectionState.isConnecting {
                connectionState = .listeningUSB(request.port)
            }
        } catch {
            self.usbListener = nil
            self.usbListenerPort = nil
            self.usbListenerSecretKey = nil
            self.usbListenerState = .failed
            handleUSBListenerFailure(error, request: request, retryContext: retryContext)
        }
    }

    /// A connection the USB listener `listener` received. Only the current listener's connections reach the
    /// handshake. Any other one, from a listener that was cancelled or replaced while the connection waited for
    /// the main actor, is cancelled: a connection that is neither started nor cancelled stays open until the app
    /// exits, and the Mac, which sees its tunnel open, waits on it instead of tunneling again.
    internal func acceptUSBListenerConnection(
        _ connection: NWConnection,
        from listener: NWListener?,
        preferredSecretKey: Data
    ) {
        guard let listener, usbListener === listener else {
            connection.cancel()
            return
        }
        let channel = FairMessageTransportChannel(wrapping: NWConnectionTransportChannel(connection: connection))
        // 真实 USB 入站一律走自动选 Mac：keyHint 精确匹配，旧 Mac 无 hint 时按已保存顺序轮换；
        // 监听启动时显式给的密钥只作为首选排序，不再锁死成唯一密钥。
        startUSBAutoHandshake(on: channel, preferredSecretKey: preferredSecretKey)
    }

    /// Mac 侧经 USB 连入时的入口。
    /// - 显式传入 `secretKey`：保持原有白名单行为（单测注入、旧调用点），直接用该密钥握手。
    /// - 未传入：自动选 Mac。先发 hello 等待认证挑战里的 keyHint（协议 8+），或按已保存 Mac 轮换（协议 7 旧 Mac）。
    private func startUSBInboundSession(
        channel: ClientSessionTransportChannel,
        secretKey: Data?
    ) {
        if let secretKey {
            activeUSBAutoProbe?.channel.close()
            activeUSBAutoProbe = nil
            startUSBHandshakeOnChannel(channel, secretKey: secretKey, isAlreadyReady: false)
            return
        }
        startUSBAutoHandshake(on: channel)
    }

    private func startUSBHandshakeOnChannel(
        _ channel: ClientSessionTransportChannel,
        secretKey: Data,
        isAlreadyReady: Bool,
        protocolVersionOverride: UInt16? = nil,
        pendingChallenge: AuthenticationChallengePayload? = nil,
        usbAutoCandidate: MacKeyHintCandidate? = nil,
        usbAutoUsedKeyHint: Bool = false,
        usbAutoCandidatesSnapshot: [MacKeyHintCandidate] = []
    ) {
        if connectionDiagnosticsSnapshot.displayPath != .usb
            || connectionDiagnosticsSnapshot.displayStage != .waitingForUSB {
            beginDiagnosticAttempt(
                path: .usb,
                preserveDisplayedFailure: lastConnectionError != nil
            )
        }
        advanceDiagnostic(path: .usb, to: .authenticating)
        cancelAuthenticationTimeout()
        reconnectTask?.cancel()
        reconnectTask = nil
        liveSessionReconnectAttempts = 0
        lanBackoffAttemptCount = 0
        lastFailureRetryPolicy = .standard
        isLANBackoffReconnectActive = false
        isFallbackToUSBFromDirectConnect = false
        isSilentBackoffAttemptInFlight = false
        cancelActiveRaceAndCandidateLegs(invalidateAttempt: true)
        localDisplaySourceDisconnectReason = nil
        closeActiveChannelOnly()
        activeConnectionWasUSB = true
        lastConnectionError = nil
        bindAndStartClientHandshake(
            on: channel,
            secretKey: secretKey,
            saveOnSuccess: nil,
            isAlreadyReady: isAlreadyReady,
            isDirectOutbound: false,
            isTLS: false,
            isAutoReconnect: false,
            connectionPath: .usb,
            protocolVersionOverride: protocolVersionOverride,
            skipHelloAndStart: pendingChallenge != nil,
            pendingChallenge: pendingChallenge,
            usbAutoCandidate: usbAutoCandidate,
            usbAutoUsedKeyHint: usbAutoUsedKeyHint,
            usbAutoCandidatesSnapshot: usbAutoCandidatesSnapshot
        )
    }

    // MARK: - USB Auto Key Selection (Protocol 8 keyHint / Protocol 7 rotation)

    private func usbKeyCandidates(preferredSecretKey: Data? = nil) -> [MacKeyHintCandidate] {
        var result: [MacKeyHintCandidate] = []
        var seenKeys = Set<Data>()
        for host in hostStore.savedHosts {
            guard let creds = try? host.toPairingCredentials() else { continue }
            guard seenKeys.insert(creds.secretKey).inserted else { continue }
            let displayName = SavedHostStore.displayName(for: host, among: hostStore.savedHosts)
            result.append(MacKeyHintCandidate(id: host.id, displayName: displayName, credentials: creds))
        }
        if let active = activeCredentials, seenKeys.insert(active.secretKey).inserted {
            let activeID = SavedHostStore.hostIdentifier(for: active)
            // 已有保存记录时沿用保存记录的显示名与 id，避免同一台 Mac 出现两个候选。
            let known = hostStore.savedHosts.first {
                $0.secretKeyHex.caseInsensitiveCompare(active.secretKeyHex) == .orderedSame
            }
            let syntheticHost = SavedMacHost(
                id: known?.id ?? activeID,
                displayName: active.serverName,
                host: active.host,
                port: active.port,
                useTLS: active.useTLS,
                secretKeyHex: active.secretKeyHex,
                usbAvailable: active.usbAvailable,
                usbPort: active.usbPort
            )
            let displayName = SavedHostStore.displayName(for: known ?? syntheticHost, among: hostStore.savedHosts)
            let candidate = MacKeyHintCandidate(
                id: known?.id ?? activeID,
                displayName: displayName,
                credentials: active
            )
            result.append(candidate)
        }
        if let preferred = preferredSecretKey,
           let index = result.firstIndex(where: { $0.secretKey == preferred }),
           index > 0 {
            let item = result.remove(at: index)
            result.insert(item, at: 0)
        }
        return result
    }

    private func activeAuthenticatedMacCandidateID(candidates: [MacKeyHintCandidate]) -> String? {
        guard connectionState.isConnected, isCurrentChannelAuthenticated else { return nil }
        let key = activeSessionSecretKey ?? activeCredentials?.secretKey
        guard let key else { return nil }
        if let match = candidates.first(where: { $0.secretKey == key }) {
            return match.id
        }
        if let active = activeCredentials {
            return "active:\(SavedHostStore.hostIdentifier(for: active))"
        }
        return "active"
    }

    internal func publishUSBSelectionNotice(_ notice: USBSelectionNotice?) {
        guard let text = notice?.localizedText, !text.isEmpty else { return }
        // 沿用现有不打扰的 toast 通道（顶部 3 秒浮层），不打断当前会话、不阻塞输入。
        usbAutoSelectionNoticeText = text
        windowActionNotice = WindowActionNotice(text: text)
    }

    private func startUSBAutoHandshake(
        on channel: ClientSessionTransportChannel,
        preferredSecretKey: Data? = nil
    ) {
        usbAutoPreferredSecretKey = preferredSecretKey
        if usbKeySelection.isAbandoned || sessionTakeover != nil {
            // 本插线周期已判定放弃（未配对或认证被拒），或会话已被另一台设备接管：静默关闭，
            // 避免每秒重试和重复提示，也不用握手把会话抢回来。
            channel.close()
            return
        }
        activeUSBAutoProbe?.timeoutTask?.cancel()
        activeUSBAutoProbe?.channel.close()
        let helloVersion = usbAutoHelloProtocolVersionCeiling ?? ProtocolConstants.protocolVersion
        let probe = USBAutoProbeContext(channel: channel, helloProtocolVersion: helloVersion)
        activeUSBAutoProbe = probe

        if connectionDiagnosticsSnapshot.displayPath != .usb
            || connectionDiagnosticsSnapshot.displayStage != .waitingForUSB {
            beginDiagnosticAttempt(path: .usb, preserveDisplayedFailure: lastConnectionError != nil)
        }
        advanceDiagnostic(path: .usb, to: .authenticating)

        let sendHello = { [weak self, weak channel, weak probe] in
            Task { @MainActor [weak self, weak channel, weak probe] in
                guard let self, let channel, let probe,
                      self.activeUSBAutoProbe === probe,
                      !probe.isResolved else { return }
                let hello = self.buildHelloPayload(protocolVersion: probe.helloProtocolVersion)
                channel.send(.hello(hello))
            }
        }
        channel.onReady = { _ = sendHello() }
        channel.onWaiting = { [weak self, weak channel, weak probe] _ in
            Task { @MainActor [weak self, weak channel, weak probe] in
                guard let self, channel != nil, let probe, self.activeUSBAutoProbe === probe else { return }
                self.finishUSBAutoProbe(probe, closeChannel: true)
                if !self.connectionState.isConnected && !self.connectionState.isConnecting {
                    if let port = self.usbListenerPort {
                        self.connectionState = .listeningUSB(port)
                    }
                }
            }
        }
        channel.onMessage = { [weak self, weak channel, weak probe] message in
            Task { @MainActor [weak self, weak channel, weak probe] in
                guard let self, let channel, let probe,
                      self.activeUSBAutoProbe === probe,
                      !probe.isResolved else { return }
                switch message {
                case .authenticationChallenge(let challenge):
                    self.handleUSBAutoProbeChallenge(challenge, probe: probe, channel: channel)
                case .authenticationResult(let result):
                    self.handleUSBAutoProbeRejection(result, probe: probe, channel: channel)
                default:
                    break
                }
            }
        }
        channel.onDisconnect = { [weak self, weak probe] _ in
            Task { @MainActor [weak self, weak probe] in
                guard let self, let probe, self.activeUSBAutoProbe === probe else { return }
                self.finishUSBAutoProbe(probe, closeChannel: false)
                if !self.connectionState.isConnected && !self.connectionState.isConnecting,
                   let port = self.usbListenerPort {
                    self.connectionState = .listeningUSB(port)
                }
            }
        }

        let timeoutSeconds = max(0.2, min(directConnectTimeoutSeconds, 4.0))
        probe.timeoutTask = Task { @MainActor [weak self, weak channel, weak probe] in
            try? await Task.sleep(nanoseconds: UInt64(timeoutSeconds * 1_000_000_000))
            guard !Task.isCancelled, let self, channel != nil, let probe,
                  self.activeUSBAutoProbe === probe, !probe.isResolved else { return }
            self.finishUSBAutoProbe(probe, closeChannel: true)
        }
        channel.start()
    }

    private func finishUSBAutoProbe(_ probe: USBAutoProbeContext, closeChannel: Bool) {
        probe.isResolved = true
        probe.timeoutTask?.cancel()
        probe.timeoutTask = nil
        if activeUSBAutoProbe === probe {
            activeUSBAutoProbe = nil
        }
        if closeChannel {
            probe.channel.close()
        }
    }

    private func restoreUSBListeningStateIfIdle() {
        guard !connectionState.isConnected, !connectionState.isConnecting else { return }
        if let port = usbListenerPort {
            connectionState = .listeningUSB(port)
        }
    }

    private func handleUSBAutoProbeChallenge(
        _ challenge: AuthenticationChallengePayload,
        probe: USBAutoProbeContext,
        channel: ClientSessionTransportChannel
    ) {
        let candidates = usbKeyCandidates(preferredSecretKey: usbAutoPreferredSecretKey)
        let activeID = activeAuthenticatedMacCandidateID(candidates: candidates)
        let decision = usbKeySelection.decide(
            candidates: candidates,
            keyHint: challenge.keyHint,
            serverNonce: challenge.serverNonce,
            activeAuthenticatedMacID: activeID
        )
        switch decision {
        case .use(let candidateID):
            guard let candidate = usbKeySelection.takeSelectedCandidate(),
                  candidate.id == candidateID else {
                finishUSBAutoProbe(probe, closeChannel: true)
                restoreUSBListeningStateIfIdle()
                return
            }
            probe.isResolved = true
            probe.timeoutTask?.cancel()
            probe.timeoutTask = nil
            activeUSBAutoProbe = nil
            let helloVersion = probe.helloProtocolVersion
            if helloVersion < ProtocolConstants.protocolVersion {
                maximumProtocolVersionByMacIdentifier[
                    protocolVersionMemoryIdentifier(for: candidate.credentials)
                ] = helloVersion
            }
            startUSBHandshakeOnChannel(
                channel,
                secretKey: candidate.credentials.secretKey,
                isAlreadyReady: true,
                protocolVersionOverride: helloVersion,
                pendingChallenge: challenge,
                usbAutoCandidate: candidate,
                usbAutoUsedKeyHint: usbKeySelection.usedKeyHintForCurrentDecision,
                usbAutoCandidatesSnapshot: candidates
            )

        case .ignoreActiveSession(_, _, let notice):
            finishUSBAutoProbe(probe, closeChannel: true)
            publishUSBSelectionNotice(notice)

        case .abandon(let notice):
            finishUSBAutoProbe(probe, closeChannel: true)
            publishUSBSelectionNotice(notice)
            // keyHint 精确匹配失败（未配对），或无 keyHint 且没有可用的下一台：停止试探直到回到前台/重新插线。
            if challenge.keyHint != nil || activeID == nil {
                usbKeySelection.markAbandonedUntilReplug()
            }
            restoreUSBListeningStateIfIdle()
        }
    }

    private func handleUSBAutoProbeRejection(
        _ result: AuthenticationResultPayload,
        probe: USBAutoProbeContext,
        channel: ClientSessionTransportChannel
    ) {
        guard !result.isAuthenticated else { return }
        // 旧版 Mac 拒绝更高版本的 hello：记录其版本上限，下一条连接用旧版本重新握手（仍走自动选 Mac）。
        if let serverVersion = ConnectionErrorFormatter.serverProtocolVersion(ofVersionRejection: result),
           serverVersion >= ProtocolConstants.minimumSupportedProtocolVersion,
           serverVersion < probe.helloProtocolVersion {
            usbAutoHelloProtocolVersionCeiling = serverVersion
            usbKeySelection.prepareForForeground()
            finishUSBAutoProbe(probe, closeChannel: true)
            restoreUSBListeningStateIfIdle()
            return
        }
        finishUSBAutoProbe(probe, closeChannel: true)
        restoreUSBListeningStateIfIdle()
    }

    /// 自动选 Mac 的 USB 握手完成认证后，把当前 Mac 切到被选中的那台：
    /// activeCredentials、显示名（serverName）、lastKnownMacState、中继配置与 lastConnectedTimestamp 一起更新。
    internal func adoptAutoSelectedMac(_ candidate: MacKeyHintCandidate) {
        let creds = hydrateRelayConfigurationIfAvailable(for: candidate.credentials)
        activeCredentials = creds
        lastRetryTarget = .credentials(creds)
        lastKnownMacState = hostStore.lastKnownMacState(for: creds)
        hostStore.upsert(from: creds)
    }

    /// 自动选 Mac 的 USB 握手被服务端拒绝认证后的处理：
    /// - 有 keyHint（已确认就是这台 Mac）或被拒原因是协议版本不匹配：放弃至回前台/重新插线。
    /// - 无 keyHint 轮换：还有下一台就留给下一次握手；全部试完则提示一次「还没配对」并停止轮换。
    internal func handleUSBAutoCandidateRejected(
        attemptState: ChannelAttemptState,
        candidate: MacKeyHintCandidate,
        rejection: AuthenticationResultPayload
    ) {
        if ConnectionErrorFormatter.serverProtocolVersion(ofVersionRejection: rejection) != nil {
            return
        }
        if attemptState.usbAutoUsedKeyHint {
            usbKeySelection.markAbandonedUntilReplug()
            publishUSBSelectionNotice(.unpaired)
            return
        }
        let candidates = attemptState.usbAutoCandidatesSnapshot
        if usbKeySelection.hasRemainingRotationCandidates(candidates) {
            return
        }
        usbKeySelection.markAbandonedUntilReplug()
        publishUSBSelectionNotice(usbKeySelection.exhaustRotation() ?? .unpaired)
    }

    /// 单测通过同一 USB 抢加入口注入内存通道，避免操作真实 usbmuxd 或 iPhone。
    internal func injectUSBIncomingChannelForTesting(
        _ channel: ClientSessionTransportChannel,
        secretKey: Data? = nil
    ) {
        startUSBInboundSession(channel: channel, secretKey: secretKey)
    }

    private func handleUSBListenerFailure(
        _ error: Error,
        request: USBListenerStartRequest,
        retryContext: USBListenerRetryContext?
    ) {
        guard !isUserInitiatedDisconnect else { return }

        if ConnectionErrorFormatter.isAddressInUse(error) {
            let nowNs = DispatchTime.now().uptimeNanoseconds
            let initialDelayNs = UInt64(max(0.02, usbListenerInitialRetryDelaySeconds) * 1_000_000_000)
            let maxBackoffNs = max(initialDelayNs, 800_000_000)
            let budgetNs = UInt64(max(0.0, usbListenerRetryBudgetSeconds) * 1_000_000_000)

            let startNs = retryContext?.startUptimeNs ?? nowNs
            let currentBackoffNs = retryContext?.nextBackoffNs ?? initialDelayNs
            let elapsedNs = nowNs >= startNs ? (nowNs - startNs) : 0

            if elapsedNs + 10_000_000 < budgetNs {
                let remainingNs = budgetNs - elapsedNs
                let sleepNs = min(currentBackoffNs, remainingNs)
                let nextContext = USBListenerRetryContext(
                    startUptimeNs: startNs,
                    nextBackoffNs: min(currentBackoffNs &* 2, maxBackoffNs)
                )
                pendingUSBListenerRequest = request
                pendingUSBListenerRetryContext = nextContext
                if !connectionState.isConnected && !connectionState.isConnecting {
                    connectionState = .listeningUSB(request.port)
                }
                usbListenerRetryTask?.cancel()
                usbListenerRetryTask = Task { @MainActor [weak self] in
                    try? await Task.sleep(nanoseconds: sleepNs)
                    guard !Task.isCancelled,
                          let self = self,
                          !self.isUserInitiatedDisconnect else {
                        return
                    }
                    self.usbListenerRetryTask = nil
                    guard let pending = self.pendingUSBListenerRequest,
                          pending.port == request.port,
                          pending.secretKey == request.secretKey else {
                        return
                    }
                    if self.cancellingUSBListener != nil {
                        return
                    }
                    let ctx = self.pendingUSBListenerRetryContext
                    self.pendingUSBListenerRequest = nil
                    self.pendingUSBListenerRetryContext = nil
                    self.createAndStartUSBListener(request: pending, retryContext: ctx)
                }
                return
            }
        }

        pendingUSBListenerRequest = nil
        pendingUSBListenerRetryContext = nil
        usbListenerRetryTask?.cancel()
        usbListenerRetryTask = nil
        if !connectionState.isConnected && !connectionState.isConnecting {
            let message = ConnectionErrorFormatter.localizedUSBListenerText(error, port: request.port)
            presentDiagnosticFailure(path: .usb, reason: message)
            lastConnectionError = DirectConnectionFailure(message: message, canRetry: false)
            connectionState = .failed(message)
        }
    }

    public func stopUSBAutoListener() {
        activeUSBAutoProbe?.channel.close()
        activeUSBAutoProbe = nil
        usbListenerRetryTask?.cancel()
        usbListenerRetryTask = nil
        pendingUSBListenerRequest = nil
        pendingUSBListenerRetryContext = nil

        if let existing = usbListener {
            if usbListenerState == .setup || usbListenerState == .ready {
                beginCancellingActiveUSBListener(existing)
            } else {
                usbListener = nil
                usbListenerPort = nil
                usbListenerSecretKey = nil
                usbListenerState = .idle
                existing.cancel()
            }
        } else if cancellingUSBListener == nil {
            usbListenerPort = nil
            usbListenerSecretKey = nil
            usbListenerState = .idle
        }

        if case .listeningUSB = connectionState {
            connectionState = .disconnected
        }
        isFallbackToUSBFromDirectConnect = false
    }
}
