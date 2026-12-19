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

public final class UsbmuxdDeviceConnector {
    public let socketPath: String
    public let devicePort: UInt16
    private let workQueue = DispatchQueue(label: KoalaIdentifiers.queueLabel("usbmuxd"), qos: .utility)
    private let listenState: UsbmuxdListenState

    private var attachedDevicesByID: [Int: UsbmuxdDeviceRecord] = [:]
    private var connectedDeviceIDs: Set<Int> = []
    private var retryTimer: DispatchSourceTimer?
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

    public var onTunnelEstablished: ((PosixSocketTransportChannel, UsbmuxdDeviceRecord) -> Void)?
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
        tunnelOpener: TunnelOpener? = nil
    ) {
        self.socketPath = socketPath
        self.devicePort = devicePort
        self.listenState = UsbmuxdListenState(
            closeHandler: closeFileDescriptor,
            shutdownHandler: shutdownFileDescriptor
        )
        self.tunnelOpener = tunnelOpener ?? Self.openDevicePortTunnel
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
            self.connectedDeviceIDs.removeAll()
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
        let timer = DispatchSource.makeTimerSource(queue: workQueue)
        timer.schedule(deadline: .now() + initialDelay, repeating: currentNormalRetryInterval)
        timer.setEventHandler { [weak self] in
            self?.attemptConnectForIdleDevices()
        }
        retryTimer = timer
        timer.resume()
    }

    private func startFastRetryTimer(force: Bool = false) {
        guard listenState.isRunning(), force || fastRetriesRemaining == nil else { return }
        fastRetriesRemaining = Self.maximumFastRetryCount
        retryTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: workQueue)
        timer.schedule(deadline: .now() + Self.fastRetryInterval, repeating: Self.fastRetryInterval)
        timer.setEventHandler { [weak self] in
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
        retryTimer = timer
        timer.resume()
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
            connectedDeviceIDs.remove(deviceID)
            onLog?("[USB] iPhone 已拔出：deviceID=\(deviceID)")

        default:
            break
        }
    }

    private func attemptConnectForIdleDevices() {
        guard listenState.isRunning() else { return }
        for (deviceID, record) in attachedDevicesByID where !connectedDeviceIDs.contains(deviceID) {
            attemptConnect(to: record)
        }
    }

    private func attemptConnect(to device: UsbmuxdDeviceRecord) {
        guard !connectedDeviceIDs.contains(device.deviceIdentifier) else { return }
        connectedDeviceIDs.insert(device.deviceIdentifier)

        DispatchQueue.global(qos: .userInteractive).async { [weak self] in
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
                self.onTunnelEstablished?(channel, device)
            } catch {
                self.workQueue.async {
                    self.connectedDeviceIDs.remove(device.deviceIdentifier)
                    self.startFastRetryTimer()
                }
            }
        }
    }

    /// 唤醒后立即重试已附着的设备；usbmuxd 监听循环本身仍保留既有的自动重连。
    public func recoverAfterWake() {
        workQueue.async { [weak self] in
            guard let self = self, self.listenState.isRunning() else { return }
            self.connectedDeviceIDs.removeAll()
            self.attemptConnectForIdleDevices()
            self.startPeriodicConnectTimer()
        }
    }

    public func notifyDeviceSessionEnded(deviceIdentifier: Int, wasAuthenticated: Bool) {
        workQueue.async { [weak self] in
            guard let self else { return }
            self.connectedDeviceIDs.remove(deviceIdentifier)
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
