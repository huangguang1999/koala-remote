import Foundation
import XCTest
import KoalaShared
@testable import KoalaMacKit

/// Protocol 11: when another device's session replaces a phone's session, the Mac tells that phone before it
/// closes the channel, so the phone stops reconnecting and the two phones no longer take turns closing each
/// other's sessions. The same installation connecting again, or a phone below protocol 11, is closed as before.
final class SessionTakeoverTests: XCTestCase {
    /// A phone's channel that records what the Mac sent and when it closed, from any queue.
    private final class PhoneChannel: MessageTransportChannel {
        enum Event: Equatable {
            case sent(ProtocolMessageType)
            case closed
        }

        let remoteDescription: String
        var onMessage: ((ProtocolMessage) -> Void)?
        var onDisconnect: ((Error?) -> Void)?
        /// When false, a send never completes, like a stalled link.
        let completesSends: Bool
        private let lock = NSLock()
        private var recordedEvents: [Event] = []
        private var recordedMessages: [ProtocolMessage] = []
        private let closedExpectation: XCTestExpectation?

        init(remoteDescription: String, completesSends: Bool = true, closedExpectation: XCTestExpectation? = nil) {
            self.remoteDescription = remoteDescription
            self.completesSends = completesSends
            self.closedExpectation = closedExpectation
        }

        var events: [Event] {
            lock.lock()
            defer { lock.unlock() }
            return recordedEvents
        }

        var messages: [ProtocolMessage] {
            lock.lock()
            defer { lock.unlock() }
            return recordedMessages
        }

        var isClosed: Bool { events.contains(.closed) }

        func start() {}

        func send(_ message: ProtocolMessage, completion: ((Error?) -> Void)?) {
            lock.lock()
            recordedMessages.append(message)
            recordedEvents.append(.sent(message.messageType))
            lock.unlock()
            if completesSends {
                completion?(nil)
            }
        }

        func close() {
            lock.lock()
            let wasClosed = recordedEvents.contains(.closed)
            if !wasClosed {
                recordedEvents.append(.closed)
            }
            lock.unlock()
            guard !wasClosed else { return }
            closedExpectation?.fulfill()
            onDisconnect?(nil)
        }
    }

    private var server: MacStreamServer!
    private let secret = Data(repeating: 0x6B, count: 32)
    private let phoneA = Data((0..<16).map { UInt8($0) })
    private let phoneB = Data((0..<16).map { UInt8(0xF0 - $0) })
    private let rebuildLock = NSLock()
    private var rebuildCount = 0

    override func setUp() {
        super.setUp()
        server = MacStreamServer(options: MacServerOptions())
        server.displayStreamRebuildHookForTesting = { [weak self] _, _, _ in
            guard let self else { return }
            self.rebuildLock.lock()
            self.rebuildCount += 1
            self.rebuildLock.unlock()
        }
    }

    private var displayRebuilds: Int {
        rebuildLock.lock()
        defer { rebuildLock.unlock() }
        return rebuildCount
    }

    override func tearDown() {
        server.teardownActiveSession()
        server.flushSessionSetupQueueForTesting()
        server = nil
        super.tearDown()
    }

    @discardableResult
    private func authenticate(
        _ channel: PhoneChannel,
        version: UInt16,
        installationIdentifier: Data?,
        path: SessionConnectionPath = .relay
    ) throws -> PhoneChannel {
        server.attachTestChannel(channel, masterSecret: secret, connectionPath: path)
        channel.onMessage?(.hello(HelloPayload(
            protocolVersion: version,
            deviceModel: "iPhone",
            screenWidthPoints: 393,
            screenHeightPoints: 852,
            screenScale: 3,
            safeAreaInsets: SafeAreaInsetsPayload(top: 0, bottom: 0)
        )))
        guard case .authenticationChallenge(let challenge) = try XCTUnwrap(channel.messages.first) else {
            XCTFail("expected a challenge")
            return channel
        }
        channel.onMessage?(try PairingCrypto.makeClientAuthenticationResponse(
            masterSecret: secret,
            protocolVersion: version,
            serverNonce: challenge.serverNonce,
            clientNonce: Data(repeating: 0x7A, count: 32),
            installationIdentifier: installationIdentifier
        ))
        server.flushSessionSetupQueueForTesting()
        XCTAssertTrue(channel.messages.contains {
            if case .authenticationResult(let result) = $0 { return result.isAuthenticated }
            return false
        }, "\(channel.remoteDescription) authenticates")
        return channel
    }

    private func takeoverNotices(_ channel: PhoneChannel) -> Int {
        channel.messages.filter { $0 == .sessionTakenOver }.count
    }

    func testProtocol11PhoneTakenOverByAnotherDeviceIsToldBeforeItsChannelCloses() throws {
        let closed = expectation(description: "phone A closed")
        let a = try authenticate(
            PhoneChannel(remoteDescription: "phone-a", closedExpectation: closed),
            version: 11,
            installationIdentifier: phoneA,
            path: .relay
        )
        let b = try authenticate(PhoneChannel(remoteDescription: "phone-b"), version: 11, installationIdentifier: phoneB, path: .lan)
        wait(for: [closed], timeout: 5)

        XCTAssertEqual(takeoverNotices(a), 1)
        XCTAssertEqual(Array(a.events.suffix(2)), [.sent(.sessionTakenOver), .closed], "the notice goes out before the close")
        XCTAssertEqual(takeoverNotices(b), 0)
        XCTAssertFalse(b.isClosed)
        XCTAssertEqual(server.activeSessionConnectionPathForTesting(), .lan, "phone B's session stays")
    }

    func testProtocol11PhoneTakenOverByAnOlderPhoneIsTold() throws {
        let closed = expectation(description: "phone A closed")
        let a = try authenticate(
            PhoneChannel(remoteDescription: "phone-a", closedExpectation: closed),
            version: 11,
            installationIdentifier: phoneA
        )
        try authenticate(PhoneChannel(remoteDescription: "old-phone"), version: 10, installationIdentifier: nil)
        wait(for: [closed], timeout: 5)
        XCTAssertEqual(takeoverNotices(a), 1, "a phone below protocol 11 sends no identifier, so it is another device")
    }

    func testProtocol10PhoneIsOnlyClosedAndNeverGetsTheNewMessage() throws {
        let a = try authenticate(PhoneChannel(remoteDescription: "phone-a"), version: 10, installationIdentifier: nil)
        try authenticate(PhoneChannel(remoteDescription: "phone-b"), version: 11, installationIdentifier: phoneB)
        XCTAssertTrue(a.isClosed, "closed at once, as before protocol 11")
        XCTAssertEqual(takeoverNotices(a), 0, "a phone on protocol 10 cannot decode type 0x64")
        XCTAssertEqual(a.events.last, .closed)
    }

    func testSameInstallationConnectingAgainOrOverAnotherPathIsNotTold() throws {
        let relay = try authenticate(PhoneChannel(remoteDescription: "relay"), version: 11, installationIdentifier: phoneA, path: .relay)
        let usb = try authenticate(PhoneChannel(remoteDescription: "usb"), version: 11, installationIdentifier: phoneA, path: .usb)
        XCTAssertTrue(relay.isClosed, "switching from the relay to USB closes the relay session at once")
        XCTAssertEqual(takeoverNotices(relay), 0)

        let reconnect = try authenticate(PhoneChannel(remoteDescription: "usb-again"), version: 11, installationIdentifier: phoneA, path: .usb)
        XCTAssertTrue(usb.isClosed)
        XCTAssertEqual(takeoverNotices(usb), 0, "reconnecting is not a takeover")
        XCTAssertFalse(reconnect.isClosed)
        XCTAssertEqual(server.activeSessionConnectionPathForTesting(), .usb)
    }

    func testReplacedSessionIsIgnoredUntilItsChannelCloses() throws {
        // A's link stalls: the notice is never handed over, so its channel stays open until the deadline.
        let a = try authenticate(
            PhoneChannel(remoteDescription: "phone-a", completesSends: false),
            version: 11,
            installationIdentifier: phoneA
        )
        try authenticate(PhoneChannel(remoteDescription: "phone-b"), version: 11, installationIdentifier: phoneB)
        XCTAssertFalse(a.isClosed, "the deadline has not passed yet")
        XCTAssertEqual(takeoverNotices(a), 1)

        let rebuildsBefore = displayRebuilds
        a.onMessage?(.ping(PingPongPayload(sequenceNumber: 9, clientTimestampNanoseconds: 1)))
        // Phone A rotates: before the fix this rebuilt the virtual display that phone B now shows.
        a.onMessage?(.updateViewport(ViewportConfigurationPayload(
            availableWidthPoints: 852,
            availableHeightPoints: 393,
            screenScale: 3,
            orientation: .landscape,
            displaySizeTier: .standard,
            preferredRefreshRate: 60
        )))
        server.flushSessionSetupQueueForTesting()
        XCTAssertFalse(a.messages.contains { $0.messageType == .pong }, "a replaced session gets no answer")
        XCTAssertEqual(displayRebuilds, rebuildsBefore, "a replaced session cannot resize the display of the new one")
    }

    func testStalledNoticeStillClosesTheChannelAfterTheDeadline() {
        let closed = expectation(description: "closed")
        let channel = PhoneChannel(remoteDescription: "stalled", completesSends: false, closedExpectation: closed)
        var sentInTime: Bool?
        let start = Date()
        SessionTakeoverPolicy.notifyThenClose(channel, deadlineSeconds: 0.2) { sentInTime = $0 }
        XCTAssertLessThan(Date().timeIntervalSince(start), 0.1, "the caller never waits")
        XCTAssertFalse(channel.isClosed)
        wait(for: [closed], timeout: 5)
        XCTAssertEqual(channel.events, [.sent(.sessionTakenOver), .closed])
        XCTAssertEqual(sentInTime, false)
    }

    func testNoticeHandedOverClosesTheChannelWithoutWaitingForTheDeadline() {
        let closed = expectation(description: "closed")
        let channel = PhoneChannel(remoteDescription: "fast", closedExpectation: closed)
        let start = Date()
        SessionTakeoverPolicy.notifyThenClose(channel, deadlineSeconds: 30)
        wait(for: [closed], timeout: 5)
        XCTAssertLessThan(Date().timeIntervalSince(start), 5, "closed after the send, long before the 30-second deadline")
        XCTAssertEqual(channel.events, [.sent(.sessionTakenOver), .closed])
    }

    func testPolicy() {
        let a = phoneA
        let b = phoneB
        XCTAssertEqual(SessionTakeoverPolicy.action(replacedPeerProtocolVersion: 11, replacedInstallationIdentifier: a, replacementInstallationIdentifier: b), .notifyThenClose)
        XCTAssertEqual(SessionTakeoverPolicy.action(replacedPeerProtocolVersion: 12, replacedInstallationIdentifier: a, replacementInstallationIdentifier: nil), .notifyThenClose)
        XCTAssertEqual(SessionTakeoverPolicy.action(replacedPeerProtocolVersion: 11, replacedInstallationIdentifier: a, replacementInstallationIdentifier: a), .closeWithoutNotice)
        XCTAssertEqual(SessionTakeoverPolicy.action(replacedPeerProtocolVersion: 11, replacedInstallationIdentifier: nil, replacementInstallationIdentifier: b), .closeWithoutNotice)
        XCTAssertEqual(SessionTakeoverPolicy.action(replacedPeerProtocolVersion: 10, replacedInstallationIdentifier: a, replacementInstallationIdentifier: b), .closeWithoutNotice)
        XCTAssertEqual(SessionTakeoverPolicy.action(replacedPeerProtocolVersion: nil, replacedInstallationIdentifier: a, replacementInstallationIdentifier: b), .closeWithoutNotice)
        XCTAssertEqual(SessionTakeoverPolicy.logPrefix(a), "00010203")
        XCTAssertEqual(SessionTakeoverPolicy.logPrefix(nil), "-")
    }
}
