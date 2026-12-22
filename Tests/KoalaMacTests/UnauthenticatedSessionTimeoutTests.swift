import XCTest
import KoalaShared
@testable import KoalaMacKit

/// A connection that never authenticates is closed after `MacStreamServer.unauthenticatedSessionTimeoutSeconds`
/// on every path. On USB this lets `UsbmuxdDeviceConnector` open a new tunnel: a phone that took a tunnel and then
/// left it open without a word (an app whose main thread was blocked, then dropped the connection without
/// closing it) used to keep the Mac from ever tunneling to that phone again, so it stayed on the relay with the
/// cable plugged in. Time is virtual: the watchdog runs when the test calls it, after the test moved the clock.
final class UnauthenticatedSessionTimeoutTests: XCTestCase {
    private final class ManualUptimeClock {
        private let lock = NSLock()
        private var milliseconds = 0

        var nanoseconds: UInt64 {
            lock.lock()
            defer { lock.unlock() }
            return UInt64(milliseconds) * 1_000_000
        }

        func set(milliseconds value: Int) {
            lock.lock()
            milliseconds = value
            lock.unlock()
        }
    }

    /// A channel whose close reports the disconnect, as the real channels do.
    private final class SilentChannel: MessageTransportChannel {
        let remoteDescription: String
        var onMessage: ((ProtocolMessage) -> Void)?
        var onDisconnect: ((Error?) -> Void)?
        private let lock = NSLock()
        private var storedMessages: [ProtocolMessage] = []
        private var closed = false

        init(remoteDescription: String) {
            self.remoteDescription = remoteDescription
        }

        var sentMessages: [ProtocolMessage] {
            lock.lock()
            defer { lock.unlock() }
            return storedMessages
        }

        var isClosed: Bool {
            lock.lock()
            defer { lock.unlock() }
            return closed
        }

        func start() {}

        func send(_ message: ProtocolMessage, completion: ((Error?) -> Void)?) {
            lock.lock()
            storedMessages.append(message)
            lock.unlock()
            completion?(nil)
        }

        func close() {
            lock.lock()
            let wasClosed = closed
            closed = true
            lock.unlock()
            if !wasClosed {
                onDisconnect?(nil)
            }
        }
    }

    private final class IdleLifecycleMonitor: MacSystemLifecycleMonitoring {
        var onWillSleep: (() -> Void)?
        var onWillPowerOff: (() -> Void)?
        var onDidWake: (() -> Void)?
        func start() {}
        func stop() {}
    }

    private final class IdleTerminationSignals: MacTerminationSignalSource {
        var onSignal: ((MacTerminationSignal) -> Void)?
        func start() {}
        func stop() {}
    }

    private static func hello() -> HelloPayload {
        HelloPayload(
            protocolVersion: ProtocolConstants.protocolVersion,
            deviceModel: "T40-Phone",
            screenWidthPoints: 440,
            screenHeightPoints: 956,
            screenScale: 3,
            safeAreaInsets: SafeAreaInsetsPayload(top: 0, bottom: 0)
        )
    }

    private func waitForRegisteredSessionCount(
        _ count: Int,
        on server: MacStreamServer,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let deadline = Date().addingTimeInterval(3)
        while server.registeredSessionCountForTesting() != count && Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.005))
        }
        XCTAssertEqual(server.registeredSessionCountForTesting(), count, file: file, line: line)
    }

    func testUSBTunnelWhosePhoneNeverAuthenticatesIsClosedAndTheDeviceIsTunneledAgainWithTheUsualBackoff() throws {
        let harness = try T30RetryHarness(succeedsEveryAttempt: true, keepsPhoneEndOpen: true)
        let server = MacStreamServer(options: MacServerOptions())
        server.uptimeNanoseconds = { UInt64(harness.clock.nowMilliseconds) * 1_000_000 }
        server.attachUSBConnectorForTesting(harness.connector, masterSecret: Data(repeating: 0x5A, count: 32))
        defer { harness.stop() }

        wait(for: [harness.server.receivedListenPacket], timeout: 3)
        try harness.server.sendAttached(deviceIdentifier: 40, serialNumber: "T40-Silent")
        harness.waitForAttemptCount(1)
        XCTAssertEqual(server.registeredSessionCountForTesting(), 1, "隧道连通后 Mac 等手机发 hello")

        // The watchdog runs once a second. Each tunnel is closed at the first pass 16 seconds after it opened,
        // and the end of an unauthenticated session keeps the existing schedule: a fast window after the first,
        // then 1.5 s twice, then doubling.
        var closeTimes: [Int] = []
        for second in 1...94 {
            let now = second * 1_000
            harness.advance(toMilliseconds: now)
            let closed = server.closeSilentAndUnauthenticatedSessions()
            XCTAssertLessThanOrEqual(closed, 1)
            if closed == 1 {
                closeTimes.append(now)
                waitForRegisteredSessionCount(0, on: server)
                harness.settle()
            }
        }
        harness.advance(toMilliseconds: 94_000)

        XCTAssertEqual(closeTimes, [16_000, 33_000, 51_000, 69_000, 88_000], "每条不说话的隧道都应在 16 秒后关闭")
        XCTAssertEqual(
            harness.attempts.attemptMilliseconds,
            [0, 16_250, 34_500, 52_500, 72_000, 94_000],
            "关闭后应按原有节奏重连：首次 250 ms 快速窗口，之后 1.5 s、1.5 s、3 s、6 s"
        )
        XCTAssertEqual(server.registeredSessionCountForTesting(), 1, "最新一条隧道仍在等待手机")
    }

    func testLANAndRelayConnectionsThatNeverAuthenticateAreClosedAfterTheHandshakeTimeout() throws {
        let clock = ManualUptimeClock()
        let server = MacStreamServer(options: MacServerOptions())
        server.uptimeNanoseconds = { clock.nanoseconds }
        let secret = Data(repeating: 0x41, count: 32)

        // A LAN connection that never sends anything, and a relay connection that stops after the challenge.
        let silentLAN = SilentChannel(remoteDescription: "lan-silent")
        server.attachTestChannel(silentLAN, masterSecret: secret, connectionPath: .lan)
        let stalledRelay = SilentChannel(remoteDescription: "relay-stalled")
        server.attachTestChannel(stalledRelay, masterSecret: secret, connectionPath: .relay)
        stalledRelay.onMessage?(.hello(Self.hello()))
        XCTAssertEqual(stalledRelay.sentMessages.first?.messageType, .authenticationChallenge)
        XCTAssertEqual(server.registeredSessionCountForTesting(), 2)

        clock.set(milliseconds: 15_999)
        XCTAssertEqual(server.closeSilentAndUnauthenticatedSessions(), 0, "16 秒前不能关闭")
        XCTAssertFalse(silentLAN.isClosed)
        XCTAssertFalse(stalledRelay.isClosed)

        clock.set(milliseconds: 16_000)
        XCTAssertEqual(server.closeSilentAndUnauthenticatedSessions(), 2)
        XCTAssertTrue(silentLAN.isClosed)
        XCTAssertTrue(stalledRelay.isClosed)
        XCTAssertEqual(server.registeredSessionCountForTesting(), 0)

        clock.set(milliseconds: 40_000)
        XCTAssertEqual(server.closeSilentAndUnauthenticatedSessions(), 0, "每个会话只关闭一次")
    }

    func testAuthenticatedSessionEndsOnlyAfterTenSecondsOfSilence() async throws {
        let clock = ManualUptimeClock()
        let server = MacStreamServer(
            options: MacServerOptions(enableTestWindow: true),
            systemLifecycleMonitor: IdleLifecycleMonitor(),
            terminationSignalSource: IdleTerminationSignals(),
            screenCaptureAccessProvider: { true },
            processTerminationHandler: {}
        )
        server.displayStreamRebuildHookForTesting = { _, _, _ in }
        server.uptimeNanoseconds = { clock.nanoseconds }
        let secret = Data(repeating: 0x42, count: 32)
        let channel = SilentChannel(remoteDescription: "usb-authenticated")
        server.attachTestChannel(channel, masterSecret: secret, connectionPath: .usb)
        channel.onMessage?(.hello(Self.hello()))
        guard case .authenticationChallenge(let challenge)? = channel.sentMessages.first else {
            return XCTFail("应收到认证挑战")
        }
        channel.onMessage?(try PairingCrypto.makeClientAuthenticationResponse(
            masterSecret: secret,
            protocolVersion: ProtocolConstants.protocolVersion,
            serverNonce: challenge.serverNonce,
            clientNonce: Data(repeating: 0x24, count: 32)
        ))
        XCTAssertEqual(server.activeSessionConnectionPathForTesting(), .usb)

        // A phone that pings every second keeps its session past the handshake timeout.
        for second in 1...20 {
            clock.set(milliseconds: second * 1_000)
            channel.onMessage?(.ping(PingPongPayload(sequenceNumber: UInt64(second), clientTimestampNanoseconds: 1)))
            XCTAssertEqual(server.closeSilentAndUnauthenticatedSessions(), 0, "认证后的会话不受握手超时影响")
        }
        XCTAssertFalse(channel.isClosed)

        // Once the pings stop, the session ends after 10 seconds of silence.
        clock.set(milliseconds: 29_999)
        XCTAssertEqual(server.closeSilentAndUnauthenticatedSessions(), 0)
        clock.set(milliseconds: 30_000)
        XCTAssertEqual(server.closeSilentAndUnauthenticatedSessions(), 1)
        XCTAssertTrue(channel.isClosed)

        await withCheckedContinuation { continuation in
            server.stopAndCleanup {
                continuation.resume()
            }
        }
    }
}
