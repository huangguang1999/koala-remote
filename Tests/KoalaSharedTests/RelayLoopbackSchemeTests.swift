import XCTest
@testable import KoalaShared

final class RelayLoopbackSchemeTests: XCTestCase {
    func testPlainWsAcceptedOnlyForLoopbackHosts() throws {
        let loopbackURLs = [
            "ws://127.0.0.1:9900/relay",
            "ws://127.0.0.1",
            "ws://localhost:8080/koala-relay",
            "ws://LOCALHOST/relay",
            "ws://localhost.:8080/relay",
            "ws://[::1]:8080/relay",
            "ws://[::1]/relay",
            "WS://127.0.0.1:9900/relay"
        ]
        for raw in loopbackURLs {
            XCTAssertNoThrow(try RelayConfiguration(url: raw), "回环地址应允许 ws://：\(raw)")
        }
        let normalized = try RelayConfiguration(url: "WS://127.0.0.1:9900/relay/")
        XCTAssertEqual(normalized.url, "ws://127.0.0.1:9900/relay")
    }

    func testPlainWsRejectedForNonLoopbackHostsWithClearReason() {
        let nonLoopbackURLs = [
            "ws://relay.example.com/koala-relay",
            "ws://mac.example.net:8080/relay",
            "ws://mac.example.net:8080/x",
            "ws://100.64.1.10/relay",
            "ws://[2001:db8::1]:8080/relay",
            "ws://127.0.0.2:8080/relay",
            "ws://127.0.0.1.evil.example/relay",
            "ws://localhost.evil.example/relay",
            "ws://evil-localhost/relay",
            "ws://0.0.0.0:8080/relay"
        ]
        for raw in nonLoopbackURLs {
            XCTAssertThrowsError(try RelayConfiguration(url: raw), "非回环地址必须拒绝 ws://：\(raw)") { error in
                guard case RelayConfigurationError.unsupportedScheme(let scheme) = error else {
                    return XCTFail("预期 unsupportedScheme，实际为 \(error)（\(raw)）")
                }
                XCTAssertEqual(scheme, "ws")
                let description = error.localizedDescription
                XCTAssertTrue(description.contains("wss://"), "错误文案应说明需要 wss://：\(description)")
                XCTAssertTrue(description.contains("回环"), "错误文案应说明原因：\(description)")
            }
        }
        XCTAssertFalse(RelayConfiguration.isLoopbackWebSocketHost("127.0.0.2"))
        XCTAssertFalse(RelayConfiguration.isLoopbackWebSocketHost("sub.localhost"))
        XCTAssertTrue(RelayConfiguration.isLoopbackWebSocketHost("127.0.0.1"))
        XCTAssertTrue(RelayConfiguration.isLoopbackWebSocketHost("[::1]"))
        XCTAssertTrue(RelayConfiguration.isLoopbackWebSocketHost("localhost"))
    }

    func testWssStillAcceptedForAnyHost() throws {
        let urls = [
            "wss://relay.example.com/koala-relay",
            "wss://192.0.2.10:8443/relay",
            "wss://[2001:db8::1]/relay",
            "wss://127.0.0.1:9900/relay"
        ]
        for raw in urls {
            XCTAssertNoThrow(try RelayConfiguration(url: raw), "wss:// 任意主机都应接受：\(raw)")
        }
        let normalized = try RelayConfiguration(url: "wss://relay.example.com/koala-relay/")
        XCTAssertEqual(normalized.url, "wss://relay.example.com/koala-relay")
    }

    func testInvalidSchemeMessageNamesWssAndLoopbackException() {
        for raw in ["https://relay.example.com", "http://127.0.0.1:9900"] {
            XCTAssertThrowsError(try RelayConfiguration(url: raw)) { error in
                guard case RelayConfigurationError.unsupportedScheme(let scheme) = error else {
                    return XCTFail("预期 unsupportedScheme，实际为 \(error)")
                }
                XCTAssertFalse(scheme.isEmpty)
                let description = error.localizedDescription
                XCTAssertTrue(description.contains("wss://"))
                XCTAssertTrue(description.contains("回环"))
            }
        }
        XCTAssertTrue(RelayConfigurationError.invalidURL("x").localizedDescription.contains("wss://"))
    }

    func testDecodingStoredConfigurationWithNonLoopbackWsFails() throws {
        let json = Data(#"{"url":"ws://relay.example.com/koala-relay","token":"t"}"#.utf8)
        XCTAssertThrowsError(try JSONDecoder().decode(RelayConfiguration.self, from: json)) { error in
            guard case RelayConfigurationError.unsupportedScheme(let scheme) = error else {
                return XCTFail("预期 unsupportedScheme，实际为 \(error)")
            }
            XCTAssertEqual(scheme, "ws")
        }
    }
}
