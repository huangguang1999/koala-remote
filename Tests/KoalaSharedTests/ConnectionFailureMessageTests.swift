import Network
import XCTest
@testable import KoalaShared

/// `ConnectionErrorFormatter.format` and `formatUSBListenerError` print the same Simplified Chinese text on the
/// Mac and in `koala-mac` as before they were built on `ConnectionFailureMessage`, and each error maps to the case
/// the iPhone app looks up in its own language.
final class ConnectionFailureMessageTests: XCTestCase {
    private struct Row {
        let error: Error
        var isTLS = false
        var duringAuthentication = false
        var hasReachedReady = false
        var wasAuthenticated = false
        let message: ConnectionFailureMessage
        let text: String
    }

    func testFormatterKeepsItsChineseTextAndMapsEveryErrorToItsMessage() {
        let refused = NWError.posix(.ECONNREFUSED)
        let inUse = NWError.posix(.EADDRINUSE)
        let reset = NWError.posix(.ECONNRESET)
        let io = NWError.posix(.EIO)
        let custom = NSError(domain: "CustomTestDomain", code: 42, userInfo: [NSLocalizedDescriptionKey: "synthetic-fault-42"])
        let raw = ConnectionErrorFormatter.rawErrorText
        let keyMismatch = "TLS 或认证失败：配对密钥不匹配，请重新扫码"
        let rows: [Row] = [
            Row(error: RelayConnectionError.macOffline, message: .relay(.macOffline), text: "Mac 不在线：中继上没有这台 Mac"),
            Row(
                error: RelayConnectionError.unexpectedHTTPStatus(503),
                message: .relay(.unexpectedHTTPStatus(503)),
                text: "连不上中继服务器（HTTP 503）"
            ),
            Row(
                error: RelayConfigurationError.missingHost,
                message: .invalidRelayConfiguration(.missingHost),
                text: "中继配置无效：中继地址缺少主机名"
            ),
            Row(
                error: PairingSecurityError.invalidPairingString(.invalidPort("abc")),
                message: .invalidPairingString(.invalidPort("abc")),
                text: "配对串格式错误：port 参数无效（abc）"
            ),
            Row(
                error: PairingSecurityError.keyTooShort(byteCount: 8),
                message: .pairingKeyTooShort(byteCount: 8),
                text: "配对串格式错误：配对密钥长度不足（8 字节，最少需要 16 字节）"
            ),
            Row(error: PairingSecurityError.authenticationFailed, message: .keyMismatch, text: keyMismatch),
            Row(error: PairingSecurityError.serverAuthenticationFailed, message: .keyMismatch, text: keyMismatch),
            Row(
                error: PairingSecurityError.protocolVersionMismatch(clientVersion: 9, serverVersion: 8),
                message: .protocolVersionMismatch(phoneVersion: 9, macVersion: 8),
                text: "协议版本不匹配：手机 v9，Mac v8"
            ),
            Row(
                error: PairingSecurityError.invalidSessionNonce,
                message: .pairingFailure(detail: "会话随机数无效，无法派生解锁会话密钥"),
                text: "配对或认证发生异常（会话随机数无效，无法派生解锁会话密钥）"
            ),
            Row(error: TransportError.connectionTimedOut, message: .timedOut, text: "连接超时：不在同一网络，或者防火墙拦住了"),
            Row(
                error: TransportError.connectionClosed, hasReachedReady: true, wasAuthenticated: true,
                message: .closedByMac, text: "连接已关闭：Mac 端结束了连接"
            ),
            Row(error: TransportError.connectionClosed, message: .timedOut, text: "连接超时：不在同一网络，或者防火墙拦住了"),
            Row(
                error: TransportError.connectionClosed, isTLS: true, duringAuthentication: true, hasReachedReady: true,
                message: .keyMismatch, text: keyMismatch
            ),
            Row(
                error: TransportError.connectionClosed, hasReachedReady: true,
                message: .closedBeforeAuthentication, text: "认证未完成，连接已中断，请确认 Mac 服务正常或重新扫码"
            ),
            Row(error: TransportError.invalidPort(0), message: .invalidPort(0), text: "配对串格式错误：端口号无效（0）"),
            Row(error: TransportError.missingSecretForTLS, message: .keyMismatch, text: keyMismatch),
            Row(
                error: TransportError.connectionFailed("detail-a"),
                message: .connectionSetupFailed(detail: "detail-a"),
                text: "连接失败：底层网络建立异常（detail-a）"
            ),
            Row(
                error: TransportError.socketWriteFailed("detail-b"),
                message: .sendFailed(detail: "detail-b"),
                text: "连接中断：数据发送失败（detail-b）"
            ),
            Row(
                error: NWError.dns(-65554), message: .hostNotResolved,
                text: "网络不可达：不在同一网络，或者防火墙拦住了（无法解析主机地址）"
            ),
            Row(error: NWError.tls(-9806), message: .keyMismatch, text: keyMismatch),
            Row(error: refused, message: .connectionRefused, text: "连接被拒绝：Mac 服务没运行或端口不对"),
            Row(error: NWError.posix(.ETIMEDOUT), message: .timedOut, text: "连接超时：不在同一网络，或者防火墙拦住了"),
            Row(error: NWError.posix(.EHOSTUNREACH), message: .networkUnreachable, text: "网络不可达：不在同一网络，或者防火墙拦住了"),
            Row(
                error: inUse, message: .localPortInUse(detail: raw(inUse)),
                text: "本地端口被占用，请稍后重试或重启 App（\(raw(inUse))）"
            ),
            Row(error: reset, isTLS: true, duringAuthentication: true, message: .keyMismatch, text: keyMismatch),
            Row(
                error: reset, hasReachedReady: true, wasAuthenticated: true,
                message: .closedByMac, text: "连接已关闭：Mac 端结束了连接"
            ),
            Row(
                error: reset, message: .resetByPeer(detail: raw(reset)),
                text: "连接被对端中断，请确认 Mac 服务状态后重试（\(raw(reset))）"
            ),
            Row(error: io, message: .networkFailure(detail: raw(io)), text: "连接失败：网络通信异常（\(raw(io))）"),
            Row(
                error: NSError(domain: NSPOSIXErrorDomain, code: Int(ECONNREFUSED)),
                message: .connectionRefused, text: "连接被拒绝：Mac 服务没运行或端口不对"
            ),
            Row(error: NSError(domain: NSOSStatusErrorDomain, code: -9806), message: .keyMismatch, text: keyMismatch),
            Row(
                error: custom, message: .unknownNetworkError(detail: "synthetic-fault-42"),
                text: "连接失败：发生未知网络错误（synthetic-fault-42）"
            ),
        ]
        for row in rows {
            let message = ConnectionErrorFormatter.message(
                for: row.error,
                isTLS: row.isTLS,
                duringAuthentication: row.duringAuthentication,
                hasReachedReady: row.hasReachedReady,
                wasAuthenticated: row.wasAuthenticated
            )
            XCTAssertEqual(message, row.message, "\(row.error)")
            let text = ConnectionErrorFormatter.format(
                row.error,
                isTLS: row.isTLS,
                duringAuthentication: row.duringAuthentication,
                hasReachedReady: row.hasReachedReady,
                wasAuthenticated: row.wasAuthenticated
            )
            XCTAssertEqual(text, row.text, "\(row.error)")
            XCTAssertEqual(message.chineseText, row.text, "\(row.error)")
        }

        // A detail is worded by the function the caller passes, and by the error's own description otherwise.
        XCTAssertEqual(
            ConnectionErrorFormatter.message(for: custom, describe: { _ in "worded-by-caller" }),
            .unknownNetworkError(detail: "worded-by-caller")
        )
    }

    func testUSBListenerTextIsUnchangedAndMapsEveryErrorToItsMessage() {
        let io = NWError.posix(.EIO)
        let custom = NSError(domain: "CustomTestDomain", code: 7, userInfo: [NSLocalizedDescriptionKey: "synthetic-fault-7"])
        let rows: [(Error, ConnectionFailureMessage, String)] = [
            (NWError.posix(.EADDRINUSE), .usbPortInUse(port: 47801), "USB 端口 47801 被占用，请稍后重试或重启 App"),
            (
                NSError(domain: NSPOSIXErrorDomain, code: Int(EADDRINUSE)), .usbPortInUse(port: 47801),
                "USB 端口 47801 被占用，请稍后重试或重启 App"
            ),
            (
                NWError.posix(.EACCES), .usbPortPermissionDenied(port: 47801),
                "没有权限监听 USB 端口 47801，请检查网络权限或重启 App"
            ),
            (
                NWError.posix(.EPERM), .usbPortPermissionDenied(port: 47801),
                "没有权限监听 USB 端口 47801，请检查网络权限或重启 App"
            ),
            (
                NWError.posix(.EADDRNOTAVAIL), .usbLoopbackUnavailable(port: 47801),
                "本机回环地址暂不可用，无法监听 USB 端口 47801，请稍后重试"
            ),
            (
                io, .usbListenerFailed(detail: ConnectionErrorFormatter.rawErrorText(io)),
                "USB 监听启动异常，请稍后重试或重启 App（\(ConnectionErrorFormatter.rawErrorText(io))）"
            ),
            (
                custom, .usbListenerFailed(detail: "synthetic-fault-7"),
                "USB 监听启动异常，请稍后重试或重启 App（synthetic-fault-7）"
            ),
        ]
        for (error, expectedMessage, expectedText) in rows {
            XCTAssertEqual(ConnectionErrorFormatter.usbListenerMessage(for: error, port: 47801), expectedMessage, "\(error)")
            XCTAssertEqual(ConnectionErrorFormatter.formatUSBListenerError(error, port: 47801), expectedText, "\(error)")
        }
    }

    func testPairingStringProblemsKeepTheirChineseText() throws {
        let key = String(repeating: "ab", count: 16)
        let parsed: [(String, PairingStringProblem)] = [
            ("   ", .empty),
            ("koala://wronghost?key=\(key)", .wrongPath),
            ("koala://pair", .missingParameters),
            ("koala://pair?host=127.0.0.1&port=47800", .missingKey),
            ("koala://pair?host=127.0.0.1&port=abc&key=\(key)", .invalidPort("abc")),
            ("koala://pair?host=127.0.0.1&key=\(key)&usb=maybe", .invalidUSB("maybe")),
            ("koala://pair?host=127.0.0.1&key=\(key)&usb=1&usb_port=99999", .invalidUSBPort("99999")),
            ("koala://pair?host=127.0.0.1&key=\(key)&relay=ftp://relay.example.com", .invalidRelay),
            ("not-a-hex-key", .neitherPairingStringNorKey),
        ]
        for (input, problem) in parsed {
            XCTAssertThrowsError(try PairingCredentials.parse(pairingString: input), input) { error in
                XCTAssertEqual(error as? PairingSecurityError, .invalidPairingString(problem), input)
            }
        }

        let texts: [(PairingStringProblem, String)] = [
            (.empty, "输入为空"),
            (.unparsableURI, "URI 解析失败"),
            (.wrongPath, "配对串路径无效（应以 koala://pair 开头）"),
            (.missingParameters, "缺少配对参数"),
            (.missingKey, "缺少有效 key 参数"),
            (.invalidPort("abc"), "port 参数无效（abc）"),
            (.invalidUSB("maybe"), "usb 参数无效（maybe）"),
            (.invalidUSBPort("99999"), "usb_port 参数无效（99999）"),
            (.invalidRelay, "relay 参数无效"),
            (.neitherPairingStringNorKey, "既不是 koala:// 配对串，也不是合法十六进制密钥"),
            (.savedKeyCorrupted, "保存的密钥格式损坏"),
        ]
        for (problem, text) in texts {
            XCTAssertEqual(problem.chineseText, text)
            XCTAssertEqual(PairingSecurityError.invalidPairingString(problem).errorDescription, "配对串格式无效：\(text)")
            XCTAssertEqual(ConnectionErrorFormatter.format(PairingSecurityError.invalidPairingString(problem)), "配对串格式错误：\(text)")
        }
    }

    /// A relay settings file that cannot be used names the problem; `koala-mac` prints the same Chinese text as
    /// before the problem became a value.
    func testRelayJSONProblemsKeepTheirChineseText() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("KoalaRelayJSONProblem-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let files: [(String, RelayJSONProblem, String)] = [
            (#"{"token":"x"}"#, .missingField("url"), "缺少字段 url"),
            (#"{"url":5}"#, .typeMismatch(fieldPath: "url"), "字段类型不匹配（url）"),
            ("[]", .typeMismatch(fieldPath: ""), "字段类型不匹配（根对象）"),
            (#"{"url":null}"#, .valueMissing(fieldPath: "url"), "字段值为空（url）"),
            ("not json", .notAJSONObject, "不是合法的 JSON 对象"),
        ]
        for (index, (content, problem, text)) in files.enumerated() {
            let fileURL = directory.appendingPathComponent("relay-\(index).json")
            try Data(content.utf8).write(to: fileURL)
            XCTAssertThrowsError(try RelayConfiguration.loadFromJSONFile(at: fileURL), content) { error in
                XCTAssertEqual(error as? RelayConfigurationError, .invalidJSONFormat(problem), content)
                XCTAssertEqual(error.localizedDescription, "中继配置文件 JSON 格式无效：\(text)", content)
            }
            XCTAssertEqual(problem.chineseText, text)
        }
        XCTAssertEqual(RelayJSONProblem.unparsable.chineseText, "解析失败")
    }

    func testUSBSelectionNoticesKeepTheirChineseText() {
        XCTAssertEqual(
            USBSelectionNotice.unpaired.chineseText,
            "插着的这台 Mac 还没和这台手机配对，请在那台 Mac 上打开配对二维码扫码"
        )
        XCTAssertEqual(
            USBSelectionNotice.usbMacDiffers(displayName: "Mac Studio").chineseText,
            "USB 上连着「Mac Studio」，要切换请在设置里选它"
        )
    }
}
