import XCTest
import KoalaShared
@testable import Koala

final class ManualConnectionTLSTests: XCTestCase {
    func testNonLoopbackManualHostDefaultsTLSOn() {
        for input in [
            "192.0.2.10:47800",
            "mac.example.net:47800",
            "100.64.1.10:47800",
            "studio.example.com:47800",
            "[2001:db8::1]:47800",
            "2001:db8::1"
        ] {
            XCTAssertTrue(
                ConnectionHomeView.defaultUseTLSOverride(forManualHostPort: input),
                "非回环地址默认应开启 TLS：\(input)"
            )
        }
    }

    func testLoopbackManualHostDefaultsTLSOff() {
        for input in [
            "127.0.0.1:47800",
            "127.0.0.1",
            "localhost:47800",
            "[::1]:47800",
            "::1"
        ] {
            XCTAssertFalse(
                ConnectionHomeView.defaultUseTLSOverride(forManualHostPort: input),
                "回环地址默认保持 TLS 关闭：\(input)"
            )
        }
    }

    func testEmptyManualHostFallsBackToLoopbackAndKeepsTLSOff() {
        // parseHostAndPort 对空输入回退到 127.0.0.1。
        let (host, _) = PairingCredentials.parseHostAndPort("   ")
        XCTAssertTrue(PairingCredentials.isLoopbackHost(host))
        XCTAssertFalse(ConnectionHomeView.defaultUseTLSOverride(forManualHostPort: "   "))
    }
}
