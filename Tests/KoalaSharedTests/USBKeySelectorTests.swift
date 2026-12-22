import XCTest
import CryptoKit
@testable import KoalaShared

final class USBKeySelectorTests: XCTestCase {
    private func makeCredentials(_ byte: UInt8, host: String = "127.0.0.1", name: String = "Mac") throws -> PairingCredentials {
        try PairingCredentials(
            secretKey: Data(repeating: byte, count: 32),
            host: host,
            port: 47800,
            useTLS: false,
            serverName: name,
            usbAvailable: true
        )
    }

    private func makeCandidate(_ byte: UInt8, name: String, host: String = "127.0.0.1") throws -> MacKeyHintCandidate {
        let creds = try makeCredentials(byte, host: host, name: name)
        return MacKeyHintCandidate(id: "\(host):47800", displayName: name, credentials: creds)
    }

    func testKeyHintStableForSameInputAndDiffersByNonceOrKey() throws {
        let keyA = Data(repeating: 0x11, count: 32)
        let keyB = Data(repeating: 0x22, count: 32)
        let nonce1 = Data(repeating: 0xAA, count: 32)
        let nonce2 = Data(repeating: 0xBB, count: 32)

        let baseline = try PairingCrypto.computeKeyHint(masterSecret: keyA, serverNonce: nonce1)
        XCTAssertEqual(baseline.count, ProtocolConstants.keyHintByteCount)
        XCTAssertEqual(baseline, try PairingCrypto.computeKeyHint(masterSecret: keyA, serverNonce: nonce1))
        XCTAssertNotEqual(baseline, try PairingCrypto.computeKeyHint(masterSecret: keyA, serverNonce: nonce2))
        XCTAssertNotEqual(baseline, try PairingCrypto.computeKeyHint(masterSecret: keyB, serverNonce: nonce1))

        // hint 密钥与认证密钥相互独立：用认证 HMAC 的结果不会撞上 hint。
        let authKey = try PairingCrypto.deriveAuthenticationKey(from: keyA)
        var transcript = Data("Koala-KeyHint-v1:".utf8)
        transcript.append(nonce1)
        var authKeyMAC = Data()
        for byte in HMAC<SHA256>.authenticationCode(for: transcript, using: authKey) {
            authKeyMAC.append(byte)
        }
        let authKeyHMAC = authKeyMAC.prefix(8)
        XCTAssertNotEqual(baseline, Data(authKeyHMAC))

        XCTAssertThrowsError(try PairingCrypto.computeKeyHint(masterSecret: Data(repeating: 1, count: 8), serverNonce: nonce1))
    }

    func testChallengeCodecWithAndWithoutKeyHint() throws {
        let nonce = Data(repeating: 0x33, count: 32)
        let hint = Data([1, 2, 3, 4, 5, 6, 7, 8])

        let plain = ProtocolMessage.authenticationChallenge(AuthenticationChallengePayload(serverNonce: nonce))
        let plainDecoded = try ProtocolMessage.decodeSingleFrame(plain.encodeFrame())
        XCTAssertEqual(plainDecoded, plain)
        guard case .authenticationChallenge(let plainPayload) = plainDecoded else {
            return XCTFail("应为认证挑战")
        }
        XCTAssertNil(plainPayload.keyHint)

        let withHint = ProtocolMessage.authenticationChallenge(
            AuthenticationChallengePayload(serverNonce: nonce, keyHint: hint)
        )
        let hintDecoded = try ProtocolMessage.decodeSingleFrame(withHint.encodeFrame())
        XCTAssertEqual(hintDecoded, withHint)
        guard case .authenticationChallenge(let hintPayload) = hintDecoded else {
            return XCTFail("应为认证挑战")
        }
        XCTAssertEqual(hintPayload.keyHint, hint)
        XCTAssertGreaterThan(withHint.encodeFrame().count, plain.encodeFrame().count)

        // 错误的 hint 长度必须拒绝，而不是被尾部检查以外的方式放过。
        var bad = BinaryEncoder()
        bad.writeData(nonce)
        bad.writeData(Data([1, 2, 3]))
        XCTAssertThrowsError(try ProtocolMessage.decodePayload(type: .authenticationChallenge, data: bad.data))
        var trailing = BinaryEncoder()
        trailing.writeData(nonce)
        trailing.writeData(hint)
        trailing.writeUInt8(0xFF)
        XCTAssertThrowsError(try ProtocolMessage.decodePayload(type: .authenticationChallenge, data: trailing.data))
    }

    func testSecurityGateOnlyIncludesKeyHintForProtocol8AndNewer() throws {
        let secret = Data(repeating: 0x44, count: 32)
        for version: UInt16 in [7, 8] {
            let gate = ServerSessionSecurityGate(masterSecret: secret)
            let hello = HelloPayload(
                protocolVersion: version,
                deviceModel: "iPhone",
                screenWidthPoints: 440,
                screenHeightPoints: 956,
                screenScale: 3,
                safeAreaInsets: SafeAreaInsetsPayload(top: 0, bottom: 0)
            )
            guard case .sendChallenge(let challenge) = try gate.processIncomingMessage(.hello(hello)) else {
                return XCTFail("应返回认证挑战")
            }
            if version >= 8 {
                XCTAssertEqual(
                    challenge.keyHint,
                    try PairingCrypto.computeKeyHint(masterSecret: secret, serverNonce: challenge.serverNonce)
                )
                // 带回 keyHint 的挑战必须仍能让协议 8 手机完成认证。
                let response = try PairingCrypto.makeClientAuthenticationResponse(
                    masterSecret: secret,
                    protocolVersion: version,
                    serverNonce: challenge.serverNonce,
                    clientNonce: Data(repeating: 0x55, count: 32)
                )
                guard case .authenticationSucceeded = try gate.processIncomingMessage(response) else {
                    return XCTFail("协议 8 应认证成功")
                }
            } else {
                XCTAssertNil(challenge.keyHint, "协议 7 手机不能收到 keyHint")
            }
            // 编码往返：协议 7 的挑战字节与旧格式一致（只有 nonce）。
            let encoded = ProtocolMessage.authenticationChallenge(challenge).encodePayload()
            var decoder = BinaryDecoder(data: encoded)
            _ = try decoder.readData(maximumBytes: 256)
            XCTAssertEqual(decoder.remainingByteCount, version >= 8 ? 12 : 0)
        }
    }

    func testSelectorMatchesRegardlessOfOrderWhenNoActiveSession() throws {
        let macA = try makeCandidate(0x01, name: "MacBook")
        let macB = try makeCandidate(0x02, name: "Mac Studio")
        let nonce = Data(repeating: 0x66, count: 32)
        let hintB = try PairingCrypto.computeKeyHint(masterSecret: macB.secretKey, serverNonce: nonce)
        let selector = USBKeySelector()
        var state = USBKeySelectorState()

        // 候选按最近连接排序，A 在前；插着的是 B，应选中 B。
        let decision = selector.decide(
            keyHint: hintB,
            serverNonce: nonce,
            candidates: [macA, macB],
            activeAuthenticatedMacID: nil,
            state: &state
        )
        XCTAssertEqual(decision, .use(candidateID: macB.id))
        XCTAssertNullNotice(state)

        // 匹配当前已认证的 Mac：继续使用。
        let hintA = try PairingCrypto.computeKeyHint(masterSecret: macA.secretKey, serverNonce: nonce)
        let same = selector.decide(
            keyHint: hintA,
            serverNonce: nonce,
            candidates: [macA, macB],
            activeAuthenticatedMacID: macA.id,
            state: &state
        )
        XCTAssertEqual(same, .use(candidateID: macA.id))
    }

    func testSelectorDoesNotInterruptActiveSessionForAnotherMacAndNotifiesOnce() throws {
        let macA = try makeCandidate(0x01, name: "MacBook")
        let macB = try makeCandidate(0x02, name: "Mac Studio", host: "203.0.113.2")
        let nonce = Data(repeating: 0x77, count: 32)
        let hintB = try PairingCrypto.computeKeyHint(masterSecret: macB.secretKey, serverNonce: nonce)
        let selector = USBKeySelector()
        var state = USBKeySelectorState()

        let first = selector.decide(
            keyHint: hintB,
            serverNonce: nonce,
            candidates: [macA, macB],
            activeAuthenticatedMacID: macA.id,
            state: &state
        )
        XCTAssertEqual(
            first,
            .ignoreActiveSession(
                activeID: macA.id,
                usbMacID: macB.id,
                notice: .usbMacDiffers(displayName: "Mac Studio")
            )
        )
        XCTAssertEqual(first.noticeForTesting?.chineseText, "USB 上连着「Mac Studio」，要切换请在设置里选它")
        let second = selector.decide(
            keyHint: hintB,
            serverNonce: nonce,
            candidates: [macA, macB],
            activeAuthenticatedMacID: macA.id,
            state: &state
        )
        XCTAssertEqual(second, .ignoreActiveSession(activeID: macA.id, usbMacID: macB.id, notice: nil))
        // 回前台保留插线提示去重。
        state.prepareForForeground()
        let afterForeground = selector.decide(
            keyHint: hintB,
            serverNonce: nonce,
            candidates: [macA, macB],
            activeAuthenticatedMacID: macA.id,
            state: &state
        )
        XCTAssertNil(afterForeground.noticeForTesting)
        // 认证成功后状态复位，下次插线可以再提示一次。
        state.reset()
        let afterReset = selector.decide(
            keyHint: hintB,
            serverNonce: nonce,
            candidates: [macA, macB],
            activeAuthenticatedMacID: macA.id,
            state: &state
        )
        XCTAssertNotNil(afterReset.noticeForTesting)
    }

    func testSelectorAbandonsUnpairedMacWithSingleNotice() throws {
        let macA = try makeCandidate(0x01, name: "MacBook")
        let stranger = try makeCandidate(0x99, name: "Stranger", host: "203.0.113.9")
        let nonce = Data(repeating: 0x88, count: 32)
        let hint = try PairingCrypto.computeKeyHint(masterSecret: stranger.secretKey, serverNonce: nonce)
        let selector = USBKeySelector()
        var state = USBKeySelectorState()

        let first = selector.decide(
            keyHint: hint,
            serverNonce: nonce,
            candidates: [macA],
            activeAuthenticatedMacID: nil,
            state: &state
        )
        XCTAssertEqual(first, .abandon(notice: .unpaired))
        XCTAssertEqual(first.noticeForTesting?.chineseText, "插着的这台 Mac 还没和这台手机配对，请在那台 Mac 上打开配对二维码扫码")
        let second = selector.decide(
            keyHint: hint,
            serverNonce: nonce,
            candidates: [macA],
            activeAuthenticatedMacID: nil,
            state: &state
        )
        XCTAssertEqual(second, .abandon(notice: nil))
        XCTAssertTrue(state.notifiedUnpaired)
    }

    func testSelectorNoHintRotationOrderAndStopCondition() throws {
        let macA = try makeCandidate(0x01, name: "MacBook", host: "127.0.0.1")
        let macB = try makeCandidate(0x02, name: "Mac Studio", host: "203.0.113.2")
        let macC = try makeCandidate(0x03, name: "Old iMac", host: "203.0.113.3")
        let candidates = [macA, macB, macC]
        let selector = USBKeySelector()
        var state = USBKeySelectorState()
        let nonce = Data(repeating: 0x99, count: 32)

        func attempt() -> USBKeySelection {
            selector.decide(
                keyHint: nil,
                serverNonce: nonce,
                candidates: candidates,
                activeAuthenticatedMacID: nil,
                state: &state
            )
        }
        XCTAssertEqual(attempt(), .use(candidateID: macA.id))
        XCTAssertTrue(selector.hasRemainingRotationCandidates(candidates: candidates, state: state))
        XCTAssertEqual(attempt(), .use(candidateID: macB.id))
        XCTAssertEqual(attempt(), .use(candidateID: macC.id))
        XCTAssertFalse(selector.hasRemainingRotationCandidates(candidates: candidates, state: state))

        // 全部失败后提示一次并停止轮换。
        XCTAssertEqual(attempt(), .abandon(notice: .unpaired))
        XCTAssertEqual(attempt(), .abandon(notice: nil))
        XCTAssertEqual(attempt(), .abandon(notice: nil))
        XCTAssertEqual(state.rotatedCandidateIDs, [macA.id, macB.id, macC.id])

        // 重新插线或 App 回到前台后重新开始轮换。
        state.prepareForForeground()
        XCTAssertEqual(attempt(), .use(candidateID: macA.id))
    }

    func testSelectorNoHintSingleMacKeepsExistingBehaviorAndProtectsMultiMacActiveSession() throws {
        let macA = try makeCandidate(0x01, name: "MacBook")
        let macB = try makeCandidate(0x02, name: "Mac Studio", host: "203.0.113.2")
        let selector = USBKeySelector()
        var state = USBKeySelectorState()
        let nonce = Data(repeating: 0xAB, count: 32)

        // 只保存一台 Mac：无 keyHint 时行为不变，继续用它的密钥（即使已连着它）。
        XCTAssertEqual(
            selector.decide(
                keyHint: nil, serverNonce: nonce, candidates: [macA],
                activeAuthenticatedMacID: macA.id, state: &state
            ),
            .use(candidateID: macA.id)
        )
        state.reset()
        XCTAssertEqual(
            selector.decide(
                keyHint: nil, serverNonce: nonce, candidates: [macA],
                activeAuthenticatedMacID: nil, state: &state
            ),
            .use(candidateID: macA.id)
        )

        // 多台 Mac 且已连着 A：无 keyHint 无法判断插着的是哪台，不打断 A。
        state.reset()
        XCTAssertEqual(
            selector.decide(
                keyHint: nil, serverNonce: nonce, candidates: [macA, macB],
                activeAuthenticatedMacID: macA.id, state: &state
            ),
            .abandon(notice: nil)
        )

        // 空候选列表：直接提示未配对。
        state.reset()
        guard case .abandon(let notice) = selector.decide(
            keyHint: nil, serverNonce: nonce, candidates: [],
            activeAuthenticatedMacID: nil, state: &state
        ) else {
            return XCTFail("没有保存任何 Mac 时应放弃握手")
        }
        XCTAssertEqual(notice, .unpaired)
    }

    private func XCTAssertNullNotice(_ state: USBKeySelectorState, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertFalse(state.notifiedUnpaired, file: file, line: line)
        XCTAssertNil(state.notifiedMismatchForMacID, file: file, line: line)
    }
}

private extension USBKeySelection {
    var noticeForTesting: USBSelectionNotice? {
        switch self {
        case .use:
            return nil
        case .ignoreActiveSession(_, _, let notice), .abandon(let notice):
            return notice
        }
    }
}
