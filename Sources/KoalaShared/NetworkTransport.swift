import Foundation
import Network
import Security
import Darwin

public enum TransportError: Error, LocalizedError {
    case connectionClosed
    case connectionTimedOut
    case connectionFailed(String)
    case socketWriteFailed(String)
    case invalidPort(UInt16)
    case missingSecretForTLS

    public var errorDescription: String? {
        switch self {
        case .connectionClosed:
            return "网络连接已关闭"
        case .connectionTimedOut:
            return "连接超时：不在同一网络，或者防火墙拦住了"
        case .connectionFailed(let detail):
            return "网络连接失败：\(detail)"
        case .socketWriteFailed(let detail):
            return "Socket 写入失败：\(detail)"
        case .invalidPort(let port):
            return "非法端口号：\(port)"
        case .missingSecretForTLS:
            return "启用 TLS-PSK 时必须提供有效配对密钥"
        }
    }
}

public enum NetworkParametersBuilder {
    public static func makeParameters(
        enableTLS: Bool,
        masterSecret: Data?,
        loopbackOnlyPort: UInt16? = nil
    ) throws -> NWParameters {
        let tcpOptions = NWProtocolTCP.Options()
        tcpOptions.noDelay = true
        tcpOptions.enableKeepalive = true
        tcpOptions.keepaliveIdle = 10

        let parameters: NWParameters
        if enableTLS {
            guard let masterSecret = masterSecret else {
                throw TransportError.missingSecretForTLS
            }
            let pskBytes = try PairingCrypto.deriveTLSPreSharedKey(from: masterSecret)
            let tlsOptions = NWProtocolTLS.Options()
            let secOptions = tlsOptions.securityProtocolOptions

            let pskNSData = pskBytes as NSData
            let pskDispatchData = DispatchData(
                bytes: UnsafeRawBufferPointer(start: pskNSData.bytes, count: pskNSData.length)
            )
            let identityNSData = Data(PairingCredentials.pskIdentity.utf8) as NSData
            let identityDispatchData = DispatchData(
                bytes: UnsafeRawBufferPointer(start: identityNSData.bytes, count: identityNSData.length)
            )

            sec_protocol_options_set_min_tls_protocol_version(secOptions, .TLSv12)
            sec_protocol_options_set_max_tls_protocol_version(secOptions, .TLSv12)
            sec_protocol_options_add_pre_shared_key(
                secOptions,
                pskDispatchData as __DispatchData,
                identityDispatchData as __DispatchData
            )
            sec_protocol_options_append_tls_ciphersuite(
                secOptions,
                tls_ciphersuite_t(rawValue: UInt16(TLS_PSK_WITH_AES_128_GCM_SHA256))!
            )
            sec_protocol_options_append_tls_ciphersuite(
                secOptions,
                tls_ciphersuite_t(rawValue: UInt16(TLS_PSK_WITH_AES_256_GCM_SHA384))!
            )
            parameters = NWParameters(tls: tlsOptions, tcp: tcpOptions)
        } else {
            parameters = NWParameters(tls: nil, tcp: tcpOptions)
        }

        if let portValue = loopbackOnlyPort {
            let resolvedPort: NWEndpoint.Port? = (portValue == 0) ? .any : NWEndpoint.Port(rawValue: portValue)
            guard let nwPort = resolvedPort else {
                throw TransportError.invalidPort(portValue)
            }
            parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: nwPort)
            parameters.acceptLocalOnly = true
        }
        return parameters
    }
}

public protocol MessageTransportChannel: AnyObject {
    var remoteDescription: String { get }
    var onMessage: ((ProtocolMessage) -> Void)? { get set }
    var onDisconnect: ((Error?) -> Void)? { get set }
    func start()
    func send(_ message: ProtocolMessage, completion: ((Error?) -> Void)?)
    func close()
}

public extension MessageTransportChannel {
    func send(_ message: ProtocolMessage) {
        send(message, completion: nil)
    }
}

public final class NWConnectionTransportChannel: MessageTransportChannel {
    public let connection: NWConnection
    private let queue: DispatchQueue
    private var streamDecoder = ProtocolFrameStreamDecoder()
    private var isClosed = false
    private var hasNotifiedDisconnect = false

    public var onMessage: ((ProtocolMessage) -> Void)?
    public var onDisconnect: ((Error?) -> Void)?
    public var onReady: (() -> Void)?
    /// Invoked when `NWConnection` enters `.waiting(error)` (e.g. ECONNREFUSED or ENETUNREACH on iOS),
    /// allowing outbound direct-connection attempts to fail fast with a concrete reason instead of hanging.
    public var onWaiting: ((NWError) -> Void)?

    public var remoteDescription: String {
        String(describing: connection.endpoint)
    }

    public init(
        connection: NWConnection,
        queue: DispatchQueue = DispatchQueue(label: KoalaIdentifiers.queueLabel("nwchannel"), qos: .userInteractive)
    ) {
        self.connection = connection
        self.queue = queue
    }

    deinit {
        connection.cancel()
    }

    public func start() {
        connection.stateUpdateHandler = { [weak self] state in
            guard let self = self else { return }
            switch state {
            case .ready:
                self.onReady?()
                self.receiveNextChunk()
            case .waiting(let error):
                self.onWaiting?(error)
            case .failed(let error):
                self.notifyDisconnectOnce(error)
            case .cancelled:
                self.notifyDisconnectOnce(nil)
            default:
                break
            }
        }
        connection.start(queue: queue)
    }

    private func receiveNextChunk() {
        guard !isClosed else { return }
        connection.receive(minimumIncompleteLength: 1, maximumLength: 256 * 1024) { [weak self] content, _, isComplete, error in
            guard let self = self else { return }
            if let data = content, !data.isEmpty {
                do {
                    let messages = try self.streamDecoder.append(data)
                    for message in messages {
                        self.onMessage?(message)
                    }
                } catch {
                    self.close()
                    self.notifyDisconnectOnce(error)
                    return
                }
            }
            if let error = error {
                self.notifyDisconnectOnce(error)
                return
            }
            if isComplete {
                self.notifyDisconnectOnce(nil)
                return
            }
            self.receiveNextChunk()
        }
    }

    public func send(_ message: ProtocolMessage, completion: ((Error?) -> Void)? = nil) {
        let frameData = message.encodeFrame()
        queue.async { [weak self] in
            guard let self = self, !self.isClosed else {
                completion?(TransportError.connectionClosed)
                return
            }
            self.connection.send(content: frameData, completion: .contentProcessed { error in
                completion?(error)
            })
        }
    }

    public func close() {
        queue.async {
            guard !self.isClosed else { return }
            self.isClosed = true
            self.connection.cancel()
        }
    }

    private func notifyDisconnectOnce(_ error: Error?) {
        guard !hasNotifiedDisconnect else { return }
        hasNotifiedDisconnect = true
        isClosed = true
        onDisconnect?(error)
    }
}

public final class PosixSocketTransportChannel: MessageTransportChannel {
    /// How long one frame may wait for the peer to accept any bytes before the connection is treated as dead.
    static let maximumSendStallNanoseconds: UInt64 = 5_000_000_000

    private var fileDescriptor: Int32
    private let labelDescription: String
    private let ioQueue: DispatchQueue
    private let writeQueue = DispatchQueue(label: KoalaIdentifiers.queueLabel("posixchannel.write"), qos: .userInteractive)
    private let writeLock = NSLock()
    private var readSource: DispatchSourceRead?
    private var streamDecoder = ProtocolFrameStreamDecoder()
    private var isClosed = false
    private var hasNotifiedDisconnect = false

    public var onMessage: ((ProtocolMessage) -> Void)?
    public var onDisconnect: ((Error?) -> Void)?

    public var remoteDescription: String {
        labelDescription
    }

    public init(
        fileDescriptor: Int32,
        description: String,
        initialBufferedBytes: Data = Data()
    ) {
        self.fileDescriptor = fileDescriptor
        self.labelDescription = description
        self.ioQueue = DispatchQueue(label: KoalaIdentifiers.queueLabel("posixchannel"), qos: .userInteractive)
        var noSigPipe: Int32 = 1
        _ = setsockopt(fileDescriptor, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
        if !initialBufferedBytes.isEmpty {
            _ = try? streamDecoder.append(initialBufferedBytes)
        }
    }

    deinit {
        if let source = readSource {
            readSource = nil
            fileDescriptor = -1
            source.cancel()
        } else if fileDescriptor >= 0 {
            Darwin.close(fileDescriptor)
            fileDescriptor = -1
        }
    }

    public func start() {
        ioQueue.async { [weak self] in
            guard let self = self, !self.isClosed, self.fileDescriptor >= 0 else { return }
            let flags = fcntl(self.fileDescriptor, F_GETFL, 0)
            _ = fcntl(self.fileDescriptor, F_SETFL, flags | O_NONBLOCK)

            let descriptor = self.fileDescriptor
            let source = DispatchSource.makeReadSource(fileDescriptor: descriptor, queue: self.ioQueue)
            source.setEventHandler { [weak self] in
                self?.handleReadable()
            }
            source.setCancelHandler {
                // 取消处理器独立持有描述符值；析构后也能可靠关闭，且不会与 deinit 重复关闭。
                Darwin.close(descriptor)
            }
            self.readSource = source
            source.resume()
        }
    }

    private func handleReadable() {
        guard !isClosed, fileDescriptor >= 0 else { return }
        var tempBuffer = [UInt8](repeating: 0, count: 128 * 1024)
        while true {
            let bytesRead = Darwin.read(fileDescriptor, &tempBuffer, tempBuffer.count)
            if bytesRead > 0 {
                do {
                    let messages = try streamDecoder.append(Data(tempBuffer[0..<bytesRead]))
                    for message in messages {
                        onMessage?(message)
                    }
                } catch {
                    close()
                    notifyDisconnectOnce(error)
                    return
                }
            } else if bytesRead == 0 {
                close()
                notifyDisconnectOnce(nil)
                return
            } else {
                let err = errno
                if err == EAGAIN || err == EWOULDBLOCK || err == EINTR {
                    break
                }
                close()
                notifyDisconnectOnce(TransportError.connectionFailed(String(cString: strerror(err))))
                return
            }
        }
    }

    public func send(_ message: ProtocolMessage, completion: ((Error?) -> Void)? = nil) {
        let frame = message.encodeFrame()
        writeQueue.async { [weak self] in
            guard let self = self else {
                completion?(TransportError.connectionClosed)
                return
            }
            self.writeLock.lock()
            defer { self.writeLock.unlock() }

            guard !self.isClosed, self.fileDescriptor >= 0 else {
                completion?(TransportError.connectionClosed)
                return
            }

            var totalSent = 0
            var stallStartedAtNanoseconds: UInt64?
            let resultError: Error? = frame.withUnsafeBytes { rawBuffer in
                guard let base = rawBuffer.baseAddress else { return nil }
                while totalSent < rawBuffer.count {
                    let pointer = base.advanced(by: totalSent)
                    let written = Darwin.send(self.fileDescriptor, pointer, rawBuffer.count - totalSent, 0)
                    if written > 0 {
                        totalSent += written
                        stallStartedAtNanoseconds = nil
                    } else if written < 0 && errno == EINTR {
                        continue
                    } else if written < 0 && (errno == EAGAIN || errno == EWOULDBLOCK) {
                        // A peer that stops reading (the phone app suspended, or usbmuxd keeping the tunnel open
                        // after the phone closed its end) would otherwise keep this loop polling forever while it
                        // holds `writeLock`, so every later send queues behind it and the session never ends.
                        let now = DispatchTime.now().uptimeNanoseconds
                        if let stallStarted = stallStartedAtNanoseconds {
                            if now - stallStarted >= Self.maximumSendStallNanoseconds {
                                let seconds = Self.maximumSendStallNanoseconds / 1_000_000_000
                                return TransportError.socketWriteFailed("对端超过 \(seconds) 秒没有接收数据")
                            }
                        } else {
                            stallStartedAtNanoseconds = now
                        }
                        var pfd = pollfd(fd: self.fileDescriptor, events: Int16(POLLOUT), revents: 0)
                        _ = poll(&pfd, 1, 500)
                        continue
                    } else {
                        let msg = String(cString: strerror(errno))
                        return TransportError.socketWriteFailed(msg)
                    }
                }
                return nil
            }
            if let error = resultError {
                self.close()
                self.notifyDisconnectOnce(error)
            }
            completion?(resultError)
        }
    }

    public func close() {
        ioQueue.async {
            guard !self.isClosed else { return }
            self.isClosed = true
            if let source = self.readSource {
                self.readSource = nil
                self.fileDescriptor = -1
                source.cancel()
            } else if self.fileDescriptor >= 0 {
                Darwin.close(self.fileDescriptor)
                self.fileDescriptor = -1
            }
            self.notifyDisconnectOnce(nil)
        }
    }

    private func notifyDisconnectOnce(_ error: Error?) {
        guard !hasNotifiedDisconnect else { return }
        hasNotifiedDisconnect = true
        onDisconnect?(error)
    }
}
