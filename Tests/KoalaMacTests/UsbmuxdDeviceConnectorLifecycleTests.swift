import XCTest
import Darwin
import KoalaShared
@testable import KoalaMacKit

private final class T27SocketOperationRecorder {
    private let lock = NSLock()
    private var recordedCloseFileDescriptors: [Int32] = []
    private var recordedShutdownFileDescriptors: [Int32] = []

    var closeFileDescriptors: [Int32] {
        lock.lock()
        defer { lock.unlock() }
        return recordedCloseFileDescriptors
    }

    var shutdownFileDescriptors: [Int32] {
        lock.lock()
        defer { lock.unlock() }
        return recordedShutdownFileDescriptors
    }

    func close(fileDescriptor: Int32) -> Int32 {
        lock.lock()
        recordedCloseFileDescriptors.append(fileDescriptor)
        lock.unlock()
        return Darwin.close(fileDescriptor)
    }

    func shutdown(fileDescriptor: Int32, how: Int32) -> Int32 {
        lock.lock()
        recordedShutdownFileDescriptors.append(fileDescriptor)
        lock.unlock()
        return Darwin.shutdown(fileDescriptor, how)
    }
}

final class T27FakeUsbmuxdServer {
    let socketPath: String
    let receivedListenPacket = XCTestExpectation(description: "fake usbmuxd received complete listen packet")
    let observedEOF = XCTestExpectation(description: "fake usbmuxd observed listener EOF")

    private let directoryURL: URL
    private let lock = NSLock()
    private var serverFileDescriptor: Int32
    private var clientFileDescriptor: Int32 = -1
    private var packet = Data()
    private var isClosed = false

    init() throws {
        directoryURL = URL(fileURLWithPath: "/tmp", isDirectory: true)
            .appendingPathComponent("ps27-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directoryURL, withIntermediateDirectories: true)
        socketPath = directoryURL.appendingPathComponent("s").path
        XCTAssertLessThan(socketPath.utf8CString.count, 104)

        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        serverFileDescriptor = fd

        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        socketPath.withCString { path in
            withUnsafeMutablePointer(to: &address.sun_path) { pathBuffer in
                let destination = UnsafeMutableRawPointer(pathBuffer).assumingMemoryBound(to: CChar.self)
                strncpy(destination, path, 103)
            }
        }
        let bindResult = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { socketAddress in
                Darwin.bind(fd, socketAddress, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bindResult == 0, Darwin.listen(fd, 1) == 0 else {
            let error = NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
            Darwin.close(fd)
            try? FileManager.default.removeItem(at: directoryURL)
            throw error
        }

        DispatchQueue.global(qos: .userInitiated).async { [self] in
            run()
        }
    }

    var listenPacket: Data {
        lock.lock()
        defer { lock.unlock() }
        return packet
    }

    func sendAttached(deviceIdentifier: Int, serialNumber: String = "T30-USB") throws {
        let packet = try UsbmuxdPacketCodec.encodePlistPacket(
            tag: 2,
            dictionary: [
                "MessageType": "Attached",
                "DeviceID": deviceIdentifier,
                "Properties": [
                    "SerialNumber": serialNumber,
                    "ConnectionType": "USB"
                ]
            ]
        )
        try send(packet: packet)
    }

    func sendDetached(deviceIdentifier: Int) throws {
        let packet = try UsbmuxdPacketCodec.encodePlistPacket(
            tag: 3,
            dictionary: [
                "MessageType": "Detached",
                "DeviceID": deviceIdentifier
            ]
        )
        try send(packet: packet)
    }

    private func send(packet: Data) throws {
        lock.lock()
        let fileDescriptor = clientFileDescriptor
        lock.unlock()
        guard fileDescriptor >= 0 else {
            throw UsbmuxdError.socketConnectionFailed("fake usbmuxd has no listener")
        }
        try Self.writeAll(fileDescriptor: fileDescriptor, data: packet)
    }

    func close() {
        lock.lock()
        guard !isClosed else {
            lock.unlock()
            return
        }
        isClosed = true
        let serverFD = serverFileDescriptor
        let clientFD = clientFileDescriptor
        serverFileDescriptor = -1
        clientFileDescriptor = -1
        lock.unlock()

        if clientFD >= 0 {
            _ = Darwin.shutdown(clientFD, SHUT_RDWR)
            _ = Darwin.close(clientFD)
        }
        if serverFD >= 0 {
            _ = Darwin.close(serverFD)
        }
        try? FileManager.default.removeItem(at: directoryURL)
    }

    private func run() {
        let acceptedFD = Darwin.accept(serverFileDescriptor, nil, nil)
        guard acceptedFD >= 0 else { return }
        lock.lock()
        clientFileDescriptor = acceptedFD
        _ = Darwin.close(serverFileDescriptor)
        serverFileDescriptor = -1
        lock.unlock()

        var header = [UInt8](repeating: 0, count: UsbmuxdPacketCodec.headerByteCount)
        guard Self.readExactly(fileDescriptor: acceptedFD, into: &header) else { return }
        let totalLength = Int(UsbmuxdPacketCodec.readUInt32LittleEndian(header, offset: 0))
        guard totalLength >= header.count,
              totalLength <= Int(UsbmuxdPacketCodec.maximumPacketByteCount) else { return }
        var body = [UInt8](repeating: 0, count: totalLength - header.count)
        guard Self.readExactly(fileDescriptor: acceptedFD, into: &body) else { return }

        lock.lock()
        packet = Data(header + body)
        lock.unlock()
        receivedListenPacket.fulfill()

        var readBuffer = [UInt8](repeating: 0, count: 1024)
        while true {
            let count = Darwin.read(acceptedFD, &readBuffer, readBuffer.count)
            if count == 0 {
                observedEOF.fulfill()
                return
            }
            if count < 0 && errno != EINTR {
                return
            }
        }
    }

    private static func writeAll(fileDescriptor: Int32, data: Data) throws {
        var sent = 0
        try data.withUnsafeBytes { buffer in
            guard let baseAddress = buffer.baseAddress else { return }
            while sent < buffer.count {
                let count = Darwin.send(
                    fileDescriptor,
                    baseAddress.advanced(by: sent),
                    buffer.count - sent,
                    0
                )
                if count > 0 {
                    sent += count
                } else if count < 0 && errno == EINTR {
                    continue
                } else {
                    throw UsbmuxdError.socketConnectionFailed(String(cString: strerror(errno)))
                }
            }
        }
    }

    private static func readExactly(fileDescriptor: Int32, into bytes: inout [UInt8]) -> Bool {
        guard !bytes.isEmpty else { return true }
        var offset = 0
        while offset < bytes.count {
            let remainingCount = bytes.count - offset
            let count = bytes.withUnsafeMutableBytes { buffer in
                Darwin.read(fileDescriptor, buffer.baseAddress!.advanced(by: offset), remainingCount)
            }
            if count > 0 {
                offset += count
            } else if count < 0 && errno == EINTR {
                continue
            } else {
                return false
            }
        }
        return true
    }
}

final class UsbmuxdDeviceConnectorLifecycleTests: XCTestCase {
    func testStopThenReleaseCompletesCleanupAndClosesListenerExactlyOnce() throws {
        let server = try T27FakeUsbmuxdServer()
        defer { server.close() }
        let operations = T27SocketOperationRecorder()
        var connector: UsbmuxdDeviceConnector? = UsbmuxdDeviceConnector(
            socketPath: server.socketPath,
            closeFileDescriptor: operations.close(fileDescriptor:),
            shutdownFileDescriptor: operations.shutdown(fileDescriptor:how:)
        )
        weak let weakConnector = connector

        connector?.start()
        wait(for: [server.receivedListenPacket], timeout: 3)
        connector?.stop()
        connector = nil

        wait(for: [server.observedEOF], timeout: 3)
        waitForListenerClose(operations)
        let releaseDeadline = Date().addingTimeInterval(2)
        while weakConnector != nil && Date() < releaseDeadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.01))
        }
        XCTAssertNil(weakConnector)
        XCTAssertFalse(server.listenPacket.isEmpty)
        XCTAssertEqual(operations.shutdownFileDescriptors.count, 1)
        XCTAssertEqual(operations.closeFileDescriptors, operations.shutdownFileDescriptors)
        XCTAssertEqual(operations.closeFileDescriptors.count, 1)
    }

    func testReleaseWithoutExplicitStopShutsDownAndClosesListenerExactlyOnce() throws {
        let server = try T27FakeUsbmuxdServer()
        defer { server.close() }
        let operations = T27SocketOperationRecorder()
        var connector: UsbmuxdDeviceConnector? = UsbmuxdDeviceConnector(
            socketPath: server.socketPath,
            closeFileDescriptor: operations.close(fileDescriptor:),
            shutdownFileDescriptor: operations.shutdown(fileDescriptor:how:)
        )
        weak let weakConnector = connector

        connector?.start()
        wait(for: [server.receivedListenPacket], timeout: 3)
        connector = nil

        let releaseDeadline = Date().addingTimeInterval(2)
        while weakConnector != nil && Date() < releaseDeadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.01))
        }
        XCTAssertNil(weakConnector)
        wait(for: [server.observedEOF], timeout: 3)
        waitForListenerClose(operations)
        XCTAssertEqual(operations.shutdownFileDescriptors.count, 1)
        XCTAssertEqual(operations.closeFileDescriptors, operations.shutdownFileDescriptors)
        XCTAssertEqual(operations.closeFileDescriptors.count, 1)
    }

    private func waitForListenerClose(
        _ operations: T27SocketOperationRecorder,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let deadline = Date().addingTimeInterval(2)
        while operations.closeFileDescriptors.isEmpty && Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.001))
        }
        XCTAssertEqual(operations.closeFileDescriptors.count, 1, file: file, line: line)
    }
}
