import Foundation
import Network

/// 抽象本机回环字节流连接（生产环境为 `NWConnection`，测试可注入慢速/内存桩）。
public protocol RelayByteStreamConnection: AnyObject, Sendable {
    func receiveChunk(maximumLength: Int, completion: @escaping @Sendable (Result<Data?, Error>) -> Void)
    func sendChunk(_ data: Data, completion: @escaping @Sendable (Error?) -> Void)
    func close()
}

/// 基于 `NWConnection` 的本机 TCP 字节流封装，使用 `.contentProcessed` 传递内核发送缓冲区反压。
public final class NWRelayByteStreamConnection: RelayByteStreamConnection, @unchecked Sendable {
    private let connection: NWConnection
    private let lock = NSLock()
    private var isClosed = false

    public init(connection: NWConnection) {
        self.connection = connection
    }

    deinit {
        connection.cancel()
    }

    public func receiveChunk(maximumLength: Int, completion: @escaping @Sendable (Result<Data?, Error>) -> Void) {
        let clampedMax = max(1, maximumLength)
        connection.receive(minimumIncompleteLength: 1, maximumLength: clampedMax) { content, _, isComplete, error in
            if let error = error {
                completion(.failure(error))
                return
            }
            if let content = content, !content.isEmpty {
                completion(.success(content))
                return
            }
            if isComplete {
                completion(.success(nil))
                return
            }
            completion(.success(Data()))
        }
    }

    public func sendChunk(_ data: Data, completion: @escaping @Sendable (Error?) -> Void) {
        connection.send(content: data, completion: .contentProcessed { error in
            completion(error)
        })
    }

    public func close() {
        lock.lock()
        guard !isClosed else {
            lock.unlock()
            return
        }
        isClosed = true
        lock.unlock()
        connection.cancel()
    }
}

/// 手机端配对前本地字节流暂存器：
/// 接受本机 TLS 连接后，在中继下发 `{"type":"paired","v":1}` 前先把读到的 `ClientHello` 等初始握手字节暂存在内存中（上限 64 KiB，满额即停止继续从本机套接字读取），
/// 绝不向 WebSocket 提前发送任何二进制帧（防止触发中继 `1008 data_before_paired`）；
/// 移交给 `RelayBidirectionalPump` 后先按顺序吐出暂存字节，再无缝衔接底层字节流读写。
public final class PrePairedBufferingByteStream: RelayByteStreamConnection, @unchecked Sendable {
    public static let defaultMaximumPrePairedBytes: Int = 64 * 1024

    public let maximumPrePairedBytes: Int
    private let underlying: RelayByteStreamConnection
    private let queue: DispatchQueue
    private let onPrePairedDisconnect: (@Sendable (Error?) -> Void)?

    private var bufferedData = Data()
    private var prePairedTerminalResult: Result<Data?, Error>?
    private var isUnderlyingReceiveInFlight = false
    private var isHandedOffToConsumer = false
    private var pendingConsumerCallback: (@Sendable (Result<Data?, Error>) -> Void)?
    private var pendingConsumerMaxLength: Int = 0
    private var isClosed = false

    public init(
        underlying: RelayByteStreamConnection,
        maximumPrePairedBytes: Int = PrePairedBufferingByteStream.defaultMaximumPrePairedBytes,
        label: String = KoalaIdentifiers.queueLabel("prepairedbuffer"),
        onPrePairedDisconnect: (@Sendable (Error?) -> Void)? = nil
    ) {
        self.underlying = underlying
        self.maximumPrePairedBytes = max(1024, maximumPrePairedBytes)
        self.queue = DispatchQueue(label: label, qos: .userInteractive)
        self.onPrePairedDisconnect = onPrePairedDisconnect
    }

    deinit {
        underlying.close()
    }

    /// 开始在内存中预读并暂存 `ClientHello` 等字节（最多 `maximumPrePairedBytes`）。
    public func startPrePairedBuffering() {
        queue.async { [weak self] in
            self?.armPrePairedReceiveIfNeeded()
        }
    }

    public func bufferedByteCountSnapshot() -> Int {
        queue.sync { bufferedData.count }
    }

    private func armPrePairedReceiveIfNeeded() {
        guard !isClosed,
              !isHandedOffToConsumer,
              !isUnderlyingReceiveInFlight,
              prePairedTerminalResult == nil else {
            return
        }
        let remainingBudget = maximumPrePairedBytes - bufferedData.count
        guard remainingBudget > 0 else {
            // 暂存区已满（64 KiB），暂停从本机套接字读取，依靠内核接收缓冲区施加反压。
            return
        }
        isUnderlyingReceiveInFlight = true
        underlying.receiveChunk(maximumLength: remainingBudget) { [weak self] result in
            guard let self = self else { return }
            self.queue.async { [weak self] in
                self?.handleUnderlyingPrePairedResult(result)
            }
        }
    }

    private func handleUnderlyingPrePairedResult(_ result: Result<Data?, Error>) {
        isUnderlyingReceiveInFlight = false
        guard !isClosed else { return }

        // 若在本次底层读取返回前已完成 paired 并移交给下游消费者，优先写入缓冲并直接满足等待中的消费者回调。
        switch result {
        case .success(let maybeChunk):
            if let chunk = maybeChunk {
                if !chunk.isEmpty {
                    bufferedData.append(chunk)
                }
            } else {
                prePairedTerminalResult = .success(nil)
            }
        case .failure(let error):
            prePairedTerminalResult = .failure(error)
        }

        if isHandedOffToConsumer {
            fulfillPendingConsumerIfPossible()
            return
        }

        if let terminal = prePairedTerminalResult {
            switch terminal {
            case .success:
                onPrePairedDisconnect?(nil)
            case .failure(let err):
                onPrePairedDisconnect?(err)
            }
            return
        }

        armPrePairedReceiveIfNeeded()
    }

    public func receiveChunk(maximumLength: Int, completion: @escaping @Sendable (Result<Data?, Error>) -> Void) {
        let clampedMax = max(1, maximumLength)
        queue.async { [weak self] in
            guard let self = self else { return }
            if self.isClosed {
                completion(.failure(TransportError.connectionClosed))
                return
            }
            self.isHandedOffToConsumer = true
            self.pendingConsumerCallback = completion
            self.pendingConsumerMaxLength = clampedMax
            self.fulfillPendingConsumerIfPossible()
        }
    }

    private func fulfillPendingConsumerIfPossible() {
        guard let callback = pendingConsumerCallback else { return }
        let maxLen = max(1, pendingConsumerMaxLength)

        if !bufferedData.isEmpty {
            pendingConsumerCallback = nil
            let takeCount = min(maxLen, bufferedData.count)
            let slice = Data(bufferedData.prefix(takeCount))
            bufferedData.removeFirst(takeCount)
            callback(.success(slice))
            return
        }

        if let terminal = prePairedTerminalResult {
            pendingConsumerCallback = nil
            prePairedTerminalResult = nil
            callback(terminal)
            return
        }

        if isUnderlyingReceiveInFlight {
            // 复用仍在途中的单次预读，待 handleUnderlyingPrePairedResult 回调时直接转交。
            return
        }

        pendingConsumerCallback = nil
        isUnderlyingReceiveInFlight = true
        underlying.receiveChunk(maximumLength: maxLen) { [weak self] result in
            guard let self = self else {
                callback(result)
                return
            }
            self.queue.async { [weak self] in
                self?.isUnderlyingReceiveInFlight = false
                callback(result)
            }
        }
    }

    public func sendChunk(_ data: Data, completion: @escaping @Sendable (Error?) -> Void) {
        underlying.sendChunk(data, completion: completion)
    }

    public func close() {
        queue.async {
            guard !self.isClosed else { return }
            self.isClosed = true
            let waiting = self.pendingConsumerCallback
            self.pendingConsumerCallback = nil
            self.bufferedData.removeAll(keepingCapacity: false)
            self.underlying.close()
            waiting?(.failure(TransportError.connectionClosed))
        }
    }
}

/// WebSocket <-> 本机 TCP 双向反压转发器（Mac 与 iOS 共用）。
/// - 本机 TCP → WebSocket：严格按 `maximumInFlightBytes`（默认 256 KiB）控制未完成 WebSocket 发送的在途字节数，
///   达到上限时暂停从本机 TCP 读取，使反压沿本机回环套接字传回发送端（触发 Mac 端拥塞丢帧与降码率）。
/// - WebSocket → 本机 TCP：严格等待本机 TCP `.contentProcessed` 写完成回调之后才继续接收下一条 WebSocket 消息。
/// - 文本消息仅用于控制面，配对后不再向 TCP 字节流转发；任一侧关闭或出错时立即关闭另一侧。
public final class RelayBidirectionalPump: @unchecked Sendable {
    public struct InFlightMetrics: Equatable, Sendable {
        public var tcpToWebSocketBytes: Int
        public var peakTCPToWebSocketBytes: Int
        public var webSocketToTCPBytes: Int
        public var peakWebSocketToTCPBytes: Int

        public init(
            tcpToWebSocketBytes: Int,
            peakTCPToWebSocketBytes: Int,
            webSocketToTCPBytes: Int,
            peakWebSocketToTCPBytes: Int
        ) {
            self.tcpToWebSocketBytes = tcpToWebSocketBytes
            self.peakTCPToWebSocketBytes = peakTCPToWebSocketBytes
            self.webSocketToTCPBytes = webSocketToTCPBytes
            self.peakWebSocketToTCPBytes = peakWebSocketToTCPBytes
        }
    }

    public static let defaultMaximumInFlightBytes: Int = 256 * 1024
    public static let defaultMaximumChunkBytes: Int = 64 * 1024

    public let maximumInFlightBytes: Int
    public let maximumChunkBytes: Int

    private let tcpConnection: RelayByteStreamConnection
    private let webSocketConnection: RelayWebSocketConnection
    private let pumpQueue: DispatchQueue
    private let onClosed: (@Sendable (Error?) -> Void)?

    private var tcpToWebSocketInFlightBytes: Int = 0
    private var peakTCPToWebSocketInFlightBytes: Int = 0
    private var webSocketToTCPInFlightBytes: Int = 0
    private var peakWebSocketToTCPInFlightBytes: Int = 0
    private var isTCPReceiveArmed: Bool = false
    private var isWebSocketReceiveArmed: Bool = false
    private var isStarted: Bool = false
    private var isClosed: Bool = false

    public init(
        tcpConnection: RelayByteStreamConnection,
        webSocketConnection: RelayWebSocketConnection,
        maximumInFlightBytes: Int = RelayBidirectionalPump.defaultMaximumInFlightBytes,
        maximumChunkBytes: Int = RelayBidirectionalPump.defaultMaximumChunkBytes,
        label: String = KoalaIdentifiers.queueLabel("relaypump"),
        onClosed: (@Sendable (Error?) -> Void)? = nil
    ) {
        self.tcpConnection = tcpConnection
        self.webSocketConnection = webSocketConnection
        let safeMaxInFlight = max(1024, maximumInFlightBytes)
        self.maximumInFlightBytes = safeMaxInFlight
        self.maximumChunkBytes = min(max(1024, maximumChunkBytes), safeMaxInFlight)
        self.pumpQueue = DispatchQueue(label: label, qos: .userInteractive)
        self.onClosed = onClosed
    }

    deinit {
        tcpConnection.close()
        webSocketConnection.close()
    }

    public func start() {
        pumpQueue.async { [weak self] in
            guard let self = self, !self.isStarted, !self.isClosed else { return }
            self.isStarted = true
            self.armTCPReceiveIfPossible()
            self.armWebSocketReceiveIfPossible()
        }
    }

    public func stop() {
        pumpQueue.async {
            self.shutdownOnQueue(error: nil)
        }
    }

    public func metricsSnapshot() -> InFlightMetrics {
        pumpQueue.sync {
            InFlightMetrics(
                tcpToWebSocketBytes: tcpToWebSocketInFlightBytes,
                peakTCPToWebSocketBytes: peakTCPToWebSocketInFlightBytes,
                webSocketToTCPBytes: webSocketToTCPInFlightBytes,
                peakWebSocketToTCPBytes: peakWebSocketToTCPInFlightBytes
            )
        }
    }

    private func armTCPReceiveIfPossible() {
        guard !isClosed, !isTCPReceiveArmed else { return }
        let availableWindow = maximumInFlightBytes - tcpToWebSocketInFlightBytes
        guard availableWindow > 0 else {
            return
        }
        let readLimit = min(maximumChunkBytes, availableWindow)
        isTCPReceiveArmed = true

        tcpConnection.receiveChunk(maximumLength: readLimit) { [weak self] result in
            guard let self = self else { return }
            self.pumpQueue.async { [weak self] in
                guard let self = self else { return }
                self.isTCPReceiveArmed = false
                guard !self.isClosed else { return }

                switch result {
                case .success(let maybeData):
                    guard let data = maybeData else {
                        self.shutdownOnQueue(error: nil)
                        return
                    }
                    guard !data.isEmpty else {
                        self.armTCPReceiveIfPossible()
                        return
                    }
                    let byteCount = data.count
                    self.tcpToWebSocketInFlightBytes += byteCount
                    if self.tcpToWebSocketInFlightBytes > self.peakTCPToWebSocketInFlightBytes {
                        self.peakTCPToWebSocketInFlightBytes = self.tcpToWebSocketInFlightBytes
                    }

                    self.webSocketConnection.sendBinary(data) { [weak self] sendError in
                        guard let self = self else { return }
                        self.pumpQueue.async {
                            self.tcpToWebSocketInFlightBytes = max(0, self.tcpToWebSocketInFlightBytes - byteCount)
                            guard !self.isClosed else { return }
                            if let sendError = sendError {
                                self.shutdownOnQueue(error: sendError)
                                return
                            }
                            self.armTCPReceiveIfPossible()
                        }
                    }

                    self.armTCPReceiveIfPossible()

                case .failure(let error):
                    self.shutdownOnQueue(error: error)
                }
            }
        }
    }

    private func armWebSocketReceiveIfPossible() {
        guard !isClosed, !isWebSocketReceiveArmed, webSocketToTCPInFlightBytes == 0 else { return }
        isWebSocketReceiveArmed = true

        webSocketConnection.receiveMessage { [weak self] result in
            guard let self = self else { return }
            self.pumpQueue.async { [weak self] in
                guard let self = self else { return }
                self.isWebSocketReceiveArmed = false
                guard !self.isClosed else { return }

                switch result {
                case .success(let message):
                    switch message {
                    case .binary(let data):
                        guard !data.isEmpty else {
                            self.armWebSocketReceiveIfPossible()
                            return
                        }
                        let byteCount = data.count
                        self.webSocketToTCPInFlightBytes += byteCount
                        if self.webSocketToTCPInFlightBytes > self.peakWebSocketToTCPInFlightBytes {
                            self.peakWebSocketToTCPInFlightBytes = self.webSocketToTCPInFlightBytes
                        }

                        self.tcpConnection.sendChunk(data) { [weak self] sendError in
                            guard let self = self else { return }
                            self.pumpQueue.async {
                                self.webSocketToTCPInFlightBytes = max(0, self.webSocketToTCPInFlightBytes - byteCount)
                                guard !self.isClosed else { return }
                                if let sendError = sendError {
                                    self.shutdownOnQueue(error: sendError)
                                    return
                                }
                                self.armWebSocketReceiveIfPossible()
                            }
                        }

                    case .text:
                        // 配对完成后的文本消息仅保留给控制面，绝不混入 TLS-PSK 字节流。
                        self.armWebSocketReceiveIfPossible()
                    }

                case .failure(let error):
                    self.shutdownOnQueue(error: error)
                }
            }
        }
    }

    private func shutdownOnQueue(error: Error?) {
        guard !isClosed else { return }
        isClosed = true
        tcpConnection.close()
        webSocketConnection.close()
        let callback = onClosed
        if let callback = callback {
            DispatchQueue.global(qos: .utility).async {
                callback(error)
            }
        }
    }
}
