import XCTest
import KoalaShared
@testable import KoalaMacKit

final class RelayLoopbackSchemeMacTests: XCTestCase {
    private var tempDir: URL!

    override func setUpWithError() throws {
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("koala-relay-loopback-mac-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tempDir)
    }

    func testMacRelayFileStoreAcceptsLoopbackWsAndRejectsNonLoopbackWs() throws {
        let store = RelayConfigurationFileStore(fileURL: tempDir.appendingPathComponent("relay.json"))

        // 回环地址的 ws:// 仍允许（Mac 端与手机端共用同一校验）。
        let loopback = try store.save(url: "ws://127.0.0.1:9900/relay", tokenInput: "{{SECRET_loopbacktoken}}")
        XCTAssertEqual(loopback.url, "ws://127.0.0.1:9900/relay")
        let loopbackV6 = try store.save(url: "ws://[::1]:9900/relay", tokenInput: "{{SECRET_loopbacktoken}}")
        XCTAssertEqual(loopbackV6.url, "ws://[::1]:9900/relay")
        let savedBefore = try XCTUnwrap(store.loadState().configurationIfLoaded)

        // 非回环地址的 ws:// 被拒绝，原文件保持完好，错误不泄露令牌。
        let sensitiveToken = "{{SECRET_rejectedtoken}}"
        for badURL in ["ws://relay.example.com/koala-relay", "ws://mac.example.net:8080/relay", "ws://mac.example.net/relay"] {
            XCTAssertThrowsError(try store.save(url: badURL, tokenInput: sensitiveToken)) { error in
                let combinedText = "\(error.localizedDescription) | \(error) | \(String(reflecting: error))"
                XCTAssertFalse(combinedText.contains(sensitiveToken), "错误描述不得泄露令牌")
                XCTAssertTrue(error.localizedDescription.contains("wss://"), "错误应说明需要 wss://：\(combinedText)")
                XCTAssertTrue(error.localizedDescription.contains("回环"), "错误应说明原因：\(combinedText)")
            }
        }
        XCTAssertEqual(try XCTUnwrap(store.loadState().configurationIfLoaded), savedBefore)

        // wss:// 非回环地址照常接受。
        let wss = try store.save(url: "wss://relay.example.com/koala-relay", tokenInput: nil)
        XCTAssertEqual(wss.url, "wss://relay.example.com/koala-relay")
    }

    func testServeArgumentsRejectNonLoopbackWsRelayConfigWithoutLeakingToken() throws {
        let configURL = tempDir.appendingPathComponent("relay.json")
        let dummyToken = "{{SECRET_wsrelaytoken}}"
        let json = #"{"url": "ws://relay.example.com/koala-relay", "token": "\#(dummyToken)"}"#
        try json.write(to: configURL, atomically: true, encoding: .utf8)

        XCTAssertThrowsError(try MacServerOptions.parseServeArguments(["--relay-config", configURL.path])) { error in
            XCTAssertFalse(error.localizedDescription.contains(dummyToken))
            XCTAssertTrue(error.localizedDescription.contains("wss://"))
            XCTAssertTrue(error.localizedDescription.contains("回环"))
        }

        // 回环地址的 ws:// 配置文件仍可加载（本地测试用）。
        let loopbackJSON = #"{"url": "ws://127.0.0.1:9900/koala-relay", "token": "\#(dummyToken)"}"#
        try loopbackJSON.write(to: configURL, atomically: true, encoding: .utf8)
        let parsed = try MacServerOptions.parseServeArguments(["--relay-config", configURL.path])
        guard case .options(let options) = parsed else {
            return XCTFail("Expected parsed options")
        }
        XCTAssertEqual(options.relayConfiguration?.url, "ws://127.0.0.1:9900/koala-relay")
    }
}

private extension RelayConfigurationLoadState {
    var configurationIfLoaded: RelayConfiguration? {
        if case .loaded(let configuration) = self { return configuration }
        return nil
    }
}
