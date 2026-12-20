import CoreGraphics
import XCTest
@testable import KoalaShared

final class DisplaySourceSupportTests: XCTestCase {
    func testSixDisplaySourceMessagesRoundTrip() throws {
        let messages = Self.sampleMessages()
        for message in messages {
            XCTAssertEqual(try ProtocolMessage.decodeSingleFrame(message.encodeFrame()), message)
        }
        XCTAssertEqual(
            messages.map(\.messageType),
            [
                .authenticationResponseWithInitialDisplaySource,
                .displaySourceListRequest,
                .displaySourceListResult,
                .displaySourceSelectionRequest,
                .displaySourceSelectionResult,
                .displaySourceReady
            ]
        )
    }

    func testDisplaySourceDecodingEnforcesLimitsAndRejectsTrailingBytes() throws {
        let entries32 = (0..<32).map { Self.displayInfo(displayIdentifier: UInt32($0 + 1)) }
        let list32 = ProtocolMessage.displaySourceListResult(.init(
            requestID: 1,
            entries: entries32,
            currentTarget: .virtualDisplay,
            isSwitching: false
        ))
        XCTAssertEqual(try ProtocolMessage.decodeSingleFrame(list32.encodeFrame()), list32)

        let list33 = ProtocolMessage.displaySourceListResult(.init(
            requestID: 1,
            entries: entries32 + [Self.displayInfo(displayIdentifier: 33)],
            currentTarget: .virtualDisplay,
            isSwitching: false
        ))
        XCTAssertThrowsError(try ProtocolMessage.decodeSingleFrame(list33.encodeFrame()))

        let name128 = String(repeating: "a", count: 128)
        let validName = ProtocolMessage.displaySourceListResult(.init(
            requestID: 2,
            entries: [Self.displayInfo(name: name128)],
            currentTarget: .virtualDisplay,
            isSwitching: false
        ))
        XCTAssertEqual(try ProtocolMessage.decodeSingleFrame(validName.encodeFrame()), validName)
        for invalidName in ["", String(repeating: "a", count: 129)] {
            let message = ProtocolMessage.displaySourceListResult(.init(
                requestID: 2,
                entries: [Self.displayInfo(name: invalidName)],
                currentTarget: .virtualDisplay,
                isSwitching: false
            ))
            XCTAssertThrowsError(try ProtocolMessage.decodeSingleFrame(message.encodeFrame()))
        }

        for invalidDimension in [UInt32(0), 16_385] {
            var info = Self.displayInfo()
            info.logicalWidth = invalidDimension
            let message = ProtocolMessage.displaySourceListResult(.init(
                requestID: 3,
                entries: [info],
                currentTarget: .virtualDisplay,
                isSwitching: false
            ))
            XCTAssertThrowsError(try ProtocolMessage.decodeSingleFrame(message.encodeFrame()))
        }

        let message1024 = String(repeating: "x", count: 1024)
        let validResult = ProtocolMessage.displaySourceSelectionResult(.init(
            requestID: 4,
            changeID: 1,
            outcome: .failure,
            actualTarget: .virtualDisplay,
            message: message1024
        ))
        XCTAssertEqual(try ProtocolMessage.decodeSingleFrame(validResult.encodeFrame()), validResult)
        let invalidResult = ProtocolMessage.displaySourceSelectionResult(.init(
            requestID: 4,
            changeID: 1,
            outcome: .failure,
            actualTarget: .virtualDisplay,
            message: message1024 + "x"
        ))
        XCTAssertThrowsError(try ProtocolMessage.decodeSingleFrame(invalidResult.encodeFrame()))

        XCTAssertThrowsError(try ProtocolMessage.decodeSingleFrame(
            ProtocolMessage.displaySourceReady(.init(changeID: 0)).encodeFrame()
        ))
        XCTAssertThrowsError(try ProtocolMessage.decodeSingleFrame(
            ProtocolMessage.displaySourceSelectionRequest(.init(
                requestID: 5,
                requestedTarget: .physicalDisplay(displayIdentifier: 0)
            )).encodeFrame()
        ))
        XCTAssertThrowsError(try ProtocolMessage.decodeSingleFrame(
            ProtocolMessage.displaySourceListResult(.init(
                requestID: 5,
                entries: [Self.displayInfo(displayIdentifier: 0)],
                currentTarget: .virtualDisplay,
                isSwitching: false
            )).encodeFrame()
        ))

        for message in Self.sampleMessages() {
            var payload = message.encodePayload()
            payload.append(0)
            XCTAssertThrowsError(
                try ProtocolMessage.decodePayload(type: message.messageType, data: payload),
                "应拒绝尾部多余字节：\(message.messageType)"
            )
        }
    }

    func testDisplaySourceDecoderRejectsInvalidRawTargetAndOutcome() throws {
        for (kind, displayIdentifier) in [(UInt8(0), UInt32(1)), (UInt8(1), UInt32(0)), (UInt8(9), UInt32(1))] {
            var encoder = BinaryEncoder()
            encoder.writeUInt64(1)
            encoder.writeUInt8(kind)
            encoder.writeUInt32(displayIdentifier)
            XCTAssertThrowsError(try ProtocolMessage.decodePayload(
                type: .displaySourceSelectionRequest,
                data: encoder.data
            ))
        }

        var encoder = BinaryEncoder()
        encoder.writeBool(false)
        encoder.writeUInt64(1)
        encoder.writeUInt8(99)
        encoder.writeUInt8(0)
        encoder.writeUInt32(0)
        encoder.writeString("")
        XCTAssertThrowsError(try ProtocolMessage.decodePayload(
            type: .displaySourceSelectionResult,
            data: encoder.data
        ))
    }

    func testPhysicalDisplayEncodingSizes() {
        let cases: [(Int, Int, Int, Int)] = [
            (2560, 1440, 2560, 1440),
            (3840, 2160, 2880, 1620),
            (5120, 2880, 2880, 1620),
            (2160, 3840, 1620, 2880),
            (3440, 1440, 2880, 1206),
            (2561, 1440, 2560, 1440),
            (1280, 720, 1280, 720)
        ]
        for (width, height, expectedWidth, expectedHeight) in cases {
            XCTAssertEqual(
                PhysicalDisplayEncodingSizeCalculator.calculate(
                    renderedPixelWidth: width,
                    renderedPixelHeight: height
                ),
                PhysicalDisplayEncodingSize(width: expectedWidth, height: expectedHeight),
                "输入 \(width)×\(height)"
            )
        }
        for (width, height) in [(0, 100), (100, 0), (-1, 100), (16_385, 100)] {
            XCTAssertNil(PhysicalDisplayEncodingSizeCalculator.calculate(
                renderedPixelWidth: width,
                renderedPixelHeight: height
            ))
        }
        XCTAssertNil(PhysicalDisplayEncodingSizeCalculator.calculate(
            renderedPixelWidth: 2560,
            renderedPixelHeight: 1440,
            maximumLongEdge: 2881
        ))
    }

    func testNegativeOriginCoordinateMappingAndClamping() throws {
        let above = CGRect(x: 27, y: -1050, width: 1920, height: 1080)
        XCTAssertEqual(
            DisplaySourceCoordinateMapper.globalPoint(localPoint: CGPoint(x: 960, y: 540), bounds: above),
            CGPoint(x: 987, y: -510)
        )
        XCTAssertEqual(
            DisplaySourceCoordinateMapper.globalPoint(localPoint: .zero, bounds: above),
            CGPoint(x: 27.5, y: -1049.5)
        )
        XCTAssertEqual(
            DisplaySourceCoordinateMapper.globalPoint(localPoint: CGPoint(x: 5000, y: 5000), bounds: above),
            CGPoint(x: 1946.5, y: 29.5)
        )

        let left = CGRect(x: -1920, y: 0, width: 1920, height: 1080)
        XCTAssertEqual(
            DisplaySourceCoordinateMapper.globalPoint(localPoint: CGPoint(x: 960, y: 540), bounds: left),
            CGPoint(x: -960, y: 540)
        )
        XCTAssertEqual(
            DisplaySourceCoordinateMapper.globalPoint(localPoint: .zero, bounds: left),
            CGPoint(x: -1919.5, y: 0.5)
        )
        XCTAssertEqual(
            DisplaySourceCoordinateMapper.globalPoint(localPoint: CGPoint(x: 1920, y: 1080), bounds: left),
            CGPoint(x: -0.5, y: 1079.5)
        )

        XCTAssertNil(DisplaySourceCoordinateMapper.globalPoint(
            localPoint: CGPoint(x: CGFloat.nan, y: 0),
            bounds: left
        ))
        XCTAssertNil(DisplaySourceCoordinateMapper.globalPoint(localPoint: .zero, bounds: .zero))
    }

    func testLegacyHMACFixedVectorAndV7TranscriptCoverage() throws {
        let masterSecret = Data(0..<32)
        let serverNonce = Data(repeating: 0x11, count: 32)
        let clientNonce = Data(repeating: 0x22, count: 32)
        let legacyHMAC = try PairingCrypto.computeClientHMAC(
            masterSecret: masterSecret,
            serverNonce: serverNonce,
            clientNonce: clientNonce
        )
        XCTAssertEqual(
            legacyHMAC.map { String(format: "%02x", $0) }.joined(),
            "9fa45279d0cc59fe6f085851cdfda5368da627196ef2970212bc2aa7d6fa0a9d"
        )

        let virtualHMAC = try PairingCrypto.computeClientHMAC(
            masterSecret: masterSecret,
            serverNonce: serverNonce,
            clientNonce: clientNonce,
            helloProtocolVersion: 7,
            initialDisplaySource: .virtualDisplay
        )
        let physicalTarget = DisplaySourceTarget.physicalDisplay(displayIdentifier: 5)
        let physicalHMAC = try PairingCrypto.computeClientHMAC(
            masterSecret: masterSecret,
            serverNonce: serverNonce,
            clientNonce: clientNonce,
            helloProtocolVersion: 7,
            initialDisplaySource: physicalTarget
        )
        let differentVersionHMAC = try PairingCrypto.computeClientHMAC(
            masterSecret: masterSecret,
            serverNonce: serverNonce,
            clientNonce: clientNonce,
            helloProtocolVersion: 6,
            initialDisplaySource: .virtualDisplay
        )
        XCTAssertNotEqual(virtualHMAC, legacyHMAC)
        XCTAssertNotEqual(virtualHMAC, physicalHMAC)
        XCTAssertNotEqual(virtualHMAC, differentVersionHMAC)
        XCTAssertTrue(try PairingCrypto.verifyClientHMAC(
            virtualHMAC,
            masterSecret: masterSecret,
            serverNonce: serverNonce,
            clientNonce: clientNonce,
            helloProtocolVersion: 7,
            initialDisplaySource: .virtualDisplay
        ))
        XCTAssertFalse(try PairingCrypto.verifyClientHMAC(
            virtualHMAC,
            masterSecret: masterSecret,
            serverNonce: serverNonce,
            clientNonce: clientNonce,
            helloProtocolVersion: 7,
            initialDisplaySource: physicalTarget
        ))
        XCTAssertFalse(try PairingCrypto.verifyClientHMAC(
            virtualHMAC,
            masterSecret: masterSecret,
            serverNonce: serverNonce,
            clientNonce: clientNonce,
            helloProtocolVersion: 6,
            initialDisplaySource: .virtualDisplay
        ))

        let legacyResponse = try PairingCrypto.makeClientAuthenticationResponse(
            masterSecret: masterSecret,
            protocolVersion: 6,
            serverNonce: serverNonce,
            clientNonce: clientNonce
        )
        guard case .authenticationResponse(let legacyPayload) = legacyResponse else {
            return XCTFail("协议 6 必须保持旧认证响应")
        }
        XCTAssertEqual(legacyPayload.clientHMAC, legacyHMAC)
        let currentResponse = try PairingCrypto.makeClientAuthenticationResponse(
            masterSecret: masterSecret,
            protocolVersion: 7,
            serverNonce: serverNonce,
            clientNonce: clientNonce
        )
        guard case .authenticationResponseWithInitialDisplaySource(let currentPayload) = currentResponse else {
            return XCTFail("协议 7 必须使用 0xA5")
        }
        XCTAssertEqual(currentPayload.initialTarget, .virtualDisplay)
        XCTAssertEqual(currentPayload.clientHMAC, virtualHMAC)
    }

    func testAuthenticationAndDisplaySourceVersionGates() throws {
        let secret = Data(0..<32)
        let gate7 = ServerSessionSecurityGate(masterSecret: secret)
        guard case .sendChallenge(let challenge7) = try gate7.processIncomingMessage(.hello(Self.makeHello(version: 7))) else {
            return XCTFail("协议 7 应返回挑战")
        }
        let oldResponse = try PairingCrypto.makeClientAuthenticationResponse(
            masterSecret: secret,
            protocolVersion: 6,
            serverNonce: challenge7.serverNonce,
            clientNonce: Data(repeating: 0x22, count: 32)
        )
        XCTAssertThrowsError(try gate7.processIncomingMessage(oldResponse))

        let validGate7 = try Self.authenticatedGate(secret: secret, version: 7)
        XCTAssertEqual(validGate7.authenticatedInitialDisplaySource, .virtualDisplay)
        for message in Self.authenticatedDisplaySourceMessages() {
            guard case .allowAuthenticatedMessage = try validGate7.processIncomingMessage(message) else {
                return XCTFail("协议 7 应允许 \(message.messageType)")
            }
        }
        let repeatedAuthentication = try PairingCrypto.makeClientAuthenticationResponse(
            masterSecret: secret,
            protocolVersion: 7,
            serverNonce: Data(repeating: 0x11, count: 32),
            clientNonce: Data(repeating: 0x22, count: 32)
        )
        XCTAssertThrowsError(try validGate7.processIncomingMessage(repeatedAuthentication))

        let gate6 = try Self.authenticatedGate(secret: secret, version: 6)
        XCTAssertEqual(gate6.authenticatedInitialDisplaySource, .virtualDisplay)
        for message in Self.authenticatedDisplaySourceMessages() {
            let oldGate = try Self.authenticatedGate(secret: secret, version: 6)
            XCTAssertThrowsError(try oldGate.processIncomingMessage(message)) { error in
                XCTAssertEqual(
                    error as? PairingSecurityError,
                    .unauthenticatedMessageRejected(message.messageType)
                )
            }
        }
        _ = gate6

        let gateWithPhysicalTarget = ServerSessionSecurityGate(masterSecret: secret)
        guard case .sendChallenge(let physicalChallenge) = try gateWithPhysicalTarget.processIncomingMessage(
            .hello(Self.makeHello(version: 7))
        ) else {
            return XCTFail("应返回挑战")
        }
        let physicalTarget = DisplaySourceTarget.physicalDisplay(displayIdentifier: 5)
        let physicalResponse = try PairingCrypto.makeClientAuthenticationResponse(
            masterSecret: secret,
            protocolVersion: 7,
            serverNonce: physicalChallenge.serverNonce,
            clientNonce: Data(repeating: 0x23, count: 32),
            initialDisplaySource: physicalTarget
        )
        guard case .authenticationSucceeded = try gateWithPhysicalTarget.processIncomingMessage(physicalResponse) else {
            return XCTFail("有效物理屏目标应通过认证")
        }
        XCTAssertEqual(gateWithPhysicalTarget.authenticatedInitialDisplaySource, physicalTarget)

        let tamperedGate = ServerSessionSecurityGate(masterSecret: secret)
        guard case .sendChallenge(let tamperedChallenge) = try tamperedGate.processIncomingMessage(
            .hello(Self.makeHello(version: 7))
        ) else {
            return XCTFail("应返回挑战")
        }
        let tamperedHMAC = try PairingCrypto.computeClientHMAC(
            masterSecret: secret,
            serverNonce: tamperedChallenge.serverNonce,
            clientNonce: Data(repeating: 0x24, count: 32),
            helloProtocolVersion: 7,
            initialDisplaySource: .virtualDisplay
        )
        let tamperedDecision = try tamperedGate.processIncomingMessage(
            .authenticationResponseWithInitialDisplaySource(.init(
                clientNonce: Data(repeating: 0x24, count: 32),
                clientHMAC: tamperedHMAC,
                initialTarget: physicalTarget
            ))
        )
        guard case .authenticationRejected = tamperedDecision else {
            return XCTFail("篡改初始目标必须认证失败")
        }

        let futureGate = ServerSessionSecurityGate(masterSecret: secret)
        let futureVersion = ProtocolConstants.protocolVersion + 1
        XCTAssertThrowsError(try futureGate.processIncomingMessage(.hello(Self.makeHello(version: futureVersion)))) { error in
            XCTAssertEqual(
                error as? PairingSecurityError,
                .protocolVersionMismatch(clientVersion: futureVersion, serverVersion: ProtocolConstants.protocolVersion)
            )
        }
    }

    private static func sampleMessages() -> [ProtocolMessage] {
        [
            .authenticationResponseWithInitialDisplaySource(.init(
                clientNonce: Data(repeating: 0x22, count: 32),
                clientHMAC: Data(repeating: 0x33, count: 32),
                initialTarget: .physicalDisplay(displayIdentifier: 5)
            )),
            .displaySourceListRequest(.init(requestID: 10)),
            .displaySourceListResult(.init(
                requestID: 10,
                entries: [
                    displayInfo(displayIdentifier: 5, name: "Studio 主屏 🖥️", isMain: true),
                    displayInfo(displayIdentifier: 9, name: "同名显示器"),
                    displayInfo(displayIdentifier: 10, name: "同名显示器")
                ],
                currentTarget: .physicalDisplay(displayIdentifier: 5),
                isSwitching: true
            )),
            .displaySourceSelectionRequest(.init(
                requestID: 11,
                requestedTarget: .physicalDisplay(displayIdentifier: 5)
            )),
            .displaySourceSelectionResult(.init(
                requestID: nil,
                changeID: 12,
                outcome: .physicalDisplayDisconnected,
                actualTarget: .virtualDisplay,
                message: "那块屏幕已断开，已切回手机比例虚拟屏"
            )),
            .displaySourceReady(.init(changeID: 12))
        ]
    }

    private static func authenticatedDisplaySourceMessages() -> [ProtocolMessage] {
        [
            .displaySourceListRequest(.init(requestID: 1)),
            .displaySourceListResult(.init(
                requestID: 1,
                entries: [],
                currentTarget: .virtualDisplay,
                isSwitching: false
            )),
            .displaySourceSelectionRequest(.init(requestID: 2, requestedTarget: .virtualDisplay)),
            .displaySourceSelectionResult(.init(
                requestID: 2,
                changeID: 0,
                outcome: .success,
                actualTarget: .virtualDisplay
            )),
            .displaySourceReady(.init(changeID: 1))
        ]
    }

    private static func displayInfo(
        displayIdentifier: UInt32 = 5,
        name: String = "Studio",
        isMain: Bool = true
    ) -> PhysicalDisplayInfo {
        PhysicalDisplayInfo(
            displayIdentifier: displayIdentifier,
            name: name,
            logicalWidth: 2560,
            logicalHeight: 1440,
            renderedPixelWidth: 2560,
            renderedPixelHeight: 1440,
            isMain: isMain
        )
    }

    private static func makeHello(version: UInt16) -> HelloPayload {
        HelloPayload(
            protocolVersion: version,
            deviceModel: "iPhone",
            screenWidthPoints: 440,
            screenHeightPoints: 956,
            screenScale: 3,
            safeAreaInsets: SafeAreaInsetsPayload(top: 0, bottom: 0)
        )
    }

    private static func authenticatedGate(
        secret: Data,
        version: UInt16
    ) throws -> ServerSessionSecurityGate {
        let gate = ServerSessionSecurityGate(masterSecret: secret)
        guard case .sendChallenge(let challenge) = try gate.processIncomingMessage(.hello(makeHello(version: version))) else {
            XCTFail("应返回挑战")
            throw PairingSecurityError.authenticationFailed
        }
        let response = try PairingCrypto.makeClientAuthenticationResponse(
            masterSecret: secret,
            protocolVersion: version,
            serverNonce: challenge.serverNonce,
            clientNonce: Data(repeating: 0x22, count: 32)
        )
        guard case .authenticationSucceeded = try gate.processIncomingMessage(response) else {
            XCTFail("认证应成功")
            throw PairingSecurityError.authenticationFailed
        }
        return gate
    }
}
