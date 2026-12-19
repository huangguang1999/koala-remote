import XCTest
@testable import KoalaShared

final class KoalaIdentifiersTests: XCTestCase {
    func testQueueLabelPrefixIsNeutral() {
        XCTAssertEqual(KoalaIdentifiers.queueLabelPrefix, "koala")
        XCTAssertEqual(KoalaIdentifiers.queueLabel("relaypump"), "koala.relaypump")
        XCTAssertEqual(KoalaIdentifiers.queueLabel("server.overflowing-panel-monitor"), "koala.server.overflowing-panel-monitor")
    }

    func testLogSubsystemUsesBundleIdentifierWhenPresent() {
        XCTAssertEqual(KoalaIdentifiers.logSubsystem(bundleIdentifier: "com.example.koala"), "com.example.koala")
        XCTAssertEqual(KoalaIdentifiers.logSubsystem(bundleIdentifier: "com.example.koala.mac"), "com.example.koala.mac")
    }

    func testLogSubsystemFallsBackWhenBundleIdentifierIsMissingOrEmpty() {
        XCTAssertEqual(KoalaIdentifiers.logSubsystem(bundleIdentifier: nil), "koala")
        XCTAssertEqual(KoalaIdentifiers.logSubsystem(bundleIdentifier: ""), "koala")
        XCTAssertEqual(KoalaIdentifiers.fallbackLogSubsystem, "koala")
    }

    func testCurrentProcessLogSubsystemIsNeverEmpty() {
        XCTAssertFalse(KoalaIdentifiers.logSubsystem.isEmpty)
    }
}
