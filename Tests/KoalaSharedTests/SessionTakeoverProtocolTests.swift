import XCTest
@testable import KoalaShared

/// Protocol 11: the `sessionTakenOver` message and the installation identifier at the end of the
/// authentication response.
final class SessionTakeoverProtocolTests: XCTestCase {
    private let identifier = Data((0..<16).map { UInt8(0xA0 + $0) })
    private let masterSecret = Data(repeating: 0x5C, count: 32)
    private let serverNonce = Data(repeating: 0x11, count: 32)
    private let clientNonce = Data(repeating: 0x22, count: 32)

    private static func hello(version: UInt16) -> HelloPayload {
        HelloPayload(
            protocolVersion: version,
            deviceModel: "FakePhone",
            screenWidthPoints: 393,
            screenHeightPoints: 852,
            screenScale: 3,
            safeAreaInsets: SafeAreaInsetsPayload(top: 0, bottom: 0)
        )
    }

    func testSessionTakenOverIsAnEmptyFrameOfType64GatedToProtocol11() throws {
        let frame = ProtocolMessage.sessionTakenOver.encodeFrame()
        XCTAssertEqual(frame.count, ProtocolConstants.frameHeaderByteCount, "no payload")
        XCTAssertEqual(frame[frame.startIndex + 2], 0x64)
        XCTAssertEqual(try ProtocolMessage.decodeSingleFrame(frame), .sessionTakenOver)

        XCTAssertEqual(ProtocolMessageType.sessionTakenOver.minimumPeerProtocolVersion, 11)
        XCTAssertFalse(ProtocolMessageType.sessionTakenOver.isDecodable(byPeerProtocolVersion: nil))
        XCTAssertFalse(ProtocolMessageType.sessionTakenOver.isDecodable(byPeerProtocolVersion: 10))
        XCTAssertTrue(ProtocolMessageType.sessionTakenOver.isDecodable(byPeerProtocolVersion: 11))
    }

    func testSessionTakenOverWithPayloadBytesIsRejected() {
        var frame = ProtocolMessage.sessionTakenOver.encodeFrame()
        frame[frame.startIndex + 7] = 1
        frame.append(0)
        XCTAssertThrowsError(try ProtocolMessage.decodeSingleFrame(frame))
    }

    func testResponseCarriesTheInstallationIdentifierOnlyFromProtocol11() throws {
        let v11 = try PairingCrypto.makeClientAuthenticationResponse(
            masterSecret: masterSecret,
            protocolVersion: 11,
            serverNonce: serverNonce,
            clientNonce: clientNonce,
            installationIdentifier: identifier
        )
        guard case .authenticationResponseWithInitialDisplaySource(let payload) = v11 else {
            return XCTFail("protocol 11 answers with authenticationResponseWithInitialDisplaySource")
        }
        XCTAssertEqual(payload.installationIdentifier, identifier)
        XCTAssertEqual(try ProtocolMessage.decodeSingleFrame(v11.encodeFrame()), v11)

        for version: UInt16 in [7, 10] {
            let withIdentifier = try PairingCrypto.makeClientAuthenticationResponse(
                masterSecret: masterSecret,
                protocolVersion: version,
                serverNonce: serverNonce,
                clientNonce: clientNonce,
                installationIdentifier: identifier
            )
            let without = try PairingCrypto.makeClientAuthenticationResponse(
                masterSecret: masterSecret,
                protocolVersion: version,
                serverNonce: serverNonce,
                clientNonce: clientNonce
            )
            XCTAssertEqual(
                withIdentifier.encodeFrame(),
                without.encodeFrame(),
                "a Mac on protocol \(version) receives the bytes it always received; it rejects trailing bytes"
            )
        }
    }

    func testIdentifierOfAnotherLengthIsRejected() {
        for length in [0, 8, 15, 17, 32] {
            let payload = AuthenticationResponseWithInitialDisplaySourcePayload(
                clientNonce: clientNonce,
                clientHMAC: Data(repeating: 0x33, count: 32),
                initialTarget: .virtualDisplay,
                installationIdentifier: Data(repeating: 0x44, count: length)
            )
            let frame = ProtocolMessage.authenticationResponseWithInitialDisplaySource(payload).encodeFrame()
            XCTAssertThrowsError(try ProtocolMessage.decodeSingleFrame(frame), "\(length) bytes")
        }
    }

    func testServerGateKeepsTheIdentifierOnlyForAPhoneOnProtocol11() throws {
        for (version, expected) in [(UInt16(11), Optional(identifier)), (UInt16(10), nil)] {
            let gate = ServerSessionSecurityGate(masterSecret: masterSecret)
            guard case .sendChallenge(let challenge) = try gate.processIncomingMessage(.hello(Self.hello(version: version))) else {
                return XCTFail("v\(version) gets a challenge")
            }
            let hmac = try PairingCrypto.computeClientHMAC(
                masterSecret: masterSecret,
                serverNonce: challenge.serverNonce,
                clientNonce: clientNonce,
                helloProtocolVersion: version,
                initialDisplaySource: .virtualDisplay
            )
            // Built by hand so that a protocol 10 response carries the identifier too: the gate must ignore it.
            let response = ProtocolMessage.authenticationResponseWithInitialDisplaySource(
                AuthenticationResponseWithInitialDisplaySourcePayload(
                    clientNonce: clientNonce,
                    clientHMAC: hmac,
                    initialTarget: .virtualDisplay,
                    installationIdentifier: identifier
                )
            )
            guard case .authenticationSucceeded = try gate.processIncomingMessage(response) else {
                return XCTFail("v\(version) authenticates")
            }
            XCTAssertEqual(gate.authenticatedInstallationIdentifier, expected, "v\(version)")
        }
    }

    func testServerGateHasNoIdentifierWhenAProtocol11PhoneSendsNone() throws {
        let gate = ServerSessionSecurityGate(masterSecret: masterSecret)
        guard case .sendChallenge(let challenge) = try gate.processIncomingMessage(.hello(Self.hello(version: 11))) else {
            return XCTFail("expected a challenge")
        }
        let response = try PairingCrypto.makeClientAuthenticationResponse(
            masterSecret: masterSecret,
            protocolVersion: 11,
            serverNonce: challenge.serverNonce,
            clientNonce: clientNonce
        )
        guard case .authenticationSucceeded = try gate.processIncomingMessage(response) else {
            return XCTFail("expected authentication to succeed")
        }
        XCTAssertNil(gate.authenticatedInstallationIdentifier)
    }
}
