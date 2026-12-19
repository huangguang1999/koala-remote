import Foundation
import Network
import KoalaShared

/// Mac 端自部署 WebSocket 中继桥接器：
/// - 对房间保持 1 条待命 WebSocket 连接（`<url>/v1/mac?room=<64位房间号>`，可选 `Authorization: Bearer <令牌>`）；
/// - 收到 `{"type":"paired","v":1}` 控制帧之前绝不连接本机监听器、也不发送任何二进制消息；
/// - 收到 `paired` 后**先补一条新的待命连接**，再连接本机 `127.0.0.1` 随机端口的 TLS-PSK `NWListener`，由 `RelayBidirectionalPump` 带反压双向转发字节；
/// - 待命连接失败或被 `4429`（`standby_replaced`）关闭时统一走 1s..30s 指数退避重连（`didOpen` 稳定存活满阈值或成功 `paired` 才清零退避计数，防止连接刚建立即被 4429 踢掉时出现紧循环）；
/// - 本机网络路径发生变化（`NWPathMonitor`）且网络可用时立即切换并重建待命连接。
public final class MacRelayBridge: @unchecked Sendable {
    private final class ActivePairedTunnel {
        let identifier: UUID
        let webSocket: RelayWebSocketConnection
        let localConnection: NWConnection
        var pump: RelayBidirectionalPump?
        var connectTimeoutItem: DispatchWorkItem?
        var didStartPump: Bool = false
        var isCleanedUp: Bool = false

        init(identifier: UUID, webSocket: RelayWebSocketConnection, localConnection: NWConnection) {
            self.identifier = identifier
            self.webSocket = webSocket
            self.localConnection = localConnection
        }

        deinit {
            connectTimeoutItem?.cancel()
            pump?.stop()
            webSocket.close()
            localConnection.cancel()
        }
    }

    public let relayConfiguration: RelayConfiguration
    public let redactedRoomPrefix: String
    public let initialBackoffSeconds: TimeInterval
    public let maximumBackoffSeconds: TimeInterval
    public let stableStandbyResetSeconds: TimeInterval

    private let roomIdentifier: String
    private let localTLSListenerPortProvider: @Sendable () -> UInt16?
    private let webSocketConnector: RelayWebSocketConnector
    private let handshakeTimeoutSeconds: TimeInterval
    private let enablePathMonitor: Bool
    private let logHandler: @Sendable (String) -> Void

    private let bridgeQueue = DispatchQueue(label: KoalaIdentifiers.queueLabel("macrelaybridge"), qos: .userInitiated)
    private var isRunning = false
    private var standbyGeneration: UInt64 = 0
    private var isStandbyConnecting = false
    private var currentStandbyWebSocket: RelayWebSocketConnection?
    private var consecutiveFailureCount = 0
    private var hasLoggedConnectedInCurrentStreak = false
    private var reconnectWorkItem: DispatchWorkItem?
    private var stabilityResetWorkItem: DispatchWorkItem?
    private var pathMonitor: NWPathMonitor?
    private var lastNetworkPathSignature: String?
    private var activePairedTunnels: [UUID: ActivePairedTunnel] = [:]

    public init(
        relayConfiguration: RelayConfiguration,
        roomIdentifier: String,
        localTLSListenerPortProvider: @escaping @Sendable () -> UInt16?,
        webSocketConnector: RelayWebSocketConnector = .shared,
        handshakeTimeoutSeconds: TimeInterval = 10.0,
        initialBackoffSeconds: TimeInterval = 1.0,
        maximumBackoffSeconds: TimeInterval = 30.0,
        stableStandbyResetSeconds: TimeInterval = 5.0,
        enablePathMonitor: Bool = true,
        logHandler: @escaping @Sendable (String) -> Void = { line in
            print(line)
            fflush(stdout)
        }
    ) {
        self.relayConfiguration = relayConfiguration
        self.roomIdentifier = roomIdentifier
        self.redactedRoomPrefix = PairingCrypto.redactedRelayRoomPrefix(roomIdentifier)
        self.localTLSListenerPortProvider = localTLSListenerPortProvider
        self.webSocketConnector = webSocketConnector
        self.handshakeTimeoutSeconds = max(0.5, handshakeTimeoutSeconds)
        self.initialBackoffSeconds = max(0.05, initialBackoffSeconds)
        self.maximumBackoffSeconds = max(self.initialBackoffSeconds, maximumBackoffSeconds)
        self.stableStandbyResetSeconds = max(0.05, stableStandbyResetSeconds)
        self.enablePathMonitor = enablePathMonitor
        self.logHandler = logHandler
    }

    deinit {
        reconnectWorkItem?.cancel()
        stabilityResetWorkItem?.cancel()
        pathMonitor?.cancel()
        currentStandbyWebSocket?.close()
        // activePairedTunnels 释放时由 ActivePairedTunnel 直接关闭转发器、WebSocket 和本机 TCP。
    }

    /// 指数退避计算（1s 起，翻倍至上限 30s），抽成纯函数便于单元测试。
    public static func computeBackoffDelaySeconds(
        failureCount: Int,
        initialSeconds: TimeInterval = 1.0,
        maximumSeconds: TimeInterval = 30.0
    ) -> TimeInterval {
        let clampedInitial = max(0.01, initialSeconds)
        let clampedMax = max(clampedInitial, maximumSeconds)
        let exponent = Double(min(30, max(0, failureCount - 1)))
        return min(clampedMax, clampedInitial * pow(2.0, exponent))
    }

    public func start() {
        bridgeQueue.async { [weak self] in
            guard let self = self, !self.isRunning else { return }
            self.isRunning = true
            self.consecutiveFailureCount = 0
            self.hasLoggedConnectedInCurrentStreak = false
            self.startPathMonitorIfNeededOnQueue()
            self.ensureStandbyOnQueue()
        }
    }

    public func stop() {
        bridgeQueue.sync {
            guard isRunning else { return }
            isRunning = false
            standbyGeneration &+= 1
            isStandbyConnecting = false

            reconnectWorkItem?.cancel()
            reconnectWorkItem = nil
            stabilityResetWorkItem?.cancel()
            stabilityResetWorkItem = nil

            pathMonitor?.cancel()
            pathMonitor = nil
            lastNetworkPathSignature = nil

            let standby = currentStandbyWebSocket
            currentStandbyWebSocket = nil
            standby?.close()

            let tunnels = Array(activePairedTunnels.values)
            activePairedTunnels.removeAll()
            for tunnel in tunnels {
                tunnel.isCleanedUp = true
                tunnel.connectTimeoutItem?.cancel()
                tunnel.connectTimeoutItem = nil
                tunnel.pump?.stop()
                tunnel.webSocket.close()
                tunnel.localConnection.cancel()
            }
        }
    }

    // MARK: - Testing Inspection Hooks

    internal var hasStandbyConnectionSnapshot: Bool {
        bridgeQueue.sync { currentStandbyWebSocket != nil }
    }

    internal var activePairedTunnelCountSnapshot: Int {
        bridgeQueue.sync { activePairedTunnels.count }
    }

    internal var consecutiveFailureCountSnapshot: Int {
        bridgeQueue.sync { consecutiveFailureCount }
    }

    /// 系统唤醒后不等既有退避计时器，清零退避并主动重建待命连接。
    public func recoverAfterWake() {
        bridgeQueue.async { [weak self] in
            guard let self = self, self.isRunning else { return }
            self.emitLog("[Relay] Mac 已唤醒，立即重建中继待命连接")
            self.handleSatisfiedNetworkChangeOnQueue()
        }
    }

    internal func simulateNetworkPathChangeForTesting() {
        bridgeQueue.async { [weak self] in
            self?.handleSatisfiedNetworkChangeOnQueue()
        }
    }

    // MARK: - Standby Lifecycle

    private func startPathMonitorIfNeededOnQueue() {
        guard enablePathMonitor, pathMonitor == nil else { return }
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            guard let self = self else { return }
            let interfaces = path.availableInterfaces.map { "\($0.type):\($0.name)" }.joined(separator: ",")
            let signature = "\(path.status)|\(interfaces)"
            if self.lastNetworkPathSignature == nil {
                self.lastNetworkPathSignature = signature
                return
            }
            guard signature != self.lastNetworkPathSignature else { return }
            self.lastNetworkPathSignature = signature
            if path.status == .satisfied {
                self.handleSatisfiedNetworkChangeOnQueue()
            }
        }
        self.pathMonitor = monitor
        monitor.start(queue: bridgeQueue)
    }

    private func handleSatisfiedNetworkChangeOnQueue() {
        guard isRunning else { return }
        consecutiveFailureCount = 0
        hasLoggedConnectedInCurrentStreak = false
        reconnectWorkItem?.cancel()
        reconnectWorkItem = nil
        stabilityResetWorkItem?.cancel()
        stabilityResetWorkItem = nil

        // 主动淘汰可能已半开的旧待命连接，递增 generation 忽略其取消回调。
        standbyGeneration &+= 1
        isStandbyConnecting = false
        let oldStandby = currentStandbyWebSocket
        currentStandbyWebSocket = nil
        oldStandby?.close()

        ensureStandbyOnQueue()
    }

    private func ensureStandbyOnQueue() {
        guard isRunning, !isStandbyConnecting, currentStandbyWebSocket == nil else { return }

        reconnectWorkItem?.cancel()
        reconnectWorkItem = nil
        stabilityResetWorkItem?.cancel()
        stabilityResetWorkItem = nil

        let endpointURL: URL
        do {
            endpointURL = try relayConfiguration.endpointURL(role: .mac, roomIdentifier: roomIdentifier)
        } catch {
            emitLog("[Relay] 中继不可达：\(Self.formatSafeErrorReason(error))")
            return
        }

        standbyGeneration &+= 1
        let generation = standbyGeneration
        isStandbyConnecting = true

        webSocketConnector.connect(
            url: endpointURL,
            authorizationHeader: relayConfiguration.authorizationHeaderValue,
            handshakeTimeoutSeconds: handshakeTimeoutSeconds
        ) { [weak self] result in
            guard let self = self else { return }
            self.bridgeQueue.async { [weak self] in
                self?.handleStandbyHandshakeResultOnQueue(result, generation: generation)
            }
        }
    }

    private func handleStandbyHandshakeResultOnQueue(
        _ result: Result<URLSessionRelayWebSocketConnection, Error>,
        generation: UInt64
    ) {
        guard isRunning, generation == standbyGeneration else {
            if case .success(let staleSocket) = result {
                staleSocket.close()
            }
            return
        }

        isStandbyConnecting = false

        switch result {
        case .success(let webSocket):
            currentStandbyWebSocket = webSocket
            if !hasLoggedConnectedInCurrentStreak {
                hasLoggedConnectedInCurrentStreak = true
                emitLog("[Relay] 已连上中继（\(relayConfiguration.hostName)）")
            }

            // 待命连接持续稳定存活超过阈值才清零退避计数，确保 HTTP 101 升级后立即收到 4429 关闭时仍按指数退避重连。
            let resetItem = DispatchWorkItem { [weak self] in
                guard let self = self,
                      self.isRunning,
                      self.standbyGeneration == generation,
                      self.currentStandbyWebSocket != nil else {
                    return
                }
                self.consecutiveFailureCount = 0
            }
            stabilityResetWorkItem = resetItem
            bridgeQueue.asyncAfter(deadline: .now() + stableStandbyResetSeconds, execute: resetItem)

            webSocket.waitForPairedControlFrame { [weak self] pairedResult in
                guard let self = self else { return }
                self.bridgeQueue.async { [weak self] in
                    self?.handleStandbyPairedOrClosedOnQueue(
                        pairedResult,
                        webSocket: webSocket,
                        generation: generation
                    )
                }
            }

        case .failure(let error):
            hasLoggedConnectedInCurrentStreak = false
            emitLog("[Relay] 中继不可达：\(Self.formatSafeErrorReason(error))")
            scheduleReconnectBackoffOnQueue()
        }
    }

    private func handleStandbyPairedOrClosedOnQueue(
        _ result: Result<Void, Error>,
        webSocket: RelayWebSocketConnection,
        generation: UInt64
    ) {
        guard isRunning, generation == standbyGeneration else {
            webSocket.close()
            return
        }

        stabilityResetWorkItem?.cancel()
        stabilityResetWorkItem = nil
        currentStandbyWebSocket = nil

        switch result {
        case .success:
            consecutiveFailureCount = 0
            emitLog("[Relay] 手机经中继连入")
            // 1. 先补一条新的待命连接；
            ensureStandbyOnQueue()
            // 2. 再连接本机 127.0.0.1 TLS-PSK 监听器并启动双向反压泵。
            attachPairedWebSocketToLocalListenerOnQueue(webSocket)

        case .failure(let error):
            hasLoggedConnectedInCurrentStreak = false
            webSocket.close()
            emitLog("[Relay] 中继不可达：\(Self.formatSafeErrorReason(error))")
            scheduleReconnectBackoffOnQueue()
        }
    }

    private func scheduleReconnectBackoffOnQueue() {
        guard isRunning else { return }
        reconnectWorkItem?.cancel()
        consecutiveFailureCount += 1
        let delay = Self.computeBackoffDelaySeconds(
            failureCount: consecutiveFailureCount,
            initialSeconds: initialBackoffSeconds,
            maximumSeconds: maximumBackoffSeconds
        )
        let item = DispatchWorkItem { [weak self] in
            guard let self = self else { return }
            self.reconnectWorkItem = nil
            self.ensureStandbyOnQueue()
        }
        reconnectWorkItem = item
        bridgeQueue.asyncAfter(deadline: .now() + delay, execute: item)
    }

    // MARK: - Paired Loopback Tunnel

    private func attachPairedWebSocketToLocalListenerOnQueue(_ webSocket: RelayWebSocketConnection) {
        guard let localPort = localTLSListenerPortProvider(),
              localPort > 0,
              let nwPort = NWEndpoint.Port(rawValue: localPort) else {
            emitLog("[Relay] 中继不可达：本机 TLS-PSK 监听端口尚未就绪")
            webSocket.close()
            return
        }

        let tcpOptions = NWProtocolTCP.Options()
        tcpOptions.noDelay = true
        let parameters = NWParameters(tls: nil, tcp: tcpOptions)
        let localConnection = NWConnection(host: .ipv4(.loopback), port: nwPort, using: parameters)

        let tunnelID = UUID()
        let tunnel = ActivePairedTunnel(
            identifier: tunnelID,
            webSocket: webSocket,
            localConnection: localConnection
        )
        activePairedTunnels[tunnelID] = tunnel

        let timeoutItem = DispatchWorkItem { [weak self] in
            self?.cleanupTunnelOnQueue(identifier: tunnelID)
        }
        tunnel.connectTimeoutItem = timeoutItem
        bridgeQueue.asyncAfter(deadline: .now() + 5.0, execute: timeoutItem)

        localConnection.stateUpdateHandler = { [weak self] state in
            guard let self = self else { return }
            switch state {
            case .ready:
                self.startPumpForReadyTunnelOnQueue(identifier: tunnelID)
            case .failed, .cancelled:
                self.cleanupTunnelOnQueue(identifier: tunnelID)
            default:
                break
            }
        }
        localConnection.start(queue: bridgeQueue)
    }

    private func startPumpForReadyTunnelOnQueue(identifier: UUID) {
        guard isRunning,
              let tunnel = activePairedTunnels[identifier],
              !tunnel.isCleanedUp,
              !tunnel.didStartPump else {
            return
        }
        tunnel.didStartPump = true
        tunnel.connectTimeoutItem?.cancel()
        tunnel.connectTimeoutItem = nil

        let tcpByteStream = NWRelayByteStreamConnection(connection: tunnel.localConnection)
        let pump = RelayBidirectionalPump(
            tcpConnection: tcpByteStream,
            webSocketConnection: tunnel.webSocket,
            label: KoalaIdentifiers.queueLabel("macrelaypump.\(identifier.uuidString.prefix(8))")
        ) { [weak self] _ in
            guard let self = self else { return }
            self.bridgeQueue.async { [weak self] in
                self?.cleanupTunnelOnQueue(identifier: identifier)
            }
        }
        tunnel.pump = pump
        pump.start()
    }

    private func cleanupTunnelOnQueue(identifier: UUID) {
        guard let tunnel = activePairedTunnels.removeValue(forKey: identifier),
              !tunnel.isCleanedUp else {
            return
        }
        tunnel.isCleanedUp = true
        tunnel.connectTimeoutItem?.cancel()
        tunnel.connectTimeoutItem = nil
        tunnel.pump?.stop()
        tunnel.webSocket.close()
        tunnel.localConnection.cancel()
    }

    // MARK: - Sanitized Logging

    private func emitLog(_ rawLine: String) {
        let token = relayConfiguration.token
        let sanitized = LogRedaction.redact(
            rawLine,
            placeholder: LogRedaction.defaultPlaceholder,
            sensitiveValues: (token?.isEmpty == false) ? [token!] : [],
            roomIdentifier: roomIdentifier.count > 8 ? roomIdentifier : nil,
            roomReplacement: redactedRoomPrefix
        )
        logHandler(sanitized)
    }

    private static func formatSafeErrorReason(_ error: Error) -> String {
        if let relayError = error as? RelayConnectionError {
            return relayError.macLogReason
        }
        if let configError = error as? RelayConfigurationError {
            switch configError {
            case .emptyURL:
                return "中继地址为空"
            case .invalidURL:
                return "中继地址格式无效"
            case .unsupportedScheme(let scheme):
                return "中继协议不受支持（\(scheme)）"
            case .missingHost:
                return "中继地址缺少主机名"
            case .unexpectedQueryOrFragment:
                return "中继基础地址不应含查询参数"
            case .fileReadFailed:
                return "无法读取中继配置文件"
            case .invalidJSONFormat(let detail):
                return "中继配置 JSON 无效（\(detail)）"
            }
        }
        if let transportError = error as? TransportError {
            switch transportError {
            case .connectionClosed:
                return "连接已关闭"
            case .connectionTimedOut:
                return "连接超时"
            default:
                return "本地传输异常"
            }
        }
        let nsError = error as NSError
        return "网络错误（\(nsError.domain) \(nsError.code)）"
    }
}
