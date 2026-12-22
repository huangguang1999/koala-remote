import XCTest
import Network
import Darwin
import KoalaShared
@testable import Koala

/// The Mac's end of a USB tunnel in a test: a plain TCP socket connected to a listener on the phone's loopback
/// address. usbmuxd turns the phone closing its end into an EOF here, so a test sees what the Mac would see.
final class FakeMacTunnelEnd {
    enum ReadResult: Equatable {
        case bytes(Data)
        case nothingYet
        case closed
    }

    private var fileDescriptor: Int32
    private var received = Data()
    private(set) var isClosedByPhone = false

    init(port: UInt16) throws {
        let descriptor = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard descriptor >= 0 else { throw POSIXError(.EBADF) }
        var noSigPipe: Int32 = 1
        _ = setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        address.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard result == 0 else {
            let code = errno
            Darwin.close(descriptor)
            throw POSIXError(POSIXErrorCode(rawValue: code) ?? .ECONNREFUSED)
        }
        _ = fcntl(descriptor, F_SETFL, fcntl(descriptor, F_GETFL, 0) | O_NONBLOCK)
        fileDescriptor = descriptor
    }

    deinit {
        close()
    }

    /// Reads whatever has arrived without waiting; the bytes collect in `receivedBytes`.
    @discardableResult
    func poll() -> ReadResult {
        guard fileDescriptor >= 0, !isClosedByPhone else { return .closed }
        var buffer = [UInt8](repeating: 0, count: 4096)
        let count = Darwin.recv(fileDescriptor, &buffer, buffer.count, 0)
        if count > 0 {
            let bytes = Data(buffer[0..<count])
            received.append(bytes)
            return .bytes(bytes)
        }
        if count == 0 {
            isClosedByPhone = true
            return .closed
        }
        return (errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR) ? .nothingYet : .closed
    }

    var receivedBytes: Data { received }

    /// The message type of the first frame the phone sent, once its 8-byte header has arrived.
    var firstFrameType: UInt8? {
        received.count >= 8 ? received[received.startIndex + 2] : nil
    }

    func close() {
        if fileDescriptor >= 0 {
            Darwin.close(fileDescriptor)
            fileDescriptor = -1
        }
    }
}

/// Hands the client a real loopback connection as if its USB listener had received it. The client's own listener
/// cannot be used for this in the simulator: it sets `acceptLocalOnly`, and the simulator drops a test socket's
/// loopback connection to such a listener before the connection handler runs, while a phone accepts the usbmuxd
/// connection. This listener has no such setting and passes each connection to `deliver` on the main actor, the
/// way the client's handler passes it to `acceptUSBListenerConnection`.
@MainActor
final class LoopbackUSBConnectionSource {
    private let listener: NWListener

    init(deliver: @escaping @MainActor (NWConnection) -> Void) throws {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
        listener.newConnectionHandler = { connection in
            Task { @MainActor in deliver(connection) }
        }
        listener.start(queue: .main)
    }

    var port: UInt16? {
        listener.state == .ready ? listener.port?.rawValue : nil
    }

    func cancel() {
        listener.cancel()
    }
}

@MainActor
final class USBListenerConnectionTests: XCTestCase {
    private var suiteName = ""
    private var defaults: UserDefaults!

    override func setUp() async throws {
        suiteName = "KoalaTestSuite.USBListenerConnection.\(UUID().uuidString)"
        defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
    }

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: suiteName)
    }

    private func waitUntil(
        timeout: TimeInterval = 3.0,
        file: StaticString = #filePath,
        line: UInt = #line,
        condition: () -> Bool
    ) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() && Date() < deadline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertTrue(condition(), "等待条件在 \(timeout) 秒内未满足", file: file, line: line)
    }

    /// A Mac tunnel that the system hands to a USB listener the client has already replaced (the main thread was
    /// busy while the connection waited) must be closed. Dropped without `cancel()`, the connection stays open
    /// until the app exits; the Mac keeps waiting on that tunnel and never tunnels to the phone again, so the
    /// phone stays on the relay with the cable plugged in.
    func testConnectionFromAUSBListenerTheClientNoLongerUsesIsClosed() async throws {
        let client = KoalaSessionClient(hostStore: SavedHostStore(defaults: defaults), isSimulatorEnvironment: false)
        defer { client.disconnect() }
        let key = Data(repeating: 0x3C, count: 32)

        // A listener the client never started stands for one it has since replaced.
        let replacedListener = try NWListener(using: .tcp)
        let source = try LoopbackUSBConnectionSource { [weak client] connection in
            guard let client else {
                connection.cancel()
                return
            }
            client.acceptUSBListenerConnection(connection, from: replacedListener, preferredSecretKey: key)
        }
        defer { source.cancel() }
        try await waitUntil { source.port != nil }
        let port = try XCTUnwrap(source.port)

        let mac = try FakeMacTunnelEnd(port: port)
        defer { mac.close() }
        try await waitUntil { mac.poll() == .closed }
        XCTAssertTrue(mac.isClosedByPhone, "旧监听器交来的 USB 连接必须关闭，Mac 才能重新连")
        XCTAssertTrue(mac.receivedBytes.isEmpty, "不能在旧监听器的连接上握手")
        XCTAssertNil(client.activeUSBAutoProbe)
    }
}
