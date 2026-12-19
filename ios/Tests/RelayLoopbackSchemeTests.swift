import XCTest
import KoalaShared
@testable import Koala

final class RelayLoopbackSchemeTests: XCTestCase {
    func testPhoneAcceptsPlainWsOnlyForLoopbackRelayHosts() throws {
        for raw in [
            "ws://127.0.0.1:9900/relay",
            "ws://localhost:8080/koala-relay",
            "ws://[::1]:8080/relay"
        ] {
            let configuration = try RelayConfiguration(url: raw, token: "{{SECRET_phoneLooptoken}}")
            XCTAssertTrue(configuration.url.hasPrefix("ws://"), "回环地址应允许 ws://：\(raw)")
        }
    }

    func testPhoneRejectsNonLoopbackPlainWsWithReasonAndWithoutTokenLeak() throws {
        let token = "{{SECRET_phoneWstoken}}"
        for raw in [
            "ws://relay.example.com/koala-relay",
            "ws://mac.example.net:8080/relay",
            "ws://mac.example.net:8080/x",
            "ws://[2001:db8::1]:8080/relay"
        ] {
            XCTAssertThrowsError(try RelayConfiguration(url: raw, token: token)) { error in
                guard case RelayConfigurationError.unsupportedScheme(let scheme) = error else {
                    return XCTFail("预期 unsupportedScheme，实际为 \(error)（\(raw)）")
                }
                XCTAssertEqual(scheme, "ws")
                let description = error.localizedDescription
                XCTAssertTrue(description.contains("wss://"))
                XCTAssertTrue(description.contains("回环"))
                XCTAssertFalse(description.contains(token), "错误文案不得包含令牌")
                let combined = "\(error) | \(String(reflecting: error))"
                XCTAssertFalse(combined.contains(token))
            }
        }
    }

    func testPhonePairingStringWithNonLoopbackWsRelayIsRejected() throws {
        let key = Data(repeating: 0x5A, count: 32).map { String(format: "%02x", $0) }.joined()
        let raw = "koala://pair?v=2&host=192.0.2.10&port=47800&tls=1&key=\(key)&relay=ws%3A%2F%2Frelay.example.com%2Fkoala-relay"
        // 配对串解析层沿用既有的包装错误（relay 参数无效），不暴露令牌；底层校验原因由中继配置错误文案给出。
        XCTAssertThrowsError(try PairingCredentials.parse(pairingString: raw)) { error in
            XCTAssertFalse(error.localizedDescription.contains("relay.example.com"), "错误文案不应回显中继地址")
        }
        let formatted = ConnectionErrorFormatter.format(RelayConfigurationError.unsupportedScheme("ws"))
        XCTAssertTrue(formatted.contains("wss://"))
        XCTAssertTrue(formatted.contains("回环"))
        let loopbackRaw = "koala://pair?v=2&host=192.0.2.10&port=47800&tls=1&key=\(key)&relay=ws%3A%2F%2F127.0.0.1%3A9900%2Fkoala-relay"
        let parsed = try PairingCredentials.parse(pairingString: loopbackRaw)
        XCTAssertEqual(parsed.relayConfiguration?.url, "ws://127.0.0.1:9900/koala-relay")
    }
}
