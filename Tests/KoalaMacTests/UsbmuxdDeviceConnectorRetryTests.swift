import XCTest
import Darwin
import KoalaShared
@testable import KoalaMacKit

/// Virtual time for `UsbmuxdDeviceConnector`'s retry timers. A timer fires only when the test
/// advances the clock: the clock runs the handler on the connector's work queue and then calls
/// `settle`, which returns once the tunnel attempt that firing started has been handled. Retry
/// times are therefore exact virtual milliseconds. With real timers they were measured with the
/// wall clock, and on a loaded machine a firing that ran late made the next interval short enough
/// to fail the lower bound.
final class T30ManualRetryClock {
    private final class ManualTimer: UsbmuxdRetryTimer {
        let queue: DispatchQueue
        let intervalMilliseconds: Int
        let handler: () -> Void
        /// Read and written only under the clock's lock.
        var nextFireMilliseconds: Int
        private let lock = NSLock()
        private var cancelled = false

        init(queue: DispatchQueue, firstFireMilliseconds: Int, intervalMilliseconds: Int, handler: @escaping () -> Void) {
            self.queue = queue
            self.nextFireMilliseconds = firstFireMilliseconds
            self.intervalMilliseconds = intervalMilliseconds
            self.handler = handler
        }

        var isCancelled: Bool {
            lock.lock()
            defer { lock.unlock() }
            return cancelled
        }

        func cancel() {
            lock.lock()
            cancelled = true
            lock.unlock()
        }
    }

    private let lock = NSLock()
    private var currentMilliseconds = 0
    private var timers: [ManualTimer] = []

    var nowMilliseconds: Int {
        lock.lock()
        defer { lock.unlock() }
        return currentMilliseconds
    }

    func makeTimer(
        queue: DispatchQueue,
        initialDelay: DispatchTimeInterval,
        interval: DispatchTimeInterval,
        handler: @escaping () -> Void
    ) -> UsbmuxdRetryTimer {
        lock.lock()
        defer { lock.unlock() }
        let timer = ManualTimer(
            queue: queue,
            firstFireMilliseconds: currentMilliseconds + Self.milliseconds(initialDelay),
            intervalMilliseconds: max(1, Self.milliseconds(interval)),
            handler: handler
        )
        timers.append(timer)
        return timer
    }

    /// Moves virtual time to `target`, firing every due timer in deadline order (timers due at
    /// the same time fire in the order they were armed). `settle` runs after each firing.
    func advance(toMilliseconds target: Int, settle: () -> Void) {
        while true {
            lock.lock()
            timers.removeAll { $0.isCancelled }
            let due = timers
                .filter { $0.nextFireMilliseconds <= target }
                .min { $0.nextFireMilliseconds < $1.nextFireMilliseconds }
            guard let timer = due else {
                currentMilliseconds = max(currentMilliseconds, target)
                lock.unlock()
                return
            }
            currentMilliseconds = timer.nextFireMilliseconds
            timer.nextFireMilliseconds += timer.intervalMilliseconds
            lock.unlock()
            timer.queue.sync {
                // The connector cancels its timers on this queue, so the check cannot race a cancel.
                if !timer.isCancelled {
                    timer.handler()
                }
            }
            settle()
        }
    }

    private static func milliseconds(_ interval: DispatchTimeInterval) -> Int {
        switch interval {
        case .seconds(let value): return value * 1_000
        case .milliseconds(let value): return value
        case .microseconds(let value): return value / 1_000
        case .nanoseconds(let value): return value / 1_000_000
        case .never: return Int.max / 4
        @unknown default: return Int.max / 4
        }
    }
}

final class T30TunnelAttemptRecorder {
    private let lock = NSLock()
    private let clock: T30ManualRetryClock
    private let succeedsFirstAttempt: Bool
    private let succeedsEveryAttempt: Bool
    private let keepsPhoneEndOpen: Bool
    private var recordedAttemptMilliseconds: [Int] = []
    private var openPhoneEnds: [Int32] = []

    /// With `keepsPhoneEndOpen`, the phone's end of each tunnel stays open and never sends anything, like a
    /// phone that accepted the connection and then dropped it without closing it.
    init(
        clock: T30ManualRetryClock,
        succeedsFirstAttempt: Bool,
        succeedsEveryAttempt: Bool,
        keepsPhoneEndOpen: Bool = false
    ) {
        self.clock = clock
        self.succeedsFirstAttempt = succeedsFirstAttempt
        self.succeedsEveryAttempt = succeedsEveryAttempt
        self.keepsPhoneEndOpen = keepsPhoneEndOpen
    }

    /// Closes the phone's end of every tunnel that is still open.
    func closePhoneEnds() {
        lock.lock()
        let ends = openPhoneEnds
        openPhoneEnds.removeAll()
        lock.unlock()
        for end in ends {
            _ = Darwin.close(end)
        }
    }

    /// The virtual time of every tunnel attempt, in milliseconds.
    var attemptMilliseconds: [Int] {
        lock.lock()
        defer { lock.unlock() }
        return recordedAttemptMilliseconds
    }

    var attemptCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return recordedAttemptMilliseconds.count
    }

    func openTunnel(
        socketPath: String,
        deviceIdentifier: Int,
        hostPort: UInt16
    ) throws -> (fileDescriptor: Int32, leftoverBytes: Data) {
        let now = clock.nowMilliseconds
        lock.lock()
        recordedAttemptMilliseconds.append(now)
        let attemptCount = recordedAttemptMilliseconds.count
        lock.unlock()

        if succeedsEveryAttempt || (succeedsFirstAttempt && attemptCount == 1) {
            var descriptors: [Int32] = [-1, -1]
            let result = descriptors.withUnsafeMutableBufferPointer { buffer in
                Darwin.socketpair(AF_UNIX, SOCK_STREAM, 0, buffer.baseAddress)
            }
            guard result == 0 else {
                throw UsbmuxdError.socketConnectionFailed(String(cString: strerror(errno)))
            }
            if keepsPhoneEndOpen {
                lock.lock()
                openPhoneEnds.append(descriptors[1])
                lock.unlock()
            } else {
                _ = Darwin.close(descriptors[1])
            }
            return (descriptors[0], Data())
        }
        throw UsbmuxdError.socketConnectionFailed("T30 injected tunnel refusal")
    }
}

/// A connector wired to a fake usbmuxd server, the manual clock, and a serial tunnel-attempt queue
/// the test can wait on. Messages from the fake server still travel through a real socket, so the
/// test waits for their effect with a deadline; everything a retry timer starts is settled before
/// virtual time moves on.
final class T30RetryHarness {
    let server: T27FakeUsbmuxdServer
    let clock = T30ManualRetryClock()
    let attempts: T30TunnelAttemptRecorder
    let connector: UsbmuxdDeviceConnector
    private let tunnelAttemptQueue = DispatchQueue(label: "t30.usbmuxd.tunnel-attempts")
    private let logLock = NSLock()
    private var logLines: [String] = []

    init(
        succeedsFirstAttempt: Bool = false,
        succeedsEveryAttempt: Bool = false,
        keepsPhoneEndOpen: Bool = false
    ) throws {
        server = try T27FakeUsbmuxdServer()
        attempts = T30TunnelAttemptRecorder(
            clock: clock,
            succeedsFirstAttempt: succeedsFirstAttempt,
            succeedsEveryAttempt: succeedsEveryAttempt,
            keepsPhoneEndOpen: keepsPhoneEndOpen
        )
        connector = UsbmuxdDeviceConnector(
            socketPath: server.socketPath,
            tunnelOpener: attempts.openTunnel(socketPath:deviceIdentifier:hostPort:),
            retryTimerFactory: clock.makeTimer(queue:initialDelay:interval:handler:),
            tunnelAttemptQueue: tunnelAttemptQueue
        )
        connector.onLog = { [weak self] line in
            guard let self else { return }
            self.logLock.lock()
            self.logLines.append(line)
            self.logLock.unlock()
        }
    }

    /// Returns once the tunnel attempt in progress, and the work-queue blocks it queued, have run.
    /// A finished attempt queues its failure handling, or `notifyDeviceSessionEnded` through
    /// `onTunnelEstablished`, on the work queue before it returns, so one pass of each is enough.
    func settle() {
        tunnelAttemptQueue.sync {}
        connector.flushWorkQueueForTesting()
    }

    func advance(toMilliseconds target: Int) {
        clock.advance(toMilliseconds: target, settle: settle)
    }

    func advance(byMilliseconds duration: Int) {
        advance(toMilliseconds: clock.nowMilliseconds + duration)
    }

    /// Waits until a message from the fake server has led to `count` tunnel attempts, then settles.
    func waitForAttemptCount(
        _ count: Int,
        timeout: TimeInterval = 3,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let deadline = Date().addingTimeInterval(timeout)
        while attempts.attemptCount < count && Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.005))
        }
        settle()
        XCTAssertEqual(
            attempts.attemptCount,
            count,
            "等待第 \(count) 次注入隧道尝试时实际为 \(attempts.attemptCount) 次",
            file: file,
            line: line
        )
    }

    /// Waits until the connector has handled a Detached message for `deviceIdentifier`, then
    /// settles. The connector's Detached log line is the only effect such a message has.
    func waitForDetachedHandled(
        deviceIdentifier: Int,
        timeout: TimeInterval = 3,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let suffix = "deviceID=\(deviceIdentifier)"
        let deadline = Date().addingTimeInterval(timeout)
        var handled = false
        while !handled && Date() < deadline {
            logLock.lock()
            handled = logLines.contains { $0.hasSuffix(suffix) }
            logLock.unlock()
            if !handled {
                RunLoop.current.run(until: Date().addingTimeInterval(0.005))
            }
        }
        settle()
        XCTAssertTrue(handled, "连接器没有处理设备 \(deviceIdentifier) 的 Detached 消息", file: file, line: line)
    }

    /// The log lines the connector wrote so far.
    var logLinesSnapshot: [String] {
        logLock.lock()
        defer { logLock.unlock() }
        return logLines
    }

    func stop() {
        connector.stop()
        connector.flushWorkQueueForTesting()
        attempts.closePhoneEnds()
        server.close()
    }
}

final class UsbmuxdDeviceConnectorRetryTests: XCTestCase {
    /// The fast window after a first failure: an attempt at 0 ms and twenty retries 250 ms apart.
    private let fastWindowMilliseconds = (0...20).map { $0 * 250 }

    func testTunnelFailureRunsBoundedFastRetriesThenStaysOnNormalPeriodAndRearmsOnAttach() throws {
        let harness = try T30RetryHarness()
        defer { harness.stop() }

        harness.connector.start()
        wait(for: [harness.server.receivedListenPacket], timeout: 3)
        try harness.server.sendAttached(deviceIdentifier: 30)

        // One immediate attempt followed by exactly twenty 250 ms fast retries.
        harness.waitForAttemptCount(1)
        harness.advance(toMilliseconds: 5_000)
        var expected = fastWindowMilliseconds
        XCTAssertEqual(harness.attempts.attemptMilliseconds, expected, "首次失败后应立即尝试一次，再每 250 ms 快速重试 20 次")

        harness.advance(toMilliseconds: 5_650)
        XCTAssertEqual(harness.attempts.attemptMilliseconds, expected, "快速预算耗尽后不能继续紧循环或重开窗口")

        // Then the normal 1.5 s period, counted from the last fast retry.
        harness.advance(toMilliseconds: 8_000)
        expected += [6_500, 8_000]
        XCTAssertEqual(harness.attempts.attemptMilliseconds, expected, "快速预算耗尽后应按 1.5 s 普通周期重试")

        // Detached alone must not arm fast retries; an unrelated detached ID
        // leaves this attached device on the same normal retry period.
        try harness.server.sendDetached(deviceIdentifier: 999)
        harness.waitForDetachedHandled(deviceIdentifier: 999)
        harness.advance(toMilliseconds: 9_500)
        expected += [9_500]
        XCTAssertEqual(harness.attempts.attemptMilliseconds, expected, "无关设备拔出后仍按原普通周期重试")

        try harness.server.sendDetached(deviceIdentifier: 30)
        harness.waitForDetachedHandled(deviceIdentifier: 30)
        harness.advance(toMilliseconds: 11_300)
        XCTAssertEqual(harness.attempts.attemptMilliseconds, expected, "拔出设备后不能再尝试隧道，也不能开启快速重试")

        // A new Attached tries at once, without virtual time passing, and its failure opens a new fast window.
        try harness.server.sendAttached(deviceIdentifier: 30, serialNumber: "T30-Reattached")
        harness.waitForAttemptCount(expected.count + 1)
        expected += [11_300]
        XCTAssertEqual(harness.attempts.attemptMilliseconds, expected, "新 Attached 必须立即尝试")

        harness.advance(toMilliseconds: 11_550)
        expected += [11_550]
        XCTAssertEqual(harness.attempts.attemptMilliseconds, expected, "新 Attached 失败后应重新开启 250 ms 快速重试")
    }

    func testAuthenticatedSessionEndedStartsFastRetryWithoutRequiringAnotherFailure() throws {
        let harness = try T30RetryHarness(succeedsFirstAttempt: true)
        defer { harness.stop() }
        let firstTunnelEstablished = XCTestExpectation(description: "first injected tunnel succeeded")
        let tickets = T30TicketBox()
        harness.connector.onTunnelEstablished = { channel, _, ticket in
            channel.close()
            tickets.append(ticket)
            firstTunnelEstablished.fulfill()
        }

        harness.connector.start()
        wait(for: [harness.server.receivedListenPacket], timeout: 3)
        try harness.server.sendAttached(deviceIdentifier: 31)
        harness.waitForAttemptCount(1)
        wait(for: [firstTunnelEstablished], timeout: 2)

        // While the session runs, the periodic timer skips the connected device.
        harness.advance(toMilliseconds: 2_000)
        XCTAssertEqual(harness.attempts.attemptMilliseconds, [0], "会话进行中不能再为该设备打开隧道")

        harness.connector.notifyDeviceSessionEnded(try XCTUnwrap(tickets.last), wasAuthenticated: true)
        harness.settle()
        harness.advance(toMilliseconds: 2_500)
        XCTAssertEqual(
            harness.attempts.attemptMilliseconds,
            [0, 2_250, 2_500],
            "已认证会话结束后必须立即开始 250 ms 快速重试，不必等下一次失败"
        )
    }

    func testUnauthenticatedLoopStaysBoundedAndAuthenticatedEndRearmsAfterExhaustion() throws {
        let harness = try T30RetryHarness(succeedsEveryAttempt: true)
        defer { harness.stop() }
        let heldTickets = T30TicketBox()
        let holdsNextTunnel = T30Flag()
        harness.connector.onTunnelEstablished = { [weak connector = harness.connector] channel, _, ticket in
            if holdsNextTunnel.take() {
                // This tunnel's session authenticates; the test ends it below.
                heldTickets.append(ticket)
                return
            }
            channel.close()
            // The transport connected, but authentication failed before Hello
            // was accepted. This must behave like an ordinary bounded failure.
            connector?.notifyDeviceSessionEnded(ticket, wasAuthenticated: false)
        }

        harness.connector.start()
        wait(for: [harness.server.receivedListenPacket], timeout: 3)
        try harness.server.sendAttached(deviceIdentifier: 32)

        harness.waitForAttemptCount(1)
        harness.advance(toMilliseconds: 5_000)
        var expected = fastWindowMilliseconds
        XCTAssertEqual(harness.attempts.attemptMilliseconds, expected, "未认证结束应按 250 ms 快速重试 20 次")

        harness.advance(toMilliseconds: 5_650)
        XCTAssertEqual(
            harness.attempts.attemptMilliseconds,
            expected,
            "连续未认证结束不能重置预算，快速尝试仍必须停在 20 次"
        )

        harness.advance(toMilliseconds: 7_999)
        expected += [6_500]
        XCTAssertEqual(harness.attempts.attemptMilliseconds, expected, "快速预算耗尽后应按 1.5 s 普通周期重试")

        holdsNextTunnel.set()
        harness.advance(toMilliseconds: 8_000)
        expected += [8_000]
        XCTAssertEqual(harness.attempts.attemptMilliseconds, expected, "快速预算耗尽后应按 1.5 s 普通周期重试")

        harness.connector.notifyDeviceSessionEnded(try XCTUnwrap(heldTickets.last), wasAuthenticated: true)
        harness.settle()
        harness.advance(toMilliseconds: 8_500)
        expected += [8_250, 8_500]
        XCTAssertEqual(harness.attempts.attemptMilliseconds, expected, "已认证结束必须重新开启 250 ms 快速重试")
    }

    /// After a wake the connector tunnels to the phone again although a session from before the sleep may still
    /// be open. When that older session ends, the device must stay with the newer tunnel: freeing it would let
    /// the connector open a second tunnel to the same phone, the phone would move to it, the end of the one it
    /// left would free the device again, and the phone would keep switching tunnels.
    func testEndOfASessionFromBeforeAWakeDoesNotFreeTheDeviceFromTheNewerTunnel() throws {
        let harness = try T30RetryHarness(succeedsEveryAttempt: true, keepsPhoneEndOpen: true)
        defer { harness.stop() }
        let tickets = T30TicketBox()
        harness.connector.onTunnelEstablished = { _, _, ticket in
            tickets.append(ticket)
        }

        harness.connector.start()
        wait(for: [harness.server.receivedListenPacket], timeout: 3)
        try harness.server.sendAttached(deviceIdentifier: 33)
        harness.waitForAttemptCount(1)
        let beforeSleep = try XCTUnwrap(tickets.last)

        harness.connector.recoverAfterWake()
        harness.waitForAttemptCount(2)
        let afterWake = try XCTUnwrap(tickets.last)
        XCTAssertNotEqual(beforeSleep, afterWake)
        XCTAssertEqual(harness.attempts.attemptMilliseconds, [0, 0], "唤醒后应立即再连一次")

        // The session from before the sleep ends, authenticated or not: nothing new may start.
        harness.connector.notifyDeviceSessionEnded(beforeSleep, wasAuthenticated: true)
        harness.settle()
        harness.advance(toMilliseconds: 10_000)
        XCTAssertEqual(
            harness.attempts.attemptMilliseconds,
            [0, 0],
            "旧隧道上的会话结束时，设备仍由唤醒后的新隧道占用，不能再开第二条隧道"
        )

        // The newer tunnel's own end frees the device and starts the fast retries as before.
        harness.connector.notifyDeviceSessionEnded(afterWake, wasAuthenticated: true)
        harness.settle()
        harness.advance(toMilliseconds: 10_250)
        XCTAssertEqual(harness.attempts.attemptMilliseconds, [0, 0, 10_250], "新隧道结束后应照常快速重试")
    }

    /// A connector that nobody gave a session handler to closes the tunnel at once and still retries, instead of
    /// keeping the device marked as connected for good.
    func testTunnelWithoutASessionHandlerIsClosedAndTheDeviceIsRetried() throws {
        let harness = try T30RetryHarness(succeedsEveryAttempt: true)
        defer { harness.stop() }

        harness.connector.start()
        wait(for: [harness.server.receivedListenPacket], timeout: 3)
        try harness.server.sendAttached(deviceIdentifier: 34)
        harness.waitForAttemptCount(1)
        harness.advance(toMilliseconds: 500)
        XCTAssertEqual(harness.attempts.attemptMilliseconds, [0, 250, 500], "没有会话处理的隧道应关闭，设备照常重试")
    }
}

/// Collects the tickets `onTunnelEstablished` receives on the tunnel-attempt queue.
final class T30TicketBox {
    private let lock = NSLock()
    private var tickets: [UsbmuxdTunnelTicket] = []

    func append(_ ticket: UsbmuxdTunnelTicket) {
        lock.lock()
        tickets.append(ticket)
        lock.unlock()
    }

    var last: UsbmuxdTunnelTicket? {
        lock.lock()
        defer { lock.unlock() }
        return tickets.last
    }

    var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return tickets.count
    }
}

/// A flag the test sets and the tunnel handler takes once.
final class T30Flag {
    private let lock = NSLock()
    private var isSet = false

    func set() {
        lock.lock()
        isSet = true
        lock.unlock()
    }

    func take() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        let wasSet = isSet
        isSet = false
        return wasSet
    }
}
