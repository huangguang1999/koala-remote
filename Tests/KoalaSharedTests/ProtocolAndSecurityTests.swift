import XCTest
import CryptoKit
import CoreMedia
import CoreVideo
import Network
import VideoToolbox
@testable import KoalaShared

final class ProtocolAndSecurityTests: XCTestCase {

    func testAllProtocolMessagesRoundTripEncodingAndDecoding() throws {
        let sampleHello = HelloPayload(
            protocolVersion: ProtocolConstants.protocolVersion,
            deviceModel: "iPhone 17 Pro Max",
            screenWidthPoints: 440,
            screenHeightPoints: 956,
            screenScale: 3.0,
            safeAreaInsets: SafeAreaInsetsPayload(top: 62, bottom: 34, left: 0, right: 0),
            viewport: ViewportConfigurationPayload(
                availableWidthPoints: 440,
                availableHeightPoints: 894,
                screenScale: 3.0,
                orientation: .portrait,
                displaySizeTier: .standard,
                preferredRefreshRate: 120.0
            ),
            qualityPreset: .automatic,
            supportsHEVC: true
        )

        let messages: [ProtocolMessage] = [
            .hello(sampleHello),
            .authenticationChallenge(AuthenticationChallengePayload(serverNonce: Data(repeating: 0xAA, count: 32))),
            .authenticationResponse(
                AuthenticationResponsePayload(
                    clientNonce: Data(repeating: 0xBB, count: 32),
                    clientHMAC: Data(repeating: 0xCC, count: 32)
                )
            ),
            .authenticationResponseWithInitialDisplaySource(
                AuthenticationResponseWithInitialDisplaySourcePayload(
                    clientNonce: Data(repeating: 0xBB, count: 32),
                    clientHMAC: Data(repeating: 0xCC, count: 32),
                    initialTarget: .physicalDisplay(displayIdentifier: 5)
                )
            ),
            .authenticationResult(
                AuthenticationResultPayload(
                    isAuthenticated: true,
                    serverHMAC: Data(repeating: 0xDD, count: 32),
                    message: "认证成功"
                )
            ),
            .displayConfiguration(
                DisplayConfigurationPayload(
                    displayIdentifier: 7,
                    logicalWidth: 550,
                    logicalHeight: 1118,
                    pixelWidth: 1100,
                    pixelHeight: 2236,
                    backingScaleFactor: 2.0,
                    refreshRate: 60.0,
                    orientation: .portrait,
                    displaySizeTier: .standard,
                    activeCodec: .hevc
                )
            ),
            .updateViewport(
                ViewportConfigurationPayload(
                    availableWidthPoints: 832,
                    availableHeightPoints: 440,
                    screenScale: 3.0,
                    orientation: .landscape,
                    displaySizeTier: .moreSpace,
                    preferredRefreshRate: 60.0
                )
            ),
            .updateQualityPreset(.crispText),
            .videoParameterSets(
                VideoParameterSetsPayload(
                    codec: .hevc,
                    parameterSets: [
                        Data([0x40, 0x01, 0x0C, 0x01]),
                        Data([0x42, 0x01, 0x01, 0x01]),
                        Data([0x44, 0x01, 0xC0, 0x73])
                    ],
                    nalUnitHeaderLength: 4
                )
            ),
            .videoFrame(
                VideoFramePayload(
                    codec: .hevc,
                    frameSequenceNumber: 42,
                    captureTimestampNanoseconds: 123_456_789_000,
                    presentationTimestampMicroseconds: 16_666,
                    isKeyframe: true,
                    isRefinementFrame: true,
                    avccOrHvccData: Data([0x00, 0x00, 0x00, 0x04, 0x26, 0x01, 0xAF, 0x10])
                )
            ),
            .requestKeyframe,
            .receiverStatistics(
                ReceiverStatisticsPayload(
                    intervalMilliseconds: 1000,
                    receivedFrameCount: 60,
                    droppedFrameCount: 1,
                    averageDecodeMicroseconds: 1450,
                    p95DecodeMicroseconds: 2300,
                    rttMilliseconds: 2.75
                )
            ),
            .inputEvent(.pointerMove(x: 215.5, y: 412.25, modifierFlags: [])),
            .inputEvent(.tap(button: .left, x: 100.0, y: 200.0, modifierFlags: [.shift])),
            .inputEvent(.tap(button: .middle, x: 150.0, y: 250.0, modifierFlags: [])),
            .inputEvent(.mouseDown(button: .left, x: 80.0, y: 90.0, modifierFlags: [])),
            .inputEvent(.mouseDragged(button: .left, x: 120.0, y: 140.0, modifierFlags: [])),
            .inputEvent(.mouseUp(button: .right, x: 120.0, y: 140.0, modifierFlags: [])),
            .inputEvent(
                .scroll(
                    x: 220.0,
                    y: 450.0,
                    deltaX: 0.0,
                    deltaY: -48.5,
                    phase: .changed,
                    momentumPhase: .none
                )
            ),
            .inputEvent(.unicodeText("手机屏中文拼音输入测试 🚀")),
            .inputEvent(.specialKey(key: .escape, modifierFlags: [])),
            .inputEvent(.modifiedCharacter(character: "w", modifierFlags: [.command])),
            .inputEvent(.magnifyGesture(x: 200, y: 300, magnification: 0.15, phase: .changed)),
            .inputEvent(.desktopSwipeGesture(direction: .nextSpace)),
            .cursorShape(
                CursorShapePayload(
                    shapeIdentifier: 0xABCD_1234,
                    pngData: Data([0x89, 0x50, 0x4E, 0x47]),
                    widthPoints: 24,
                    heightPoints: 24,
                    hotspotX: 4,
                    hotspotY: 3,
                    isVisible: true
                )
            ),
            .cursorPosition(CursorPositionPayload(x: 310.5, y: 512.0, isInsideVirtualDisplay: true)),
            .windowListRequest,
            .windowListResponse([
                WindowInformation(
                    windowIdentifier: 1024,
                    ownerProcessIdentifier: 888,
                    applicationName: "SampleApp",
                    windowTitle: "AI Agent 控制台",
                    frameX: -550,
                    frameY: 30,
                    frameWidth: 550,
                    frameHeight: 1088,
                    isOnVirtualDisplay: true
                )
            ]),
            .moveWindowRequest(
                MoveWindowRequestPayload(
                    windowIdentifier: 1024,
                    ownerProcessIdentifier: 888,
                    target: .toVirtualDisplay
                )
            ),
            .moveWindowResponse(
                MoveWindowResponsePayload(
                    windowIdentifier: 1024,
                    succeeded: true,
                    message: "窗口已铺满虚拟显示器"
                )
            ),
            .applicationListRequest,
            .applicationListResponse([
                RunningApplicationInfo(
                    processIdentifier: 888,
                    bundleIdentifier: "com.example.sampleapp.browser",
                    applicationName: "SampleApp",
                    iconPNGData: Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A]),
                    isActive: true,
                    hasWindowOnVirtualDisplay: true
                )
            ]),
            .activateApplicationRequest(
                ActivateApplicationRequestPayload(
                    processIdentifier: 888,
                    bundleIdentifier: "com.example.sampleapp.browser"
                )
            ),
            .activateApplicationResponse(
                ActivateApplicationResponsePayload(
                    processIdentifier: 888,
                    succeeded: true,
                    message: "已激活并移至手机屏"
                )
            ),
            .ping(
                PingPongPayload(
                    sequenceNumber: 9,
                    clientTimestampNanoseconds: 1_000_000,
                    serverTimestampNanoseconds: 0
                )
            ),
            .pong(
                PingPongPayload(
                    sequenceNumber: 9,
                    clientTimestampNanoseconds: 1_000_000,
                    serverTimestampNanoseconds: 1_050_000
                )
            ),
            .clipboardText(ClipboardTextPayload(text: "双向剪贴板同步内容", changeCount: 17)),
            .audioStreamRequest(AudioStreamRequestPayload(isEnabled: true)),
            .audioConfiguration(
                AudioConfigurationPayload(
                    codec: .aacELD,
                    sampleRate: 48_000,
                    channelCount: 2,
                    framesPerPacket: 1024,
                    configurationData: Data([0x11, 0x90])
                )
            ),
            .audioConfiguration(AudioConfigurationPayload(unavailableReason: "屏幕录制权限不可用")),
            .audioFrame(
                AudioFramePayload(
                    sequenceNumber: 88,
                    captureTimestampNanoseconds: 123_456_789,
                    durationNanoseconds: 21_333_333,
                    encodedData: Data([0x21, 0x22, 0x23, 0x24])
                )
            ),
            .fileTransferListRequest(.init(requestID: 1)),
            .fileTransferListResult(.init(requestID: 1, entries: [
                .init(name: "示例.txt", size: 5_242_880, modificationTimestampNanoseconds: 1_765_432_100_000_000_000)
            ])),
            .fileTransferListResult(.init(requestID: 2, unavailableReason: "Mac 关闭了文件传输")),
            .fileTransferDownloadRequest(.init(
                transferID: 3,
                name: "示例.txt",
                expectedSize: 5_242_880,
                expectedModificationTimestampNanoseconds: 1_765_432_100_000_000_000
            )),
            .fileTransferStart(.init(transferID: 3, name: "示例.txt", size: 5_242_880)),
            .fileTransferData(.init(transferID: 3, offset: 0, data: Data([0x01, 0x02]))),
            .fileTransferAcknowledgment(.init(transferID: 3, receivedByteCount: 2)),
            .fileTransferEnd(.init(transferID: 3, sha256: Data(repeating: 0x42, count: 32))),
            .fileTransferResult(.init(transferID: 3, sha256: Data(repeating: 0x42, count: 32), finalFileName: "示例.txt")),
            .fileTransferResult(.init(transferID: 4, failureReason: "校验不一致已删除")),
            .fileTransferCancel(.init(transferID: 4))
        ] + SessionEndingReason.allCases.map { reason in
            .sessionEnding(SessionEndingPayload(reason: reason))
        }

        for original in messages {
            let encoded = original.encodeFrame()
            let decoded = try ProtocolMessage.decodeSingleFrame(encoded)
            XCTAssertEqual(decoded, original, "消息编解码不一致：\(original.messageType)")
        }

        // Verify stream decoder handles 1-byte fragmentation and coalesced bursts
        var combinedStream = Data()
        for message in messages {
            combinedStream.append(message.encodeFrame())
        }

        var fragmentedDecoder = ProtocolFrameStreamDecoder()
        var recovered: [ProtocolMessage] = []
        for singleByte in combinedStream {
            let emitted = try fragmentedDecoder.append(Data([singleByte]))
            recovered.append(contentsOf: emitted)
        }
        XCTAssertEqual(recovered, messages)
        XCTAssertEqual(fragmentedDecoder.bufferedByteCount, 0)
    }

    func testPairingKeyStorePermissionsAndPersistence() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("KoalaKeyTest-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let store = PairingKeyStore(directoryURL: tempDir)
        let generatedKey = try store.loadOrCreateSecretKey()
        XCTAssertEqual(generatedKey.count, 32, "默认密钥必须为 256 位（32 字节）")

        let reloadedKey = try store.loadOrCreateSecretKey()
        XCTAssertEqual(generatedKey, reloadedKey, "重复读取必须返回同一持久化密钥")

        let attributes = try FileManager.default.attributesOfItem(atPath: store.keyFileURL.path)
        let posixPermissions = (attributes[.posixPermissions] as? NSNumber)?.intValue ?? 0
        XCTAssertEqual(posixPermissions & 0o777, 0o600, "密钥文件权限必须严格为 0600")

        let credentials = try PairingCredentials(
            secretKey: generatedKey,
            host: "198.51.100.20",
            port: 47800,
            useTLS: true,
            serverName: "MyMacStudio"
        )
        let uri = credentials.toPairingURIString()
        let parsed = try PairingCredentials.parse(pairingString: uri)
        XCTAssertEqual(parsed, credentials)

        let qrText = TerminalQRCodeRenderer.renderUTF8QRCode(for: uri)
        XCTAssertGreaterThan(qrText.split(separator: "\n").count, 10)
    }

    func testPairingKeyStoreDefaultDirectoryUsesApplicationSupportKoala() throws {
        let fakeSupport = URL(fileURLWithPath: "/tmp/testuser/Library/Application Support", isDirectory: true)
        let expected = fakeSupport.appendingPathComponent("Koala", isDirectory: true)
        XCTAssertEqual(PairingKeyStore.defaultDirectoryURL(applicationSupportDirectory: fakeSupport), expected)

        let defaultStore = PairingKeyStore()
        XCTAssertEqual(defaultStore.directoryURL.lastPathComponent, "Koala", "默认密钥目录名必须是 Koala，不读旧目录")
        XCTAssertEqual(defaultStore.keyFileURL.lastPathComponent, "pairing.key")
        XCTAssertEqual(
            defaultStore.directoryURL.deletingLastPathComponent().lastPathComponent,
            "Application Support"
        )

        // 显式目录（--data-dir）原样使用，不与默认目录混用。
        let custom = FileManager.default.temporaryDirectory
            .appendingPathComponent("KoalaDataDirTest-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: custom) }
        let customStore = PairingKeyStore(directoryURL: custom)
        XCTAssertEqual(customStore.directoryURL, custom)
        XCTAssertEqual(customStore.keyFileURL, custom.appendingPathComponent("pairing.key"))
        let key = try customStore.loadOrCreateSecretKey()
        XCTAssertEqual(key.count, 32)
        XCTAssertEqual(try customStore.loadOrCreateSecretKey(), key)
    }

    func testPairingKeyStoreOnlyReadsKoalaDirectory() throws {
        let parent = FileManager.default.temporaryDirectory
            .appendingPathComponent("KoalaKeyDirTest-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: parent) }
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)

        // 新目录为空时生成新密钥并写入 Koala 目录。
        let newDir = parent.appendingPathComponent("Koala", isDirectory: true)
        let store = PairingKeyStore(directoryURL: newDir)
        _ = try store.loadOrCreateSecretKey()
        XCTAssertTrue(FileManager.default.fileExists(atPath: newDir.appendingPathComponent("pairing.key").path))
        let dirAttributes = try FileManager.default.attributesOfItem(atPath: newDir.path)
        let dirPermissions = (dirAttributes[.posixPermissions] as? NSNumber)?.intValue ?? 0
        XCTAssertEqual(dirPermissions & 0o777, 0o700)
    }

    func testSecurityGateRejectsUnauthenticatedInputAndVerifiesHMAC() throws {
        let masterSecret = try PairingCrypto.generateRandomBytes(count: 32)
        let wrongSecret = try PairingCrypto.generateRandomBytes(count: 32)

        // 1. Direct input event before hello/auth must be rejected immediately
        let gateRejectInput = ServerSessionSecurityGate(masterSecret: masterSecret)
        XCTAssertFalse(gateRejectInput.isAuthenticated)
        XCTAssertThrowsError(
            try gateRejectInput.processIncomingMessage(
                .inputEvent(.tap(button: .left, x: 50, y: 50, modifierFlags: []))
            )
        ) { error in
            XCTAssertEqual(error as? PairingSecurityError, .unauthenticatedMessageRejected(.inputEvent))
        }
        XCTAssertFalse(gateRejectInput.isAuthenticated)

        // 2. Input event right after hello (before HMAC response) must also be rejected
        let gateRejectAfterHello = ServerSessionSecurityGate(masterSecret: masterSecret)
        let hello = HelloPayload(
            deviceModel: "iPhone 17 Pro Max",
            screenWidthPoints: 440,
            screenHeightPoints: 956,
            screenScale: 3.0,
            safeAreaInsets: SafeAreaInsetsPayload(top: 62, bottom: 34)
        )
        let challengeDecision = try gateRejectAfterHello.processIncomingMessage(.hello(hello))
        guard case .sendChallenge(let challenge) = challengeDecision else {
            return XCTFail("Expected challenge after hello")
        }
        XCTAssertFalse(gateRejectAfterHello.isAuthenticated)
        XCTAssertThrowsError(
            try gateRejectAfterHello.processIncomingMessage(.windowListRequest)
        ) { error in
            XCTAssertEqual(error as? PairingSecurityError, .unauthenticatedMessageRejected(.windowListRequest))
        }

        // 3. Wrong HMAC key must fail authentication
        let gateWrongKey = ServerSessionSecurityGate(masterSecret: masterSecret)
        guard case .sendChallenge(let challenge2) = try gateWrongKey.processIncomingMessage(.hello(hello)) else {
            return XCTFail("Expected challenge")
        }
        let clientNonce = try PairingCrypto.generateRandomBytes(count: 32)
        let wrongResponse = try PairingCrypto.makeClientAuthenticationResponse(
            masterSecret: wrongSecret,
            protocolVersion: hello.protocolVersion,
            serverNonce: challenge2.serverNonce,
            clientNonce: clientNonce
        )
        let wrongDecision = try gateWrongKey.processIncomingMessage(wrongResponse)
        guard case .authenticationRejected(let failureResult) = wrongDecision else {
            return XCTFail("Expected authentication rejection")
        }
        XCTAssertFalse(failureResult.isAuthenticated)
        XCTAssertFalse(gateWrongKey.isAuthenticated)

        // 4. Correct HMAC key succeeds and verifies mutual serverHMAC
        let gateValid = ServerSessionSecurityGate(masterSecret: masterSecret)
        guard case .sendChallenge(let challenge3) = try gateValid.processIncomingMessage(.hello(hello)) else {
            return XCTFail("Expected challenge")
        }
        let validResponse = try PairingCrypto.makeClientAuthenticationResponse(
            masterSecret: masterSecret,
            protocolVersion: hello.protocolVersion,
            serverNonce: challenge3.serverNonce,
            clientNonce: clientNonce
        )
        let okDecision = try gateValid.processIncomingMessage(validResponse)
        guard case .authenticationSucceeded(let okResult, _) = okDecision else {
            return XCTFail("Expected authentication success")
        }
        XCTAssertTrue(okResult.isAuthenticated)
        XCTAssertTrue(gateValid.isAuthenticated)
        XCTAssertTrue(
            try PairingCrypto.verifyServerHMAC(
                okResult.serverHMAC,
                masterSecret: masterSecret,
                serverNonce: challenge3.serverNonce,
                clientNonce: clientNonce
            )
        )
        _ = challenge
    }

    func testTLSPSKEncryptedChannelRoundTrip() throws {
        let secret = try PairingCrypto.generateRandomBytes(count: 32)
        let serverParameters = try NetworkParametersBuilder.makeParameters(enableTLS: true, masterSecret: secret)
        let listener = try NWListener(using: serverParameters, on: .any)

        let readyExpectation = expectation(description: "TLS-PSK listener ready")
        let messageExpectation = expectation(description: "TLS-PSK message echoed")
        var serverChannelRef: NWConnectionTransportChannel?
        var clientChannelRef: NWConnectionTransportChannel?

        listener.newConnectionHandler = { connection in
            let channel = NWConnectionTransportChannel(connection: connection)
            serverChannelRef = channel
            channel.onMessage = { incoming in
                if case .ping(let ping) = incoming {
                    channel.send(
                        .pong(
                            PingPongPayload(
                                sequenceNumber: ping.sequenceNumber,
                                clientTimestampNanoseconds: ping.clientTimestampNanoseconds,
                                serverTimestampNanoseconds: 999
                            )
                        )
                    )
                }
            }
            channel.start()
        }

        listener.stateUpdateHandler = { state in
            if case .ready = state, let port = listener.port {
                readyExpectation.fulfill()
                do {
                    let clientParams = try NetworkParametersBuilder.makeParameters(enableTLS: true, masterSecret: secret)
                    let clientConn = NWConnection(host: .ipv4(.loopback), port: port, using: clientParams)
                    let clientChannel = NWConnectionTransportChannel(connection: clientConn)
                    clientChannelRef = clientChannel
                    clientChannel.onReady = {
                        clientChannel.send(.ping(PingPongPayload(sequenceNumber: 7, clientTimestampNanoseconds: 1234)))
                    }
                    clientChannel.onMessage = { response in
                        if case .pong(let pong) = response, pong.sequenceNumber == 7 && pong.serverTimestampNanoseconds == 999 {
                            messageExpectation.fulfill()
                        }
                    }
                    clientChannel.start()
                } catch {
                    XCTFail("Client TLS setup failed: \(error)")
                }
            }
        }

        listener.start(queue: .global())
        wait(for: [readyExpectation, messageExpectation], timeout: 5.0)
        clientChannelRef?.close()
        serverChannelRef?.close()
        listener.cancel()
    }

    func testUsbmuxdPacketCodecAndNetworkByteOrderPort() throws {
        let hostPort: UInt16 = 47801 // 0xBAB9 -> network byte order 0xB9BA = 47546
        let networkOrdered = UsbmuxdPacketCodec.hostPortToNetworkByteOrderInteger(hostPort)
        XCTAssertEqual(networkOrdered, Int(CFSwapInt16HostToBig(47801)))
        XCTAssertEqual(UsbmuxdPacketCodec.networkByteOrderIntegerToHostPort(networkOrdered), hostPort)

        let listenPacket = try UsbmuxdPacketCodec.makeListenPacket(tag: 1)
        let (listenTag, listenDict) = try UsbmuxdPacketCodec.decodePacket(listenPacket)
        XCTAssertEqual(listenTag, 1)
        XCTAssertEqual(listenDict["MessageType"] as? String, "Listen")

        let connectPacket = try UsbmuxdPacketCodec.makeConnectPacket(tag: 2, deviceIdentifier: 15, hostPort: hostPort)
        let (connectTag, connectDict) = try UsbmuxdPacketCodec.decodePacket(connectPacket)
        XCTAssertEqual(connectTag, 2)
        XCTAssertEqual(connectDict["MessageType"] as? String, "Connect")
        XCTAssertEqual(connectDict["DeviceID"] as? Int, 15)
        XCTAssertEqual(connectDict["PortNumber"] as? Int, networkOrdered)

        // Test inbound Result, Attached, Detached, DeviceList via fragmented stream
        let resultPacket = try UsbmuxdPacketCodec.encodePlistPacket(
            tag: 2,
            dictionary: ["MessageType": "Result", "Number": 0]
        )
        let attachedPacket = try UsbmuxdPacketCodec.encodePlistPacket(
            tag: 0,
            dictionary: [
                "MessageType": "Attached",
                "DeviceID": 15,
                "Properties": [
                    "DeviceID": 15,
                    "SerialNumber": "00008140-00112233445566",
                    "ConnectionType": "USB",
                    "ProductID": 4776
                ]
            ]
        )
        let detachedPacket = try UsbmuxdPacketCodec.encodePlistPacket(
            tag: 0,
            dictionary: ["MessageType": "Detached", "DeviceID": 15]
        )

        var combined = Data()
        combined.append(resultPacket)
        combined.append(attachedPacket)
        combined.append(detachedPacket)

        var streamDecoder = UsbmuxdStreamDecoder()
        var parsed: [UsbmuxdInboundMessage] = []
        for idx in stride(from: 0, to: combined.count, by: 7) {
            let end = min(idx + 7, combined.count)
            parsed.append(contentsOf: try streamDecoder.append(Data(combined[idx..<end])))
        }

        XCTAssertEqual(parsed.count, 3)
        XCTAssertEqual(parsed[0], .result(tag: 2, resultCode: 0))
        XCTAssertEqual(
            parsed[1],
            .deviceAttached(
                UsbmuxdDeviceRecord(
                    deviceIdentifier: 15,
                    serialNumber: "00008140-00112233445566",
                    connectionType: "USB",
                    productIdentifier: 4776
                )
            )
        )
        XCTAssertEqual(parsed[2], .deviceDetached(deviceIdentifier: 15))
    }

    /// Regression: when the phone stopped reading, a USB send used to poll forever while holding the write lock,
    /// so the server never noticed the phone was gone and the virtual display stayed up.
    func testPosixChannelGivesUpWhenPeerStopsReading() throws {
        var fileDescriptors: [Int32] = [0, 0]
        XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &fileDescriptors), 0)
        let silentPeer = fileDescriptors[1]
        defer { Darwin.close(silentPeer) }

        let channel = PosixSocketTransportChannel(fileDescriptor: fileDescriptors[0], description: "stall-test")
        let disconnected = expectation(description: "the stalled peer is reported as a disconnect")
        disconnected.assertForOverFulfill = false
        channel.onDisconnect = { _ in disconnected.fulfill() }
        channel.start()

        let oversizedFrame = VideoFramePayload(
            codec: .hevc,
            frameSequenceNumber: 1,
            captureTimestampNanoseconds: 0,
            presentationTimestampMicroseconds: 0,
            isKeyframe: true,
            avccOrHvccData: Data(count: 2 * 1024 * 1024)
        )
        let sendReturned = expectation(description: "the stalled send returns instead of blocking forever")
        var sendError: Error?
        channel.send(.videoFrame(oversizedFrame)) { error in
            sendError = error
            sendReturned.fulfill()
        }

        let stallLimitSeconds = Double(PosixSocketTransportChannel.maximumSendStallNanoseconds) / 1_000_000_000
        wait(for: [sendReturned, disconnected], timeout: stallLimitSeconds + 5)
        XCTAssertNotNil(sendError)
    }

    func testPairingURIWithAndWithoutUSBParametersAndInvalidFormats() throws {
        let key = try PairingCrypto.generateRandomBytes(count: 32)

        // 1. Legacy URI without usb parameter remains parseable.
        let legacyCreds = try PairingCredentials(
            secretKey: key,
            host: "198.51.100.25",
            port: 47800,
            useTLS: true,
            serverName: "OfficeMac"
        )
        let legacyURI = legacyCreds.toPairingURIString()
        XCTAssertFalse(legacyURI.contains("usb="))
        let parsedLegacy = try PairingCredentials.parse(pairingString: legacyURI)
        XCTAssertEqual(parsedLegacy, legacyCreds)
        XCTAssertFalse(parsedLegacy.usbAvailable)
        XCTAssertEqual(parsedLegacy.usbPort, ProtocolConstants.defaultUSBDevicePort)

        // 2. USB-enabled URI with default usbPort emits usb=1 without redundant usb_port.
        let usbDefaultCreds = try PairingCredentials(
            secretKey: key,
            host: "127.0.0.1",
            port: 47800,
            useTLS: false,
            serverName: "StudioMac",
            usbAvailable: true,
            usbPort: ProtocolConstants.defaultUSBDevicePort
        )
        let usbDefaultURI = usbDefaultCreds.toPairingURIString()
        XCTAssertTrue(usbDefaultURI.contains("usb=1"))
        XCTAssertFalse(usbDefaultURI.contains("usb_port="))
        let parsedUSBDefault = try PairingCredentials.parse(pairingString: usbDefaultURI)
        XCTAssertEqual(parsedUSBDefault, usbDefaultCreds)
        XCTAssertTrue(parsedUSBDefault.usbAvailable)
        XCTAssertEqual(parsedUSBDefault.usbPort, ProtocolConstants.defaultUSBDevicePort)

        // 3. USB-enabled URI with custom usbPort round-trips both usb=1 and usb_port.
        let usbCustomCreds = try PairingCredentials(
            secretKey: key,
            host: "127.0.0.1",
            port: 47800,
            useTLS: false,
            serverName: "StudioMac",
            usbAvailable: true,
            usbPort: 48900
        )
        let usbCustomURI = usbCustomCreds.toPairingURIString()
        XCTAssertTrue(usbCustomURI.contains("usb=1"))
        XCTAssertTrue(usbCustomURI.contains("usb_port=48900"))
        let parsedUSBCustom = try PairingCredentials.parse(pairingString: usbCustomURI)
        XCTAssertEqual(parsedUSBCustom, usbCustomCreds)

        // 旧配对串前缀不再接受（开发阶段不做兼容）。
        XCTAssertThrowsError(
            try PairingCredentials.parse(pairingString: "pocket" + "screen://pair?host=127.0.0.1&port=47800&key=\(usbDefaultCreds.secretKeyHex)")
        )

        // 4. Bare hex key compatibility.
        let bareHexParsed = try PairingCredentials.parse(
            pairingString: usbDefaultCreds.secretKeyHex,
            fallbackHost: "100.64.1.2",
            fallbackPort: 47800,
            fallbackTLS: true
        )
        XCTAssertEqual(bareHexParsed.secretKey, key)
        XCTAssertEqual(bareHexParsed.host, "100.64.1.2")
        XCTAssertFalse(bareHexParsed.usbAvailable)

        // 5. Invalid pairing strings throw PairingSecurityError and format into Chinese hints.
        let invalidInputs = [
            "",
            "   ",
            "not-a-hex-key",
            "koala://wronghost?key=\(usbDefaultCreds.secretKeyHex)",
            "koala://pair?host=127.0.0.1&port=47800",
            "koala://pair?host=127.0.0.1&port=abc&key=\(usbDefaultCreds.secretKeyHex)",
            "koala://pair?host=127.0.0.1&port=47800&key=abcd",
            "koala://pair?host=127.0.0.1&port=47800&key=\(usbDefaultCreds.secretKeyHex)&usb=1&usb_port=99999"
        ]
        for bad in invalidInputs {
            XCTAssertThrowsError(try PairingCredentials.parse(pairingString: bad), "Expected failure for \(bad)") { error in
                let formatted = ConnectionErrorFormatter.format(error)
                XCTAssertTrue(formatted.contains("配对串格式错误"), "Unexpected error format for \(bad): \(formatted)")
            }
        }
    }

    func testLoopbackHostDetectionAndSimulatorVsDeviceRouting() throws {
        let loopbackHosts = [
            "127.0.0.1",
            "127.0.1.9",
            "::1",
            "[::1]",
            "::ffff:127.0.0.1",
            "localhost",
            "LOCALHOST.",
            "dev.localhost"
        ]
        for host in loopbackHosts {
            XCTAssertTrue(PairingCredentials.isLoopbackHost(host), "Expected loopback for \(host)")
        }

        let nonLoopbackHosts = [
            "",
            "198.51.100.10",
            "100.64.2.3",
            "203.0.113.5",
            "mac-studio.local",
            "fe80::1",
            "128.0.0.1"
        ]
        for host in nonLoopbackHosts {
            XCTAssertFalse(PairingCredentials.isLoopbackHost(host), "Expected non-loopback for \(host)")
        }

        let parsedIPv6Bracket = PairingCredentials.parseHostAndPort("[::1]:48000")
        XCTAssertEqual(parsedIPv6Bracket.host, "::1")
        XCTAssertEqual(parsedIPv6Bracket.port, 48000)

        let parsedIPv6Bare = PairingCredentials.parseHostAndPort("::1")
        XCTAssertEqual(parsedIPv6Bare.host, "::1")
        XCTAssertEqual(parsedIPv6Bare.port, ProtocolConstants.defaultServerPort)

        let parsedIPv4 = PairingCredentials.parseHostAndPort("198.51.100.8:47802")
        XCTAssertEqual(parsedIPv4.host, "198.51.100.8")
        XCTAssertEqual(parsedIPv4.port, 47802)

        let key = try PairingCrypto.generateRandomBytes(count: 32)
        let loopbackNoUSB = try PairingCredentials(secretKey: key, host: "127.0.0.1", port: 47800, useTLS: false, usbAvailable: false)
        let loopbackWithUSB = try PairingCredentials(secretKey: key, host: "::1", port: 47800, useTLS: false, usbAvailable: true, usbPort: 48123)
        let relay = try RelayConfiguration(url: "wss://relay.example.com/koala-relay")
        let loopbackWithUSBAndRelay = try PairingCredentials(
            secretKey: key,
            host: "127.0.0.1",
            port: 47800,
            useTLS: false,
            usbAvailable: true,
            usbPort: 48123,
            relayConfiguration: relay
        )
        let lanWithUSB = try PairingCredentials(secretKey: key, host: "198.51.100.50", port: 47800, useTLS: true, usbAvailable: true, usbPort: 48123)
        let lanNoUSB = try PairingCredentials(secretKey: key, host: "198.51.100.50", port: 47800, useTLS: true, usbAvailable: false)

        // Real device (isSimulator == false): loopback -> USB auto-listen; non-loopback (including LAN + usb=1) -> direct connect first.
        XCTAssertEqual(loopbackNoUSB.resolveConnectionAction(isSimulator: false), .listenUSB(port: ProtocolConstants.defaultUSBDevicePort))
        XCTAssertEqual(loopbackWithUSB.resolveConnectionAction(isSimulator: false), .listenUSB(port: 48123))
        XCTAssertEqual(loopbackWithUSBAndRelay.resolveConnectionAction(isSimulator: false), .listenUSB(port: 48123))
        XCTAssertEqual(lanWithUSB.resolveConnectionAction(isSimulator: false), .directConnect)
        XCTAssertEqual(lanNoUSB.resolveConnectionAction(isSimulator: false), .directConnect)

        // Simulator (isSimulator == true): preserves direct connect for loopback and non-loopback hosts.
        XCTAssertEqual(loopbackNoUSB.resolveConnectionAction(isSimulator: true), .directConnect)
        XCTAssertEqual(loopbackWithUSB.resolveConnectionAction(isSimulator: true), .directConnect)
        XCTAssertEqual(loopbackWithUSBAndRelay.resolveConnectionAction(isSimulator: true), .directConnect)
        XCTAssertEqual(lanWithUSB.resolveConnectionAction(isSimulator: true), .directConnect)
        XCTAssertEqual(lanNoUSB.resolveConnectionAction(isSimulator: true), .directConnect)
    }

    func testConnectionErrorFormatterChineseMapping() {
        let refused = ConnectionErrorFormatter.format(NWError.posix(.ECONNREFUSED))
        XCTAssertTrue(refused.contains("Mac 服务没运行或端口不对"), refused)

        let unreachable = ConnectionErrorFormatter.format(NWError.posix(.ENETUNREACH))
        XCTAssertTrue(unreachable.contains("不在同一网络，或者防火墙拦住了"), unreachable)

        let timedOut = ConnectionErrorFormatter.format(TransportError.connectionTimedOut)
        XCTAssertTrue(timedOut.contains("不在同一网络，或者防火墙拦住了"), timedOut)

        let tlsFail = ConnectionErrorFormatter.format(NWError.tls(-9806))
        XCTAssertTrue(tlsFail.contains("配对密钥不匹配，请重新扫码"), tlsFail)

        let authFail = ConnectionErrorFormatter.format(PairingSecurityError.authenticationFailed)
        XCTAssertTrue(authFail.contains("配对密钥不匹配，请重新扫码"), authFail)

        let rejected = ConnectionErrorFormatter.formatAuthenticationRejection(serverMessage: "HMAC 校验失败")
        XCTAssertTrue(rejected.contains("配对密钥不匹配，请重新扫码"), rejected)

        // EADDRINUSE detection and USB listener formatting (no "连接失败：" prefix, Chinese primary text).
        XCTAssertTrue(ConnectionErrorFormatter.isAddressInUse(NWError.posix(.EADDRINUSE)))
        XCTAssertTrue(ConnectionErrorFormatter.isAddressInUse(NSError(domain: NSPOSIXErrorDomain, code: Int(EADDRINUSE))))
        XCTAssertFalse(ConnectionErrorFormatter.isAddressInUse(NWError.posix(.ECONNREFUSED)))

        let listenerInUse = ConnectionErrorFormatter.formatUSBListenerError(NWError.posix(.EADDRINUSE), port: 47801)
        XCTAssertEqual(listenerInUse, "USB 端口 47801 被占用，请稍后重试或重启 App")
        XCTAssertFalse(listenerInUse.contains("连接失败："))

        let listenerPerm = ConnectionErrorFormatter.formatUSBListenerError(NWError.posix(.EACCES), port: 47801)
        XCTAssertFalse(listenerPerm.contains("连接失败："))
        XCTAssertTrue(listenerPerm.contains("47801"), listenerPerm)

        // "Mac 端结束了连接" is ONLY allowed when the channel both reached ready AND completed authentication.
        let closedBeforeReady = ConnectionErrorFormatter.format(
            TransportError.connectionClosed,
            hasReachedReady: false,
            wasAuthenticated: false
        )
        XCTAssertFalse(closedBeforeReady.contains("Mac 端结束了连接"), closedBeforeReady)
        XCTAssertTrue(closedBeforeReady.contains("不在同一网络，或者防火墙拦住了"), closedBeforeReady)

        let closedBeforeAuth = ConnectionErrorFormatter.format(
            TransportError.connectionClosed,
            hasReachedReady: true,
            wasAuthenticated: false
        )
        XCTAssertFalse(closedBeforeAuth.contains("Mac 端结束了连接"), closedBeforeAuth)

        let closedAfterAuth = ConnectionErrorFormatter.format(
            TransportError.connectionClosed,
            hasReachedReady: true,
            wasAuthenticated: true
        )
        XCTAssertEqual(closedAfterAuth, "连接已关闭：Mac 端结束了连接")

        let unknown = NSError(
            domain: "CustomTestDomain",
            code: 42,
            userInfo: [NSLocalizedDescriptionKey: "synthetic-kernel-fault-42"]
        )
        let unknownText = ConnectionErrorFormatter.format(unknown)
        XCTAssertTrue(unknownText.hasPrefix("连接失败：发生未知网络错误（"), unknownText)
        XCTAssertTrue(unknownText.contains("synthetic-kernel-fault-42"), unknownText)
    }

    func testMacStatusAndUnlockMessagesRoundTrip() throws {
        let status = MacStatusPayload(
            isScreenLocked: true,
            isAccessibilityTrusted: false,
            hasPostEventAccess: true
        )
        XCTAssertFalse(status.hasInputControlPermission)
        let decodedStatus = try ProtocolMessage.decodeSingleFrame(ProtocolMessage.macStatus(status).encodeFrame())
        XCTAssertEqual(decodedStatus, .macStatus(status))

        let unlockReq = UnlockMacRequestPayload(sealedBoxData: Data(repeating: 0xAB, count: 48))
        let decodedReq = try ProtocolMessage.decodeSingleFrame(ProtocolMessage.unlockMacRequest(unlockReq).encodeFrame())
        XCTAssertEqual(decodedReq, .unlockMacRequest(unlockReq))

        for unlockStatus in UnlockMacStatus.allCases {
            let response = UnlockMacResponsePayload(status: unlockStatus, message: "状态-\(unlockStatus.logLabel)")
            let decodedResp = try ProtocolMessage.decodeSingleFrame(
                ProtocolMessage.unlockMacResponse(response).encodeFrame()
            )
            XCTAssertEqual(decodedResp, .unlockMacResponse(response))
        }
    }

    func testUnlockPasswordSessionKeyEncryptionTamperAndNonceMismatch() throws {
        let masterSecret = try PairingCrypto.generateRandomBytes(count: 32)
        let serverNonce = try PairingCrypto.generateRandomBytes(count: 32)
        let clientNonce = try PairingCrypto.generateRandomBytes(count: 32)
        let password = "Koala!@#2026_Az"

        // 1. Round-trip encryption/decryption using HKDF-SHA256 session key + AES-GCM + message-type AAD
        let sealed = try PairingCrypto.encryptUnlockPassword(
            password,
            masterSecret: masterSecret,
            serverNonce: serverNonce,
            clientNonce: clientNonce
        )
        var decryptedBytes = try PairingCrypto.decryptUnlockPasswordBytes(
            sealed,
            masterSecret: masterSecret,
            serverNonce: serverNonce,
            clientNonce: clientNonce
        )
        XCTAssertEqual(String(decoding: decryptedBytes, as: UTF8.self), password)
        SecureZeroing.wipe(&decryptedBytes)
        XCTAssertTrue(decryptedBytes.isEmpty)

        // 2. Tamper detection: flipping a bit in nonce, ciphertext, or authentication tag must fail
        for tamperIndex in [0, 12, sealed.count - 1] {
            var tampered = sealed
            tampered[tamperIndex] ^= 0x01
            XCTAssertThrowsError(
                try PairingCrypto.decryptUnlockPasswordBytes(
                    tampered,
                    masterSecret: masterSecret,
                    serverNonce: serverNonce,
                    clientNonce: clientNonce
                )
            )
        }

        // 3. AAD mismatch (different message type) must fail
        XCTAssertThrowsError(
            try PairingCrypto.decryptUnlockPasswordBytes(
                sealed,
                masterSecret: masterSecret,
                serverNonce: serverNonce,
                clientNonce: clientNonce,
                messageType: .clipboardText
            )
        )

        // 4. Different serverNonce, clientNonce, swapped nonces, or different masterSecret must fail
        var otherServerNonce = serverNonce
        otherServerNonce[0] ^= 0xFF
        XCTAssertThrowsError(
            try PairingCrypto.decryptUnlockPasswordBytes(
                sealed,
                masterSecret: masterSecret,
                serverNonce: otherServerNonce,
                clientNonce: clientNonce
            )
        )

        var otherClientNonce = clientNonce
        otherClientNonce[0] ^= 0xFF
        XCTAssertThrowsError(
            try PairingCrypto.decryptUnlockPasswordBytes(
                sealed,
                masterSecret: masterSecret,
                serverNonce: serverNonce,
                clientNonce: otherClientNonce
            )
        )

        XCTAssertThrowsError(
            try PairingCrypto.decryptUnlockPasswordBytes(
                sealed,
                masterSecret: masterSecret,
                serverNonce: clientNonce,
                clientNonce: serverNonce
            )
        )

        let otherSecret = try PairingCrypto.generateRandomBytes(count: 32)
        XCTAssertThrowsError(
            try PairingCrypto.decryptUnlockPasswordBytes(
                sealed,
                masterSecret: otherSecret,
                serverNonce: serverNonce,
                clientNonce: clientNonce
            )
        )

        // 5. ServerSessionSecurityGate retains both nonces after handshake and unlocks with them
        let gate = ServerSessionSecurityGate(masterSecret: masterSecret)
        XCTAssertNil(gate.authenticatedNonces)
        let hello = HelloPayload(
            deviceModel: "iPhone17,2",
            screenWidthPoints: 440,
            screenHeightPoints: 956,
            screenScale: 3.0,
            safeAreaInsets: SafeAreaInsetsPayload(top: 62, bottom: 34, left: 0, right: 0),
            viewport: ViewportConfigurationPayload(
                availableWidthPoints: 440,
                availableHeightPoints: 894,
                screenScale: 3.0,
                orientation: .portrait,
                displaySizeTier: .largeText,
                preferredRefreshRate: 120.0
            ),
            qualityPreset: .automatic,
            supportsHEVC: true
        )
        guard case .sendChallenge(let challenge) = try gate.processIncomingMessage(.hello(hello)) else {
            return XCTFail("Expected challenge")
        }
        let cNonce = try PairingCrypto.generateRandomBytes(count: 32)
        let response = try PairingCrypto.makeClientAuthenticationResponse(
            masterSecret: masterSecret,
            protocolVersion: hello.protocolVersion,
            serverNonce: challenge.serverNonce,
            clientNonce: cNonce
        )
        guard case .authenticationSucceeded = try gate.processIncomingMessage(response) else {
            return XCTFail("Expected auth success")
        }

        let retained = try XCTUnwrap(gate.authenticatedNonces)
        XCTAssertEqual(retained.serverNonce, challenge.serverNonce)
        XCTAssertEqual(retained.clientNonce, cNonce)

        let sessionSealed = try PairingCrypto.encryptUnlockPassword(
            password,
            masterSecret: masterSecret,
            serverNonce: retained.serverNonce,
            clientNonce: retained.clientNonce
        )
        var sessionDecrypted = try PairingCrypto.decryptUnlockPasswordBytes(
            sessionSealed,
            masterSecret: masterSecret,
            serverNonce: retained.serverNonce,
            clientNonce: retained.clientNonce
        )
        XCTAssertEqual(String(decoding: sessionDecrypted, as: UTF8.self), password)
        SecureZeroing.wipe(&sessionDecrypted)
    }

    func testRelayRoomIdentifierDerivationMatchesFixedVectors() throws {
        let vector1Key = Data((0..<32).map { UInt8($0) })
        XCTAssertEqual(vector1Key.count, 32, "固定向量 1 密钥长度必须为 32 字节")
        let room1 = try PairingCrypto.deriveRelayRoomIdentifier(from: vector1Key)
        XCTAssertEqual(room1, "45f868456971c8cbdcd75ceea5701c48035047e08e52c489ea9e3875d925d323")
        XCTAssertEqual(room1.count, 64)
        XCTAssertEqual(PairingCrypto.redactedRelayRoomPrefix(room1), "45f86845")

        let vector2Key = Data(repeating: 0xAB, count: 16)
        let room2 = try PairingCrypto.deriveRelayRoomIdentifier(from: vector2Key)
        XCTAssertEqual(room2, "bcaf729c9072c0240b76cf07ca8fb06ef513a705a16b4f4950fb9a274b125028")
        XCTAssertEqual(room2.count, 64)
        XCTAssertEqual(PairingCrypto.redactedRelayRoomPrefix(room2), "bcaf729c")

        XCTAssertThrowsError(try PairingCrypto.deriveRelayRoomIdentifier(from: Data(repeating: 0x01, count: 15)))
    }

    /// 用独立的 HKDF-SHA256/HMAC 实现（CryptoKit，不复用 PairingCrypto 的任何常量）按
    /// Koala 开头的派生字符串重新计算各握手/解锁输出，防止常量被误改或两端不一致。
    /// 期望值由独立脚本（Python hmac/hashlib）计算：
    /// masterSecret = 00..1f，serverNonce = 11×32，clientNonce = 22×32。
    private static func independentHKDFSHA256(ikm: Data, salt: Data, info: Data, length: Int) -> Data {
        let effectiveSalt = salt.isEmpty ? Data(repeating: 0, count: 32) : salt
        let prk = Data(HMAC<SHA256>.authenticationCode(for: ikm, using: SymmetricKey(data: effectiveSalt)))
        let prkKey = SymmetricKey(data: prk)
        var okm = Data()
        var previous = Data()
        var counter: UInt8 = 1
        while okm.count < length {
            var input = Data()
            input.append(previous)
            input.append(info)
            input.append(counter)
            let block = Data(HMAC<SHA256>.authenticationCode(for: input, using: prkKey))
            okm.append(block)
            previous = block
            counter &+= 1
        }
        return okm.prefix(length)
    }

    private static func independentHMACSHA256(key: Data, message: Data) -> Data {
        Data(HMAC<SHA256>.authenticationCode(for: message, using: SymmetricKey(data: key)))
    }

    private static func hex(_ data: Data) -> String {
        data.map { String(format: "%02x", $0) }.joined()
    }

    func testKoalaDerivationStringsMatchIndependentlyComputedVectors() throws {
        let masterSecret = Data(0..<32)
        let serverNonce = Data(repeating: 0x11, count: 32)
        let clientNonce = Data(repeating: 0x22, count: 32)

        // 握手与派生的固定字符串（新值）。
        XCTAssertEqual(PairingCredentials.pskIdentity, "Koala-v1")
        XCTAssertEqual(PairingCrypto.unlockKeyDerivationInfo, Data("koala-unlock-v1".utf8))
        XCTAssertEqual(PairingCrypto.keyHintDerivationInfo, Data("Koala-KeyHint-v1".utf8))
        XCTAssertEqual(PairingCrypto.savedHostIdentifierInfo, Data("Koala-HostID-v1".utf8))
        XCTAssertEqual(PairingCrypto.relayRoomSalt, Data("koala-relay-room-v1".utf8))
        XCTAssertEqual(PairingCrypto.relayRoomInfo, Data("room".utf8))

        // 认证密钥 HKDF info = "Koala-HMAC-Auth-v1"。
        let expectedAuthKey = Self.independentHKDFSHA256(
            ikm: masterSecret, salt: Data(), info: Data("Koala-HMAC-Auth-v1".utf8), length: 32
        )
        XCTAssertEqual(Self.hex(expectedAuthKey), "11c103a67f8a4dbfa785c5631aeda3f37a7ea6c118a60051b634dc52043fc856")
        let authKey = try PairingCrypto.deriveAuthenticationKey(from: masterSecret)
        XCTAssertEqual(Self.hex(authKey.withUnsafeBytes { Data($0) }), Self.hex(expectedAuthKey))

        // 客户端/服务端 HMAC transcript 前缀。
        let expectedClientHMAC = Self.independentHMACSHA256(
            key: expectedAuthKey,
            message: Data("Koala-Client-HMAC-v1:".utf8) + serverNonce + clientNonce
        )
        XCTAssertEqual(Self.hex(expectedClientHMAC), "9fa45279d0cc59fe6f085851cdfda5368da627196ef2970212bc2aa7d6fa0a9d")
        XCTAssertEqual(
            Self.hex(try PairingCrypto.computeClientHMAC(masterSecret: masterSecret, serverNonce: serverNonce, clientNonce: clientNonce)),
            Self.hex(expectedClientHMAC)
        )
        let expectedServerHMAC = Self.independentHMACSHA256(
            key: expectedAuthKey,
            message: Data("Koala-Server-HMAC-v1:".utf8) + serverNonce + clientNonce
        )
        XCTAssertEqual(Self.hex(expectedServerHMAC), "7f5a602e29146f2a1f9d89b5b1e58b941b28c77356f33e6d0bf4d53e7201b8d2")
        XCTAssertEqual(
            Self.hex(try PairingCrypto.computeServerHMAC(masterSecret: masterSecret, serverNonce: serverNonce, clientNonce: clientNonce)),
            Self.hex(expectedServerHMAC)
        )

        // TLS-PSK HKDF info = "Koala-TLS-PSK-v1"。
        let expectedPSK = Self.independentHKDFSHA256(
            ikm: masterSecret, salt: Data(), info: Data("Koala-TLS-PSK-v1".utf8), length: 32
        )
        XCTAssertEqual(Self.hex(expectedPSK), "035f2cbbc8f013e902c3573149dd74e5421cf1f9992d7a9ea2f881ff552bb3d8")
        XCTAssertEqual(Self.hex(try PairingCrypto.deriveTLSPreSharedKey(from: masterSecret)), Self.hex(expectedPSK))

        // 解锁会话密钥 HKDF info = "koala-unlock-v1"，salt = serverNonce || clientNonce。
        let expectedUnlockKey = Self.independentHKDFSHA256(
            ikm: masterSecret, salt: serverNonce + clientNonce, info: Data("koala-unlock-v1".utf8), length: 32
        )
        XCTAssertEqual(Self.hex(expectedUnlockKey), "0f3169046f8a351c7a10bb68a110d50a48037b95bb58d04a1783bc6d9e96215e")
        let unlockKey = try PairingCrypto.deriveUnlockSessionKey(
            masterSecret: masterSecret, serverNonce: serverNonce, clientNonce: clientNonce
        )
        XCTAssertEqual(Self.hex(unlockKey.withUnsafeBytes { Data($0) }), Self.hex(expectedUnlockKey))
        var expectedUnlockAAD = Data("koala-unlock-v1:".utf8)
        expectedUnlockAAD.append(ProtocolMessageType.unlockMacRequest.rawValue)
        XCTAssertEqual(PairingCrypto.unlockAuthenticatedData(), expectedUnlockAAD)

        // keyHint：HKDF info "Koala-KeyHint-v1" 后用 "Koala-KeyHint-v1:" || serverNonce 做 HMAC，取前 8 字节。
        let hintKey = Self.independentHKDFSHA256(
            ikm: masterSecret, salt: Data(), info: Data("Koala-KeyHint-v1".utf8), length: 32
        )
        let expectedHint = Self.independentHMACSHA256(
            key: hintKey, message: Data("Koala-KeyHint-v1:".utf8) + serverNonce
        ).prefix(8)
        XCTAssertEqual(Self.hex(Data(expectedHint)), "016f7ebbde2d3039")
        XCTAssertEqual(
            Self.hex(try PairingCrypto.computeKeyHint(masterSecret: masterSecret, serverNonce: serverNonce)),
            Self.hex(Data(expectedHint))
        )

        // 回环保存记录标识：HKDF info "Koala-HostID-v1" 后用固定串 "Koala-HostID-v1:" 做 HMAC，取前 8 字节。
        let hostIDKey = Self.independentHKDFSHA256(
            ikm: masterSecret, salt: Data(), info: Data("Koala-HostID-v1".utf8), length: 32
        )
        let expectedHostID = Self.independentHMACSHA256(
            key: hostIDKey, message: Data("Koala-HostID-v1:".utf8)
        ).prefix(8)
        XCTAssertEqual(Self.hex(Data(expectedHostID)), "294f8f1b596a9e60")
        let savedID = PairingCrypto.savedHostIdentifier(for: "127.0.0.1", port: 47800, masterSecret: masterSecret)
        XCTAssertEqual(savedID, "loopback-\(Self.hex(Data(expectedHostID)))")
    }

    func testRelayConfigurationPairingURIAndLegacyCredentialsCompatibility() throws {
        let key = try PairingCrypto.generateRandomBytes(count: 32)
        let sampleToken = "demo-token+with/special=chars&v1"
        let relayConfig = try RelayConfiguration(
            url: "wss://relay.example.com/koala-relay/",
            token: sampleToken
        )
        XCTAssertEqual(relayConfig.url, "wss://relay.example.com/koala-relay")
        XCTAssertEqual(relayConfig.hostName, "relay.example.com")
        XCTAssertFalse(String(describing: relayConfig).contains(sampleToken))
        XCTAssertFalse(String(reflecting: relayConfig).contains(sampleToken))

        let roomID = try PairingCrypto.deriveRelayRoomIdentifier(from: key)
        let macURL = try relayConfig.endpointURL(role: .mac, roomIdentifier: roomID)
        let phoneURL = try relayConfig.endpointURL(role: .phone, roomIdentifier: roomID)
        XCTAssertEqual(macURL.absoluteString, "wss://relay.example.com/koala-relay/v1/mac?room=\(roomID)")
        XCTAssertEqual(phoneURL.absoluteString, "wss://relay.example.com/koala-relay/v1/phone?room=\(roomID)")

        // 1. Pairing URI round-trip with URL-encoded relay & relay_token
        let credentialsWithRelay = try PairingCredentials(
            secretKey: key,
            host: "198.51.100.30",
            port: 47800,
            useTLS: true,
            serverName: "StudioMac",
            usbAvailable: true,
            usbPort: 47801,
            relayConfiguration: relayConfig
        )
        XCTAssertFalse(String(describing: credentialsWithRelay).contains(sampleToken))
        let uri = credentialsWithRelay.toPairingURIString()
        XCTAssertTrue(uri.contains("relay="), uri)
        XCTAssertTrue(uri.contains("relay_token="), uri)
        XCTAssertTrue(uri.contains("%26v1"), "特殊字符 & 应在 URI 查询参数中被编码: \(uri)")
        let parsedWithRelay = try PairingCredentials.parse(pairingString: uri)
        XCTAssertEqual(parsedWithRelay, credentialsWithRelay)
        XCTAssertEqual(parsedWithRelay.relayConfiguration?.url, "wss://relay.example.com/koala-relay")
        XCTAssertEqual(parsedWithRelay.relayConfiguration?.token, sampleToken)

        // Fully percent-encoded relay URL & relay_token from external tools must also decode identically
        let fullyEncodedURI = "koala://pair?v=2&host=198.51.100.30&port=47800&tls=1&key=\(credentialsWithRelay.secretKeyHex)&name=StudioMac&usb=1&relay=wss%3A%2F%2Frelay.example.com%2Fkoala-relay&relay_token=demo-token%2Bwith%2Fspecial%3Dchars%26v1"
        let parsedFullyEncoded = try PairingCredentials.parse(pairingString: fullyEncodedURI)
        XCTAssertEqual(parsedFullyEncoded, credentialsWithRelay)

        // 2. Pairing URI with relay URL only (no token)
        let tokenlessRelay = try RelayConfiguration(url: "wss://relay.example.com/koala-relay", token: nil)
        let tokenlessCreds = try PairingCredentials(
            secretKey: key,
            host: "127.0.0.1",
            port: 47800,
            useTLS: false,
            serverName: "USBRelayMac",
            usbAvailable: true,
            relayConfiguration: tokenlessRelay
        )
        let tokenlessURI = tokenlessCreds.toPairingURIString()
        XCTAssertFalse(tokenlessURI.contains("relay_token="))
        let parsedTokenless = try PairingCredentials.parse(pairingString: tokenlessURI)
        XCTAssertEqual(parsedTokenless, tokenlessCreds)
        XCTAssertEqual(parsedTokenless.resolveConnectionAction(isSimulator: false), .listenUSB(port: 47801))

        // 3. Legacy v1 pairing string without relay parameters continues to parse cleanly
        let legacyURI = "koala://pair?v=1&host=198.51.100.30&port=47800&tls=1&key=\(credentialsWithRelay.secretKeyHex)&name=LegacyMac"
        let parsedLegacy = try PairingCredentials.parse(pairingString: legacyURI)
        XCTAssertNil(parsedLegacy.relayConfiguration)
        XCTAssertEqual(parsedLegacy.host, "198.51.100.30")
        XCTAssertEqual(parsedLegacy.serverName, "LegacyMac")

        // 4. Legacy JSON-encoded PairingCredentials (without relayConfiguration field) decodes cleanly via decodeIfPresent
        let legacyJSONObject: [String: Any] = [
            "secretKey": key.base64EncodedString(),
            "host": "198.51.100.88",
            "port": 47800,
            "useTLS": true,
            "serverName": "PersistedLegacyMac"
        ]
        let legacyJSONData = try JSONSerialization.data(withJSONObject: legacyJSONObject)
        let decodedLegacyCreds = try JSONDecoder().decode(PairingCredentials.self, from: legacyJSONData)
        XCTAssertEqual(decodedLegacyCreds.secretKey, key)
        XCTAssertEqual(decodedLegacyCreds.host, "198.51.100.88")
        XCTAssertNil(decodedLegacyCreds.relayConfiguration)
    }

    func testRelayConfigurationMessageCodecAndProtocolVersionCompatibility() throws {
        XCTAssertEqual(ProtocolConstants.protocolVersion, 11)
        XCTAssertEqual(ProtocolConstants.sessionTakeoverMinimumProtocolVersion, 11)
        XCTAssertEqual(ProtocolConstants.systemAuthorizationPromptMinimumProtocolVersion, 10)
        XCTAssertEqual(ProtocolConstants.reasonCodeMinimumProtocolVersion, 9)
        XCTAssertEqual(ProtocolConstants.sessionEndingMinimumProtocolVersion, 3)
        XCTAssertEqual(ProtocolConstants.atomicClipboardPasteMinimumProtocolVersion, 4)
        XCTAssertEqual(ProtocolConstants.audioMinimumProtocolVersion, 5)
        XCTAssertEqual(ProtocolConstants.fileTransferMinimumProtocolVersion, 6)
        XCTAssertEqual(ProtocolConstants.displaySourceMinimumProtocolVersion, 7)
        XCTAssertEqual(ProtocolConstants.minimumSupportedProtocolVersion, 1)

        let withToken = ProtocolMessage.relayConfiguration(
            RelayConfigurationPayload(url: "wss://relay.example.com/koala-relay", token: "example-token-01")
        )
        let withoutToken = ProtocolMessage.relayConfiguration(
            RelayConfigurationPayload(url: "wss://relay.example.com/koala-relay", token: nil)
        )
        XCTAssertFalse(String(describing: withToken).contains("example-token-01"))

        for msg in [withToken, withoutToken] {
            let encoded = msg.encodeFrame()
            let decoded = try ProtocolMessage.decodeSingleFrame(encoded)
            XCTAssertEqual(decoded, msg)
        }

        // ServerSessionSecurityGate accepts every older phone and the new protocol 7 response.
        let secret = try PairingCrypto.generateRandomBytes(count: 32)
        for clientVersion: UInt16 in [1, 2, 3, 4, 5, 6, 7, 8] {
            let gate = ServerSessionSecurityGate(masterSecret: secret)
            let hello = HelloPayload(
                protocolVersion: clientVersion,
                deviceModel: "iPhone",
                screenWidthPoints: 440,
                screenHeightPoints: 956,
                screenScale: 3.0,
                safeAreaInsets: SafeAreaInsetsPayload(top: 0, bottom: 0)
            )
            guard case .sendChallenge(let challenge) = try gate.processIncomingMessage(.hello(hello)) else {
                return XCTFail("Expected challenge for clientVersion=\(clientVersion)")
            }
            let clientNonce = try PairingCrypto.generateRandomBytes(count: 32)
            let response = try PairingCrypto.makeClientAuthenticationResponse(
                masterSecret: secret,
                protocolVersion: clientVersion,
                serverNonce: challenge.serverNonce,
                clientNonce: clientNonce
            )
            guard case .authenticationSucceeded(_, let acceptedHello) = try gate.processIncomingMessage(response) else {
                return XCTFail("Expected auth success for clientVersion=\(clientVersion)")
            }
            XCTAssertEqual(acceptedHello.protocolVersion, clientVersion)
        }

        // Unsupported protocolVersion (0 or 99) is rejected
        for invalidVersion: UInt16 in [0, 99] {
            let gate = ServerSessionSecurityGate(masterSecret: secret)
            let badHello = HelloPayload(
                protocolVersion: invalidVersion,
                deviceModel: "iPhone",
                screenWidthPoints: 440,
                screenHeightPoints: 956,
                screenScale: 3.0,
                safeAreaInsets: SafeAreaInsetsPayload(top: 0, bottom: 0)
            )
            XCTAssertThrowsError(try gate.processIncomingMessage(.hello(badHello))) { error in
                XCTAssertEqual(
                    error as? PairingSecurityError,
                    .protocolVersionMismatch(clientVersion: invalidVersion, serverVersion: ProtocolConstants.protocolVersion)
                )
            }
        }
    }

    func testClipboardTextAndAtomicPasteRoundTripByteExact100Times() throws {
        let flag = "🇨🇳"
        let nearLimitText = String(
            repeating: "a",
            count: ProtocolConstants.maximumClipboardTextByteCount - flag.utf8.count
        ) + flag
        let samples = [
            "中文剪贴板，来回保持一致",
            "家庭 👨‍👩‍👧‍👦 ZWJ",
            "肤色 👍🏽 👋🏿",
            "国旗 🇨🇳 🇸🇬 🇯🇵",
            "第一行\n第二行\r\n第三行\n",
            "制表符\tA\tB  首尾空白 \n",
            nearLimitText
        ]
        XCTAssertEqual(nearLimitText.utf8.count, ProtocolConstants.maximumClipboardTextByteCount)

        for (sampleIndex, text) in samples.enumerated() {
            for iteration in 0..<100 {
                let sequence = UInt64(sampleIndex * 100 + iteration + 1)
                let messages: [ProtocolMessage] = [
                    .clipboardText(ClipboardTextPayload(text: text, changeCount: sequence)),
                    .clipboardPasteRequest(ClipboardPasteRequestPayload(text: text, sequenceNumber: sequence)),
                    .clipboardPasteResult(ClipboardPasteResultPayload(
                        sequenceNumber: sequence,
                        succeeded: iteration % 2 == 0,
                        message: iteration % 2 == 0 ? "" : "Mac 剪贴板写入失败，未粘贴"
                    ))
                ]
                for message in messages {
                    let decoded = try ProtocolMessage.decodeSingleFrame(message.encodeFrame())
                    XCTAssertEqual(decoded, message)
                }
                guard case .clipboardText(let clipboard) = try ProtocolMessage.decodeSingleFrame(
                    messages[0].encodeFrame()
                ), case .clipboardPasteRequest(let request) = try ProtocolMessage.decodeSingleFrame(
                    messages[1].encodeFrame()
                ) else {
                    return XCTFail("预期剪贴板消息")
                }
                XCTAssertEqual(Data(clipboard.text.utf8), Data(text.utf8))
                XCTAssertEqual(Data(request.text.utf8), Data(text.utf8))
            }
        }

        let oversized = String(
            repeating: "x",
            count: ProtocolConstants.maximumClipboardTextByteCount + 1
        )
        let oversizedRequest = ProtocolMessage.clipboardPasteRequest(
            ClipboardPasteRequestPayload(text: oversized, sequenceNumber: 1)
        )
        XCTAssertThrowsError(try ProtocolMessage.decodeSingleFrame(oversizedRequest.encodeFrame()))
    }

    func testRelayErrorCloseCodesAndHTTPStatusChineseMapping() {
        let code4404 = try? XCTUnwrap(RelayConnectionError.fromWebSocketCloseCode(4404))
        XCTAssertEqual(code4404, .macOffline)
        XCTAssertEqual(ConnectionErrorFormatter.format(RelayConnectionError.macOffline), "Mac 不在线：中继上没有这台 Mac")

        let http401 = RelayConnectionError.fromHTTPStatusCode(401)
        XCTAssertEqual(http401, .unauthorizedToken)
        XCTAssertEqual(ConnectionErrorFormatter.format(http401), "中继令牌错误")

        let unreachable = RelayConnectionError.unreachable("连接超时")
        XCTAssertEqual(ConnectionErrorFormatter.format(unreachable), "连不上中继服务器")

        let code4429 = RelayConnectionError.fromWebSocketCloseCode(4429)
        XCTAssertEqual(code4429, .roomLimitExceeded)
        XCTAssertTrue(ConnectionErrorFormatter.format(RelayConnectionError.roomLimitExceeded).contains("上限"))

        let code4413 = RelayConnectionError.fromWebSocketCloseCode(4413)
        XCTAssertEqual(code4413, .payloadOrBacklogTooLarge)
        XCTAssertTrue(ConnectionErrorFormatter.format(RelayConnectionError.payloadOrBacklogTooLarge).contains("上限"))

        let http400 = RelayConnectionError.fromHTTPStatusCode(400)
        XCTAssertEqual(http400, .invalidRoomIdentifier)
        XCTAssertTrue(ConnectionErrorFormatter.format(http400).contains("房间号"))

        let code1008 = RelayConnectionError.fromWebSocketCloseCode(1008)
        XCTAssertEqual(code1008, .dataBeforePaired)
        XCTAssertTrue(ConnectionErrorFormatter.format(RelayConnectionError.dataBeforePaired).contains("1008"))
        XCTAssertTrue(RelayConnectionError.macOffline.requiresReconnectBackoff)
        XCTAssertTrue(RelayConnectionError.roomLimitExceeded.requiresReconnectBackoff)
        XCTAssertFalse(RelayConnectionError.unreachable(nil).requiresReconnectBackoff)
    }

    func testPrePairedBufferingHoldsClientHelloUntilPairedAndCapsPrePairedMemory() {
        final class ScriptedLocalStream: RelayByteStreamConnection, @unchecked Sendable {
            private let lock = NSLock()
            private var source: Data
            private var offset = 0

            init(source: Data) {
                self.source = source
            }

            var bytesReadSoFar: Int {
                lock.lock()
                defer { lock.unlock() }
                return offset
            }

            func receiveChunk(maximumLength: Int, completion: @escaping @Sendable (Result<Data?, Error>) -> Void) {
                lock.lock()
                guard offset < source.count else {
                    lock.unlock()
                    return
                }
                let take = min(maximumLength, min(4096, source.count - offset))
                let slice = Data(source[offset..<(offset + take)])
                offset += take
                lock.unlock()
                completion(.success(slice))
            }

            func sendChunk(_ data: Data, completion: @escaping @Sendable (Error?) -> Void) {
                completion(nil)
            }

            func close() {}
        }

        final class RecordingWebSocket: RelayWebSocketConnection, @unchecked Sendable {
            private let lock = NSLock()
            private(set) var sentBinary = Data()
            var onBytesUpdated: (@Sendable (Int) -> Void)?

            func receiveMessage(completion: @escaping @Sendable (Result<RelayWebSocketMessage, Error>) -> Void) {
                // Keep open without sending inbound frames.
            }

            func sendBinary(_ data: Data, completion: @escaping @Sendable (Error?) -> Void) {
                lock.lock()
                sentBinary.append(data)
                let count = sentBinary.count
                let hook = onBytesUpdated
                lock.unlock()
                completion(nil)
                hook?(count)
            }

            func sendPing(completion: @escaping @Sendable (Error?) -> Void) {
                completion(nil)
            }

            func close() {}
        }

        let totalPayload = Data((0..<(40 * 1024)).map { UInt8($0 & 0xFF) })
        let localStream = ScriptedLocalStream(source: totalPayload)
        let webSocket = RecordingWebSocket()
        let prePairedCap = 16 * 1024
        let buffer = PrePairedBufferingByteStream(
            underlying: localStream,
            maximumPrePairedBytes: prePairedCap
        )
        buffer.startPrePairedBuffering()

        let capReached = expectation(description: "配对前暂存达到上限后停止继续从本机套接字读取")
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.1) {
            capReached.fulfill()
        }
        wait(for: [capReached], timeout: 2.0)

        XCTAssertEqual(buffer.bufferedByteCountSnapshot(), prePairedCap)
        XCTAssertEqual(localStream.bytesReadSoFar, prePairedCap)
        XCTAssertEqual(webSocket.sentBinary.count, 0, "收到 paired 之前绝不能向 WebSocket 发送任何二进制消息")

        let allForwarded = expectation(description: "收到 paired 启动转发器后按序发出全部暂存与后续字节")
        webSocket.onBytesUpdated = { total in
            if total == totalPayload.count {
                allForwarded.fulfill()
            }
        }
        let pump = RelayBidirectionalPump(tcpConnection: buffer, webSocketConnection: webSocket)
        pump.start()
        wait(for: [allForwarded], timeout: 3.0)
        XCTAssertEqual(webSocket.sentBinary, totalPayload)
        pump.stop()
    }

    func testRelayBidirectionalPumpEnforcesBackpressureInFlightCapWhenWebSocketIsSlow() {
        final class ControlledMockTCPStream: RelayByteStreamConnection, @unchecked Sendable {
            private let lock = NSLock()
            private var outboundSource = Data()
            private var readOffset = 0
            private(set) var totalBytesReadFromTCP = 0
            private(set) var receivedFromWebSocket = Data()
            private var pendingTCPWriteCompletions: [() -> Void] = []
            var holdTCPWrites = false
            private(set) var isClosed = false

            init(totalSourceBytes: Int) {
                var pattern = [UInt8](repeating: 0, count: totalSourceBytes)
                for idx in 0..<totalSourceBytes {
                    pattern[idx] = UInt8(idx & 0xFF)
                }
                self.outboundSource = Data(pattern)
            }

            var sourceData: Data { outboundSource }

            func receiveChunk(maximumLength: Int, completion: @escaping @Sendable (Result<Data?, Error>) -> Void) {
                lock.lock()
                if isClosed {
                    lock.unlock()
                    completion(.failure(TransportError.connectionClosed))
                    return
                }
                guard readOffset < outboundSource.count else {
                    lock.unlock()
                    // Hold EOF until test finishes verifying drain.
                    return
                }
                let end = min(outboundSource.count, readOffset + maximumLength)
                let slice = Data(outboundSource[readOffset..<end])
                readOffset = end
                totalBytesReadFromTCP += slice.count
                lock.unlock()
                completion(.success(slice))
            }

            func sendChunk(_ data: Data, completion: @escaping @Sendable (Error?) -> Void) {
                lock.lock()
                receivedFromWebSocket.append(data)
                if holdTCPWrites {
                    pendingTCPWriteCompletions.append { completion(nil) }
                    lock.unlock()
                } else {
                    lock.unlock()
                    completion(nil)
                }
            }

            func releaseNextTCPWrite() -> Bool {
                lock.lock()
                guard !pendingTCPWriteCompletions.isEmpty else {
                    lock.unlock()
                    return false
                }
                let next = pendingTCPWriteCompletions.removeFirst()
                lock.unlock()
                next()
                return true
            }

            func close() {
                lock.lock()
                isClosed = true
                lock.unlock()
            }
        }

        final class SlowMockWebSocket: RelayWebSocketConnection, @unchecked Sendable {
            private let lock = NSLock()
            private(set) var forwardedData = Data()
            private var heldSendCompletions: [(@Sendable (Error?) -> Void)] = []
            private var queuedInboundMessages: [RelayWebSocketMessage] = []
            private var waitingReceive: (@Sendable (Result<RelayWebSocketMessage, Error>) -> Void)?
            private(set) var receiveCallCount = 0
            var holdSends = true

            func enqueueInbound(_ message: RelayWebSocketMessage) {
                lock.lock()
                if let waiter = waitingReceive {
                    waitingReceive = nil
                    lock.unlock()
                    waiter(.success(message))
                } else {
                    queuedInboundMessages.append(message)
                    lock.unlock()
                }
            }

            func receiveMessage(completion: @escaping @Sendable (Result<RelayWebSocketMessage, Error>) -> Void) {
                lock.lock()
                receiveCallCount += 1
                if !queuedInboundMessages.isEmpty {
                    let msg = queuedInboundMessages.removeFirst()
                    lock.unlock()
                    completion(.success(msg))
                } else {
                    waitingReceive = completion
                    lock.unlock()
                }
            }

            func sendBinary(_ data: Data, completion: @escaping @Sendable (Error?) -> Void) {
                lock.lock()
                forwardedData.append(data)
                if holdSends {
                    heldSendCompletions.append(completion)
                    lock.unlock()
                } else {
                    lock.unlock()
                    completion(nil)
                }
            }

            var pendingSendCount: Int {
                lock.lock()
                defer { lock.unlock() }
                return heldSendCompletions.count
            }

            func completeAllAndDisableHold() {
                lock.lock()
                holdSends = false
                let pending = heldSendCompletions
                heldSendCompletions.removeAll()
                lock.unlock()
                for cb in pending {
                    cb(nil)
                }
            }

            func sendPing(completion: @escaping @Sendable (Error?) -> Void) {
                completion(nil)
            }

            func close() {}
        }

        let totalBytes = 1024 * 1024 // 1 MiB ready immediately on local TCP
        let capBytes = 256 * 1024    // 256 KiB in-flight cap
        let tcp = ControlledMockTCPStream(totalSourceBytes: totalBytes)
        tcp.holdTCPWrites = true
        let slowWS = SlowMockWebSocket()
        slowWS.enqueueInbound(.text(#"{"type":"noop","v":1}"#))
        slowWS.enqueueInbound(.binary(Data(repeating: 0x41, count: 32 * 1024)))
        slowWS.enqueueInbound(.binary(Data(repeating: 0x42, count: 32 * 1024)))

        let pump = RelayBidirectionalPump(
            tcpConnection: tcp,
            webSocketConnection: slowWS,
            maximumInFlightBytes: capBytes,
            maximumChunkBytes: 64 * 1024
        )
        pump.start()

        // Allow pump queue to fill up to the 256 KiB cap while WebSocket send callbacks are held.
        Thread.sleep(forTimeInterval: 0.15)
        let stalledMetrics = pump.metricsSnapshot()
        XCTAssertEqual(stalledMetrics.tcpToWebSocketBytes, capBytes, "慢发期间在途字节应恰好停在 256 KiB 上限")
        XCTAssertLessThanOrEqual(stalledMetrics.peakTCPToWebSocketBytes, capBytes, "峰值在途字节绝不能超过上限")
        XCTAssertEqual(tcp.totalBytesReadFromTCP, capBytes, "达到在途上限后必须暂停从本机 TCP 读取")

        // Verify reverse direction (WS -> TCP) also waits for TCP write completion before reading next binary frame
        XCTAssertEqual(stalledMetrics.webSocketToTCPBytes, 32 * 1024)
        XCTAssertEqual(slowWS.receiveCallCount, 2, "控制帧忽略后收到首条二进制帧，TCP 写未完成前不应读取第二条二进制帧")

        XCTAssertTrue(tcp.releaseNextTCPWrite())
        Thread.sleep(forTimeInterval: 0.05)
        XCTAssertEqual(slowWS.receiveCallCount, 3, "TCP 写完成后才继续接收下一条 WebSocket 消息")
        XCTAssertTrue(tcp.releaseNextTCPWrite())
        Thread.sleep(forTimeInterval: 0.05)
        XCTAssertEqual(tcp.receivedFromWebSocket.count, 64 * 1024)

        // Release WebSocket backpressure and verify all 1 MiB drain without ever exceeding the 256 KiB cap
        slowWS.completeAllAndDisableHold()
        let drainDeadline = Date().addingTimeInterval(2.0)
        while slowWS.forwardedData.count < totalBytes && Date() < drainDeadline {
            Thread.sleep(forTimeInterval: 0.02)
        }

        let finalMetrics = pump.metricsSnapshot()
        XCTAssertEqual(slowWS.forwardedData, tcp.sourceData)
        XCTAssertEqual(finalMetrics.tcpToWebSocketBytes, 0)
        XCTAssertLessThanOrEqual(finalMetrics.peakTCPToWebSocketBytes, capBytes)
        pump.stop()
    }

    private func makeEncodedH264Sample() throws -> (VideoParameterSetsPayload, VideoFramePayload) {
        var pixelBufferOut: CVPixelBuffer?
        let cvStatus = CVPixelBufferCreate(
            kCFAllocatorDefault,
            64,
            64,
            kCVPixelFormatType_32BGRA,
            [kCVPixelBufferIOSurfacePropertiesKey: [:] as [String: Any]] as CFDictionary,
            &pixelBufferOut
        )
        XCTAssertEqual(cvStatus, kCVReturnSuccess)
        let pixelBuffer = try XCTUnwrap(pixelBufferOut)

        var compressionOut: VTCompressionSession?
        let createStatus = VTCompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            width: 64,
            height: 64,
            codecType: kCMVideoCodecType_H264,
            encoderSpecification: nil,
            imageBufferAttributes: nil,
            compressedDataAllocator: nil,
            outputCallback: nil,
            refcon: nil,
            compressionSessionOut: &compressionOut
        )
        XCTAssertEqual(createStatus, noErr)
        let compression = try XCTUnwrap(compressionOut)
        defer { VTCompressionSessionInvalidate(compression) }
        VTSessionSetProperty(compression, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        VTSessionSetProperty(compression, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)

        var capturedParameterSets: VideoParameterSetsPayload?
        var capturedFrame: VideoFramePayload?
        let encodeStatus = VTCompressionSessionEncodeFrame(
            compression,
            imageBuffer: pixelBuffer,
            presentationTimeStamp: CMTime(value: 0, timescale: 60),
            duration: .invalid,
            frameProperties: [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary,
            infoFlagsOut: nil
        ) { status, _, sampleBuffer in
            guard status == noErr,
                  let sampleBuffer,
                  let formatDesc = CMSampleBufferGetFormatDescription(sampleBuffer),
                  let dataBuffer = CMSampleBufferGetDataBuffer(sampleBuffer) else { return }
            capturedParameterSets = try? VideoFormatUtilities.extractParameterSets(from: formatDesc, codec: .h264)
            let length = CMBlockBufferGetDataLength(dataBuffer)
            var bytes = Data(count: length)
            _ = bytes.withUnsafeMutableBytes { rawBuffer -> OSStatus in
                guard let base = rawBuffer.baseAddress else { return -1 }
                return CMBlockBufferCopyDataBytes(dataBuffer, atOffset: 0, dataLength: length, destination: base)
            }
            capturedFrame = VideoFramePayload(
                codec: .h264,
                frameSequenceNumber: 1,
                captureTimestampNanoseconds: 1_000,
                presentationTimestampMicroseconds: 0,
                isKeyframe: true,
                avccOrHvccData: bytes
            )
        }
        XCTAssertEqual(encodeStatus, noErr)
        VTCompressionSessionCompleteFrames(compression, untilPresentationTimeStamp: .invalid)
        return (try XCTUnwrap(capturedParameterSets), try XCTUnwrap(capturedFrame))
    }

    func testHardwareVideoDecoderNoOpsAfterInvalidateWithoutCreatingSessionOrThrowing() throws {
        let (parameterSets, keyframe) = try makeEncodedH264Sample()

        // 1. 正常解码器：updateParameterSets 创建一次解压会话并可正常解码帧
        let activeDecoder = HardwareVideoDecoder()
        var activeSessionCreatedCount = 0
        activeDecoder.onDecompressionSessionCreated = {
            activeSessionCreatedCount += 1
        }
        try activeDecoder.updateParameterSets(parameterSets)
        XCTAssertEqual(activeSessionCreatedCount, 1)
        XCTAssertNotNil(activeDecoder.currentFormatDescription())
        XCTAssertNotNil(try activeDecoder.decode(keyframe))

        // 2. 预先 invalidate 后：updateParameterSets 不建 VTDecompressionSession、不抛错；decode 返回 nil、不抛错
        let preInvalidatedDecoder = HardwareVideoDecoder()
        var preInvalidatedSessionCount = 0
        preInvalidatedDecoder.onDecompressionSessionCreated = {
            preInvalidatedSessionCount += 1
        }
        preInvalidatedDecoder.invalidate()
        XCTAssertNoThrow(try preInvalidatedDecoder.updateParameterSets(parameterSets))
        XCTAssertEqual(preInvalidatedSessionCount, 0)
        XCTAssertNil(preInvalidatedDecoder.currentFormatDescription())
        XCTAssertNil(try preInvalidatedDecoder.decode(keyframe))

        // 3. updateParameterSets 在锁外完成 formatDescription 创建后、加锁建会话前并发发生 invalidate：加锁后检查阻止建会话
        let racingDecoder = HardwareVideoDecoder()
        var racingSessionCount = 0
        racingDecoder.onDecompressionSessionCreated = {
            racingSessionCount += 1
        }
        racingDecoder.didCreateFormatDescriptionForTesting = { [weak racingDecoder] in
            racingDecoder?.invalidate()
        }
        XCTAssertNoThrow(try racingDecoder.updateParameterSets(parameterSets))
        XCTAssertEqual(racingSessionCount, 0, "锁外创建 formatDescription 期间作废后，加锁内不得再创建 VTDecompressionSession")
        XCTAssertNil(racingDecoder.currentFormatDescription())
        XCTAssertNil(try racingDecoder.decode(keyframe))
    }

    func testHardwareVideoDecoderInvalidatedWhileDecodingReturnsNilInsteadOfThrowing() throws {
        let (parameterSets, keyframe) = try makeEncodedH264Sample()
        let decoder = HardwareVideoDecoder()
        try decoder.updateParameterSets(parameterSets)
        var decodedFrameCount = 0
        decoder.onDecodedFrame = { _, _, _, _ in decodedFrameCount += 1 }

        // decode 在锁内取到解码会话后、真正解码前被作废：VideoToolbox 在已作废的会话上报错，
        // 这次报错来自作废本身，必须和作废后再调用 decode 一样返回 nil，不能抛给会话层记成解码失败。
        decoder.didCaptureDecodeSessionForTesting = { [weak decoder] in
            decoder?.invalidate()
        }
        var result: CVPixelBuffer?
        XCTAssertNoThrow(result = try decoder.decode(keyframe), "解码期间被作废时不得抛出解码错误")
        XCTAssertNil(result)
        XCTAssertEqual(decodedFrameCount, 0)
        XCTAssertNil(decoder.currentFormatDescription())
    }
}
