import Foundation

/// 中继文本控制帧（例如 `{"type":"paired","v":1}`）。
public struct RelayControlMessage: Codable, Equatable, Sendable {
    public var type: String
    public var v: Int

    public init(type: String, v: Int = 1) {
        self.type = type
        self.v = v
    }

    public var isPairedV1: Bool {
        type == "paired" && v == 1
    }

    public static func parsePairedControlFrame(_ text: String) -> Bool {
        guard let data = text.data(using: .utf8),
              let decoded = try? JSONDecoder().decode(RelayControlMessage.self, from: data) else {
            return false
        }
        return decoded.isPairedV1
    }
}

public enum RelayWebSocketMessage: Equatable, Sendable {
    case text(String)
    case binary(Data)
}

/// 抽象中继 WebSocket 连接（生产环境为 `URLSessionWebSocketTask`，测试可注入慢发桩验证反压）。
public protocol RelayWebSocketConnection: AnyObject, Sendable {
    func receiveMessage(completion: @escaping @Sendable (Result<RelayWebSocketMessage, Error>) -> Void)
    func sendBinary(_ data: Data, completion: @escaping @Sendable (Error?) -> Void)
    func sendPing(completion: @escaping @Sendable (Error?) -> Void)
    func close()
}

// MARK: - URLSession WebSocket Client with HTTP 401/400 & Close Code 4404/4429/4413 Mapping

/// 共享的 `URLSession` WebSocket 复用器，区分本机回环（绕过系统代理）与外部网络会话，避免重复创建 `URLSession` 造成句柄泄漏。
public final class RelayWebSocketConnector: @unchecked Sendable {
    public static let shared = RelayWebSocketConnector()

    private let multiplexer = RelayURLSessionMultiplexer()
    private let standardSession: URLSession
    private let loopbackSession: URLSession

    public init() {
        let delegateQueue = OperationQueue()
        delegateQueue.name = KoalaIdentifiers.queueLabel("relayws.delegate")
        delegateQueue.maxConcurrentOperationCount = 1

        let standardConfig = URLSessionConfiguration.ephemeral
        standardConfig.waitsForConnectivity = false
        standardConfig.timeoutIntervalForRequest = 86_400
        standardConfig.timeoutIntervalForResource = 7 * 86_400
        standardConfig.httpCookieStorage = nil
        standardConfig.urlCache = nil

        let loopbackConfig = URLSessionConfiguration.ephemeral
        loopbackConfig.waitsForConnectivity = false
        loopbackConfig.timeoutIntervalForRequest = 86_400
        loopbackConfig.timeoutIntervalForResource = 7 * 86_400
        loopbackConfig.httpCookieStorage = nil
        loopbackConfig.urlCache = nil
        loopbackConfig.connectionProxyDictionary = [:]

        self.standardSession = URLSession(configuration: standardConfig, delegate: multiplexer, delegateQueue: delegateQueue)
        self.loopbackSession = URLSession(configuration: loopbackConfig, delegate: multiplexer, delegateQueue: delegateQueue)
    }

    /// 发起到中继服务的 WebSocket 握手，成功收到 HTTP 101 Upgrade 后回调返回连接对象。
    public func connect(
        url: URL,
        authorizationHeader: String?,
        handshakeTimeoutSeconds: TimeInterval = 10.0,
        completion: @escaping @Sendable (Result<URLSessionRelayWebSocketConnection, Error>) -> Void
    ) {
        var request = URLRequest(url: url)
        // 保持长连接超时，由下方显式握手定时器约束 Upgrade 阶段，避免待命连接空闲 10s 被 URLSession 误杀。
        request.timeoutInterval = 86_400
        if let authorizationHeader = authorizationHeader, !authorizationHeader.isEmpty {
            request.setValue(authorizationHeader, forHTTPHeaderField: "Authorization")
        }

        let isLoopback = PairingCredentials.isLoopbackHost(url.host ?? "")
        let session = isLoopback ? loopbackSession : standardSession
        let task = session.webSocketTask(with: request)
        task.maximumMessageSize = 1024 * 1024

        let connection = URLSessionRelayWebSocketConnection(task: task, multiplexer: multiplexer)
        multiplexer.register(connection: connection, for: task.taskIdentifier)
        connection.beginHandshake(timeoutSeconds: handshakeTimeoutSeconds, completion: completion)
        task.resume()
    }
}

public final class URLSessionRelayWebSocketConnection: RelayWebSocketConnection, @unchecked Sendable {
    public static let maximumFrameBytes: Int = 1024 * 1024

    private let task: URLSessionWebSocketTask
    private weak var multiplexer: RelayURLSessionMultiplexer?
    private let lock = NSLock()
    private var didOpen = false
    private var isClosed = false
    private var terminalError: Error?
    private var handshakeCompletion: (@Sendable (Result<URLSessionRelayWebSocketConnection, Error>) -> Void)?
    private var handshakeTimeoutWorkItem: DispatchWorkItem?
    private var pendingReceiveCallbacks: [@Sendable (Result<RelayWebSocketMessage, Error>) -> Void] = []

    fileprivate init(task: URLSessionWebSocketTask, multiplexer: RelayURLSessionMultiplexer) {
        self.task = task
        self.multiplexer = multiplexer
    }

    deinit {
        multiplexer?.unregister(taskIdentifier: task.taskIdentifier)
        task.cancel()
    }

    fileprivate func beginHandshake(
        timeoutSeconds: TimeInterval,
        completion: @escaping @Sendable (Result<URLSessionRelayWebSocketConnection, Error>) -> Void
    ) {
        let timeoutItem = DispatchWorkItem { [weak self] in
            self?.handleHandshakeTimeout()
        }
        lock.lock()
        self.handshakeCompletion = completion
        self.handshakeTimeoutWorkItem = timeoutItem
        lock.unlock()

        let delay = max(0.2, timeoutSeconds)
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + delay, execute: timeoutItem)
    }

    private func handleHandshakeTimeout() {
        lock.lock()
        guard !didOpen, !isClosed else {
            lock.unlock()
            return
        }
        isClosed = true
        let err = RelayConnectionError.unreachable("连接中继握手超时")
        terminalError = err
        let openCallback = handshakeCompletion
        handshakeCompletion = nil
        handshakeTimeoutWorkItem = nil
        let receivers = pendingReceiveCallbacks
        pendingReceiveCallbacks.removeAll()
        lock.unlock()

        multiplexer?.unregister(taskIdentifier: task.taskIdentifier)
        task.cancel()
        openCallback?(.failure(err))
        for receiver in receivers {
            receiver(.failure(err))
        }
    }

    fileprivate func handleDidOpen() {
        lock.lock()
        guard !isClosed, !didOpen else {
            lock.unlock()
            return
        }
        didOpen = true
        let timeoutItem = handshakeTimeoutWorkItem
        handshakeTimeoutWorkItem = nil
        let openCallback = handshakeCompletion
        handshakeCompletion = nil
        lock.unlock()

        timeoutItem?.cancel()
        openCallback?(.success(self))
    }

    fileprivate func handleDidClose(closeCode: Int) {
        let mapped: Error = RelayConnectionError.fromWebSocketCloseCode(closeCode) ?? TransportError.connectionClosed
        failIfNeeded(with: mapped)
    }

    fileprivate func handleDidComplete(task: URLSessionTask, error: Error?) {
        let resolvedError: Error
        if let wsTask = task as? URLSessionWebSocketTask,
           wsTask.closeCode != .invalid,
           let closeMapped = RelayConnectionError.fromWebSocketCloseCode(wsTask.closeCode.rawValue) {
            resolvedError = closeMapped
        } else if let httpResponse = task.response as? HTTPURLResponse,
                  httpResponse.statusCode != 101 {
            resolvedError = RelayConnectionError.fromHTTPStatusCode(httpResponse.statusCode)
        } else {
            lock.lock()
            let opened = didOpen
            let existing = terminalError
            lock.unlock()
            if let existing = existing {
                resolvedError = existing
            } else if !opened {
                resolvedError = RelayConnectionError.unreachable(Self.sanitizedErrorReason(error))
            } else {
                resolvedError = error ?? TransportError.connectionClosed
            }
        }
        failIfNeeded(with: resolvedError)
    }

    private func failIfNeeded(with error: Error) {
        lock.lock()
        if terminalError == nil {
            terminalError = error
        }
        let finalError = terminalError ?? error
        isClosed = true
        let timeoutItem = handshakeTimeoutWorkItem
        handshakeTimeoutWorkItem = nil
        let openCallback = handshakeCompletion
        handshakeCompletion = nil
        let receivers = pendingReceiveCallbacks
        pendingReceiveCallbacks.removeAll()
        lock.unlock()

        timeoutItem?.cancel()
        openCallback?(.failure(finalError))
        for receiver in receivers {
            receiver(.failure(finalError))
        }
    }

    public func receiveMessage(completion: @escaping @Sendable (Result<RelayWebSocketMessage, Error>) -> Void) {
        lock.lock()
        if let err = terminalError {
            lock.unlock()
            completion(.failure(err))
            return
        }
        if isClosed {
            lock.unlock()
            completion(.failure(TransportError.connectionClosed))
            return
        }
        let callbackIndex = pendingReceiveCallbacks.count
        pendingReceiveCallbacks.append(completion)
        lock.unlock()

        task.receive { [weak self] result in
            guard let self = self else { return }
            self.lock.lock()
            let storedError = self.terminalError
            let closed = self.isClosed
            // 如果尚未被 handleDidClose / handleDidComplete 批量清空，取出本次回调。
            var callbackToInvoke: (@Sendable (Result<RelayWebSocketMessage, Error>) -> Void)?
            if callbackIndex < self.pendingReceiveCallbacks.count {
                callbackToInvoke = self.pendingReceiveCallbacks.removeFirst()
            } else if !self.pendingReceiveCallbacks.isEmpty {
                callbackToInvoke = self.pendingReceiveCallbacks.removeFirst()
            }
            self.lock.unlock()

            guard let callback = callbackToInvoke else { return }

            switch result {
            case .success(let message):
                switch message {
                case .string(let text):
                    callback(.success(.text(text)))
                case .data(let data):
                    callback(.success(.binary(data)))
                @unknown default:
                    callback(.failure(TransportError.connectionClosed))
                }
            case .failure(let error):
                if let storedError = storedError {
                    callback(.failure(storedError))
                } else if self.task.closeCode != .invalid,
                          let closeMapped = RelayConnectionError.fromWebSocketCloseCode(self.task.closeCode.rawValue) {
                    callback(.failure(closeMapped))
                } else if let httpResponse = self.task.response as? HTTPURLResponse,
                          httpResponse.statusCode != 101 {
                    callback(.failure(RelayConnectionError.fromHTTPStatusCode(httpResponse.statusCode)))
                } else if closed {
                    callback(.failure(TransportError.connectionClosed))
                } else {
                    // 延迟一拍让 URLSession delegate 的 didCloseWith / didCompleteWithError 先写入精确 closeCode 或 HTTP 状态码。
                    DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 0.02) { [weak self] in
                        guard let self = self else {
                            callback(.failure(error))
                            return
                        }
                        self.lock.lock()
                        let refined = self.terminalError
                        self.lock.unlock()
                        if let refined = refined {
                            callback(.failure(refined))
                        } else if self.task.closeCode != .invalid,
                                  let closeMapped = RelayConnectionError.fromWebSocketCloseCode(self.task.closeCode.rawValue) {
                            callback(.failure(closeMapped))
                        } else {
                            callback(.failure(error))
                        }
                    }
                }
            }
        }
    }

    /// 等待中继下发文本控制帧 `{"type":"paired","v":1}`。
    public func waitForPairedControlFrame(
        completion: @escaping @Sendable (Result<Void, Error>) -> Void
    ) {
        receiveMessage { [weak self] result in
            switch result {
            case .success(let message):
                switch message {
                case .text(let text):
                    if RelayControlMessage.parsePairedControlFrame(text) {
                        completion(.success(()))
                    } else {
                        // 忽略未来版本可能扩展的其他文本控制帧，继续等待 paired。
                        self?.waitForPairedControlFrame(completion: completion)
                    }
                case .binary:
                    // 配对完成前不应收到二进制载荷；忽略并继续等待控制帧。
                    self?.waitForPairedControlFrame(completion: completion)
                }
            case .failure(let error):
                completion(.failure(error))
            }
        }
    }

    public func sendBinary(_ data: Data, completion: @escaping @Sendable (Error?) -> Void) {
        lock.lock()
        if let err = terminalError {
            lock.unlock()
            completion(err)
            return
        }
        if isClosed {
            lock.unlock()
            completion(TransportError.connectionClosed)
            return
        }
        lock.unlock()

        task.send(.data(data)) { [weak self] error in
            if let error = error {
                self?.lock.lock()
                let refined = self?.terminalError
                self?.lock.unlock()
                completion(refined ?? error)
            } else {
                completion(nil)
            }
        }
    }

    public func sendPing(completion: @escaping @Sendable (Error?) -> Void) {
        lock.lock()
        if isClosed {
            lock.unlock()
            completion(TransportError.connectionClosed)
            return
        }
        lock.unlock()
        task.sendPing(pongReceiveHandler: completion)
    }

    public func close() {
        lock.lock()
        guard !isClosed else {
            lock.unlock()
            return
        }
        isClosed = true
        let opened = didOpen
        let timeoutItem = handshakeTimeoutWorkItem
        handshakeTimeoutWorkItem = nil
        let openCallback = handshakeCompletion
        handshakeCompletion = nil
        let receivers = pendingReceiveCallbacks
        pendingReceiveCallbacks.removeAll()
        lock.unlock()

        timeoutItem?.cancel()
        multiplexer?.unregister(taskIdentifier: task.taskIdentifier)
        if opened {
            task.cancel(with: .normalClosure, reason: nil)
        } else {
            task.cancel()
        }
        openCallback?(.failure(TransportError.connectionClosed))
        for receiver in receivers {
            receiver(.failure(TransportError.connectionClosed))
        }
    }

    private static func sanitizedErrorReason(_ error: Error?) -> String? {
        guard let error = error else { return nil }
        let nsError = error as NSError
        // URLError 的 localizedDescription 不含请求头（Authorization），但可能含完整 URL（带 room 查询参数），因此只保留错误码摘要。
        if nsError.domain == NSURLErrorDomain {
            switch nsError.code {
            case NSURLErrorCannotFindHost, NSURLErrorDNSLookupFailed:
                return "无法解析中继域名"
            case NSURLErrorCannotConnectToHost:
                return "无法连接到中继主机"
            case NSURLErrorTimedOut:
                return "连接中继超时"
            case NSURLErrorNotConnectedToInternet, NSURLErrorNetworkConnectionLost:
                return "当前网络不可用或连接中断"
            case NSURLErrorServerCertificateUntrusted,
                 NSURLErrorServerCertificateHasBadDate,
                 NSURLErrorServerCertificateHasUnknownRoot,
                 NSURLErrorSecureConnectionFailed:
                return "中继 TLS 证书或安全连接校验失败"
            default:
                return "网络错误（URLError \(nsError.code)）"
            }
        }
        return "网络错误（\(nsError.domain) \(nsError.code)）"
    }
}

fileprivate final class RelayURLSessionMultiplexer: NSObject, URLSessionWebSocketDelegate, URLSessionTaskDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var connectionsByTaskID: [Int: URLSessionRelayWebSocketConnection] = [:]

    func register(connection: URLSessionRelayWebSocketConnection, for taskIdentifier: Int) {
        lock.lock()
        connectionsByTaskID[taskIdentifier] = connection
        lock.unlock()
    }

    func unregister(taskIdentifier: Int) {
        lock.lock()
        connectionsByTaskID.removeValue(forKey: taskIdentifier)
        lock.unlock()
    }

    private func lookup(taskIdentifier: Int, remove: Bool = false) -> URLSessionRelayWebSocketConnection? {
        lock.lock()
        defer { lock.unlock() }
        if remove {
            return connectionsByTaskID.removeValue(forKey: taskIdentifier)
        }
        return connectionsByTaskID[taskIdentifier]
    }

    func urlSession(
        _ session: URLSession,
        webSocketTask: URLSessionWebSocketTask,
        didOpenWithProtocol protocolName: String?
    ) {
        lookup(taskIdentifier: webSocketTask.taskIdentifier)?.handleDidOpen()
    }

    func urlSession(
        _ session: URLSession,
        webSocketTask: URLSessionWebSocketTask,
        didCloseWith closeCode: URLSessionWebSocketTask.CloseCode,
        reason: Data?
    ) {
        lookup(taskIdentifier: webSocketTask.taskIdentifier)?.handleDidClose(closeCode: closeCode.rawValue)
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didCompleteWithError error: Error?
    ) {
        lookup(taskIdentifier: task.taskIdentifier, remove: true)?.handleDidComplete(task: task, error: error)
    }
}
