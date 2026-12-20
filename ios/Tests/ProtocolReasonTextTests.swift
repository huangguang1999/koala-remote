import Foundation
import XCTest
import KoalaShared
@testable import Koala

/// From protocol 9 the Mac sends a reason code (`ProtocolReason`) next to its Chinese reason text, and the
/// phone shows the code's text from its String Catalog (`ios/StreamCore/ProtocolReasonText.swift`). The
/// `KoalaiOS` test action runs in zh-Hans, where every code must show exactly the Chinese text the Mac sends.
/// A Mac before protocol 9 sends no code; then the phone shows the Mac's own text.
final class ProtocolReasonTextTests: XCTestCase {
    private static let generalText = "Mac 返回了这个版本不认识的原因（代码 60000），请把 App 更新到最新版本"
    private static let pairingKeyMismatchText = "TLS 或认证失败：配对密钥不匹配，请重新扫码"

    override func setUpWithError() throws {
        try super.setUpWithError()
        XCTAssertEqual(Bundle.main.preferredLocalizations.first, "zh-Hans", "the KoalaiOS test action must run in zh-Hans")
    }

    /// Numbers are sent as text, so "1420" must not become "1,420".
    private static func sampleArguments(for code: ProtocolReasonCode) -> [String] {
        (0..<code.argumentCount).map { String(1420 + $0) }
    }

    func testEveryReasonShowsTheMacChineseTextOnASimplifiedChinesePhone() {
        for code in ProtocolReasonCode.allCases {
            let reason = ProtocolReason(rawCode: code.rawValue, arguments: Self.sampleArguments(for: code))
            XCTAssertFalse(reason.chineseText.isEmpty, "\(code)")
            XCTAssertEqual(reason.localizedText, reason.chineseText, "\(code)")
        }
        for code in [ProtocolReasonCode.windowPullFailed, .fullScreenExitFailed, .applicationWindowNotInAccessibility] {
            let unnamed = ProtocolReason(code, "")
            XCTAssertTrue(unnamed.localizedText.contains("该应用"), "\(code)")
            XCTAssertEqual(unnamed.localizedText, unnamed.chineseText, "\(code)")
        }
    }

    func testUnknownOrMalformedReasonShowsTheGeneralText() {
        XCTAssertEqual(ProtocolReason(rawCode: 60_000, arguments: ["x"]).localizedText, Self.generalText)
        XCTAssertEqual(
            ProtocolReason(rawCode: ProtocolReasonCode.windowPullFailed.rawValue, arguments: []).localizedText,
            "Mac 返回了这个版本不认识的原因（代码 108），请把 App 更新到最新版本"
        )
    }

    func testResultTextsUseTheCodeAndOtherwiseTheTextOfAnOlderMac() {
        let oldText = "旧版 Mac 的原因"
        let newText = "新版 Mac 的原因"
        func paste(_ reason: ProtocolReason?) -> ClipboardPasteResultPayload {
            var payload = ClipboardPasteResultPayload(sequenceNumber: 1, succeeded: false, message: reason == nil ? oldText : newText)
            payload.reason = reason
            return payload
        }
        XCTAssertEqual(paste(nil).localizedMessage, oldText)
        XCTAssertEqual(paste(ProtocolReason(.pasteTimedOut)).localizedMessage, "Mac 处理超时，未粘贴")
        XCTAssertEqual(paste(ProtocolReason(rawCode: 60_000)).localizedMessage, Self.generalText)

        XCTAssertEqual(UnlockMacResponsePayload(status: .stillLocked, message: oldText).localizedMessage, oldText)
        XCTAssertEqual(
            UnlockMacResponsePayload(status: .stillLocked, reason: ProtocolReason(.unlockStillLocked)).localizedMessage,
            "Mac 仍处于锁屏状态，可能密码错误，请重试"
        )

        XCTAssertEqual(FileTransferResultPayload(transferID: 1, failureReason: oldText).localizedFailureReason, oldText)
        XCTAssertEqual(
            FileTransferResultPayload(transferID: 1, reason: ProtocolReason(.macDiskFull)).localizedFailureReason,
            "Mac 磁盘空间不足"
        )
        XCTAssertNil(FileTransferResultPayload(transferID: 1, sha256: Data(count: 32), finalFileName: "a.txt").localizedFailureReason)

        XCTAssertEqual(FileTransferListResultPayload(requestID: 1, unavailableReason: oldText).localizedUnavailableReason, oldText)
        XCTAssertEqual(
            FileTransferListResultPayload(requestID: 1, reason: ProtocolReason(.fileTransferTurnedOff)).localizedUnavailableReason,
            "Mac 关闭了文件传输"
        )
        XCTAssertNil(FileTransferListResultPayload(requestID: 1, entries: []).localizedUnavailableReason)
    }

    func testAuthenticationRejectionTexts() {
        func rejection(_ reason: ProtocolReason) -> String {
            AuthenticationResultPayload(isAuthenticated: false, reason: reason).localizedRejectionText
        }
        XCTAssertEqual(rejection(ProtocolReason(.authenticationFailed)), Self.pairingKeyMismatchText)
        XCTAssertEqual(rejection(ProtocolReason(.unexpectedMessage, "11")), Self.pairingKeyMismatchText)
        XCTAssertEqual(
            rejection(ProtocolReason(.protocolVersionMismatch, "10", "9")),
            "连接失败：协议版本不匹配：客户端 v10，服务端 v9"
        )
        XCTAssertEqual(rejection(ProtocolReason(rawCode: 60_000)), "连接失败：" + Self.generalText)

        // A Mac before protocol 9 sends only text; the phone shows what it showed before.
        for message in [
            "HMAC 校验失败",
            "协议版本不匹配：客户端 v9，服务端 v8",
            "  协议版本不匹配：客户端 v9，服务端 v5\n",
            "拒绝未认证连接发送的消息（type=0x11）",
            "",
        ] {
            XCTAssertEqual(
                AuthenticationResultPayload(isAuthenticated: false, message: message).localizedRejectionText,
                ConnectionErrorFormatter.formatAuthenticationRejection(serverMessage: message),
                message
            )
        }
    }

    @MainActor
    private static func makeClient(suiteName: String) -> KoalaSessionClient {
        let defaults = UserDefaults(suiteName: suiteName)!
        return KoalaSessionClient(hostStore: SavedHostStore(defaults: defaults), isSimulatorEnvironment: false)
    }

    @MainActor
    func testWindowNoticesFollowTheCodeAndForAnOlderMacTheWideningText() async throws {
        let suiteName = "KoalaTestSuite.ReasonNotice.\(UUID().uuidString)"
        let client = Self.makeClient(suiteName: suiteName)
        defer {
            client.disconnect()
            UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName)
        }

        /// A shown notice arrives through a main-actor task; a hidden one is decided before any task starts.
        func notice(succeeded: Bool, message: String, reason: ProtocolReason?, expectShown: Bool) async throws -> String? {
            client.windowActionNotice = nil
            client.publishWindowActionNoticeIfNeeded(succeeded: succeeded, message: message, reason: reason)
            if expectShown {
                for _ in 0..<100 where client.windowActionNotice == nil {
                    try await Task.sleep(nanoseconds: 10_000_000)
                }
            } else {
                try await Task.sleep(nanoseconds: 50_000_000)
            }
            return client.windowActionNotice?.text
        }

        let widened = ProtocolReason(.displayWidenedForWindow, "740", "740")
        let widenedByCode = try await notice(succeeded: true, message: "旧文字", reason: widened, expectShown: true)
        XCTAssertEqual(widenedByCode, "这个窗口最窄 740 pt，手机屏已放宽到 740 pt 以完整显示", "a widening code is shown with its own text")

        let movedByCode = try await notice(
            succeeded: true, message: widened.chineseText, reason: ProtocolReason(.windowMoved), expectShown: false
        )
        XCTAssertNil(movedByCode, "a success without widening is not shown, even if the text mentions it")

        let failedByCode = try await notice(
            succeeded: false, message: "旧文字", reason: ProtocolReason(.windowPullFailed, "SampleApp"), expectShown: true
        )
        XCTAssertEqual(failedByCode, "SampleApp 的窗口没能移到手机屏")

        let unknownOnSuccess = try await notice(
            succeeded: true, message: "新版 Mac 的放宽提示", reason: ProtocolReason(rawCode: 60_000), expectShown: true
        )
        XCTAssertEqual(unknownOnSuccess, Self.generalText, "an unknown code on success falls back to the widening text rule")

        let widenedByOldMac = try await notice(succeeded: true, message: widened.chineseText, reason: nil, expectShown: true)
        XCTAssertEqual(widenedByOldMac, "这个窗口最窄 740 pt，手机屏已放宽到 740 pt 以完整显示", "an older Mac's widening text is shown")

        let movedByOldMac = try await notice(succeeded: true, message: "窗口移动完成", reason: nil, expectShown: false)
        XCTAssertNil(movedByOldMac, "an older Mac's success is not shown")

        let failedByOldMac = try await notice(succeeded: false, message: "旧版 Mac 的原因", reason: nil, expectShown: true)
        XCTAssertEqual(failedByOldMac, "旧版 Mac 的原因")
    }

    @MainActor
    func testUnlockFeedbackShowsTheCodeOrTheTextOfAnOlderMac() {
        let suiteName = "KoalaTestSuite.ReasonUnlock.\(UUID().uuidString)"
        let client = Self.makeClient(suiteName: suiteName)
        defer {
            client.disconnect()
            UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName)
        }
        var response = UnlockMacResponsePayload(status: .stillLocked, message: "旧文字")
        response.reason = ProtocolReason(.unlockStillLocked)
        client.applyUnlockMacResponse(response)
        XCTAssertEqual(client.latestUnlockFeedback?.message, "Mac 仍处于锁屏状态，可能密码错误，请重试")
        client.applyUnlockMacResponse(UnlockMacResponsePayload(status: .stillLocked, message: "旧版 Mac 的原因"))
        XCTAssertEqual(client.latestUnlockFeedback?.message, "旧版 Mac 的原因")
    }
}
