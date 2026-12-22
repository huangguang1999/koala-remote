import Foundation
import Darwin
import KoalaShared

private final class UsbmuxdListenState {
    private let lock = NSLock()
    private var running = false
    private var generation: UInt64 = 0
    private var listenFileDescriptor: Int32 = -1
    private let closeHandler: (Int32) -> Int32
    private let shutdownHandler: (Int32, Int32) -> Int32

    init(
        closeHandler: @escaping (Int32) -> Int32,
        shutdownHandler: @escaping (Int32, Int32) -> Int32
    ) {
        self.closeHandler = closeHandler
        self.shutdownHandler = shutdownHandler
    }

    func begin() -> UInt64? {
        lock.lock()
        defer { lock.unlock() }
        guard !running else { return nil }
        generation &+= 1
        running = true
        return generation
    }

    func isRunning(generation expectedGeneration: UInt64? = nil) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard running else { return false }
        if let expectedGeneration {
            return generation == expectedGeneration
        }
        return true
    }

    func installListenFileDescriptor(_ fileDescriptor: Int32, generation expectedGeneration: UInt64) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard running, generation == expectedGeneration else { return false }
        listenFileDescriptor = fileDescriptor
        return true
    }

    func stop() {
        lock.lock()
        defer { lock.unlock() }
        running = false
        let fileDescriptor = listenFileDescriptor
        listenFileDescriptor = -1
        if fileDescriptor >= 0 {
            // Keep shutdown and the listener's close mutually exclusive. Otherwise
            // a peer EOF could close and reuse the number before this shutdown.
            _ = shutdownHandler(fileDescriptor, SHUT_RDWR)
        }
    }

    func closeListenFileDescriptor(_ fileDescriptor: Int32) {
        lock.lock()
        defer { lock.unlock() }
        if listenFileDescriptor == fileDescriptor {
            listenFileDescriptor = -1
        }
        _ = closeHandler(fileDescriptor)
    }
}

/// A repeating retry timer that `UsbmuxdDeviceConnector` cancels before it arms the next one.
protocol UsbmuxdRetryTimer: AnyObject {
    func cancel()
}

/// Arms a repeating retry timer whose handler runs on `queue`, first after `initialDelay` and then
/// every `interval`. Production uses a `DispatchSourceTimer`. Tests pass a manual clock, so the
/// retry schedule they check is counted in virtual time and does not depend on how long a busy
/// machine takes to fire a timer or run a queued block.
typealias UsbmuxdRetryTimerFactory = (
    _ queue: DispatchQueue,
    _ initialDelay: DispatchTimeInterval,
    _ interval: DispatchTimeInterval,
    _ handler: @escaping () -> Void
) -> UsbmuxdRetryTimer

private final class DispatchUsbmuxdRetryTimer: UsbmuxdRetryTimer {
    private let source: DispatchSourceTimer

    init(
        queue: DispatchQueue,
        initialDelay: DispatchTimeInterval,
        interval: DispatchTimeInterval,
        handler: @escaping () -> Void
    ) {
        source = DispatchSource.makeTimerSource(queue: queue)
        source.schedule(deadline: .now() + initialDelay, repeating: interval)
        source.setEventHandler(handler: handler)
        source.resume()
    }

    func cancel() {
        source.cancel()
    }
}

/// One tunnel attempt the connector made to a device. The session that runs on the tunnel hands it back to
/// `UsbmuxdDeviceConnector.notifyDeviceSessionEnded(_:wasAuthenticated:)` when it ends.
public struct UsbmuxdTunnelTicket: Equatable, Sendable {
    public let deviceIdentifier: Int
    let attemptIdentifier: UInt64
}

public final class UsbmuxdDeviceConnector {
    public let socketPath: String
    public let devicePort: UInt16
    private let workQueue = DispatchQueue(label: KoalaIdentifiers.queueLabel("usbmuxd"), qos: .utility)
    private let listenState: UsbmuxdListenState

    private var attachedDevicesByID: [Int: UsbmuxdDeviceRecord] = [:]
    /// The attempt that holds each device: a device with an entry gets no new tunnel. Only the end of that
    /// attempt frees the device, so a session that ends after a wake or a reattachment already started a newer
    /// tunnel cannot free the device under it and start a second tunnel to the same phone.
    private var tunnelAttemptByDeviceID: [Int: UInt64] = [:]
    private var lastTunnelAttemptIdentifier: UInt64 = 0
    private var retryTimer: UsbmuxdRetryTimer?
    private let makeRetryTimer: UsbmuxdRetryTimerFactory
    /// Runs each blocking tunnel attempt. Production uses the global user-interactive queue; tests
    /// pass a serial queue they can wait on.
    private let tunnelAttemptQueue: DispatchQueue
    // nil allows a failure to start a fast window. Zero keeps the normal schedule
    // after the budget is exhausted until an explicit session/wake event resets it.
    private var fastRetriesRemaining: Int?
    private let tunnelOpener: TunnelOpener

    private static let normalRetryInterval = DispatchTimeInterval.milliseconds(1500)
    private static let fastRetryInterval = DispatchTimeInterval.milliseconds(250)
    private static let maximumFastRetryCount = 20
    /// 快速窗口耗尽后，同一设备连续未认证结束仍按原 1.5 秒间隔重试若干次；之后逐次翻倍，最多拉长到该上限，避免一直每秒重连刷日志。
    private static let maximumSlowRetryIntervalSeconds: Double = 30.0
    private static let normalRetryIntervalSeconds: Double = 1.5
    private static let slowBackoffFreeUnauthenticatedEnds = 2
    private var unauthenticatedEndsAfterFastWindow = 0

    private var currentNormalRetryIntervalSeconds: Double {
        let extra = unauthenticatedEndsAfterFastWindow - Self.slowBackoffFreeUnauthenticatedEnds
        guard extra > 0 else { return Self.normalRetryIntervalSeconds }
        return min(
            Self.maximumSlowRetryIntervalSeconds,
            Self.normalRetryIntervalSeconds * pow(2.0, Double(min(extra, 8)))
        )
    }

    private var currentNormalRetryInterval: DispatchTimeInterval {
        .milliseconds(Int(currentNormalRetryIntervalSeconds * 1000))
    }

    typealias TunnelOpener = (
        _ socketPath: String,
        _ deviceIdentifier: Int,
        _ hostPort: UInt16
    ) throws -> (fileDescriptor: Int32, leftoverBytes: Data)

    /// Receives each tunnel that opened. The device gets no other tunnel until the session on this one ends and
    /// its ticket is passed to `notifyDeviceSessionEnded(_:wasAuthenticated:)`, so every path that ends the
    /// session, including closing it because the phone never authenticated, must report it.
    public var onTunnelEstablished: ((PosixSocketTransportChannel, UsbmuxdDeviceRecord, UsbmuxdTunnelTicket) -> Void)?
    public var onLog: ((String) -> Void)?

    public convenience init(
        socketPath: String = "/var/run/usbmuxd",
        devicePort: UInt16 = ProtocolConstants.defaultUSBDevicePort
    ) {
        self.init(
            socketPath: socketPath,
            devicePort: devicePort,
            closeFileDescriptor: Darwin.close,
            shutdownFileDescriptor: Darwin.shutdown
        )
    }

    init(
        socketPath: String,
        devicePort: UInt16 = ProtocolConstants.defaultUSBDevicePort,
        closeFileDescriptor: @escaping (Int32) -> Int32 = Darwin.close,
        shutdownFileDescriptor: @escaping (Int32, Int32) -> Int32 = Darwin.shutdown,
        tunnelOpener: TunnelOpener? = nil,
        retryTimerFactory: UsbmuxdRetryTimerFactory? = nil,
        tunnelAttemptQueue: DispatchQueue? = nil
    ) {
        self.socketPath = socketPath
        self.devicePort = devicePort
        self.listenState = UsbmuxdListenState(
            closeHandler: closeFileDescriptor,
            shutdownHandler: shutdownFileDescriptor
        )
        self.tunnelOpener = tunnelOpener ?? Self.openDevicePortTunnel
        self.makeRetryTimer = retryTimerFactory ?? { queue, initialDelay, interval, handler in
            DispatchUsbmuxdRetryTimer(queue: queue, initialDelay: initialDelay, interval: interval, handler: handler)
        }
        self.tunnelAttemptQueue = tunnelAttemptQueue ?? DispatchQueue.global(qos: .userInteractive)
    }

    deinit {
        retryTimer?.cancel()
        listenState.stop()
    }

    public func start() {
        workQueue.async { [weak self] in
            guard let self, let generation = self.listenState.begin() else { return }
            self.startListenLoop(generation: generation)
            self.startPeriodicConnectTimer()
        }
    }

    public func stop() {
        // Keep the object alive until this explicit cleanup has run. The listener
        // itself only holds listenState, not the connector, across blocking reads.
        workQueue.async {
            self.listenState.stop()
            self.retryTimer?.cancel()
            self.retryTimer = nil
            self.fastRetriesRemaining = nil
            self.attachedDevicesByID.removeAll()
            self.tunnelAttemptByDeviceID.removeAll()
            self.unauthenticatedEndsAfterFastWindow = 0
        }
    }

    private func startPeriodicConnectTimer(
        initialDelay: DispatchTimeInterval = .milliseconds(800),
        preservingFastRetryState: Bool = false
    ) {
        if !preservingFastRetryState {
            fastRetriesRemaining = nil
            unauthenticatedEndsAfterFastWindow = 0
        }
        retryTimer?.cancel()
        retryTimer = makeRetryTimer(workQueue, initialDelay, currentNormalRetryInterval) { [weak self] in
            self?.attemptConnectForIdleDevices()
        }
    }

    private func startFastRetryTimer(force: Bool = false) {
        guard listenState.isRunning(), force || fastRetriesRemaining == nil else { return }
        fastRetriesRemaining = Self.maximumFastRetryCount
        retryTimer?.cancel()
        retryTimer = makeRetryTimer(workQueue, Self.fastRetryInterval, Self.fastRetryInterval) { [weak self] in
            guard let self, let remaining = self.fastRetriesRemaining, remaining > 0 else { return }
            self.fastRetriesRemaining = remaining - 1
            self.attemptConnectForIdleDevices()
            if remaining == 1 {
                self.startPeriodicConnectTimer(
                    initialDelay: .milliseconds(Int(self.currentNormalRetryIntervalSeconds * 1000)),
                    preservingFastRetryState: true
                )
            }
        }
    }

    private func startListenLoop(generation: UInt64) {
        let listenState = self.listenState
        let socketPath = self.socketPath
        DispatchQueue.global(qos: .utility).async { [weak self] in
            while listenState.isRunning(generation: generation) {
                var fileDescriptor: Int32 = -1
                do {
                    let fd = try Self.openUnixSocket(path: socketPath)
                    fileDescriptor = fd
                    guard listenState.installListenFileDescriptor(fd, generation: generation) else {
                        break
                    }
                    let listenPacket = try UsbmuxdPacketCodec.makeListenPacket(tag: 1)
                    try Self.writeAll(fileDescriptor: fd, data: listenPacket)

                    var streamDecoder = UsbmuxdStreamDecoder()
                    var readBuffer = [UInt8](repeating: 0, count: 16 * 1024)

                    // Do not promote weak self across this blocking read. deinit can
                    // synchronously shut down the socket and wake us if the caller
                    // releases the connector without making an explicit stop call.
                    while listenState.isRunning(generation: generation) {
                        let count = Darwin.read(fd, &readBuffer, readBuffer.count)
                        if count <= 0 {
                            break
                        }
                        let messages = try streamDecoder.append(Data(readBuffer[0..<count]))
                        if let self {
                            self.workQueue.async { [weak self] in
                                guard let self,
                                      self.listenState.isRunning(generation: generation) else { return }
                                for message in messages {
                                    self.handleListenMessage(message)
                                }
                            }
                        }
                    }
                } catch {
                    if listenState.isRunning(generation: generation) {
                        self?.onLog?("[USB] usbmuxd 监听重连中：\(error.localizedDescription)")
                    }
                }

                // This loop is the sole close owner. stop/deinit only shutdown the
                // descriptor to wake read, then remove it from the shared state.
                if fileDescriptor >= 0 {
                    listenState.closeListenFileDescriptor(fileDescriptor)
                }
                if listenState.isRunning(generation: generation) {
                    Thread.sleep(forTimeInterval: 2.0)
                }
            }
        }
    }

    private func handleListenMessage(_ message: UsbmuxdInboundMessage) {
        switch message {
        case .deviceAttached(let record) where record.isUSBConnection:
            attachedDevicesByID[record.deviceIdentifier] = record
            onLog?("[USB] 检测到 iPhone 已插线：deviceID=\(record.deviceIdentifier) serial=\(record.serialNumber)")
            // A fresh attachment is a new opportunity to catch the iPhone app
            // shortly after it starts listening, even if an earlier budget ran out.
            unauthenticatedEndsAfterFastWindow = 0
            startPeriodicConnectTimer()
            attemptConnect(to: record)

        case .deviceDetached(let deviceID):
            attachedDevicesByID.removeValue(forKey: deviceID)
            tunnelAttemptByDeviceID.removeValue(forKey: deviceID)
            onLog?("[USB] iPhone 已拔出：deviceID=\(deviceID)")

        default:
            break
        }
    }

    private func attemptConnectForIdleDevices() {
        guard listenState.isRunning() else { return }
        for (deviceID, record) in attachedDevicesByID where tunnelAttemptByDeviceID[deviceID] == nil {
            attemptConnect(to: record)
        }
    }

    private func attemptConnect(to device: UsbmuxdDeviceRecord) {
        guard tunnelAttemptByDeviceID[device.deviceIdentifier] == nil else { return }
        lastTunnelAttemptIdentifier &+= 1
        let ticket = UsbmuxdTunnelTicket(
            deviceIdentifier: device.deviceIdentifier,
            attemptIdentifier: lastTunnelAttemptIdentifier
        )
        tunnelAttemptByDeviceID[device.deviceIdentifier] = ticket.attemptIdentifier

        tunnelAttemptQueue.async { [weak self] in
            guard let self = self else { return }
            let socketPath = self.socketPath
            let devicePort = self.devicePort
            let tunnelOpener = self.tunnelOpener
            do {
                let (tunnelFD, leftoverBytes) = try tunnelOpener(
                    socketPath,
                    device.deviceIdentifier,
                    devicePort
                )
                let channel = PosixSocketTransportChannel(
                    fileDescriptor: tunnelFD,
                    description: "usb://\(device.serialNumber):\(devicePort)",
                    initialBufferedBytes: leftoverBytes
                )
                self.onLog?("[USB] 已通过 usbmuxd 连通 iPhone 端口 \(devicePort)（\(device.serialNumber)）")
                if let onTunnelEstablished = self.onTunnelEstablished {
                    onTunnelEstablished(channel, device, ticket)
                } else {
                    // Nobody runs a session on it, so nobody would ever report its end and the device would get
                    // no tunnel again.
                    channel.close()
                    self.notifyDeviceSessionEnded(ticket, wasAuthenticated: false)
                }
            } catch {
                self.workQueue.async {
                    guard self.releaseTunnel(ticket) else { return }
                    self.startFastRetryTimer()
                }
            }
        }
    }

    /// Frees the device if `ticket` is the attempt that holds it. Returns false for an older attempt, whose end
    /// must not schedule anything: the device already has a newer tunnel, or it was detached.
    private func releaseTunnel(_ ticket: UsbmuxdTunnelTicket) -> Bool {
        guard tunnelAttemptByDeviceID[ticket.deviceIdentifier] == ticket.attemptIdentifier else { return false }
        tunnelAttemptByDeviceID.removeValue(forKey: ticket.deviceIdentifier)
        return true
    }

    /// Waits until every block already queued on the work queue has run. Tests call it after a
    /// timer firing or a usbmuxd message, so the retry state is settled before virtual time moves
    /// on. Never call it from the work queue.
    internal func flushWorkQueueForTesting() {
        workQueue.sync {}
    }

    /// 唤醒后立即重试已附着的设备；usbmuxd 监听循环本身仍保留既有的自动重连。
    public func recoverAfterWake() {
        workQueue.async { [weak self] in
            guard let self = self, self.listenState.isRunning() else { return }
            // A tunnel from before the sleep may be dead without an EOF. Its session ends later through the
            // server's watchdog; that end is ignored because the device then holds the attempt started here.
            self.tunnelAttemptByDeviceID.removeAll()
            self.attemptConnectForIdleDevices()
            self.startPeriodicConnectTimer()
        }
    }

    /// Reports that the session on the tunnel `ticket` names has ended, so the device can get a new tunnel. The
    /// end of an older tunnel than the one that holds the device is ignored.
    public func notifyDeviceSessionEnded(_ ticket: UsbmuxdTunnelTicket, wasAuthenticated: Bool) {
        workQueue.async { [weak self] in
            guard let self, self.releaseTunnel(ticket) else { return }
            if wasAuthenticated {
                // 认证成功后立即复位未认证退避，并沿用原有「已认证断开立刻快速重连」行为。
                self.unauthenticatedEndsAfterFastWindow = 0
                self.startFastRetryTimer(force: true)
                return
            }
            self.startFastRetryTimer()
            if (self.fastRetriesRemaining ?? 0) > 0 {
                // 仍在原有快速重试预算内：不计数、不重置预算。
                self.unauthenticatedEndsAfterFastWindow = 0
                return
            }
            self.unauthenticatedEndsAfterFastWindow += 1
            // 快速窗口已耗尽：按连续未认证次数拉长普通重试间隔（1.5s ×2 → 3s → 6s … 最多 30s）。
            // 必须保留快速重试「已耗尽」标记，否则下一次未认证结束会重新打开快速窗口并清零退避计数。
            self.startPeriodicConnectTimer(
                initialDelay: self.currentNormalRetryInterval,
                preservingFastRetryState: true
            )
        }
    }

    public static func openDevicePortTunnel(
        socketPath: String = "/var/run/usbmuxd",
        deviceIdentifier: Int,
        hostPort: UInt16
    ) throws -> (fileDescriptor: Int32, leftoverBytes: Data) {
        let fd = try openUnixSocket(path: socketPath)
        do {
            let connectPacket = try UsbmuxdPacketCodec.makeConnectPacket(
                tag: 100,
                deviceIdentifier: deviceIdentifier,
                hostPort: hostPort
            )
            try writeAll(fileDescriptor: fd, data: connectPacket)

            // Read exact 16-byte usbmuxd response header first so we never swallow Koala stream bytes!
            let headerData = try readExact(fileDescriptor: fd, count: UsbmuxdPacketCodec.headerByteCount)
            let headerBytes = Array(headerData)
            let totalLength = Int(UsbmuxdPacketCodec.readUInt32LittleEndian(headerBytes, offset: 0))
            guard totalLength >= UsbmuxdPacketCodec.headerByteCount,
                  totalLength <= Int(UsbmuxdPacketCodec.maximumPacketByteCount) else {
                throw UsbmuxdError.invalidHeaderLength(UInt32(clamping: totalLength))
            }
            let bodyLength = totalLength - UsbmuxdPacketCodec.headerByteCount
            let bodyData = try readExact(fileDescriptor: fd, count: bodyLength)
            var fullPacket = Data(capacity: totalLength)
            fullPacket.append(headerData)
            fullPacket.append(bodyData)

            let response = try UsbmuxdPacketCodec.parseInboundMessage(from: fullPacket)
            guard case .result(_, let resultCode) = response else {
                throw UsbmuxdError.invalidPropertyList
            }
            guard resultCode == 0 else {
                throw UsbmuxdError.connectRejected(resultCode: resultCode)
            }
            return (fd, Data())
        } catch {
            Darwin.close(fd)
            throw error
        }
    }

    private static func openUnixSocket(path: String) throws -> Int32 {
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw UsbmuxdError.socketConnectionFailed(String(cString: strerror(errno)))
        }
        var noSigPipe: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))

        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutablePointer(to: &address.sun_path) { sunPathPtr in
            path.withCString { cStr in
                let raw = UnsafeMutableRawPointer(sunPathPtr).assumingMemoryBound(to: CChar.self)
                strncpy(raw, cStr, 103)
            }
        }
        let addrLen = socklen_t(MemoryLayout<sockaddr_un>.size)
        let connectResult = withUnsafePointer(to: &address) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.connect(fd, sockPtr, addrLen)
            }
        }
        if connectResult != 0 {
            let msg = String(cString: strerror(errno))
            Darwin.close(fd)
            throw UsbmuxdError.socketConnectionFailed(msg)
        }
        return fd
    }

    private static func writeAll(fileDescriptor: Int32, data: Data) throws {
        var sent = 0
        try data.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return }
            while sent < rawBuf.count {
                let n = Darwin.send(fileDescriptor, base.advanced(by: sent), rawBuf.count - sent, 0)
                if n > 0 {
                    sent += n
                } else if n < 0 && errno == EINTR {
                    continue
                } else {
                    throw UsbmuxdError.socketConnectionFailed(String(cString: strerror(errno)))
                }
            }
        }
    }

    private static func readExact(fileDescriptor: Int32, count: Int) throws -> Data {
        guard count > 0 else { return Data() }
        var bytes = [UInt8](repeating: 0, count: count)
        var offset = 0
        while offset < count {
            let n = bytes.withUnsafeMutableBytes { ptr in
                Darwin.recv(fileDescriptor, ptr.baseAddress!.advanced(by: offset), count - offset, 0)
            }
            if n > 0 {
                offset += n
            } else if n < 0 && errno == EINTR {
                continue
            } else {
                throw UsbmuxdError.socketConnectionFailed("usbmuxd EOF")
            }
        }
        return Data(bytes)
    }
}
