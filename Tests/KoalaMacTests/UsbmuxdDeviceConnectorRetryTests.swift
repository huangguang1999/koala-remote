import XCTest
import Darwin
import KoalaShared
@testable import KoalaMacKit

private final class T30TunnelAttemptRecorder {
    private let lock = NSLock()
    private let succeedsFirstAttempt: Bool
    private let succeedsEveryAttempt: Bool
    private var recordedAttemptTimes: [TimeInterval] = []

    init(succeedsFirstAttempt: Bool = false, succeedsEveryAttempt: Bool = false) {
        self.succeedsFirstAttempt = succeedsFirstAttempt
        self.succeedsEveryAttempt = succeedsEveryAttempt
    }

    var attemptTimes: [TimeInterval] {
        lock.lock()
        defer { lock.unlock() }
        return recordedAttemptTimes
    }

    var attemptCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return recordedAttemptTimes.count
    }

    func openTunnel(
        socketPath: String,
        deviceIdentifier: Int,
        hostPort: UInt16
    ) throws -> (fileDescriptor: Int32, leftoverBytes: Data) {
        lock.lock()
        recordedAttemptTimes.append(TimeInterval(DispatchTime.now().uptimeNanoseconds) / 1_000_000_000)
        let attemptCount = recordedAttemptTimes.count
        lock.unlock()

        if succeedsEveryAttempt || (succeedsFirstAttempt && attemptCount == 1) {
            var descriptors: [Int32] = [-1, -1]
            let result = descriptors.withUnsafeMutableBufferPointer { buffer in
                Darwin.socketpair(AF_UNIX, SOCK_STREAM, 0, buffer.baseAddress)
            }
            guard result == 0 else {
                throw UsbmuxdError.socketConnectionFailed(String(cString: strerror(errno)))
            }
            _ = Darwin.close(descriptors[1])
            return (descriptors[0], Data())
        }
        throw UsbmuxdError.socketConnectionFailed("T30 injected tunnel refusal")
    }
}

final class UsbmuxdDeviceConnectorRetryTests: XCTestCase {
    func testTunnelFailureRunsBoundedFastRetriesThenStaysOnNormalPeriodAndRearmsOnAttach() throws {
        let server = try T27FakeUsbmuxdServer()
        defer { server.close() }
        let attempts = T30TunnelAttemptRecorder()
        let connector = UsbmuxdDeviceConnector(
            socketPath: server.socketPath,
            tunnelOpener: attempts.openTunnel(socketPath:deviceIdentifier:hostPort:)
        )

        connector.start()
        wait(for: [server.receivedListenPacket], timeout: 3)
        try server.sendAttached(deviceIdentifier: 30)

        // One immediate attempt followed by exactly twenty 250 ms fast retries.
        var times = waitForAttemptCount(21, in: attempts, timeout: 8)
        guard times.count == 21 else { connector.stop(); return }
        for index in 1..<times.count {
            assertFastInterval(times[index] - times[index - 1], index: index)
        }

        runFor(0.65)
        XCTAssertEqual(attempts.attemptCount, 21, "快速预算耗尽后不能继续紧循环或重开窗口")

        times = waitForAttemptCount(22, in: attempts, timeout: 3)
        guard times.count == 22 else { connector.stop(); return }
        assertNormalInterval(times[21] - times[20])
        times = waitForAttemptCount(23, in: attempts, timeout: 3)
        guard times.count == 23 else { connector.stop(); return }
        assertNormalInterval(times[22] - times[21])

        // Detached alone must not arm fast retries; an unrelated detached ID
        // leaves this attached device on the same normal retry period.
        try server.sendDetached(deviceIdentifier: 999)
        times = waitForAttemptCount(24, in: attempts, timeout: 3)
        guard times.count == 24 else { connector.stop(); return }
        assertNormalInterval(times[23] - times[22])

        try server.sendDetached(deviceIdentifier: 30)
        runFor(1.8)
        XCTAssertEqual(attempts.attemptCount, 24, "拔出设备后不能再尝试隧道，也不能开启快速重试")

        let attachedTime = TimeInterval(DispatchTime.now().uptimeNanoseconds) / 1_000_000_000
        try server.sendAttached(deviceIdentifier: 30, serialNumber: "T30-Reattached")
        times = waitForAttemptCount(25, in: attempts, timeout: 1)
        guard times.count == 25 else { connector.stop(); return }
        XCTAssertGreaterThanOrEqual(times[24], attachedTime)
        XCTAssertLessThan(times[24] - attachedTime, 0.5, "新 Attached 必须立即尝试")

        times = waitForAttemptCount(26, in: attempts, timeout: 2)
        guard times.count == 26 else { connector.stop(); return }
        assertFastInterval(times[25] - times[24], index: 1)
        connector.stop()
    }

    func testAuthenticatedSessionEndedStartsFastRetryWithoutRequiringAnotherFailure() throws {
        let server = try T27FakeUsbmuxdServer()
        defer { server.close() }
        let attempts = T30TunnelAttemptRecorder(succeedsFirstAttempt: true)
        let connector = UsbmuxdDeviceConnector(
            socketPath: server.socketPath,
            tunnelOpener: attempts.openTunnel(socketPath:deviceIdentifier:hostPort:)
        )
        let firstTunnelEstablished = XCTestExpectation(description: "first injected tunnel succeeded")
        connector.onTunnelEstablished = { channel, _ in
            channel.close()
            firstTunnelEstablished.fulfill()
        }

        connector.start()
        wait(for: [server.receivedListenPacket], timeout: 3)
        try server.sendAttached(deviceIdentifier: 31)
        wait(for: [firstTunnelEstablished], timeout: 2)

        let sessionEndedTime = TimeInterval(DispatchTime.now().uptimeNanoseconds) / 1_000_000_000
        connector.notifyDeviceSessionEnded(deviceIdentifier: 31, wasAuthenticated: true)
        var times = waitForAttemptCount(2, in: attempts, timeout: 2)
        guard times.count == 2 else { connector.stop(); return }
        assertFastInterval(times[1] - sessionEndedTime, index: 1)

        times = waitForAttemptCount(3, in: attempts, timeout: 2)
        guard times.count == 3 else { connector.stop(); return }
        assertFastInterval(times[2] - times[1], index: 2)
        connector.stop()
    }

    func testUnauthenticatedLoopStaysBoundedAndAuthenticatedEndRearmsAfterExhaustion() throws {
        let server = try T27FakeUsbmuxdServer()
        defer { server.close() }
        let attempts = T30TunnelAttemptRecorder(succeedsEveryAttempt: true)
        let connector = UsbmuxdDeviceConnector(
            socketPath: server.socketPath,
            tunnelOpener: attempts.openTunnel(socketPath:deviceIdentifier:hostPort:)
        )
        connector.onTunnelEstablished = { [weak connector] channel, device in
            channel.close()
            // The transport connected, but authentication failed before Hello
            // was accepted. This must behave like an ordinary bounded failure.
            connector?.notifyDeviceSessionEnded(
                deviceIdentifier: device.deviceIdentifier,
                wasAuthenticated: false
            )
        }

        connector.start()
        wait(for: [server.receivedListenPacket], timeout: 3)
        try server.sendAttached(deviceIdentifier: 32)

        var times = waitForAttemptCount(21, in: attempts, timeout: 8)
        guard times.count == 21 else { connector.stop(); return }
        for index in 1..<times.count {
            assertFastInterval(times[index] - times[index - 1], index: index)
        }

        runFor(0.65)
        XCTAssertEqual(
            attempts.attemptCount,
            21,
            "连续未认证结束不能重置预算，快速尝试仍必须停在 20 次"
        )

        times = waitForAttemptCount(22, in: attempts, timeout: 3)
        guard times.count == 22 else { connector.stop(); return }
        assertNormalInterval(times[21] - times[20])
        times = waitForAttemptCount(23, in: attempts, timeout: 3)
        guard times.count == 23 else { connector.stop(); return }
        assertNormalInterval(times[22] - times[21])

        let authenticatedEndTime = TimeInterval(DispatchTime.now().uptimeNanoseconds) / 1_000_000_000
        connector.notifyDeviceSessionEnded(deviceIdentifier: 32, wasAuthenticated: true)
        times = waitForAttemptCount(24, in: attempts, timeout: 2)
        guard times.count == 24 else { connector.stop(); return }
        assertFastInterval(times[23] - authenticatedEndTime, index: 1)
        times = waitForAttemptCount(25, in: attempts, timeout: 2)
        guard times.count == 25 else { connector.stop(); return }
        assertFastInterval(times[24] - times[23], index: 2)
        connector.stop()
    }

    private func waitForAttemptCount(
        _ expectedCount: Int,
        in attempts: T30TunnelAttemptRecorder,
        timeout: TimeInterval,
        file: StaticString = #filePath,
        line: UInt = #line
    ) -> [TimeInterval] {
        let deadline = Date().addingTimeInterval(timeout)
        while attempts.attemptCount < expectedCount && Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.005))
        }
        let times = attempts.attemptTimes
        XCTAssertEqual(
            times.count,
            expectedCount,
            "等待第 \(expectedCount) 次注入隧道尝试时实际为 \(times.count) 次",
            file: file,
            line: line
        )
        return times
    }

    private func assertFastInterval(
        _ interval: TimeInterval,
        index: Int,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        XCTAssertGreaterThanOrEqual(interval, 0.15, "第 \(index) 次快速间隔过短", file: file, line: line)
        XCTAssertLessThan(interval, 0.75, "第 \(index) 次快速间隔过长", file: file, line: line)
    }

    private func assertNormalInterval(
        _ interval: TimeInterval,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        XCTAssertGreaterThanOrEqual(interval, 1.0, file: file, line: line)
        XCTAssertLessThan(interval, 3.0, file: file, line: line)
    }

    private func runFor(_ duration: TimeInterval) {
        RunLoop.current.run(until: Date().addingTimeInterval(duration))
    }
}
