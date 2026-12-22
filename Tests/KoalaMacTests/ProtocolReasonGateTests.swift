import Foundation
import XCTest
import KoalaShared
@testable import KoalaMacKit

/// Every Mac session sends through `PeerVersionGatedChannel`, so a phone below protocol 9 receives the
/// protocol 8 payload with the Chinese reason, and a phone on protocol 9 or later also gets the reason code.
final class ProtocolReasonGateTests: XCTestCase {
    private final class RecordingChannel: MessageTransportChannel {
        let remoteDescription = "reason-gate-test"
        var onMessage: ((ProtocolMessage) -> Void)?
        var onDisconnect: ((Error?) -> Void)?
        private(set) var messages: [ProtocolMessage] = []
        private(set) var isClosed = false
        func start() {}
        func send(_ message: ProtocolMessage, completion: ((Error?) -> Void)?) {
            messages.append(message)
            completion?(nil)
        }
        func close() { isClosed = true }

        var authenticationResults: [AuthenticationResultPayload] {
            messages.compactMap {
                guard case .authenticationResult(let result) = $0 else { return nil }
                return result
            }
        }
    }

    private static func hello(version: UInt16) -> HelloPayload {
        HelloPayload(
            protocolVersion: version,
            deviceModel: "FakePhone",
            screenWidthPoints: 440,
            screenHeightPoints: 956,
            screenScale: 3,
            safeAreaInsets: SafeAreaInsetsPayload(top: 0, bottom: 0)
        )
    }

    /// A fake phone that answers the challenge with the wrong key and returns what the Mac replied.
    private func rejectedResult(helloVersion: UInt16) throws -> (AuthenticationResultPayload, RecordingChannel) {
        let server = MacStreamServer(options: MacServerOptions())
        let channel = RecordingChannel()
        server.attachTestChannel(channel, masterSecret: try PairingCrypto.generateRandomBytes(count: 32))
        channel.onMessage?(.hello(Self.hello(version: helloVersion)))
        guard case .authenticationChallenge(let challenge) = try XCTUnwrap(channel.messages.first) else {
            XCTFail("v\(helloVersion) should get a challenge")
            throw PairingSecurityError.authenticationFailed
        }
        channel.onMessage?(try PairingCrypto.makeClientAuthenticationResponse(
            masterSecret: try PairingCrypto.generateRandomBytes(count: 32),
            protocolVersion: helloVersion,
            serverNonce: challenge.serverNonce,
            clientNonce: Data(repeating: 0x24, count: 32)
        ))
        XCTAssertTrue(channel.isClosed, "a rejected connection is closed")
        return (try XCTUnwrap(channel.authenticationResults.last), channel)
    }

    func testPhoneBeforeProtocol9GetsTheProtocol8RejectionWithItsChineseText() throws {
        for version: UInt16 in [6, 8] {
            let (result, channel) = try rejectedResult(helloVersion: version)
            XCTAssertNil(result.reason, "v\(version)")
            XCTAssertEqual(result.message, "HMAC 校验失败")
            let sent = try XCTUnwrap(channel.messages.last)
            XCTAssertEqual(
                sent.encodePayload(),
                ProtocolMessage.authenticationResult(
                    AuthenticationResultPayload(isAuthenticated: false, serverHMAC: Data(), message: "HMAC 校验失败")
                ).encodePayload(),
                "v\(version) receives the protocol 8 bytes"
            )
        }
    }

    func testPhoneOnProtocol9GetsTheReasonCodeWithTheSameText() throws {
        let (result, _) = try rejectedResult(helloVersion: ProtocolConstants.protocolVersion)
        XCTAssertEqual(result.reason, ProtocolReason(.authenticationFailed))
        XCTAssertEqual(result.message, "HMAC 校验失败")
    }

    func testNewerPhoneGetsTheVersionMismatchCodeAndOlderTextShape() throws {
        let server = MacStreamServer(options: MacServerOptions())
        let channel = RecordingChannel()
        server.attachTestChannel(channel, masterSecret: try PairingCrypto.generateRandomBytes(count: 32))
        let future = ProtocolConstants.protocolVersion + 1
        channel.onMessage?(.hello(Self.hello(version: future)))
        let result = try XCTUnwrap(channel.authenticationResults.first)
        XCTAssertFalse(result.isAuthenticated)
        XCTAssertEqual(
            result.reason,
            ProtocolReason(.protocolVersionMismatch, String(future), String(ProtocolConstants.protocolVersion))
        )
        XCTAssertEqual(result.message, "协议版本不匹配：客户端 v\(future)，服务端 v\(ProtocolConstants.protocolVersion)")
        XCTAssertTrue(channel.isClosed)
    }

    func testGatedChannelRemovesEveryReasonBelowProtocol9() {
        let messages: [ProtocolMessage] = [
            .authenticationResult(AuthenticationResultPayload(isAuthenticated: false, reason: ProtocolReason(.authenticationFailed))),
            .moveWindowResponse(MoveWindowResponsePayload(windowIdentifier: 1, succeeded: false, reason: ProtocolReason(.windowNotFound))),
            .activateApplicationResponse(ActivateApplicationResponsePayload(
                processIdentifier: 2, succeeded: true, reason: ProtocolReason(.displayWidenedForPanel, "837", "854")
            )),
            .clipboardPasteResult(ClipboardPasteResultPayload(sequenceNumber: 3, succeeded: false, reason: ProtocolReason(.pasteTimedOut))),
            .unlockMacResponse(UnlockMacResponsePayload(status: .notLocked, reason: ProtocolReason(.unlockNotLocked))),
            .displaySourceSelectionResult(DisplaySourceSelectionResultPayload(
                requestID: nil, changeID: 4, outcome: .failure, actualTarget: .virtualDisplay,
                reason: ProtocolReason(.displaySourceReadyTimedOut)
            )),
            .fileTransferResult(FileTransferResultPayload(transferID: 5, reason: ProtocolReason(.connectionLost))),
            .fileTransferListResult(FileTransferListResultPayload(requestID: 6, reason: ProtocolReason(.fileTransferUnavailable))),
            .ping(PingPongPayload(sequenceNumber: 7, clientTimestampNanoseconds: 8)),
        ]
        var peerVersion: UInt16?
        let underlying = RecordingChannel()
        let gated = PeerVersionGatedChannel(underlying) { peerVersion }
        var droppedBeforeHello = 0
        for version: UInt16? in [nil, 8, 9] {
            peerVersion = version
            for message in messages {
                let countBefore = underlying.messages.count
                gated.send(message)
                guard message.messageType.isDecodable(byPeerProtocolVersion: version) else {
                    // Before a hello only types every version knows are sent (SystemAuthorizationPromptMonitorTests).
                    XCTAssertNil(version, "\(message.messageType) is known to v\(String(describing: version))")
                    XCTAssertEqual(underlying.messages.count, countBefore, "\(message.messageType) before a hello")
                    droppedBeforeHello += 1
                    continue
                }
                XCTAssertEqual(
                    underlying.messages.last,
                    message.adapted(toPeerProtocolVersion: version),
                    "\(message.messageType) to v\(String(describing: version))"
                )
                if version == 9 {
                    XCTAssertEqual(underlying.messages.last, message, "v9 receives the message unchanged")
                } else if let sent = underlying.messages.last {
                    XCTAssertNil(Self.reason(of: sent), "\(message.messageType) to v\(String(describing: version))")
                }
            }
        }
        XCTAssertEqual(droppedBeforeHello, 4, "clipboardPasteResult, displaySourceSelectionResult and both fileTransfer results")
        XCTAssertEqual(underlying.messages.count, messages.count * 3 - droppedBeforeHello)
        XCTAssertEqual(messages.compactMap(Self.reason(of:)).count, 8, "all eight message types carry a reason here")
    }

    private static func reason(of message: ProtocolMessage) -> ProtocolReason? {
        switch message {
        case .authenticationResult(let p): return p.reason
        case .moveWindowResponse(let p): return p.reason
        case .activateApplicationResponse(let p): return p.reason
        case .clipboardPasteResult(let p): return p.reason
        case .unlockMacResponse(let p): return p.reason
        case .displaySourceSelectionResult(let p): return p.reason
        case .fileTransferResult(let p): return p.reason
        case .fileTransferListResult(let p): return p.reason
        default: return nil
        }
    }
}
