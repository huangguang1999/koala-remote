import XCTest
@testable import KoalaShared

final class LogRedactionTests: XCTestCase {
    private let placeholder = LogRedaction.defaultPlaceholder
    private let secretHex = String(repeating: "ab", count: 32)
    private let roomID = String(repeating: "0123456789abcdef", count: 4)
    private let fakeRelayToken = "fake-relay-token-9f3c2a"

    // MARK: - 正例：敏感内容会被替换

    func testPairingURIIsRedactedIncludingKeyAndRelayToken() {
        let uri = "koala://pair?v=7&host=127.0.0.1&port=47800&tls=0&key=\(secretHex)&name=Mac&relay=wss%3A%2F%2Frelay.example.com%2Fx&relay_token=\(fakeRelayToken)"
        let output = LogRedaction.redact("打开配对串 \(uri) 结束")
        XCTAssertFalse(output.contains(secretHex))
        XCTAssertFalse(output.contains(fakeRelayToken))
        XCTAssertFalse(output.contains("wss%3A%2F%2Frelay.example.com"))
        XCTAssertEqual(output, "打开配对串 koala://pair?\(placeholder) 结束")
    }

    func testStandaloneQueryParametersAreRedacted() {
        let input = "url=/v1/phone?room=\(roomID)&token=\(fakeRelayToken)&relay_token=\(fakeRelayToken)&key=\(secretHex)&port=47800"
        let output = LogRedaction.redact(input)
        XCTAssertEqual(
            output,
            "url=/v1/phone?room=\(placeholder)&token=\(placeholder)&relay_token=\(placeholder)&key=\(placeholder)&port=47800"
        )
    }

    func testRoomQueryParameterCanUsePrefixReplacement() {
        let input = "/v1/mac?room=\(roomID)&x=1"
        let output = LogRedaction.redact(input, roomReplacement: String(roomID.prefix(8)))
        XCTAssertEqual(output, "/v1/mac?room=01234567&x=1")
    }

    func testBearerTokenIsRedacted() {
        let output = LogRedaction.redact("Authorization: Bearer \(fakeRelayToken)\nnext line")
        XCTAssertEqual(output, "Authorization: Bearer \(placeholder)\nnext line")
    }

    func testLongHexStringIsRedacted() {
        let seventyTwo = String(repeating: "0f", count: 36)
        let output = LogRedaction.redact("key=\(secretHex) room \(roomID) hash \(seventyTwo)")
        XCTAssertEqual(output, "key=\(placeholder) room \(placeholder) hash \(placeholder)")
        XCTAssertFalse(output.contains(roomID))
    }

    func testExplicitRoomIdentifierUsesPrefixReplacement() {
        let output = LogRedaction.redact(
            "[Relay] /v1/mac?room=\(roomID) 断开",
            roomIdentifier: roomID,
            roomReplacement: String(roomID.prefix(8))
        )
        XCTAssertEqual(output, "[Relay] /v1/mac?room=01234567 断开")
    }

    func testExplicitSensitiveValuesAreRedactedForAllVariants() {
        let sensitive = "Secret Token"
        let input = "原值 Secret Token 小写 secret token 编码 Secret%20Token"
        let output = LogRedaction.redact(
            input,
            sensitiveValues: [sensitive],
            expandSensitiveValueVariants: true
        )
        XCTAssertEqual(output, "原值 \(placeholder) 小写 \(placeholder) 编码 \(placeholder)")
    }

    func testJSONSecretFieldsAreRedacted() {
        let input = "{\"url\":\"wss://relay.example.com/x\",\"token\":\"\(fakeRelayToken)\",\"room\":\"\(roomID)\"}"
        let output = LogRedaction.redact(input)
        XCTAssertEqual(
            output,
            "{\"url\":\"wss://relay.example.com/x\",\"token\":\"\(placeholder)\",\"room\":\"\(placeholder)\"}"
        )
    }

    func testCustomPlaceholderIsHonored() {
        let output = LogRedaction.redact(
            "Bearer \(fakeRelayToken) key=\(secretHex) \(roomID)",
            placeholder: "[已隐藏]"
        )
        XCTAssertEqual(output, "Bearer [已隐藏] key=[已隐藏] [已隐藏]")
    }

    // MARK: - 反例：普通日志内容保持不变

    func testTimestampsAndPortsAreNotDamaged() {
        let input = "[12-18 14:03:05.250] [Server] 监听 127.0.0.1:47800 端口 47801 时间 2026-12-19T06:03:05.123Z"
        XCTAssertEqual(LogRedaction.redact(input), input)
    }

    func testWindowNumbersAndOrdinaryNumbersAreNotDamaged() {
        let input = "窗口 502 编号 12345 帧率 60 码率 12.50 Mbps 大小 440×956 次数 12345678901234567890"
        XCTAssertEqual(LogRedaction.redact(input), input)
    }

    func testShortHexStringsAndRoomPrefixAreNotDamaged() {
        let input = "房间前缀 45f86845 会话 ID 7 错误码 0x1F 短哈希 deadbeef pictureInPicture 0xdeadbeef"
        XCTAssertEqual(LogRedaction.redact(input), input)
    }

    func testUUIDIsNotDamaged() {
        let input = "tunnel 123e4567-e89b-12d3-a456-426614174000 已清理"
        XCTAssertEqual(LogRedaction.redact(input), input)
    }

    func testOrdinaryWordsContainingKeyOrTokenAreNotDamaged() {
        let input = "keyboard=on hotkey=cmd monkey=3 tokenizer=ok relay_status=connected room_type=lan"
        XCTAssertEqual(LogRedaction.redact(input), input)
    }

    func testOrdinaryURLWithoutSecretQueryParametersIsUnchanged() {
        let input = "GET https://relay.example.com/healthz?verbose=1 HTTP/1.1 200 OK"
        XCTAssertEqual(LogRedaction.redact(input), input)
    }

    func testEmptyInputAndIdempotence() {
        XCTAssertEqual(LogRedaction.redact(""), "")
        let once = LogRedaction.redact("Bearer abc \(secretHex) koala://pair?key=\(secretHex)")
        XCTAssertEqual(LogRedaction.redact(once), once)
    }
}
