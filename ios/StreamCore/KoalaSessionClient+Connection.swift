import Foundation
import UIKit
import Network
import Combine
import CryptoKit
import QuartzCore
import KoalaShared

@MainActor
extension KoalaSessionClient {
    /// 回环配对串优先给 USB 一个短宽限期；只有宽限期内没有建立已认证会话，才单独启动中继兜底。
    /// 局域网候选在这里没有物理意义，因此始终由 connectDirect 的 canAttemptLAN == false 保证只创建中继。
    internal func scheduleRelayAfterUSBGrace(
        credentials: PairingCredentials,
        initialViewport: ViewportConfigurationPayload? = nil,
        isAutoReconnect: Bool,
        showConnectingState: Bool
    ) {
        // After a takeover only a user action connects again, and it clears `sessionTakeover` first.
        guard sessionTakeover == nil else { return }
        guard !forceRelayMode, credentials.relayConfiguration != nil else { return }
        isCurrentNetworkAttemptAutomatic = isAutoReconnect
        guard !isAutoReconnect || !isPhoneNetworkUnavailable else {
            presentPhoneNetworkUnavailable()
            return
        }
        usbRelayGraceTask?.cancel()
        if batteryStateProvider() == .unplugged {
            usbRelayGraceTask = nil
            connectDirect(
                credentials: credentials,
                initialViewport: initialViewport,
                isAutoReconnect: isAutoReconnect,
                showConnectingState: showConnectingState
            )
            return
        }
        let generation = racePlanner.invalidateCurrentAttempt()
        let delayNs = UInt64(usbRelayGracePeriodSeconds * 1_000_000_000)
        usbRelayGraceTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: delayNs)
            guard !Task.isCancelled,
                  let self = self,
                  !self.isUserInitiatedDisconnect,
                  !self.shouldSuspendSessionInBackground,
                  (isAutoReconnect || !self.isPhoneNetworkUnavailable),
                  !self.connectionState.isConnected,
                  self.racePlanner.currentAttemptIdentifier == generation else {
                return
            }
            self.usbRelayGraceTask = nil
            self.connectDirect(
                credentials: credentials,
                initialViewport: initialViewport,
                isAutoReconnect: isAutoReconnect,
                showConnectingState: showConnectingState
            )
        }
    }

    internal func hydrateRelayConfigurationIfAvailable(for credentials: PairingCredentials) -> PairingCredentials {
        guard credentials.relayConfiguration == nil else {
            return credentials
        }
        let hostID = SavedHostStore.hostIdentifier(for: credentials)
        let matchedByHostAndKey = hostStore.savedHosts.first {
            $0.id == hostID && $0.secretKeyHex.caseInsensitiveCompare(credentials.secretKeyHex) == .orderedSame
        }?.relayConfiguration
        let matchedByKeyOnly = hostStore.savedHosts.first {
            $0.secretKeyHex.caseInsensitiveCompare(credentials.secretKeyHex) == .orderedSame && $0.relayConfiguration != nil
        }?.relayConfiguration
        guard let storedRelay = matchedByHostAndKey ?? matchedByKeyOnly else {
            return credentials
        }
        var copy = credentials
        copy.relayConfiguration = storedRelay
        return copy
    }

    private func resolvedAuthenticationTimeoutSeconds(for leg: ConnectionRaceLeg) -> TimeInterval {
        let base = max(0.1, directConnectTimeoutSeconds)
        if leg == .relay && directConnectTimeoutSeconds >= Self.directConnectAuthenticationTimeoutSeconds {
            return max(base, Self.relayConnectMinimumAuthenticationTimeoutSeconds)
        }
        return base
    }

    internal func connectDirect(
        credentials: PairingCredentials,
        initialViewport: ViewportConfigurationPayload? = nil,
        isAutoReconnect: Bool,
        showConnectingState: Bool? = nil,
        isSilentBackoff: Bool = false,
        lanEndpointOverride: NWEndpoint? = nil
    ) {
        // After a takeover only a user action connects again, and it clears `sessionTakeover` first.
        guard sessionTakeover == nil else { return }
        let resolvedCredentials = hydrateRelayConfigurationIfAvailable(for: credentials)
        lastKnownMacState = hostStore.lastKnownMacState(for: resolvedCredentials)
        guard !isAutoReconnect || !isPhoneNetworkUnavailable else {
            activeCredentials = resolvedCredentials
            lastRetryTarget = .credentials(resolvedCredentials)
            presentPhoneNetworkUnavailable()
            return
        }
        isUserInitiatedDisconnect = false
        localDisplaySourceDisconnectReason = nil
        reconnectTask?.cancel()
        reconnectTask = nil
        cancelAuthenticationTimeout()
        cancelActiveRaceAndCandidateLegs(invalidateAttempt: false)
        closeActiveChannelOnly()
        isCurrentNetworkAttemptAutomatic = isAutoReconnect
        currentAttemptLANEndpointOverride = lanEndpointOverride

        if !isAutoReconnect {
            liveSessionReconnectAttempts = 0
            lanBackoffAttemptCount = 0
            isLANBackoffReconnectActive = false
            lastFailureRetryPolicy = .standard
            lastConnectionError = nil
            lastRelayConnectionError = nil
        }

        activeCredentials = resolvedCredentials
        lastRetryTarget = .credentials(resolvedCredentials)
        activeConnectionWasUSB = false
        isSilentBackoffAttemptInFlight = isSilentBackoff
        if let vp = initialViewport {
            pendingViewport = vp
        }

        let canAttemptLAN = isSimulatorEnvironment || !resolvedCredentials.isLoopbackHost
        let initialDiagnosticPath: SessionConnectionPath =
            forceRelayMode || (!canAttemptLAN && resolvedCredentials.relayConfiguration != nil) ? .relay : .lan
        beginDiagnosticAttempt(
            path: initialDiagnosticPath,
            preserveDisplayedFailure: isAutoReconnect && lastConnectionError != nil
        )
        if isAutoReconnect {
            recordAutomaticDiagnosticReconnect()
        }
        let shouldShowConnecting = showConnectingState ?? !isAutoReconnect
        if shouldShowConnecting {
            if (forceRelayMode || !canAttemptLAN),
               let relayHost = resolvedCredentials.relayConfiguration?.hostName {
                connectionState = .connecting(relayHost)
            } else {
                connectionState = .connecting("\(resolvedCredentials.host):\(resolvedCredentials.port)")
            }
        }

        let (_, initialActions) = racePlanner.beginAttempt(
            canAttemptLAN: canAttemptLAN,
            hasRelayConfiguration: resolvedCredentials.relayConfiguration != nil,
            forceRelay: forceRelayMode
        )
        processRaceActions(
            initialActions,
            credentials: resolvedCredentials,
            isAutoReconnect: isAutoReconnect
        )
    }

    internal func cancelActiveRaceAndCandidateLegs(invalidateAttempt: Bool) {
        relayFallbackTimerTask?.cancel()
        relayFallbackTimerTask = nil
        usbRelayGraceTask?.cancel()
        usbRelayGraceTask = nil
        currentAttemptLANEndpointOverride = nil
        if invalidateAttempt {
            _ = racePlanner.invalidateCurrentAttempt()
        }
        let legsToCancel = Array(candidateLegs.values)
        candidateLegs.removeAll()
        for legContext in legsToCancel {
            let bridge = legContext.relayBridge
            legContext.cancelAndCleanup()
            forgetRelayBridge(bridge)
        }
        isRelayLegInFlight = false
    }

    private func processRaceActions(
        _ actions: [ConnectionRaceAction],
        credentials: PairingCredentials,
        isAutoReconnect: Bool
    ) {
        for action in actions {
            switch action {
            case .startLeg(let attemptIdentifier, let leg):
                startDiagnosticLeg(leg.sessionConnectionPath)
                startCandidateLeg(
                    attemptIdentifier: attemptIdentifier,
                    leg: leg,
                    credentials: credentials,
                    isAutoReconnect: isAutoReconnect
                )

            case .scheduleRelayFallbackTimer(let attemptIdentifier, let delaySeconds):
                relayFallbackTimerTask?.cancel()
                let delayNs = UInt64(max(0.01, delaySeconds) * 1_000_000_000)
                relayFallbackTimerTask = Task { @MainActor [weak self] in
                    try? await Task.sleep(nanoseconds: delayNs)
                    guard !Task.isCancelled,
                          let self = self,
                          !self.isUserInitiatedDisconnect,
                          self.racePlanner.currentAttemptIdentifier == attemptIdentifier else {
                        return
                    }
                    self.relayFallbackTimerTask = nil
                    let followUpActions = self.racePlanner.handleRelayFallbackTimerFired(
                        attemptIdentifier: attemptIdentifier
                    )
                    self.processRaceActions(
                        followUpActions,
                        credentials: credentials,
                        isAutoReconnect: isAutoReconnect
                    )
                }

            case .cancelRelayFallbackTimer(let attemptIdentifier):
                guard racePlanner.currentAttemptIdentifier == attemptIdentifier else { continue }
                relayFallbackTimerTask?.cancel()
                relayFallbackTimerTask = nil

            case .cancelLeg(let attemptIdentifier, let leg):
                guard racePlanner.currentAttemptIdentifier == attemptIdentifier else { continue }
                if let cancelledContext = candidateLegs.removeValue(forKey: leg) {
                    let bridge = cancelledContext.relayBridge
                    cancelledContext.cancelAndCleanup()
                    forgetRelayBridge(bridge)
                }
                isRelayLegInFlight = (candidateLegs[.relay] != nil)

            case .promoteWinner(let attemptIdentifier, let leg):
                guard racePlanner.currentAttemptIdentifier == attemptIdentifier,
                      let winnerContext = candidateLegs.removeValue(forKey: leg),
                      let winningChannel = winnerContext.channel else {
                    continue
                }
                let remainingLosers = Array(candidateLegs.values)
                candidateLegs.removeAll()
                for loser in remainingLosers {
                    let bridge = loser.relayBridge
                    loser.cancelAndCleanup()
                    forgetRelayBridge(bridge)
                }
                isRelayLegInFlight = false
                winnerContext.authTimeoutTask?.cancel()
                winnerContext.authTimeoutTask = nil

                self.activeChannel = winningChannel
                self.activeRelayBridge = winnerContext.relayBridge
                winnerContext.relayBridge = nil
                self.activeConnectionPath = leg.sessionConnectionPath
                self.updateDiagnostics { $0.cancelOtherLegs(winner: leg.sessionConnectionPath) }
                self.activeConnectionWasUSB = false
                self.isCurrentChannelAuthenticated = true
                self.activeSessionSecretKey = credentials.secretKey
                self.serverNonce = winnerContext.serverNonce
                self.clientNonce = winnerContext.clientNonce
                self.hasMeasuredRTT = false
                self.latestRTTMilliseconds = 0
                self.lastInboundTrafficUptimeNs = DispatchTime.now().uptimeNanoseconds
                if leg == .relay {
                    self.lastRelayConnectionError = nil
                }
                self.macStatus = nil
                self.isAccessibilityBannerDismissed = false
                self.isUnlockingMac = false
                self.latestUnlockFeedback = nil
                self.cancelAuthenticationTimeout()
                self.reconnectTask?.cancel()
                self.reconnectTask = nil
                self.liveSessionReconnectAttempts = 0
                self.lanBackoffAttemptCount = 0
                self.isLANBackoffReconnectActive = false
                self.lastFailureRetryPolicy = .standard
                self.isFallbackToUSBFromDirectConnect = false
                self.isSilentBackoffAttemptInFlight = false
                self.lastConnectionError = nil
                self.hostStore.upsert(from: credentials)
                self.startSessionTimers()

            case .failAttempt(let attemptIdentifier, let leg, let message, let retryPolicy):
                guard racePlanner.currentAttemptIdentifier == attemptIdentifier else { continue }
                isRelayLegInFlight = false
                if forceRelayMode && credentials.relayConfiguration == nil {
                    lastRelayConnectionError = .notConfigured
                }
                handleDirectConnectionFailure(
                    message: message,
                    canRetry: lastRetryTarget != nil,
                    isAutoReconnect: isAutoReconnect,
                    retryPolicy: retryPolicy,
                    connectionPath: leg.sessionConnectionPath
                )
            }
        }
    }

    private func startCandidateLeg(
        attemptIdentifier: UInt64,
        leg: ConnectionRaceLeg,
        credentials: PairingCredentials,
        isAutoReconnect: Bool
    ) {
        guard !isUserInitiatedDisconnect,
              racePlanner.currentAttemptIdentifier == attemptIdentifier,
              candidateLegs[leg] == nil else {
            return
        }

        // 中继链路始终连接到 Mac 的本机 TLS-PSK 回环监听端口（enableTLS 恒为 true）。
        let legUsesTLS = (leg == .relay) ? true : credentials.useTLS
        let legContext = CandidateLegContext(
            attemptIdentifier: attemptIdentifier,
            leg: leg,
            isTLS: legUsesTLS
        )
        candidateLegs[leg] = legContext
        if leg == .relay {
            isRelayLegInFlight = true
        }

        let timeoutSeconds = resolvedAuthenticationTimeoutSeconds(for: leg)
        let timeoutNs = UInt64(timeoutSeconds * 1_000_000_000)
        legContext.authTimeoutTask = Task { @MainActor [weak self, weak legContext] in
            try? await Task.sleep(nanoseconds: timeoutNs)
            guard !Task.isCancelled,
                  let self = self,
                  let legContext = legContext,
                  !legContext.isCancelled,
                  !legContext.isAuthenticated,
                  !legContext.hasResolvedTerminalFailure,
                  self.racePlanner.currentAttemptIdentifier == attemptIdentifier else {
                return
            }
            let timeoutError: Error
            if let relayErr = legContext.relayBridge?.terminalErrorSnapshot as? RelayConnectionError {
                timeoutError = relayErr
            } else if leg == .relay && !legContext.hasReachedReady {
                timeoutError = RelayConnectionError.unreachable("连接中继服务器超时")
            } else {
                timeoutError = TransportError.connectionTimedOut
            }
            self.failCandidateLeg(
                error: timeoutError,
                legContext: legContext,
                credentials: credentials,
                isAutoReconnect: isAutoReconnect
            )
        }

        switch leg {
        case .lan:
            do {
                let channel: ClientSessionTransportChannel
                if let legFactory = legChannelFactory {
                    channel = try legFactory(.lan, credentials)
                } else if let directFactory = directChannelFactory {
                    channel = try directFactory(credentials)
                } else if let endpointOverride = currentAttemptLANEndpointOverride {
                    let parameters = try NetworkParametersBuilder.makeParameters(
                        enableTLS: credentials.useTLS,
                        masterSecret: credentials.secretKey
                    )
                    let connection = NWConnection(to: endpointOverride, using: parameters)
                    channel = FairMessageTransportChannel(wrapping: NWConnectionTransportChannel(connection: connection))
                } else {
                    guard let nwPort = NWEndpoint.Port(rawValue: credentials.port) else {
                        throw TransportError.invalidPort(credentials.port)
                    }
                    let parameters = try NetworkParametersBuilder.makeParameters(
                        enableTLS: credentials.useTLS,
                        masterSecret: credentials.secretKey
                    )
                    let connection = NWConnection(
                        host: NWEndpoint.Host(credentials.host),
                        port: nwPort,
                        using: parameters
                    )
                    channel = FairMessageTransportChannel(wrapping: NWConnectionTransportChannel(connection: connection))
                }
                legContext.channel = channel
                attachCandidateLegCallbacks(
                    channel: channel,
                    legContext: legContext,
                    credentials: credentials,
                    isAutoReconnect: isAutoReconnect
                )
                channel.start()
            } catch {
                failCandidateLeg(
                    error: error,
                    legContext: legContext,
                    credentials: credentials,
                    isAutoReconnect: isAutoReconnect
                )
            }

        case .relay:
            guard let relayConfig = credentials.relayConfiguration else {
                failCandidateLeg(
                    error: RelayConnectionError.notConfigured,
                    legContext: legContext,
                    credentials: credentials,
                    isAutoReconnect: isAutoReconnect
                )
                return
            }

            if relayBridgeFactory == nil, let legFactory = legChannelFactory {
                do {
                    let channel = try legFactory(.relay, credentials)
                    legContext.channel = channel
                    attachCandidateLegCallbacks(
                        channel: channel,
                        legContext: legContext,
                        credentials: credentials,
                        isAutoReconnect: isAutoReconnect
                    )
                    channel.start()
                } catch {
                    failCandidateLeg(
                        error: error,
                        legContext: legContext,
                        credentials: credentials,
                        isAutoReconnect: isAutoReconnect
                    )
                }
                return
            }

            let roomIdentifier: String
            do {
                roomIdentifier = try PairingCrypto.deriveRelayRoomIdentifier(from: credentials.secretKey)
            } catch {
                failCandidateLeg(
                    error: error,
                    legContext: legContext,
                    credentials: credentials,
                    isAutoReconnect: isAutoReconnect
                )
                return
            }
            let bridge: PhoneRelayBridging
            if let relayBridgeFactory = relayBridgeFactory {
                bridge = relayBridgeFactory(
                    relayConfig,
                    roomIdentifier,
                    min(10.0, timeoutSeconds),
                    max(12.0, timeoutSeconds)
                )
            } else {
                bridge = PhoneRelayBridge(
                    relayConfiguration: relayConfig,
                    roomIdentifier: roomIdentifier,
                    webSocketConnector: relayWebSocketConnector,
                    handshakeTimeoutSeconds: min(10.0, timeoutSeconds),
                    pairedWaitTimeoutSeconds: max(12.0, timeoutSeconds)
                )
            }
            legContext.relayBridge = bridge
            registerRelayBridge(bridge, attemptIdentifier: attemptIdentifier)

            bridge.onPhaseChange = { [weak self, weak legContext] phase in
                Task { @MainActor [weak self, weak legContext] in
                    guard let self = self,
                          let legContext = legContext,
                          !legContext.isCancelled,
                          !legContext.isAuthenticated,
                          !legContext.hasResolvedTerminalFailure,
                          self.racePlanner.currentAttemptIdentifier == attemptIdentifier else {
                        return
                    }
                    switch phase {
                    case .waitingForMac:
                        self.advanceDiagnostic(path: .relay, to: .waitingForMac)
                    case .paired:
                        legContext.isRelayPaired = true
                        self.advanceDiagnostic(path: .relay, to: .authenticating)
                    }
                }
            }

            bridge.start(
                onBridgeFailure: { [weak self, weak legContext, weak bridge] (bridgeError: Error) in
                    Task { @MainActor [weak self, weak legContext, weak bridge] in
                        guard let self = self else { return }
                        if let relayError = bridgeError as? RelayConnectionError {
                            self.lastRelayConnectionError = relayError
                        }
                        if let legContext = legContext,
                           !legContext.isAuthenticated,
                           !legContext.isCancelled,
                           !legContext.hasResolvedTerminalFailure,
                           self.racePlanner.currentAttemptIdentifier == attemptIdentifier {
                            self.failCandidateLeg(
                                error: bridgeError,
                                legContext: legContext,
                                credentials: credentials,
                                isAutoReconnect: isAutoReconnect
                            )
                        } else if let bridge = bridge, self.activeRelayBridge === bridge {
                            // 已晋升为活跃中继会话期间桥接断开：保留底层 RelayConnectionError，触发活跃通道关闭重连。
                            self.activeChannel?.close()
                        }
                    }
                },
                completion: { [weak self, weak legContext, weak bridge] (startResult: Result<UInt16, Error>) in
                    Task { @MainActor [weak self, weak legContext, weak bridge] in
                        guard let self = self,
                              let legContext = legContext,
                              !legContext.isCancelled,
                              !legContext.hasResolvedTerminalFailure,
                              self.racePlanner.currentAttemptIdentifier == attemptIdentifier else {
                            bridge?.stop()
                            return
                        }
                        switch startResult {
                        case .failure(let startError):
                            self.failCandidateLeg(
                                error: startError,
                                legContext: legContext,
                                credentials: credentials,
                                isAutoReconnect: isAutoReconnect
                            )
                        case .success(let localLoopbackPort):
                            do {
                                let channel: ClientSessionTransportChannel
                                if let legFactory = self.legChannelFactory {
                                    channel = try legFactory(.relay, credentials)
                                } else {
                                    guard let nwPort = NWEndpoint.Port(rawValue: localLoopbackPort) else {
                                        throw TransportError.invalidPort(localLoopbackPort)
                                    }
                                    let parameters = try NetworkParametersBuilder.makeParameters(
                                        enableTLS: true,
                                        masterSecret: credentials.secretKey
                                    )
                                    let connection = NWConnection(
                                        host: .ipv4(.loopback),
                                        port: nwPort,
                                        using: parameters
                                    )
                                    channel = FairMessageTransportChannel(wrapping: NWConnectionTransportChannel(connection: connection))
                                }
                                legContext.channel = channel
                                self.attachCandidateLegCallbacks(
                                    channel: channel,
                                    legContext: legContext,
                                    credentials: credentials,
                                    isAutoReconnect: isAutoReconnect
                                )
                                channel.start()
                            } catch {
                                self.failCandidateLeg(
                                    error: error,
                                    legContext: legContext,
                                    credentials: credentials,
                                    isAutoReconnect: isAutoReconnect
                                )
                            }
                        }
                    }
                }
            )
        }
    }

    internal func protocolVersionMemoryIdentifier(for credentials: PairingCredentials) -> String {
        SHA256.hash(data: credentials.secretKey)
            .prefix(8)
            .map { String(format: "%02x", $0) }
            .joined()
    }

    internal func outboundProtocolVersion(for credentials: PairingCredentials) -> UInt16 {
        let macIdentifier = protocolVersionMemoryIdentifier(for: credentials)
        return min(
            ProtocolConstants.protocolVersion,
            maximumProtocolVersionByMacIdentifier[macIdentifier] ?? ProtocolConstants.protocolVersion
        )
    }

    private func fallbackProtocolVersion(
        rejection: AuthenticationResultPayload,
        credentials: PairingCredentials
    ) -> UInt16? {
        guard let serverVersion = ConnectionErrorFormatter.serverProtocolVersion(ofVersionRejection: rejection),
              serverVersion >= ProtocolConstants.minimumSupportedProtocolVersion,
              serverVersion < outboundProtocolVersion(for: credentials) else { return nil }
        return serverVersion
    }

    internal func retryWithLowerProtocolIfNeeded(
        rejection: AuthenticationResultPayload,
        credentials: PairingCredentials,
        isAutoReconnect: Bool
    ) -> Bool {
        guard let fallbackVersion = fallbackProtocolVersion(
            rejection: rejection,
            credentials: credentials
        ) else { return false }
        maximumProtocolVersionByMacIdentifier[protocolVersionMemoryIdentifier(for: credentials)] = fallbackVersion
        connectDirect(
            credentials: credentials,
            initialViewport: pendingViewport,
            isAutoReconnect: isAutoReconnect
        )
        return true
    }

    internal func prepareLowerProtocolFallbackForUSBIfNeeded(
        rejection: AuthenticationResultPayload,
        credentials: PairingCredentials
    ) -> Bool {
        guard let fallbackVersion = fallbackProtocolVersion(
            rejection: rejection,
            credentials: credentials
        ) else { return false }
        maximumProtocolVersionByMacIdentifier[protocolVersionMemoryIdentifier(for: credentials)] = fallbackVersion
        closeActiveChannelOnly()
        lastConnectionError = nil
        if let port = usbListenerPort {
            connectionState = .listeningUSB(port)
        }
        return true
    }

    private func attachCandidateLegCallbacks(
        channel: ClientSessionTransportChannel,
        legContext: CandidateLegContext,
        credentials: PairingCredentials,
        isAutoReconnect: Bool
    ) {
        let attemptIdentifier = legContext.attemptIdentifier
        let leg = legContext.leg
        let isTLS = legContext.isTLS
        let secretKey = credentials.secretKey
        let channelAttemptState = ChannelAttemptState(hasReachedReady: false)
        legContext.attemptState = channelAttemptState
        let protocolVersion = outboundProtocolVersion(for: credentials)
        let initialDisplaySourceTarget = initialDisplaySource(
            secretKey: secretKey,
            protocolVersion: protocolVersion
        )
        channelAttemptState.initialDisplaySourceTarget = initialDisplaySourceTarget

        channel.onReady = { [weak self, weak channel, weak legContext] in
            Task { @MainActor [weak self, weak channel, weak legContext] in
                guard let self = self,
                      let channel = channel,
                      let legContext = legContext,
                      !legContext.isCancelled,
                      !legContext.hasResolvedTerminalFailure,
                      self.racePlanner.currentAttemptIdentifier == attemptIdentifier else {
                    return
                }
                legContext.hasReachedReady = true
                channelAttemptState.hasReachedReady = true
                if leg == .lan || legContext.relayBridge == nil || legContext.isRelayPaired {
                    self.advanceDiagnostic(path: leg.sessionConnectionPath, to: .authenticating)
                }
                let hello = self.buildHelloPayload(protocolVersion: protocolVersion)
                channelAttemptState.helloViewport = hello.viewport
                channel.send(.hello(hello))
            }
        }

        channel.onWaiting = { [weak self, weak legContext] nwError in
            Task { @MainActor [weak self, weak legContext] in
                guard let self = self,
                      let legContext = legContext,
                      !legContext.isCancelled,
                      !legContext.isAuthenticated,
                      !legContext.hasResolvedTerminalFailure,
                      self.racePlanner.currentAttemptIdentifier == attemptIdentifier else {
                    return
                }
                let effectiveError: Error = (legContext.relayBridge?.terminalErrorSnapshot as? RelayConnectionError) ?? nwError
                self.failCandidateLeg(
                    error: effectiveError,
                    legContext: legContext,
                    credentials: credentials,
                    isAutoReconnect: isAutoReconnect
                )
            }
        }

        channel.onMessage = { [weak self, weak channel, weak legContext] message in
            guard let self = self, let channel = channel else { return }
            switch message {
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
                    Task { @MainActor [weak self, weak legContext] in
                        guard let self = self,
                              let legContext = legContext,
                              !legContext.isCancelled,
                              !legContext.hasResolvedTerminalFailure,
                              self.racePlanner.currentAttemptIdentifier == attemptIdentifier else {
                            return
                        }
                        legContext.hasReachedReady = true
                        channelAttemptState.hasReachedReady = true
                        legContext.serverNonce = sNonce
                        legContext.clientNonce = cNonce
                    }
                    channel.send(authenticationResponse)
                } catch {
                    Task { @MainActor [weak self, weak legContext] in
                        guard let self = self,
                              let legContext = legContext,
                              !legContext.isCancelled,
                              !legContext.hasResolvedTerminalFailure,
                              self.racePlanner.currentAttemptIdentifier == attemptIdentifier else {
                            return
                        }
                        self.failCandidateLeg(
                            error: error,
                            legContext: legContext,
                            credentials: credentials,
                            isAutoReconnect: isAutoReconnect
                        )
                    }
                }

            case .authenticationResult(let result):
                Task { @MainActor [weak self, weak channel, weak legContext] in
                    guard let self = self,
                          let channel = channel,
                          let legContext = legContext,
                          !legContext.isCancelled,
                          !legContext.hasResolvedTerminalFailure,
                          self.racePlanner.currentAttemptIdentifier == attemptIdentifier else {
                        return
                    }
                    legContext.hasReachedReady = true
                    channelAttemptState.hasReachedReady = true

                    guard result.isAuthenticated else {
                        if self.retryWithLowerProtocolIfNeeded(
                            rejection: result,
                            credentials: credentials,
                            isAutoReconnect: isAutoReconnect
                        ) {
                            return
                        }
                        let message = result.localizedRejectionText
                        self.failCandidateLegWithRecord(
                            ConnectionRaceFailureRecord(
                                leg: leg,
                                message: message,
                                retryPolicy: .manualOnly,
                                isAuthenticationOrProtocolRejection: true
                            ),
                            legContext: legContext,
                            credentials: credentials,
                            isAutoReconnect: isAutoReconnect
                        )
                        return
                    }

                    let okServer = (try? PairingCrypto.verifyServerHMAC(
                        result.serverHMAC,
                        masterSecret: secretKey,
                        serverNonce: legContext.serverNonce,
                        clientNonce: legContext.clientNonce
                    )) ?? false

                    guard okServer else {
                        let message = ConnectionErrorFormatter.localizedText(
                            PairingSecurityError.serverAuthenticationFailed,
                            isTLS: isTLS,
                            duringAuthentication: true,
                            hasReachedReady: true,
                            wasAuthenticated: false
                        )
                        self.failCandidateLegWithRecord(
                            ConnectionRaceFailureRecord(
                                leg: leg,
                                message: message,
                                retryPolicy: .manualOnly,
                                isAuthenticationOrProtocolRejection: true
                            ),
                            legContext: legContext,
                            credentials: credentials,
                            isAutoReconnect: isAutoReconnect
                        )
                        return
                    }

                    legContext.isAuthenticated = true
                    channelAttemptState.isAuthenticated = true
                    self.clearLastKnownMacState(afterAuthenticationWith: credentials)
                    self.advanceDiagnostic(path: leg.sessionConnectionPath, to: .waitingForFirstFrame)
                    let winActions = self.racePlanner.handleLegAuthenticated(
                        attemptIdentifier: attemptIdentifier,
                        leg: leg
                    )
                    self.processRaceActions(
                        winActions,
                        credentials: credentials,
                        isAutoReconnect: isAutoReconnect
                    )
                    if self.activeChannel === channel {
                        self.activeSessionSupportsAtomicClipboardPaste = self.outboundProtocolVersion(
                            for: credentials
                        ) >= ProtocolConstants.atomicClipboardPasteMinimumProtocolVersion
                        self.activeSessionSupportsAudio = self.outboundProtocolVersion(
                            for: credentials
                        ) >= ProtocolConstants.audioMinimumProtocolVersion
                        self.activeSessionSupportsFiles = self.outboundProtocolVersion(
                            for: credentials
                        ) >= ProtocolConstants.fileTransferMinimumProtocolVersion
                        self.configureAudioAfterAuthentication(path: leg.sessionConnectionPath)
                        self.configureFilesAfterAuthentication(path: leg.sessionConnectionPath)
                        self.configureDisplaySourcesAfterAuthentication(
                            protocolVersion: protocolVersion,
                            initialTarget: initialDisplaySourceTarget,
                            on: channel
                        )
                        self.sendPendingViewportAfterAuthenticationIfNeeded(
                            on: channel,
                            helloViewport: channelAttemptState.helloViewport
                        )
                        self.drainHeldMessagesOnReceiveQueue(
                            attemptState: channelAttemptState,
                            channel: channel
                        ) { [weak self, weak channel] buffered in
                            guard let self, let channel else { return }
                            self.handleIncomingMessage(
                                buffered,
                                on: channel,
                                attemptState: channelAttemptState,
                                protocolVersion: protocolVersion,
                                initialDisplaySourceTarget: initialDisplaySourceTarget,
                                secretKey: secretKey,
                                saveOnSuccess: nil,
                                isDirectOutbound: true,
                                isTLS: isTLS,
                                isAutoReconnect: isAutoReconnect
                            )
                        }
                    } else {
                        channelAttemptState.promotionGate.rejectAndClear()
                    }
                }

            default:
                switch channelAttemptState.promotionGate.enqueueIfPending(message) {
                case .deliverImmediately:
                    self.handleIncomingMessage(
                        message,
                        on: channel,
                        attemptState: channelAttemptState,
                        protocolVersion: protocolVersion,
                        initialDisplaySourceTarget: initialDisplaySourceTarget,
                        secretKey: secretKey,
                        saveOnSuccess: nil,
                        isDirectOutbound: true,
                        isTLS: isTLS,
                        isAutoReconnect: isAutoReconnect
                    )
                case .enqueued, .rejected:
                    break
                }
            }
        }

        channel.onDisconnect = { [weak self, weak channel, weak legContext] error in
            Task { @MainActor [weak self, weak channel, weak legContext] in
                guard let self = self, let channel = channel else { return }

                // 1. 尚在竞速认证阶段断开：将失败汇报给 racePlanner（若另一路仍在连接或需立即切中继，由 planner 决策）。
                if let legContext = legContext,
                   !legContext.isAuthenticated {
                    guard !legContext.isCancelled,
                          !legContext.hasResolvedTerminalFailure,
                          self.racePlanner.currentAttemptIdentifier == attemptIdentifier else {
                        return
                    }
                    let effectiveError: Error
                    if let relayErr = legContext.relayBridge?.terminalErrorSnapshot as? RelayConnectionError {
                        effectiveError = relayErr
                    } else {
                        effectiveError = error ?? TransportError.connectionClosed
                    }
                    self.failCandidateLeg(
                        error: effectiveError,
                        legContext: legContext,
                        credentials: credentials,
                        isAutoReconnect: isAutoReconnect
                    )
                    return
                }

                // 2. 已晋升为活跃会话后意外断开：触发自动重连或退避策略。
                guard !channelAttemptState.hasResolvedTerminalFailure,
                      self.activeChannel === channel else {
                    return
                }
                channelAttemptState.hasResolvedTerminalFailure = true
                if channelAttemptState.sessionTakenOverReceived.withLock({ $0 }) {
                    // The Mac said another device took over before it closed: no reconnect.
                    self.applySessionTakenOver(on: channel)
                    return
                }

                let relayTerminalError = self.activeRelayBridge?.terminalErrorSnapshot as? RelayConnectionError
                if let relayTerminalError {
                    self.lastRelayConnectionError = relayTerminalError
                }
                let activeFailureReason = ConnectionErrorFormatter.localizedText(
                    relayTerminalError ?? error ?? TransportError.connectionClosed,
                    isTLS: isTLS,
                    duringAuthentication: false,
                    hasReachedReady: true,
                    wasAuthenticated: true
                )
                self.recordDiagnosticFailure(
                    path: leg.sessionConnectionPath,
                    reason: relayTerminalError?.localizedText ?? activeFailureReason
                )
                self.cancelAuthenticationTimeout()
                self.recordDisplaySourceDisconnectBeforeConfirmationIfNeeded(reason: activeFailureReason)
                self.closeActiveChannelOnly()

                if self.isUserInitiatedDisconnect {
                    self.connectionState = .disconnected
                    return
                }

                if let relayTerminalError {
                    let policy = ConnectionFailureRetryPolicy.fromRelayError(relayTerminalError)
                    if policy != .standard {
                        self.handleDirectConnectionFailure(
                            message: relayTerminalError.localizedText,
                            canRetry: self.lastRetryTarget != nil,
                            isAutoReconnect: true,
                            retryPolicy: policy
                        )
                        return
                    }
                }

                let reason = activeFailureReason
                self.scheduleAutoReconnectIfPossible(reason: reason)
            }
        }
    }

    private func failCandidateLeg(
        error: Error,
        legContext: CandidateLegContext,
        credentials: PairingCredentials,
        isAutoReconnect: Bool
    ) {
        let resolvedError: Error
        if let relayError = error as? RelayConnectionError {
            resolvedError = relayError
            lastRelayConnectionError = relayError
        } else if let bridgeRelayError = legContext.relayBridge?.terminalErrorSnapshot as? RelayConnectionError {
            resolvedError = bridgeRelayError
            lastRelayConnectionError = bridgeRelayError
        } else {
            resolvedError = error
        }

        let retryPolicy: ConnectionFailureRetryPolicy
        let isAuthOrProtocolRejection: Bool
        if let relayError = resolvedError as? RelayConnectionError {
            retryPolicy = ConnectionFailureRetryPolicy.fromRelayError(relayError)
            isAuthOrProtocolRejection = false
        } else if let secError = resolvedError as? PairingSecurityError {
            switch secError {
            case .authenticationFailed, .serverAuthenticationFailed, .protocolVersionMismatch:
                retryPolicy = .manualOnly
                isAuthOrProtocolRejection = true
            default:
                retryPolicy = .standard
                isAuthOrProtocolRejection = false
            }
        } else {
            retryPolicy = .standard
            isAuthOrProtocolRejection = false
        }

        let formattedMessage = ConnectionErrorFormatter.localizedText(
            resolvedError,
            isTLS: legContext.isTLS,
            duringAuthentication: true,
            hasReachedReady: legContext.hasReachedReady,
            wasAuthenticated: false
        )

        failCandidateLegWithRecord(
            ConnectionRaceFailureRecord(
                leg: legContext.leg,
                message: formattedMessage,
                retryPolicy: retryPolicy,
                isAuthenticationOrProtocolRejection: isAuthOrProtocolRejection
            ),
            legContext: legContext,
            credentials: credentials,
            isAutoReconnect: isAutoReconnect
        )
    }

    private func failCandidateLegWithRecord(
        _ failureRecord: ConnectionRaceFailureRecord,
        legContext: CandidateLegContext,
        credentials: PairingCredentials,
        isAutoReconnect: Bool
    ) {
        guard !legContext.isCancelled,
              !legContext.hasResolvedTerminalFailure,
              racePlanner.currentAttemptIdentifier == legContext.attemptIdentifier else {
            return
        }
        legContext.hasResolvedTerminalFailure = true
        recordDiagnosticFailure(path: legContext.leg.sessionConnectionPath, reason: failureRecord.message)
        _ = candidateLegs.removeValue(forKey: legContext.leg)
        let bridge = legContext.relayBridge
        legContext.cancelAndCleanup()
        forgetRelayBridge(bridge)
        isRelayLegInFlight = (candidateLegs[.relay] != nil)

        let nextActions = racePlanner.handleLegFailed(
            attemptIdentifier: legContext.attemptIdentifier,
            failure: failureRecord
        )
        processRaceActions(
            nextActions,
            credentials: credentials,
            isAutoReconnect: isAutoReconnect
        )
    }

    public func retryLastDirectConnection() {
        guard let target = lastRetryTarget else { return }
        sessionTakeover = nil
        switch target {
        case .credentials(let credentials):
            connectDirect(credentials: credentials, isAutoReconnect: false)
        case .bonjour(let endpoint, let serviceName, let secretKey, let useTLS):
            connectToBonjourEndpoint(
                endpoint,
                serviceName: serviceName,
                secretKey: secretKey,
                useTLS: useTLS
            )
        }
    }

    internal func cancelAuthenticationTimeout() {
        authenticationTimeoutTask?.cancel()
        authenticationTimeoutTask = nil
    }

    internal func closeActiveChannelOnly() {
        isCurrentNetworkAttemptAutomatic = nil
        activeSessionSupportsAtomicClipboardPaste = false
        activeSessionSupportsAudio = false
        activeSessionSupportsFiles = false
        activeSessionSupportsDisplaySources = false
        availablePhysicalDisplays = []
        currentDisplaySourceTarget = .virtualDisplay
        isDisplaySourceSwitching = false
        displaySourceSelectionRequestIdentifier = nil
        displaySourceSelectionTarget = nil
        awaitingDisplaySourceChangeID = nil
        lastHandledDisplaySourceChangeID = 0
        pendingDisplaySourceConfirmation = nil
        pendingDisplaySourceConfiguration = nil
        deferredDisplayConfigurationTask?.cancel()
        deferredDisplayConfigurationTask = nil
        initialDisplaySourceTargetForActiveSession = nil
        hasPresentedPhysicalDisplayDisconnectNotice = false
        fileTransferController.interruptActiveTransfers(reason: String(localized: "连接断开导致传输中断"))
        audioPlaybackController.resetForNewSession()
        macAudioStatistics = MacAudioPlaybackStatistics()
        pendingClipboardPasteSequence = nil
        clipboardPasteTimeoutTask?.cancel()
        clipboardPasteTimeoutTask = nil
        stopSessionTimers()
        unlockResponseTimeoutTask?.cancel()
        unlockResponseTimeoutTask = nil
        networkTransitionLivenessTask?.cancel()
        networkTransitionLivenessTask = nil
        let oldChannel = activeChannel
        activeChannel = nil
        let oldRelayBridge = activeRelayBridge
        activeRelayBridge = nil
        activeConnectionPath = nil
        hasMeasuredRTT = false
        latestRTTMilliseconds = 0
        liveFramesPerSecond = 0
        liveReceiveBitrateMbps = 0
        statsLock.lock()
        receivedVideoBitrateMeter = ReceivedVideoBitrateMeter()
        diagnosticFrameAttempts.removeAll(keepingCapacity: true)
        statsLock.unlock()
        isCurrentChannelAuthenticated = false
        if var secret = activeSessionSecretKey {
            SecureZeroing.wipe(&secret)
        }
        activeSessionSecretKey = nil
        SecureZeroing.wipe(&serverNonce)
        SecureZeroing.wipe(&clientNonce)
        macStatus = nil
        isAccessibilityBannerDismissed = false
        isUnlockingMac = false
        latestUnlockFeedback = nil
        windowActionNotice = nil
        usbAutoSelectionNoticeText = nil
        lastViewOnlyTouchNoticeUptime = nil
        oldChannel?.close()
        oldRelayBridge?.stop()
        forgetRelayBridge(oldRelayBridge)
        stopAllRegisteredRelayBridges()
        replaceDecoder()
        isPointerDragging = false
        hasPendingPointerMove = false
        pendingPointerModifiers = []
    }

    internal func handleDirectConnectionFailure(
        error: Error,
        isTLS: Bool,
        duringAuthentication: Bool,
        hasReachedReady: Bool,
        wasAuthenticated: Bool,
        isAutoReconnect: Bool,
        connectionPath: SessionConnectionPath? = nil
    ) {
        let retryPolicy: ConnectionFailureRetryPolicy
        if let relayError = error as? RelayConnectionError {
            lastRelayConnectionError = relayError
            retryPolicy = ConnectionFailureRetryPolicy.fromRelayError(relayError)
        } else if let secError = error as? PairingSecurityError {
            switch secError {
            case .authenticationFailed, .serverAuthenticationFailed, .protocolVersionMismatch:
                retryPolicy = .manualOnly
            default:
                retryPolicy = .standard
            }
        } else {
            retryPolicy = .standard
        }
        let message = ConnectionErrorFormatter.localizedText(
            error,
            isTLS: isTLS,
            duringAuthentication: duringAuthentication,
            hasReachedReady: hasReachedReady,
            wasAuthenticated: wasAuthenticated
        )
        handleDirectConnectionFailure(
            message: message,
            canRetry: lastRetryTarget != nil,
            isAutoReconnect: isAutoReconnect,
            retryPolicy: retryPolicy,
            connectionPath: connectionPath
        )
    }

    private func shouldUseLastKnownMacState(
        forFailureMessage message: String,
        retryPolicy: ConnectionFailureRetryPolicy,
        path: SessionConnectionPath
    ) -> Bool {
        guard lastKnownMacState != nil else { return false }
        switch path {
        case .relay:
            return message == RelayConnectionError.macOffline.localizedText
        case .lan:
            return retryPolicy != .manualOnly
        case .usb:
            return false
        }
    }

    internal func handleDirectConnectionFailure(
        message: String,
        canRetry: Bool,
        isAutoReconnect: Bool,
        retryPolicy: ConnectionFailureRetryPolicy = .standard,
        connectionPath: SessionConnectionPath? = nil
    ) {
        guard !isPhoneNetworkUnavailable else {
            presentPhoneNetworkUnavailable()
            return
        }
        let diagnosticPath = connectionPath ?? connectionDiagnosticsSnapshot.displayPath ?? .lan
        presentDiagnosticFailure(path: diagnosticPath, reason: message)
        cancelAuthenticationTimeout()
        cancelActiveRaceAndCandidateLegs(invalidateAttempt: false)
        let wasSilentBackoff = isSilentBackoffAttemptInFlight
        isSilentBackoffAttemptInFlight = false
        lastFailureRetryPolicy = retryPolicy
        recordDisplaySourceDisconnectBeforeConfirmationIfNeeded(reason: message)
        closeActiveChannelOnly()

        if retryPolicy == .standard
            && isAutoReconnect
            && !isUserInitiatedDisconnect
            && !isLANBackoffReconnectActive
            && liveSessionReconnectAttempts < Self.maxLiveSessionReconnectAttempts {
            scheduleAutoReconnectIfPossible(reason: message)
            return
        }

        let visibleMessage = shouldUseLastKnownMacState(
            forFailureMessage: message,
            retryPolicy: retryPolicy,
            path: diagnosticPath
        ) ? lastKnownMacState?.displayText ?? message : message
        lastConnectionError = DirectConnectionFailure(message: visibleMessage, canRetry: canRetry)

        let directCreds = recentDirectConnectCredentials
        let shouldUsePersistentBackoff = retryPolicy == .exponentialBackoff
            || (retryPolicy != .manualOnly && isAutoReconnect)
        let shouldContinueLANBackoff = shouldUsePersistentBackoff
            && !isUserInitiatedDisconnect
            && directCreds != nil

        if shouldContinueLANBackoff {
            isLANBackoffReconnectActive = true
        } else {
            liveSessionReconnectAttempts = 0
            lanBackoffAttemptCount = 0
            isLANBackoffReconnectActive = false
        }

        // 先退出 .connecting / .reconnecting 状态，确保回退到 USB 监听时能立刻更新为 .listeningUSB；
        // 静默退避探测在已处于 .listeningUSB 时失败则保持原状态，避免界面闪烁。
        if !wasSilentBackoff || !connectionState.isListeningUSB {
            connectionState = .failed(visibleMessage)
        }

        var fellBackToUSB = false
        if hostStore.isUSBAutoListenEnabled && !forceRelayMode {
            if let current = activeCredentials, current.usbAvailable {
                // 非回环地址带 usb=1（如 serve --lan --usb）直连失败或超时后，先持久化密钥再自动回退到 USB 监听。
                hostStore.upsert(from: current)
                isFallbackToUSBFromDirectConnect = (directCreds != nil)
                startUSBAutoListener(
                    port: current.usbPort,
                    secretKey: current.secretKey,
                    preserveConnectionError: true
                )
                fellBackToUSB = true
            } else if let savedCreds = hostStore.mostRecentCredentials {
                // 已开启 USB 自动连接且已有保存密钥时，直连失败后自动回退到 USB 监听，避免卡在纯报错页。
                isFallbackToUSBFromDirectConnect = (directCreds != nil)
                startUSBAutoListener(
                    port: savedCreds.usbPort,
                    secretKey: savedCreds.secretKey,
                    preserveConnectionError: true
                )
                fellBackToUSB = true
            } else if let existingPort = usbListenerPort, let existingSecret = usbListenerSecretKey {
                // 发起直连前本就处于 USB 监听时，失败后回到原有 USB 监听并保留错误原因。
                isFallbackToUSBFromDirectConnect = (directCreds != nil)
                startUSBAutoListener(
                    port: existingPort,
                    secretKey: existingSecret,
                    preserveConnectionError: true
                )
                fellBackToUSB = true
            }
        }
        if !fellBackToUSB {
            isFallbackToUSBFromDirectConnect = false
        }
        if retryPolicy == .manualOnly || (!shouldContinueLANBackoff && !fellBackToUSB) {
            setPictureInPictureDisplayableContent(false, stopReason: .reconnectFailed)
        }

        if shouldContinueLANBackoff, let creds = directCreds, !shouldSuspendSessionInBackground {
            scheduleLANBackoffReconnect(credentials: creds)
        }
    }

    internal func bindAndStartClientHandshake(
        on channel: ClientSessionTransportChannel,
        secretKey: Data,
        saveOnSuccess: PairingCredentials?,
        isAlreadyReady: Bool = false,
        isDirectOutbound: Bool,
        isTLS: Bool,
        isAutoReconnect: Bool,
        connectionPath: SessionConnectionPath,
        protocolVersionOverride: UInt16? = nil,
        skipHelloAndStart: Bool = false,
        pendingChallenge: AuthenticationChallengePayload? = nil,
        usbAutoCandidate: MacKeyHintCandidate? = nil,
        usbAutoUsedKeyHint: Bool = false,
        usbAutoCandidatesSnapshot: [MacKeyHintCandidate] = []
    ) {
        let attemptState = ChannelAttemptState(hasReachedReady: isAlreadyReady)
        attemptState.usbAutoCandidate = usbAutoCandidate
        attemptState.usbAutoUsedKeyHint = usbAutoUsedKeyHint
        attemptState.usbAutoCandidatesSnapshot = usbAutoCandidatesSnapshot
        self.activeChannel = channel
        self.isCurrentChannelAuthenticated = false
        self.activeSessionSecretKey = secretKey
        self.serverNonce = Data()
        self.clientNonce = Data()
        self.macStatus = nil
        self.isAccessibilityBannerDismissed = false
        self.isUnlockingMac = false
        self.latestUnlockFeedback = nil

        if isDirectOutbound {
            cancelAuthenticationTimeout()
            let timeoutNs = UInt64(max(0.1, directConnectTimeoutSeconds) * 1_000_000_000)
            authenticationTimeoutTask = Task { @MainActor [weak self, weak channel] in
                try? await Task.sleep(nanoseconds: timeoutNs)
                guard !Task.isCancelled,
                      let self = self,
                      let channel = channel,
                      self.activeChannel === channel,
                      !attemptState.isAuthenticated,
                      !attemptState.hasResolvedTerminalFailure else {
                    return
                }
                attemptState.hasResolvedTerminalFailure = true
                self.handleDirectConnectionFailure(
                    error: TransportError.connectionTimedOut,
                    isTLS: isTLS,
                    duringAuthentication: true,
                    hasReachedReady: attemptState.hasReachedReady,
                    wasAuthenticated: false,
                    isAutoReconnect: isAutoReconnect
                )
            }

            channel.onWaiting = { [weak self, weak channel] nwError in
                Task { @MainActor [weak self, weak channel] in
                    guard let self = self,
                          let channel = channel,
                          self.activeChannel === channel,
                          !attemptState.isAuthenticated,
                          !attemptState.hasResolvedTerminalFailure else {
                        return
                    }
                    attemptState.hasResolvedTerminalFailure = true
                    self.handleDirectConnectionFailure(
                        error: nwError,
                        isTLS: isTLS,
                        duringAuthentication: true,
                        hasReachedReady: attemptState.hasReachedReady,
                        wasAuthenticated: false,
                        isAutoReconnect: isAutoReconnect
                    )
                }
            }
        }

        let protocolVersion = protocolVersionOverride ?? activeCredentials.map {
            outboundProtocolVersion(for: $0)
        } ?? ProtocolConstants.protocolVersion
        let initialDisplaySourceTarget = initialDisplaySource(
            secretKey: secretKey,
            protocolVersion: protocolVersion
        )
        attemptState.initialDisplaySourceTarget = initialDisplaySourceTarget

        let sendHello: () -> Void = { [weak self, weak channel] in
            Task { @MainActor [weak self, weak channel] in
                guard let self = self,
                      let channel = channel,
                      self.activeChannel === channel,
                      !attemptState.hasResolvedTerminalFailure else {
                    return
                }
                attemptState.hasReachedReady = true
                self.advanceDiagnostic(path: connectionPath, to: .authenticating)
                let hello = self.buildHelloPayload(protocolVersion: protocolVersion)
                attemptState.helloViewport = hello.viewport
                channel.send(.hello(hello))
            }
        }

        channel.onReady = {
            if !skipHelloAndStart {
                sendHello()
            }
        }
        if isAlreadyReady && !skipHelloAndStart {
            sendHello()
        }

        channel.onMessage = { [weak self, weak channel] message in
            guard let self = self, let channel = channel else { return }
            switch message {
            case .authenticationChallenge, .authenticationResult:
                break
            default:
                // 与竞速候选链路同一规则：认证结果在主线程核对服务端 HMAC 之前，其余消息（含视频）只按到达顺序暂存，
                // 认证成功后由 handleIncomingMessage 排空，被拒或通道失效时整批丢弃。
                guard attemptState.promotionGate.enqueueIfPending(message) == .deliverImmediately else { return }
            }
            self.handleIncomingMessage(
                message,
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

        channel.onDisconnect = { [weak self, weak channel] error in
            Task { @MainActor [weak self, weak channel] in
                guard let self = self,
                      let channel = channel else { return }
                // 同一通道一旦由超时 / waiting / failed / 认证拒绝确定了失败原因，后续断开回调不再改写原因。
                guard !attemptState.hasResolvedTerminalFailure else { return }
                guard self.activeChannel === channel else { return }
                attemptState.hasResolvedTerminalFailure = true
                if attemptState.isAuthenticated, attemptState.sessionTakenOverReceived.withLock({ $0 }) {
                    // The Mac said another device took over before it closed: no reconnect.
                    self.applySessionTakenOver(on: channel)
                    return
                }

                let hasReachedReady = attemptState.hasReachedReady
                let wasAuthenticated = attemptState.isAuthenticated
                let wasUSB = self.activeConnectionWasUSB
                if wasAuthenticated {
                    let reason = ConnectionErrorFormatter.localizedText(
                        error ?? TransportError.connectionClosed,
                        isTLS: isTLS,
                        duringAuthentication: false,
                        hasReachedReady: hasReachedReady,
                        wasAuthenticated: true
                    )
                    self.recordDiagnosticFailure(path: connectionPath, reason: reason)
                    self.recordDisplaySourceDisconnectBeforeConfirmationIfNeeded(reason: reason)
                }
                self.cancelAuthenticationTimeout()
                self.closeActiveChannelOnly()

                if self.isUserInitiatedDisconnect {
                    self.connectionState = .disconnected
                    return
                }

                if !wasAuthenticated {
                    if isDirectOutbound {
                        self.handleDirectConnectionFailure(
                            error: error ?? TransportError.connectionClosed,
                            isTLS: isTLS,
                            duringAuthentication: true,
                            hasReachedReady: hasReachedReady,
                            wasAuthenticated: false,
                            isAutoReconnect: isAutoReconnect
                        )
                    } else if self.usbListener != nil, let port = self.usbListenerPort {
                        self.connectionState = .listeningUSB(port)
                    } else if self.hostStore.isUSBAutoListenEnabled {
                        self.startUSBAutoListener()
                    } else {
                        self.connectionState = .disconnected
                    }
                    if !isDirectOutbound, let creds = self.recentDirectConnectCredentials {
                        self.scheduleRelayAfterUSBGrace(
                            credentials: creds,
                            isAutoReconnect: true,
                            showConnectingState: true
                        )
                    }
                    return
                }

                // Live authenticated session disconnected unexpectedly
                if wasUSB {
                    if let relayCredentials = self.recentDirectConnectCredentials,
                       relayCredentials.relayConfiguration != nil,
                       let port = self.usbListenerPort {
                        self.connectionState = .listeningUSB(port)
                    }
                    if self.hostStore.isUSBAutoListenEnabled {
                        self.startUSBAutoListener(
                            port: self.usbListenerPort ?? ProtocolConstants.defaultUSBDevicePort,
                            preserveConnectionError: false
                        )
                    } else {
                        self.connectionState = .disconnected
                    }
                    if let creds = self.recentDirectConnectCredentials {
                        self.scheduleRelayAfterUSBGrace(
                            credentials: creds,
                            isAutoReconnect: true,
                            showConnectingState: true
                        )
                    }
                } else {
                    let reason = ConnectionErrorFormatter.localizedText(
                        error ?? TransportError.connectionClosed,
                        isTLS: isTLS,
                        duringAuthentication: false,
                        hasReachedReady: hasReachedReady,
                        wasAuthenticated: true
                    )
                    self.scheduleAutoReconnectIfPossible(reason: reason)
                }
            }
        }

        if let pendingChallenge {
            handleIncomingMessage(
                .authenticationChallenge(pendingChallenge),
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
        if !skipHelloAndStart {
            channel.start()
        }
    }

    /// 服务端 HMAC 已核对后在主线程调用：把暂存消息按到达顺序交给该通道投递实时消息的接收队列逐条处理，主线程不解码视频。
    /// 每条消息走与实时消息相同的 `handleIncomingMessage`：视频在接收队列上解码，其余消息由各自的分支切回主线程，
    /// 所以两类消息之间的先后关系与接收队列直接投递时一致。排空结束前新到的消息排在暂存消息之后（见 `AtomicChannelPromotionGate`）。
    internal func drainHeldMessagesOnReceiveQueue(
        attemptState: ChannelAttemptState,
        channel: MessageTransportChannel,
        deliver: @escaping (ProtocolMessage) -> Void
    ) {
        let gate = attemptState.promotionGate
        guard gate.beginDraining() else { return }
        let queue = (channel as? ClientSessionTransportChannel)?.messageDeliveryQueue
            ?? heldMessageDrainFallbackQueue
        gate.drainHeldMessages(on: queue, deliver: deliver)
    }

    internal func nextBackoffReconnectDelaySeconds(attemptIndex: Int) -> TimeInterval {
        guard !backoffReconnectIntervalsSeconds.isEmpty else { return 30.0 }
        let clampedIndex = min(max(0, attemptIndex), backoffReconnectIntervalsSeconds.count - 1)
        return backoffReconnectIntervalsSeconds[clampedIndex]
    }

    internal func setupLifecycleAndNetworkObservers() {
        screenLockObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.protectedDataWillBecomeUnavailableNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.localDisplaySourceDisconnectReason = .screenLocked
            }
        }
        backgroundObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didEnterBackgroundNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.handleDidEnterBackground()
            }
        }

        // 回到前台时停止小窗的请求可能被系统忽略：iOS 弹出「允许粘贴」时 App 还没有变为活跃，
        // 停止请求和 1 秒后的重试都会落空（2026-12-22 真机）。App 真正变为活跃时小窗仍在，就再停一次。
        becomeActiveObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, !self.isAppInBackground, self.pictureInPictureSession.isActive else { return }
                Self.sessionLogger.notice("pictureInPictureStillActiveWhenAppBecameActive")
                self.pictureInPictureSession.stop(reason: .returnedToApp)
            }
        }

        foregroundObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.willEnterForegroundNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self = self else { return }
                self.isAppInBackground = false
                self.didApplyLegacyBackgroundFlow = false
                self.resetPictureInPictureStartWait()
                if self.pictureInPictureSession.isActive {
                    // 从图标或多任务界面回到 App 与点击还原一样，只结束小窗，不进入旧后台流程。
                    self.pictureInPictureSession.stop(reason: .returnedToApp)
                }
                // 回到前台：恢复 USB 自动选 Mac 的轮换与提示（视为新的插线机会）。
                self.usbKeySelection.prepareForForeground()
                self.usbAutoHelloProtocolVersionCeiling = nil
                if self.connectionState.isConnected {
                    self.localDisplaySourceDisconnectReason = nil
                    self.startPointerDisplayLinkIfNeeded()
                }
                self.updateMacAudioRequestAndPlayback()
                self.syncLocalClipboardToMacIfNeeded(force: false)
                guard !self.connectionState.isConnected,
                      !self.connectionState.isConnecting,
                      !self.isConnectAttemptInFlight,
                      !self.isUserInitiatedDisconnect else {
                    return
                }
                if self.forceRelayMode {
                    guard let credentials = self.recentDirectConnectCredentials,
                          self.lastFailureRetryPolicy != .manualOnly else {
                        return
                    }
                    self.reconnectTask?.cancel()
                    self.reconnectTask = nil
                    self.usbRelayGraceTask?.cancel()
                    self.usbRelayGraceTask = nil
                    self.lanBackoffAttemptCount = 0
                    if self.usbListener != nil || self.cancellingUSBListener != nil {
                        self.stopUSBAutoListener()
                    }
                    self.connectDirect(
                        credentials: credentials,
                        isAutoReconnect: self.isLANBackoffReconnectActive,
                        showConnectingState: true
                    )
                    return
                }
                if case .listeningUSB(let port) = self.connectionState {
                    if self.hostStore.isUSBAutoListenEnabled {
                        let creds = self.activeCredentials ?? self.hostStore.mostRecentCredentials
                        self.startUSBAutoListener(
                            port: port,
                            secretKey: creds?.secretKey,
                            preserveConnectionError: true,
                            forceRestart: true
                        )
                    }
                    if self.lastFailureRetryPolicy != .manualOnly,
                       let directCreds = self.recentDirectConnectCredentials,
                       !self.isConnectAttemptInFlight {
                        self.reconnectTask?.cancel()
                        self.reconnectTask = nil
                        self.lanBackoffAttemptCount = 0
                        if directCreds.isLoopbackHost, directCreds.relayConfiguration != nil {
                            self.scheduleRelayAfterUSBGrace(
                                credentials: directCreds,
                                isAutoReconnect: self.isLANBackoffReconnectActive,
                                showConnectingState: true
                            )
                        } else {
                            self.connectDirect(
                                credentials: directCreds,
                                isAutoReconnect: self.isLANBackoffReconnectActive,
                                showConnectingState: true
                            )
                        }
                    }
                    return
                }
                if let rawCreds = self.activeCredentials ?? self.hostStore.mostRecentCredentials {
                    let creds = self.hydrateRelayConfigurationIfAvailable(for: rawCreds)
                    switch creds.resolveConnectionAction(isSimulator: self.isSimulatorEnvironment) {
                    case .listenUSB(let usbPort):
                        if self.hostStore.isUSBAutoListenEnabled {
                            self.startUSBAutoListener(
                                port: usbPort,
                                secretKey: creds.secretKey,
                                preserveConnectionError: false,
                                forceRestart: true
                            )
                        }
                        if creds.relayConfiguration != nil,
                           self.lastFailureRetryPolicy != .manualOnly,
                           !self.isConnectAttemptInFlight {
                            self.reconnectTask?.cancel()
                            self.reconnectTask = nil
                            self.lanBackoffAttemptCount = 0
                            if creds.isLoopbackHost {
                                self.scheduleRelayAfterUSBGrace(
                                    credentials: creds,
                                    isAutoReconnect: self.isLANBackoffReconnectActive,
                                    showConnectingState: true
                                )
                            } else {
                                self.connectDirect(
                                    credentials: creds,
                                    isAutoReconnect: self.isLANBackoffReconnectActive,
                                    showConnectingState: true
                                )
                            }
                        }
                    case .directConnect:
                        guard !self.isConnectAttemptInFlight,
                              self.lastFailureRetryPolicy != .manualOnly else { return }
                        switch self.connectionState {
                        case .reconnecting:
                            self.reconnectTask?.cancel()
                            self.reconnectTask = nil
                            self.connectDirect(credentials: creds, isAutoReconnect: true, showConnectingState: false)
                        case .disconnected, .failed:
                            self.reconnectTask?.cancel()
                            self.reconnectTask = nil
                            self.lanBackoffAttemptCount = 0
                            self.connectDirect(
                                credentials: creds,
                                isAutoReconnect: self.isLANBackoffReconnectActive,
                                showConnectingState: true
                            )
                        default:
                            break
                        }
                    }
                } else if self.hostStore.isUSBAutoListenEnabled {
                    self.startUSBAutoListener(forceRestart: true)
                }
            }
        }

        guard isNetworkPathMonitorEnabled else { return }
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            let snapshot = NetworkPathSnapshot(path: path)
            Task { @MainActor [weak self] in
                self?.handleNetworkPathUpdate(snapshot)
            }
        }
        monitor.start(queue: DispatchQueue(label: KoalaIdentifiers.queueLabel("pathmonitor")))
        self.pathMonitor = monitor
    }

    private func presentPhoneNetworkUnavailable() {
        guard !(activeConnectionWasUSB && activeChannel != nil) else { return }
        let networkCredentials = recentDirectConnectCredentials
        let prefersRelay = forceRelayMode
            || (networkCredentials?.isLoopbackHost == true && networkCredentials?.relayConfiguration != nil)
        let preferredNetworkPath: SessionConnectionPath? = prefersRelay ? .relay : nil
        let diagnosticPath = activeConnectionPath
            ?? preferredNetworkPath
            ?? connectionDiagnosticsSnapshot.displayPath
            ?? (effectiveRelayConfiguration != nil ? .relay : .lan)
        let shouldRecordDiagnostic = lastConnectionError?.message != Self.phoneNetworkUnavailableMessage

        reconnectTask?.cancel()
        reconnectTask = nil
        networkTransitionLivenessTask?.cancel()
        networkTransitionLivenessTask = nil
        cancelAuthenticationTimeout()
        isSilentBackoffAttemptInFlight = false
        cancelActiveRaceAndCandidateLegs(invalidateAttempt: true)
        localDisplaySourceDisconnectReason = .phoneNetworkUnavailable
        closeActiveChannelOnly()
        lastRelayConnectionError = nil

        if shouldRecordDiagnostic {
            beginDiagnosticAttempt(path: diagnosticPath)
            presentDiagnosticFailure(path: diagnosticPath, reason: String(localized: "手机网络不可用"))
        }
        lastConnectionError = DirectConnectionFailure(
            message: Self.phoneNetworkUnavailableMessage,
            canRetry: lastRetryTarget != nil
        )
        if !connectionState.isListeningUSB {
            connectionState = .failed(Self.phoneNetworkUnavailableMessage)
        }
    }

    internal func handleNetworkPathUpdate(
        _ snapshot: NetworkPathSnapshot,
        livenessProbeTimeoutSeconds: TimeInterval = 1.2
    ) {
        let previous = self.lastObservedPathSnapshot
        self.lastObservedPathSnapshot = snapshot
        let decision = snapshot.isNetworkUnavailable ? "unavailable" : "available"
        Self.networkLogger.log(
            "path status=\(String(describing: snapshot.status), privacy: .public) physical=\(snapshot.physicalInterfaceSignature, privacy: .public) other=\(snapshot.otherInterfaceSignature, privacy: .public) decision=\(decision, privacy: .public)"
        )
        if snapshot.isNetworkUnavailable {
            guard (previous == nil || previous != snapshot),
                  !shouldSuspendSessionInBackground,
                  !isUserInitiatedDisconnect else {
                return
            }
            if isCurrentNetworkAttemptAutomatic == false,
               isConnectAttemptInFlight || usbRelayGraceTask != nil {
                return
            }
            presentPhoneNetworkUnavailable()
            return
        }
        guard let previous = previous,
              previous != snapshot,
              !shouldSuspendSessionInBackground,
              !isUserInitiatedDisconnect else {
            return
        }

        // 1. 已建立会话期间发生网络接口切换（例如从家庭 Wi-Fi 走出门切到蜂窝数据，或从蜂窝切回 Wi-Fi）：
        //    立刻发送存活探测 ping；若旧套接字在探活窗口内无任何入站流量响应，主动拆掉僵死连接触发自动重连竞速（无缝切到中继或局域网）。
        if connectionState.isConnected {
            guard activeConnectionPath != .usb else { return }
            let interfaceChanged = (previous.primaryInterfaceSignature != snapshot.primaryInterfaceSignature)
                || (previous.physicalInterfaceSignature != snapshot.physicalInterfaceSignature)
            guard interfaceChanged, let watchedChannel = activeChannel else {
                return
            }
            let probeBaselineNs = DispatchTime.now().uptimeNanoseconds
            sendImmediatePingSample()
            networkTransitionLivenessTask?.cancel()
            let probeWaitNs = UInt64(max(0.05, livenessProbeTimeoutSeconds) * 1_000_000_000)
            networkTransitionLivenessTask = Task { @MainActor [weak self, weak watchedChannel] in
                try? await Task.sleep(nanoseconds: probeWaitNs)
                guard !Task.isCancelled,
                      let self = self,
                      let watchedChannel = watchedChannel,
                      !self.isUserInitiatedDisconnect,
                      !self.shouldSuspendSessionInBackground,
                      self.connectionState.isConnected,
                      self.activeChannel === watchedChannel else {
                    return
                }
                self.networkTransitionLivenessTask = nil
                guard self.lastInboundTrafficUptimeNs < probeBaselineNs else {
                    // 旧链路在网络切换后依然双向连通，无需中断当前画面。
                    return
                }
                self.cancelAuthenticationTimeout()
                self.recordDisplaySourceDisconnectBeforeConfirmationIfNeeded(reason: String(localized: "网络已切换，显示内容确认前断线"))
                self.closeActiveChannelOnly()
                self.scheduleAutoReconnectIfPossible(reason: String(localized: "网络已切换，正在重新连接"))
            }
            return
        }

        // 2. 未连接（重连中或退避等待中）时网络恢复或接口切换（如断网恢复、Wi-Fi 切蜂窝）：立即唤醒连接竞速。
        guard !isConnectAttemptInFlight,
              lastFailureRetryPolicy != .manualOnly else {
            return
        }
        let recoveredNetwork = !snapshot.isNetworkUnavailable && (
            previous.isNetworkUnavailable
                || (previous.status != .satisfied && snapshot.status == .satisfied)
        )
        let switchedInterface = (previous.primaryInterfaceSignature != snapshot.primaryInterfaceSignature)
            || (previous.physicalInterfaceSignature != snapshot.physicalInterfaceSignature)
        guard recoveredNetwork || switchedInterface else {
            return
        }

        if recoveredNetwork, let credentials = recentDirectConnectCredentials {
            reconnectTask?.cancel()
            reconnectTask = nil
            usbRelayGraceTask?.cancel()
            usbRelayGraceTask = nil
            lanBackoffAttemptCount = 0
            if lastConnectionError?.message == Self.phoneNetworkUnavailableMessage {
                lastConnectionError = nil
            }
            connectDirect(
                credentials: credentials,
                isAutoReconnect: true,
                showConnectingState: true
            )
            return
        }

        if case .reconnecting = connectionState,
           let creds = recentDirectConnectCredentials {
            reconnectTask?.cancel()
            reconnectTask = nil
            connectDirect(credentials: creds, isAutoReconnect: true, showConnectingState: false)
        } else if isLANBackoffReconnectActive,
                  let directCreds = recentDirectConnectCredentials {
            reconnectTask?.cancel()
            reconnectTask = nil
            lanBackoffAttemptCount = 0
            connectDirect(
                credentials: directCreds,
                isAutoReconnect: true,
                showConnectingState: false,
                isSilentBackoff: true
            )
        }
    }

    internal func scheduleAutoReconnectIfPossible(reason: String) {
        guard !isPhoneNetworkUnavailable else {
            presentPhoneNetworkUnavailable()
            return
        }
        if let path = connectionDiagnosticsSnapshot.displayPath {
            recordDiagnosticFailure(path: path, reason: reason)
        }
        guard let creds = recentDirectConnectCredentials else {
            setPictureInPictureDisplayableContent(false, stopReason: .reconnectFailed)
            if hostStore.isUSBAutoListenEnabled && !forceRelayMode {
                startUSBAutoListener()
            } else {
                connectionState = .disconnected
            }
            return
        }
        connectionState = .reconnecting(reason)
        guard !shouldSuspendSessionInBackground else {
            reconnectTask?.cancel()
            reconnectTask = nil
            return
        }
        liveSessionReconnectAttempts += 1
        let delayNs = UInt64(max(0.01, fastReconnectDelaySeconds) * 1_000_000_000)
        reconnectTask?.cancel()
        reconnectTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: delayNs)
            guard !Task.isCancelled,
                  let self = self,
                  !self.isUserInitiatedDisconnect,
                  !self.shouldSuspendSessionInBackground,
                  !self.isPhoneNetworkUnavailable,
                  !self.connectionState.isConnected,
                  !self.isConnectAttemptInFlight else {
                return
            }
            self.reconnectTask = nil
            self.connectDirect(credentials: creds, isAutoReconnect: true, showConnectingState: false)
        }
    }

    internal func scheduleLANBackoffReconnect(credentials: PairingCredentials) {
        guard !isUserInitiatedDisconnect,
              !shouldSuspendSessionInBackground,
              !isPhoneNetworkUnavailable,
              !connectionState.isConnected else {
            return
        }
        let delaySeconds = nextBackoffReconnectDelaySeconds(attemptIndex: lanBackoffAttemptCount)
        lanBackoffAttemptCount += 1
        let delayNs = UInt64(max(0.01, delaySeconds) * 1_000_000_000)
        reconnectTask?.cancel()
        reconnectTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: delayNs)
            guard !Task.isCancelled,
                  let self = self,
                  !self.isUserInitiatedDisconnect,
                  !self.shouldSuspendSessionInBackground,
                  !self.isPhoneNetworkUnavailable,
                  !self.connectionState.isConnected,
                  !self.isConnectAttemptInFlight else {
                return
            }
            self.reconnectTask = nil
            self.connectDirect(
                credentials: credentials,
                isAutoReconnect: true,
                showConnectingState: false,
                isSilentBackoff: true
            )
        }
    }
}
