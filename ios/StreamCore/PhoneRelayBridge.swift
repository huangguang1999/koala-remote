import Foundation
import Network
import KoalaShared

enum PhoneRelayBridgePhase: Equatable, Sendable {
    case waitingForMac
    case paired
}

internal protocol PhoneRelayWebSocketConnecting: Sendable {
    func connect(
        url: URL,
        authorizationHeader: String?,
        handshakeTimeoutSeconds: TimeInterval,
        completion: @escaping @Sendable (Result<RelayWebSocketConnection, Error>) -> Void
    )
}

private struct SystemPhoneRelayWebSocketConnector: PhoneRelayWebSocketConnecting {
    let connector: RelayWebSocketConnector

    func connect(
        url: URL,
        authorizationHeader: String?,
        handshakeTimeoutSeconds: TimeInterval,
        completion: @escaping @Sendable (Result<RelayWebSocketConnection, Error>) -> Void
    ) {
        connector.connect(
            url: url,
            authorizationHeader: authorizationHeader,
            handshakeTimeoutSeconds: handshakeTimeoutSeconds
        ) { result in
            completion(result.map { $0 as RelayWebSocketConnection })
        }
    }
}

private func waitForPairedControlFrame(
    on connection: RelayWebSocketConnection,
    completion: @escaping @Sendable (Result<Void, Error>) -> Void
) {
    connection.receiveMessage { result in
        switch result {
        case .success(let message):
            switch message {
            case .text(let text):
                if RelayControlMessage.parsePairedControlFrame(text) {
                    completion(.success(()))
                } else {
                    waitForPairedControlFrame(on: connection, completion: completion)
                }
            case .binary:
                waitForPairedControlFrame(on: connection, completion: completion)
            }
        case .failure(let error):
            completion(.failure(error))
        }
    }
}

struct PhoneRelayBridgeStateSnapshot {
    let isRunning: Bool
    let hasWebSocketConnection: Bool
    let isPairedReady: Bool
    let acceptedLocalConnectionCount: Int
    let didStartBidirectionalPump: Bool
}

internal protocol PhoneRelayBridging: AnyObject, Sendable {
    var terminalErrorSnapshot: Error? { get }
    var onPhaseChange: (@Sendable (PhoneRelayBridgePhase) -> Void)? { get set }
    func start(
        onBridgeFailure: @escaping @Sendable (Error) -> Void,
        completion: @escaping @Sendable (Result<UInt16, Error>) -> Void
    )
    func stop()
}

/// iOS 端本机回环中继桥接器：
/// 1. 在 `127.0.0.1` 随机端口启动仅接受本机连接（`acceptLocalOnly = true`）的临时 `NWListener`；
/// 2. iOS 既有 `NWConnection` TLS-PSK 客户端连接该本机端口后，在收到中继 `{"type":"paired","v":1}` 控制帧之前，
///    通过 `PrePairedBufferingByteStream` 将 `ClientHello` 等初始字节暂存在内存（上限 64 KiB），绝不提前向 WebSocket 发送二进制帧；
/// 3. WebSocket `<url>/v1/phone?room=<64位房间号>` 收到 `paired` 控制帧后，启动 `RelayBidirectionalPump` 带 256 KiB 在途反压双向转发字节；
/// 4. 捕获并保留精确的 `RelayConnectionError`（如 `4404`、`4429`、`4413`、HTTP `401`、不可达），避免本机套接字关闭将其冲淡为通用断开错误。
internal final class PhoneRelayBridge: PhoneRelayBridging, @unchecked Sendable {
    let relayConfiguration: RelayConfiguration
    let roomIdentifier: String

    private let webSocketConnector: any PhoneRelayWebSocketConnecting
    private let handshakeTimeoutSeconds: TimeInterval
    private let pairedWaitTimeoutSeconds: TimeInterval
    private let bridgeQueue = DispatchQueue(label: KoalaIdentifiers.queueLabel("phonerelaybridge"), qos: .userInteractive)

    private let errorLock = NSLock()
    private var storedTerminalError: Error?
    var onPhaseChange: (@Sendable (PhoneRelayBridgePhase) -> Void)?

    private var isRunning = false
    private var didCompleteListenerStart = false
    private var hasAcceptedLocalConnection = false
    private var acceptedLocalConnectionCount = 0
    private var isPairedReady = false
    private var didStartBidirectionalPump = false

    private var localListener: NWListener?
    private var acceptedLocalConnection: NWConnection?
    private var prePairedBuffer: PrePairedBufferingByteStream?
    private var webSocketConnection: RelayWebSocketConnection?
    private var bidirectionalPump: RelayBidirectionalPump?
    private var pairedTimeoutWorkItem: DispatchWorkItem?
    private var bridgeFailureHandler: (@Sendable (Error) -> Void)?

    init(
        relayConfiguration: RelayConfiguration,
        roomIdentifier: String,
        webSocketConnector: RelayWebSocketConnector = .shared,
        handshakeTimeoutSeconds: TimeInterval = 10.0,
        pairedWaitTimeoutSeconds: TimeInterval = 15.0
    ) {
        self.relayConfiguration = relayConfiguration
        self.roomIdentifier = roomIdentifier
        self.webSocketConnector = SystemPhoneRelayWebSocketConnector(connector: webSocketConnector)
        self.handshakeTimeoutSeconds = max(0.5, handshakeTimeoutSeconds)
        self.pairedWaitTimeoutSeconds = max(1.0, pairedWaitTimeoutSeconds)
    }

    init(
        relayConfiguration: RelayConfiguration,
        roomIdentifier: String,
        webSocketConnector: any PhoneRelayWebSocketConnecting,
        handshakeTimeoutSeconds: TimeInterval = 10.0,
        pairedWaitTimeoutSeconds: TimeInterval = 15.0
    ) {
        self.relayConfiguration = relayConfiguration
        self.roomIdentifier = roomIdentifier
        self.webSocketConnector = webSocketConnector
        self.handshakeTimeoutSeconds = max(0.5, handshakeTimeoutSeconds)
        self.pairedWaitTimeoutSeconds = max(1.0, pairedWaitTimeoutSeconds)
    }

    deinit {
        pairedTimeoutWorkItem?.cancel()
        bidirectionalPump?.stop()
        prePairedBuffer?.close()
        webSocketConnection?.close()
        acceptedLocalConnection?.cancel()
        localListener?.cancel()
    }

    var stateSnapshotForTesting: PhoneRelayBridgeStateSnapshot {
        bridgeQueue.sync {
            PhoneRelayBridgeStateSnapshot(
                isRunning: isRunning,
                hasWebSocketConnection: webSocketConnection != nil,
                isPairedReady: isPairedReady,
                acceptedLocalConnectionCount: acceptedLocalConnectionCount,
                didStartBidirectionalPump: didStartBidirectionalPump
            )
        }
    }

    var terminalErrorSnapshot: Error? {
        errorLock.lock()
        defer { errorLock.unlock() }
        return storedTerminalError
    }

    func start(
        onBridgeFailure: @escaping @Sendable (Error) -> Void,
        completion: @escaping @Sendable (Result<UInt16, Error>) -> Void
    ) {
        bridgeQueue.async { [weak self] in
            guard let self = self else {
                completion(.failure(TransportError.connectionClosed))
                return
            }
            guard !self.isRunning else {
                completion(.failure(TransportError.connectionFailed(String(localized: "中继桥接已在运行"))))
                return
            }

            let endpointURL: URL
            do {
                endpointURL = try self.relayConfiguration.endpointURL(role: .phone, roomIdentifier: self.roomIdentifier)
            } catch {
                self.recordTerminalErrorIfEmpty(error)
                completion(.failure(error))
                return
            }

            do {
                let tcpOptions = NWProtocolTCP.Options()
                tcpOptions.noDelay = true
                let parameters = NWParameters(tls: nil, tcp: tcpOptions)
                parameters.acceptLocalOnly = true
                parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)

                let listener = try NWListener(using: parameters)
                self.isRunning = true
                self.bridgeFailureHandler = onBridgeFailure
                self.localListener = listener

                listener.newConnectionHandler = { [weak self] incomingConnection in
                    self?.handleAcceptedLocalConnectionOnQueue(incomingConnection)
                }

                listener.stateUpdateHandler = { [weak self, weak listener] state in
                    guard let self = self, let listener = listener, self.localListener === listener else {
                        return
                    }
                    switch state {
                    case .ready:
                        guard !self.didCompleteListenerStart else { return }
                        guard let assignedPort = listener.port?.rawValue, assignedPort > 0 else {
                            self.didCompleteListenerStart = true
                            let portError = TransportError.invalidPort(0)
                            self.recordTerminalErrorIfEmpty(portError)
                            self.shutdownResourcesOnQueue()
                            completion(.failure(portError))
                            return
                        }
                        self.didCompleteListenerStart = true
                        self.connectWebSocketOnQueue(endpointURL: endpointURL)
                        completion(.success(assignedPort))

                    case .failed(let error):
                        if !self.didCompleteListenerStart {
                            self.didCompleteListenerStart = true
                            self.recordTerminalErrorIfEmpty(error)
                            self.shutdownResourcesOnQueue()
                            completion(.failure(error))
                        } else {
                            self.failBridgeOnQueue(error)
                        }

                    case .cancelled:
                        if !self.didCompleteListenerStart {
                            self.didCompleteListenerStart = true
                            let closedError = TransportError.connectionClosed
                            self.recordTerminalErrorIfEmpty(closedError)
                            self.shutdownResourcesOnQueue()
                            completion(.failure(closedError))
                        }

                    default:
                        break
                    }
                }

                listener.start(queue: self.bridgeQueue)
            } catch {
                self.recordTerminalErrorIfEmpty(error)
                self.shutdownResourcesOnQueue()
                completion(.failure(error))
            }
        }
    }

    func stop() {
        bridgeQueue.async {
            self.shutdownResourcesOnQueue()
        }
    }

    // MARK: - Internal Queue Pipeline

    private func handleAcceptedLocalConnectionOnQueue(_ incomingConnection: NWConnection) {
        guard isRunning, !hasAcceptedLocalConnection else {
            incomingConnection.cancel()
            return
        }
        hasAcceptedLocalConnection = true
        acceptedLocalConnectionCount += 1
        acceptedLocalConnection = incomingConnection

        incomingConnection.stateUpdateHandler = { [weak self] state in
            guard let self = self, self.isRunning else { return }
            switch state {
            case .ready:
                guard self.prePairedBuffer == nil else { return }
                let rawStream = NWRelayByteStreamConnection(connection: incomingConnection)
                let bufferingStream = PrePairedBufferingByteStream(
                    underlying: rawStream,
                    label: KoalaIdentifiers.queueLabel("phoneprepaired")
                ) { [weak self] disconnectError in
                    self?.bridgeQueue.async { [weak self] in
                        self?.failBridgeOnQueue(disconnectError ?? TransportError.connectionClosed)
                    }
                }
                self.prePairedBuffer = bufferingStream
                if self.isPairedReady {
                    self.startBidirectionalPumpIfReadyOnQueue()
                } else {
                    bufferingStream.startPrePairedBuffering()
                }

            case .failed(let error):
                self.failBridgeOnQueue(error)

            case .cancelled:
                self.failBridgeOnQueue(TransportError.connectionClosed)

            default:
                break
            }
        }

        incomingConnection.start(queue: bridgeQueue)
    }

    private func connectWebSocketOnQueue(endpointURL: URL) {
        guard isRunning else { return }
        webSocketConnector.connect(
            url: endpointURL,
            authorizationHeader: relayConfiguration.authorizationHeaderValue,
            handshakeTimeoutSeconds: handshakeTimeoutSeconds
        ) { [weak self] result in
            guard let self = self else { return }
            self.bridgeQueue.async { [weak self] in
                self?.handleWebSocketHandshakeResultOnQueue(result)
            }
        }
    }

    private func handleWebSocketHandshakeResultOnQueue(
        _ result: Result<RelayWebSocketConnection, Error>
    ) {
        guard isRunning else {
            if case .success(let staleSocket) = result {
                staleSocket.close()
            }
            return
        }

        switch result {
        case .success(let openedSocket):
            self.webSocketConnection = openedSocket
            self.onPhaseChange?(.waitingForMac)

            let timeoutItem = DispatchWorkItem { [weak self] in
                self?.failBridgeOnQueue(RelayConnectionError.unreachable("等待中继配对响应超时"))
            }
            self.pairedTimeoutWorkItem = timeoutItem
            bridgeQueue.asyncAfter(deadline: .now() + pairedWaitTimeoutSeconds, execute: timeoutItem)

            waitForPairedControlFrame(on: openedSocket) { [weak self] pairedResult in
                guard let self = self else { return }
                self.bridgeQueue.async { [weak self] in
                    guard let self = self, self.isRunning else { return }
                    self.pairedTimeoutWorkItem?.cancel()
                    self.pairedTimeoutWorkItem = nil

                    switch pairedResult {
                    case .success:
                        self.isPairedReady = true
                        self.onPhaseChange?(.paired)
                        self.startBidirectionalPumpIfReadyOnQueue()
                    case .failure(let error):
                        self.failBridgeOnQueue(error)
                    }
                }
            }

        case .failure(let error):
            failBridgeOnQueue(error)
        }
    }

    private func startBidirectionalPumpIfReadyOnQueue() {
        guard isRunning,
              !didStartBidirectionalPump,
              isPairedReady,
              let bufferingStream = prePairedBuffer,
              let webSocket = webSocketConnection else {
            return
        }
        didStartBidirectionalPump = true

        let pump = RelayBidirectionalPump(
            tcpConnection: bufferingStream,
            webSocketConnection: webSocket,
            label: KoalaIdentifiers.queueLabel("phonerelaypump")
        ) { [weak self] closeError in
            guard let self = self else { return }
            self.bridgeQueue.async { [weak self] in
                self?.failBridgeOnQueue(closeError ?? TransportError.connectionClosed)
            }
        }
        self.bidirectionalPump = pump
        pump.start()
    }

    private func failBridgeOnQueue(_ error: Error) {
        guard isRunning else { return }
        let resolvedError = recordTerminalErrorIfEmpty(error)
        let failureCallback = bridgeFailureHandler
        shutdownResourcesOnQueue()
        failureCallback?(resolvedError)
    }

    @discardableResult
    private func recordTerminalErrorIfEmpty(_ error: Error) -> Error {
        errorLock.lock()
        defer { errorLock.unlock() }
        if let existing = storedTerminalError {
            return existing
        }
        storedTerminalError = error
        return error
    }

    private func shutdownResourcesOnQueue() {
        isRunning = false
        bridgeFailureHandler = nil

        pairedTimeoutWorkItem?.cancel()
        pairedTimeoutWorkItem = nil

        let pump = bidirectionalPump
        bidirectionalPump = nil
        pump?.stop()

        let buffer = prePairedBuffer
        prePairedBuffer = nil
        buffer?.close()

        let webSocket = webSocketConnection
        webSocketConnection = nil
        webSocket?.close()

        let localConn = acceptedLocalConnection
        acceptedLocalConnection = nil
        localConn?.cancel()

        let listener = localListener
        localListener = nil
        listener?.cancel()
    }
}
