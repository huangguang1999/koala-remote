import Foundation
import XCTest
@testable import KoalaShared

/// From protocol 9 the Mac appends a reason code to eight result messages (`ProtocolReason`). The message
/// text keeps the Simplified Chinese reason the Mac sent before, and a phone on protocol 8 or older receives
/// exactly the protocol 8 payload.
final class ProtocolReasonTests: XCTestCase {
    /// Every code, its wire value, sample arguments, and the text the Mac sent for it before reason codes
    /// existed (copied from the string literals the codes replaced).
    private static let releasedReasons: [(rawCode: UInt16, reason: ProtocolReason, text: String)] = [
        (1, ProtocolReason(.protocolVersionMismatch, "10", "9"), "协议版本不匹配：客户端 v10，服务端 v9"),
        (2, ProtocolReason(.authenticationFailed), "HMAC 校验失败"),
        (3, ProtocolReason(.unexpectedMessage, "11"), "拒绝未认证连接发送的消息（type=0x11）"),

        (100, ProtocolReason(.windowPullNotNeededOnPhysicalDisplay), "物理屏模式下不需要拉窗口，切回手机比例虚拟屏后再拉"),
        (101, ProtocolReason(.virtualDisplayNotReady), "虚拟显示器未就绪"),
        (102, ProtocolReason(.testModeWindowMoveBlocked), "测试模式安全限制：禁止移动非本进程窗口"),
        (103, ProtocolReason(.ownWindowMoved), "已移动本进程窗口"),
        (104, ProtocolReason(.ownWindowMoveFailed), "移动本进程窗口失败"),
        (105, ProtocolReason(.windowNotFound), "未找到目标 AXUIElement 窗口"),
        (106, ProtocolReason(.windowMoved), "窗口移动完成"),
        (107, ProtocolReason(.windowPositionFailed), "AX 设置窗口位置失败"),
        (108, ProtocolReason(.windowPullFailed, "SampleApp"), "SampleApp 的窗口没能移到手机屏"),
        (109, ProtocolReason(.fullScreenExitFailed, "SampleApp"), "SampleApp 正在全屏显示，没能退出全屏。请先在 Mac 上退出全屏再试"),
        (110, ProtocolReason(.testModeActivationBlocked), "测试模式安全限制：禁止激活非本进程应用"),
        (111, ProtocolReason(.testModeActivationAndMoveBlocked), "测试模式安全限制：禁止激活或移动非本进程应用"),
        (112, ProtocolReason(.applicationNotRunning), "目标应用未运行"),
        (113, ProtocolReason(.applicationActivated), "已激活应用"),
        (114, ProtocolReason(.applicationActivatedAndFilled), "已激活并铺满手机屏"),
        (115, ProtocolReason(.applicationHasNoMovableWindow), "应用已激活，但当前无可移动窗口"),
        (116, ProtocolReason(.applicationWindowPositionFailed), "应用窗口设置位置失败"),
        (117, ProtocolReason(.applicationWindowNotInAccessibility, "SampleApp"),
         "SampleApp 已激活，但辅助功能里找不到它的窗口，暂时没法移到手机屏"),
        (118, ProtocolReason(.displayWidenedForWindow, "740", "740"), "这个窗口最窄 740 pt，手机屏已放宽到 740 pt 以完整显示"),
        (119, ProtocolReason(.displayWidenedToLimitForWindow, "1500", "1420", "80"),
         "这个窗口最窄 1500 pt，手机屏已放宽到上限 1420 pt，右侧仍超出约 80 pt"),
        (120, ProtocolReason(.displayAtLimitForWindow, "1600", "1420", "180"),
         "这个窗口最窄 1600 pt，手机屏已达上限 1420 pt，右侧仍超出约 180 pt"),
        (121, ProtocolReason(.displayWidenedForPanel, "837", "854"), "弹出的面板宽 837 pt，手机屏已临时放宽到 854 pt，面板关闭后恢复"),
        (122, ProtocolReason(.panelWiderThanDisplayLimit, "1580"), "弹出的面板宽 1580 pt，超过手机屏上限，右侧仍有部分超出"),

        (200, ProtocolReason(.pasteDisplaySourceSwitching), "正在切换显示内容"),
        (201, ProtocolReason(.pasteSessionEnded), "连接已结束，未粘贴"),
        (202, ProtocolReason(.pasteTimedOut), "Mac 处理超时，未粘贴"),
        (203, ProtocolReason(.pasteTextTooLarge), "剪贴板文字超过 2 MB，未粘贴"),
        (204, ProtocolReason(.pasteClipboardWriteFailed), "Mac 剪贴板写入失败，未粘贴"),
        (205, ProtocolReason(.pasteClipboardCheckFailed), "Mac 剪贴板读回核对失败，未粘贴"),
        (206, ProtocolReason(.pasteKeystrokeFailed), "Mac 无法发送 ⌘V，请检查辅助功能权限"),

        (300, ProtocolReason(.unlockInProgress), "正在处理上一次解锁请求，请稍候"),
        (301, ProtocolReason(.unlockRateLimited), "解锁请求过于频繁，请 3 秒后再试"),
        (302, ProtocolReason(.unlockMissingPermission), "Mac 缺少辅助功能或事件发送权限，无法远程解锁"),
        (303, ProtocolReason(.unlockNotLocked), "Mac 当前未锁屏"),
        (304, ProtocolReason(.unlockRequestInvalid), "解锁请求校验失败，请重试"),
        (305, ProtocolReason(.unlockPasswordEmpty), "解锁密码为空"),
        (306, ProtocolReason(.unlockUntypableCharacter), "密码包含无法键入的字符"),
        (307, ProtocolReason(.unlockKeyEventsFailed), "无法向系统发送键盘事件，请检查 Mac 辅助功能权限"),
        (308, ProtocolReason(.unlockSucceeded), "Mac 已解锁"),
        (309, ProtocolReason(.unlockStillLocked), "Mac 仍处于锁屏状态，可能密码错误，请重试"),
        (310, ProtocolReason(.unlockSessionNonceMissing), "当前会话缺少安全随机数，请重新连接后再试"),

        (400, ProtocolReason(.displaySourceSwitchInProgress), "正在切换显示内容，请稍候"),
        (401, ProtocolReason(.physicalCaptureFailed), "物理屏采集失败，已切回手机比例虚拟屏"),
        (402, ProtocolReason(.selectedPhysicalDisplayDisconnected), "所选物理屏已断开，已切回手机比例虚拟屏"),
        (403, ProtocolReason(.displaySourceReadyTimedOut), "等待手机确认显示内容超时"),
        (404, ProtocolReason(.physicalDisplayDisconnected), "那块屏幕已断开，已切回手机比例虚拟屏"),

        (500, ProtocolReason(.fileTransferUnavailable), "文件传输不可用"),
        (501, ProtocolReason(.fileTransferTurnedOff), "Mac 关闭了文件传输"),
        (502, ProtocolReason(.outboxUnreadable), "无法读取 Mac 发到手机目录"),
        (503, ProtocolReason(.macDiskFull), "Mac 磁盘空间不足"),
        (504, ProtocolReason(.fileTooLarge), "文件超过 2 GB"),
        (505, ProtocolReason(.invalidFileName), "文件名无效"),
        (506, ProtocolReason(.receivedFileCreateFailed), "Mac 无法创建接收文件"),
        (507, ProtocolReason(.invalidDataOffset), "文件数据偏移无效"),
        (508, ProtocolReason(.receivedFileWriteFailed), "Mac 写入接收文件失败"),
        (509, ProtocolReason(.checksumMismatch), "校验不一致已删除"),
        (510, ProtocolReason(.receivedFileFinishFailed), "Mac 无法完成接收文件"),
        (511, ProtocolReason(.invalidFileNameOrPath), "文件名或路径无效"),
        (512, ProtocolReason(.fileChanged), "文件已变化，请刷新"),
        (513, ProtocolReason(.fileReadFailed), "Mac 读取文件失败"),
        (514, ProtocolReason(.connectionLost), "连接断开，传输中断"),
        (515, ProtocolReason(.cancelled), "已取消"),
    ]

    func testReasonCodesKeepTheirValuesAndTheMacChineseTexts() {
        XCTAssertEqual(
            Set(Self.releasedReasons.compactMap(\.reason.code)),
            Set(ProtocolReasonCode.allCases),
            "every code has a row with its old Chinese text"
        )
        for row in Self.releasedReasons {
            XCTAssertEqual(row.reason.rawCode, row.rawCode, "\(String(describing: row.reason.code)) changed its wire value")
            XCTAssertEqual(row.reason.chineseText, row.text)
        }
    }

    func testAnUnnamedApplicationIsSentAsAnEmptyArgument() {
        let unnamed = ProtocolReason.unnamedApplicationChineseName
        XCTAssertEqual(ProtocolReason.applicationNameArgument(unnamed), "")
        XCTAssertEqual(ProtocolReason.applicationNameArgument("SampleApp"), "SampleApp")
        for code in [ProtocolReasonCode.windowPullFailed, .fullScreenExitFailed, .applicationWindowNotInAccessibility] {
            XCTAssertEqual(
                ProtocolReason(code, "").chineseText,
                ProtocolReason(code, unnamed).chineseText,
                "an empty name still reads 该应用 in the Chinese text of \(code)"
            )
        }
        XCTAssertEqual(ProtocolReason(.windowPullFailed, "").chineseText, "该应用 的窗口没能移到手机屏")
    }

    /// Before codes existed the phone showed a successful move only when its text contained "放宽".
    func testWideningNoticesAreTheCodesWhoseTextReportsAWiderDisplay() throws {
        for row in Self.releasedReasons {
            let code = try XCTUnwrap(row.reason.code)
            XCTAssertEqual(code.isWideningNotice, row.text.contains("放宽"), "\(code)")
        }
    }

    func testUnknownCodesAndWrongArgumentCountsHaveNoCode() throws {
        let unknown = ProtocolReason(rawCode: 60_000, arguments: ["x"])
        XCTAssertNil(unknown.code)
        XCTAssertEqual(unknown.chineseText, "")
        XCTAssertNil(ProtocolReason(rawCode: ProtocolReasonCode.windowPullFailed.rawValue, arguments: []).code)
        XCTAssertNil(ProtocolReason(rawCode: ProtocolReasonCode.windowMoved.rawValue, arguments: ["extra"]).code)

        // A phone keeps the connection when a newer Mac sends a code it does not know.
        let message = ProtocolMessage.clipboardPasteResult(
            ClipboardPasteResultPayload(sequenceNumber: 3, succeeded: false, message: "新版 Mac 的原因")
                .with(reason: unknown)
        )
        let decoded = try ProtocolMessage.decodeSingleFrame(message.encodeFrame())
        XCTAssertEqual(decoded, message)
    }

    func testDecodingRejectsTooManyOrTooLongArguments() {
        func payload(arguments: [String]) -> Data {
            var encoder = BinaryEncoder()
            encoder.writeUInt64(1)
            encoder.writeBool(false)
            encoder.writeString("x")
            ProtocolReason(rawCode: 1, arguments: arguments).encode(into: &encoder)
            return encoder.data
        }
        XCTAssertNoThrow(try ProtocolMessage.decodePayload(type: .clipboardPasteResult, data: payload(arguments: ["a", "b"])))
        XCTAssertThrowsError(try ProtocolMessage.decodePayload(
            type: .clipboardPasteResult,
            data: payload(arguments: Array(repeating: "a", count: ProtocolReason.maximumArgumentCount + 1))
        ))
        XCTAssertThrowsError(try ProtocolMessage.decodePayload(
            type: .clipboardPasteResult,
            data: payload(arguments: [String(repeating: "a", count: ProtocolReason.maximumArgumentUTF8ByteCount + 1)])
        ))
    }

    /// One message of each type that carries a reason, built as the Mac builds it.
    private static func messagesWithReasons() -> [ProtocolMessage] {
        [
            .authenticationResult(AuthenticationResultPayload(isAuthenticated: false, reason: ProtocolReason(.authenticationFailed))),
            .moveWindowResponse(MoveWindowResponsePayload(
                windowIdentifier: 42, succeeded: true, reason: ProtocolReason(.displayWidenedForWindow, "740", "740")
            )),
            .activateApplicationResponse(ActivateApplicationResponsePayload(
                processIdentifier: 7, succeeded: false, reason: ProtocolReason(.windowPullFailed, "SampleApp")
            )),
            .clipboardPasteResult(ClipboardPasteResultPayload(
                sequenceNumber: 9, succeeded: false, reason: ProtocolReason(.pasteTimedOut)
            )),
            .unlockMacResponse(UnlockMacResponsePayload(status: .stillLocked, reason: ProtocolReason(.unlockStillLocked))),
            .displaySourceSelectionResult(DisplaySourceSelectionResultPayload(
                requestID: 5, changeID: 6, outcome: .physicalDisplayDisconnected, actualTarget: .virtualDisplay,
                reason: ProtocolReason(.selectedPhysicalDisplayDisconnected)
            )),
            .fileTransferResult(FileTransferResultPayload(transferID: 11, reason: ProtocolReason(.macDiskFull))),
            .fileTransferListResult(FileTransferListResultPayload(requestID: 12, reason: ProtocolReason(.fileTransferTurnedOff))),
        ]
    }

    /// The same message as a Mac before protocol 9 built it: only the Chinese text.
    private static func protocol8Message(_ message: ProtocolMessage) -> ProtocolMessage {
        switch message {
        case .authenticationResult(let p):
            return .authenticationResult(AuthenticationResultPayload(
                isAuthenticated: p.isAuthenticated, serverHMAC: p.serverHMAC, message: p.message
            ))
        case .moveWindowResponse(let p):
            return .moveWindowResponse(MoveWindowResponsePayload(
                windowIdentifier: p.windowIdentifier, succeeded: p.succeeded, message: p.message
            ))
        case .activateApplicationResponse(let p):
            return .activateApplicationResponse(ActivateApplicationResponsePayload(
                processIdentifier: p.processIdentifier, succeeded: p.succeeded, message: p.message
            ))
        case .clipboardPasteResult(let p):
            return .clipboardPasteResult(ClipboardPasteResultPayload(
                sequenceNumber: p.sequenceNumber, succeeded: p.succeeded, message: p.message
            ))
        case .unlockMacResponse(let p):
            return .unlockMacResponse(UnlockMacResponsePayload(status: p.status, message: p.message))
        case .displaySourceSelectionResult(let p):
            return .displaySourceSelectionResult(DisplaySourceSelectionResultPayload(
                requestID: p.requestID, changeID: p.changeID, outcome: p.outcome, actualTarget: p.actualTarget, message: p.message
            ))
        case .fileTransferResult(let p):
            return .fileTransferResult(FileTransferResultPayload(transferID: p.transferID, failureReason: p.failureReason ?? ""))
        case .fileTransferListResult(let p):
            return .fileTransferListResult(FileTransferListResultPayload(requestID: p.requestID, unavailableReason: p.unavailableReason ?? ""))
        default:
            XCTFail("no protocol 8 form for \(message.messageType)")
            return message
        }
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

    func testProtocol9PeersReceiveTheReasonAndOlderPeersTheProtocol8Payload() throws {
        let messages = Self.messagesWithReasons()
        XCTAssertEqual(messages.count, 8)
        for message in messages {
            let type = message.messageType
            let reason = try XCTUnwrap(Self.reason(of: message), "\(type)")
            let old = Self.protocol8Message(message)

            // Protocol 9 and later: the reason survives the round trip, after the unchanged protocol 8 fields.
            for version in [ProtocolConstants.reasonCodeMinimumProtocolVersion, ProtocolConstants.protocolVersion, 10] {
                XCTAssertEqual(message.adapted(toPeerProtocolVersion: version), message, "\(type) to v\(version)")
            }
            let newBytes = message.encodePayload()
            let oldBytes = old.encodePayload()
            XCTAssertEqual(newBytes.prefix(oldBytes.count), oldBytes, "\(type): the reason is appended after the old fields")
            XCTAssertGreaterThan(newBytes.count, oldBytes.count, "\(type)")
            let decoded = try ProtocolMessage.decodeSingleFrame(message.encodeFrame())
            XCTAssertEqual(decoded, message, "\(type)")
            XCTAssertEqual(Self.reason(of: decoded), reason, "\(type)")

            // Protocol 8 and older, or no hello yet: exactly the bytes a Mac before protocol 9 sent.
            for version: UInt16? in [nil, 1, 7, 8] {
                let adapted = message.adapted(toPeerProtocolVersion: version)
                XCTAssertEqual(adapted.encodePayload(), oldBytes, "\(type) to v\(String(describing: version))")
                XCTAssertNil(Self.reason(of: adapted), "\(type)")
            }

            // A Mac before protocol 9: the new phone decodes no reason and keeps the Chinese text.
            let fromOldMac = try ProtocolMessage.decodeSingleFrame(old.encodeFrame())
            XCTAssertNil(Self.reason(of: fromOldMac), "\(type)")
            XCTAssertEqual(fromOldMac, old, "\(type)")
        }
    }

    func testMessageTextIsTheReasonsChineseText() throws {
        let paste = ClipboardPasteResultPayload(sequenceNumber: 1, succeeded: false, reason: ProtocolReason(.pasteTimedOut))
        XCTAssertEqual(paste.message, "Mac 处理超时，未粘贴")
        let result = FileTransferResultPayload(transferID: 1, reason: ProtocolReason(.checksumMismatch))
        XCTAssertEqual(result.failureReason, "校验不一致已删除")
        XCTAssertFalse(result.isSuccess)
        let list = FileTransferListResultPayload(requestID: 1, reason: ProtocolReason(.outboxUnreadable))
        XCTAssertEqual(list.unavailableReason, "无法读取 Mac 发到手机目录")
        let switchResult = DisplaySourceSelectionResultPayload(
            requestID: nil, changeID: 1, outcome: .success, actualTarget: .virtualDisplay, reason: nil
        )
        XCTAssertEqual(switchResult.message, "")

        // The protocol 8 layout of one payload, byte for byte: UInt64 sequence, Bool, UInt32 length, UTF-8.
        let text = Data("正在切换显示内容".utf8)
        var expected = Data([0, 0, 0, 0, 0, 0, 0, 7, 0])
        expected.append(contentsOf: [0, 0, 0, UInt8(text.count)])
        expected.append(text)
        let pasteMessage = ProtocolMessage.clipboardPasteResult(
            ClipboardPasteResultPayload(sequenceNumber: 7, succeeded: false, reason: ProtocolReason(.pasteDisplaySourceSwitching))
        )
        XCTAssertEqual(pasteMessage.adapted(toPeerProtocolVersion: 8).encodePayload(), expected)
        var withReason = expected
        withReason.append(contentsOf: [0, 200, 0, 0, 0, 0])
        XCTAssertEqual(pasteMessage.encodePayload(), withReason)
    }

    func testAuthenticationRejectionsKeepTheirTextAndCarryAReason() throws {
        let mismatch = PairingSecurityError.protocolVersionMismatch(clientVersion: 10, serverVersion: 9)
        XCTAssertEqual(mismatch.errorDescription, "协议版本不匹配：客户端 v10，服务端 v9")
        XCTAssertEqual(mismatch.protocolReason, ProtocolReason(.protocolVersionMismatch, "10", "9"))
        let unexpected = PairingSecurityError.unauthenticatedMessageRejected(.videoFrame)
        XCTAssertEqual(unexpected.errorDescription, "拒绝未认证连接发送的消息（type=0x11）")
        XCTAssertEqual(unexpected.protocolReason, ProtocolReason(.unexpectedMessage, "11"))
        XCTAssertNil(PairingSecurityError.authenticationFailed.protocolReason)
        XCTAssertTrue(ConnectionErrorFormatter.isProtocolVersionRejection(serverMessage: mismatch.errorDescription ?? ""))
        XCTAssertFalse(ConnectionErrorFormatter.isProtocolVersionRejection(serverMessage: "HMAC 校验失败"))

        let secret = try PairingCrypto.generateRandomBytes(count: 32)
        let wrongSecret = try PairingCrypto.generateRandomBytes(count: 32)
        for version in [UInt16(8), ProtocolConstants.protocolVersion] {
            let gate = ServerSessionSecurityGate(masterSecret: secret)
            XCTAssertNil(gate.peerProtocolVersion)
            guard case .sendChallenge(let challenge) = try gate.processIncomingMessage(.hello(Self.makeHello(version: version))) else {
                return XCTFail("v\(version) should get a challenge")
            }
            XCTAssertEqual(gate.peerProtocolVersion, version)
            let response = try PairingCrypto.makeClientAuthenticationResponse(
                masterSecret: wrongSecret,
                protocolVersion: version,
                serverNonce: challenge.serverNonce,
                clientNonce: Data(repeating: 0x24, count: 32),
                initialDisplaySource: .virtualDisplay
            )
            guard case .authenticationRejected(let result) = try gate.processIncomingMessage(response) else {
                return XCTFail("a wrong key must be rejected")
            }
            XCTAssertEqual(result.message, "HMAC 校验失败")
            XCTAssertEqual(result.reason, ProtocolReason(.authenticationFailed))
            XCTAssertEqual(gate.peerProtocolVersion, version, "the version stays known after the rejection")
        }

        let futureGate = ServerSessionSecurityGate(masterSecret: secret)
        let future = ProtocolConstants.protocolVersion + 1
        XCTAssertThrowsError(try futureGate.processIncomingMessage(.hello(Self.makeHello(version: future))))
        XCTAssertEqual(futureGate.peerProtocolVersion, future, "a rejected version is still recorded for the reply")
    }

    /// The phone connects again with the Mac's version after a version rejection. From protocol 9 it reads that
    /// version from the reason code only; the text is read only for a Mac that sends no code.
    func testVersionRejectionReadsTheMacVersionFromTheCodeAndFromTheTextOnlyWithoutACode() {
        func rejection(_ reason: ProtocolReason?, message: String) -> AuthenticationResultPayload {
            var payload = AuthenticationResultPayload(isAuthenticated: false, message: message)
            payload.reason = reason
            return payload
        }
        func version(_ payload: AuthenticationResultPayload) -> UInt16? {
            ConnectionErrorFormatter.serverProtocolVersion(ofVersionRejection: payload)
        }
        let oldMacText = "协议版本不匹配：客户端 v10，服务端 v8"

        // A Mac on protocol 9 or later: the code and its second argument.
        let mismatch = ProtocolReason(.protocolVersionMismatch, "10", "9")
        XCTAssertEqual(version(AuthenticationResultPayload(isAuthenticated: false, reason: mismatch)), 9)
        XCTAssertEqual(version(rejection(mismatch, message: "")), 9, "the code alone names the version")
        XCTAssertEqual(version(rejection(mismatch, message: oldMacText)), 9, "the code wins over the text")

        // A Mac before protocol 9: only the Chinese text.
        XCTAssertEqual(version(rejection(nil, message: oldMacText)), 8)
        XCTAssertEqual(version(rejection(nil, message: "协议版本不匹配：客户端 v9，服务端 v2")), 2)
        XCTAssertNil(version(rejection(nil, message: "HMAC 校验失败")))
        XCTAssertNil(version(rejection(nil, message: "协议版本不匹配")))
        XCTAssertNil(version(rejection(nil, message: "")))

        // A code whose version argument is not a version is unknown: never a version read from the text.
        for badVersion in ["", "v8", "8a", "-1", "65536", " 8", "８"] {
            let bad = ProtocolReason(rawCode: ProtocolReasonCode.protocolVersionMismatch.rawValue, arguments: ["10", badVersion])
            XCTAssertNil(version(rejection(bad, message: oldMacText)), "argument \(badVersion.debugDescription)")
        }
        let wrongCount = ProtocolReason(rawCode: ProtocolReasonCode.protocolVersionMismatch.rawValue, arguments: ["8"])
        XCTAssertNil(version(rejection(wrongCount, message: oldMacText)), "a code with the wrong argument count is unknown")
        XCTAssertNil(version(rejection(ProtocolReason(rawCode: 999, arguments: ["10", "8"]), message: oldMacText)))
        XCTAssertNil(version(rejection(ProtocolReason(.authenticationFailed), message: oldMacText)))

        var accepted = AuthenticationResultPayload(isAuthenticated: true, message: oldMacText)
        XCTAssertNil(version(accepted))
        accepted.reason = mismatch
        XCTAssertNil(version(accepted))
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
}

private extension ClipboardPasteResultPayload {
    func with(reason: ProtocolReason) -> Self {
        var copy = self
        copy.reason = reason
        return copy
    }
}
