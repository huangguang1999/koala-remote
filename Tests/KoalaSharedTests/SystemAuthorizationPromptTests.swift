import CoreGraphics
import Foundation
import XCTest
@testable import KoalaShared

/// The protocol 10 `systemAuthorizationPrompt` message and the table that says which protocol version can
/// decode each message type.
final class SystemAuthorizationPromptTests: XCTestCase {
    private let present = SystemAuthorizationPromptPayload.present(
        on: .physicalDisplay(displayIdentifier: 0x0102_0304),
        isOnMainDisplay: true,
        frameInDisplay: CGRect(x: 1150, y: 532.5, width: 260, height: 375)
    )

    func testPresentAndClosedRoundTripThroughAFrameWithTypeB0() throws {
        for payload in [present, .closed, .present(on: .virtualDisplay, isOnMainDisplay: false, frameInDisplay: CGRect(x: -10, y: 0, width: 1, height: 2))] {
            let frame = ProtocolMessage.systemAuthorizationPrompt(payload).encodeFrame()
            XCTAssertEqual(frame[frame.startIndex + 2], 0xB0)
            XCTAssertEqual(try ProtocolMessage.decodeSingleFrame(frame), .systemAuthorizationPrompt(payload))
        }
        XCTAssertGreaterThanOrEqual(ProtocolConstants.protocolVersion, 10)
        XCTAssertEqual(ProtocolConstants.systemAuthorizationPromptMinimumProtocolVersion, 10)
    }

    func testWireFormatIsFixed() {
        var expected = Data([0x01, 0x01, 0x01, 0x02, 0x03, 0x04, 0x01])
        for value in [1150.0, 532.5, 260.0, 375.0] {
            withUnsafeBytes(of: value.bitPattern.bigEndian) { expected.append(contentsOf: $0) }
        }
        XCTAssertEqual(ProtocolMessage.systemAuthorizationPrompt(present).encodePayload(), expected)

        var closed = Data([0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00])
        closed.append(Data(repeating: 0, count: 32))
        XCTAssertEqual(ProtocolMessage.systemAuthorizationPrompt(.closed).encodePayload(), closed)
    }

    func testClosedPromptIgnoresTheOtherFields() throws {
        var payload = ProtocolMessage.systemAuthorizationPrompt(present).encodePayload()
        payload[payload.startIndex] = 0
        XCTAssertEqual(
            try ProtocolMessage.decodePayload(type: .systemAuthorizationPrompt, data: payload),
            .systemAuthorizationPrompt(.closed)
        )
    }

    func testMalformedPresentPromptIsRejected() {
        func payload(
            kind: UInt8 = 1,
            identifier: UInt32 = 7,
            frame: [Double] = [10, 20, 260, 375]
        ) -> Data {
            var encoder = BinaryEncoder()
            encoder.writeBool(true)
            encoder.writeUInt8(kind)
            encoder.writeUInt32(identifier)
            encoder.writeBool(false)
            frame.forEach { encoder.writeDouble($0) }
            return encoder.data
        }
        XCTAssertNoThrow(try ProtocolMessage.decodePayload(type: .systemAuthorizationPrompt, data: payload()))
        let malformed: [(String, Data)] = [
            ("physical display 0", payload(identifier: 0)),
            ("unknown display kind", payload(kind: 7)),
            ("NaN origin", payload(frame: [.nan, 20, 260, 375])),
            ("infinite height", payload(frame: [10, 20, 260, .infinity])),
            ("zero width", payload(frame: [10, 20, 0, 375])),
            ("negative height", payload(frame: [10, 20, 260, -1])),
            ("beyond the largest display", payload(frame: [16_385, 20, 260, 375])),
            ("truncated", payload().dropLast(1)),
            ("trailing byte", payload() + Data([0])),
        ]
        for (name, data) in malformed {
            XCTAssertThrowsError(
                try ProtocolMessage.decodePayload(type: .systemAuthorizationPrompt, data: Data(data)),
                name
            )
        }
    }

    func testEveryMessageTypeNamesTheVersionThatCanDecodeIt() {
        let expected: [ProtocolMessageType: UInt16] = [
            .relayConfiguration: 2,
            .sessionEnding: 3,
            .clipboardPasteRequest: 4, .clipboardPasteResult: 4,
            .audioStreamRequest: 5, .audioConfiguration: 5, .audioFrame: 5,
            .fileTransferListRequest: 6, .fileTransferListResult: 6, .fileTransferDownloadRequest: 6,
            .fileTransferStart: 6, .fileTransferData: 6, .fileTransferAcknowledgment: 6,
            .fileTransferEnd: 6, .fileTransferResult: 6, .fileTransferCancel: 6,
            .displaySourceListRequest: 7, .displaySourceListResult: 7, .displaySourceSelectionRequest: 7,
            .displaySourceSelectionResult: 7, .displaySourceReady: 7, .authenticationResponseWithInitialDisplaySource: 7,
            .systemAuthorizationPrompt: 10,
            .sessionTakenOver: 11,
        ]
        let allTypes = (0...UInt8.max).compactMap(ProtocolMessageType.init(rawValue:))
        XCTAssertEqual(allTypes.count, 52)
        for type in allTypes {
            XCTAssertEqual(type.minimumPeerProtocolVersion, expected[type], "\(type)")
            if let minimum = expected[type] {
                XCTAssertFalse(type.isDecodable(byPeerProtocolVersion: nil), "\(type) before a hello")
                XCTAssertFalse(type.isDecodable(byPeerProtocolVersion: minimum - 1), "\(type) to v\(minimum - 1)")
                XCTAssertTrue(type.isDecodable(byPeerProtocolVersion: minimum), "\(type) to v\(minimum)")
                XCTAssertLessThanOrEqual(minimum, ProtocolConstants.protocolVersion)
            } else {
                XCTAssertTrue(type.isDecodable(byPeerProtocolVersion: nil), "\(type) is known to every version")
            }
        }
    }
}
