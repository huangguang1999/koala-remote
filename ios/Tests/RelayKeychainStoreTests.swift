import XCTest
@testable import Koala

final class RelayKeychainStoreTests: XCTestCase {
    func testServiceNameIsDerivedFromBundleIdentifier() {
        XCTAssertEqual(
            SystemRelayKeychainStore.serviceName(bundleIdentifier: "com.example.koala"),
            "com.example.koala.relay-configuration.v1"
        )
        XCTAssertEqual(
            SystemRelayKeychainStore.serviceName(bundleIdentifier: "com.example.koala.mac"),
            "com.example.koala.mac.relay-configuration.v1"
        )
    }

    func testServiceNameFallsBackWhenBundleIdentifierIsMissingOrEmpty() {
        XCTAssertEqual(
            SystemRelayKeychainStore.serviceName(bundleIdentifier: nil),
            "koala.relay-configuration.v1"
        )
        XCTAssertEqual(
            SystemRelayKeychainStore.serviceName(bundleIdentifier: ""),
            "koala.relay-configuration.v1"
        )
    }

    func testDefaultServiceNameMatchesRunningBundleIdentifierRule() {
        XCTAssertEqual(
            SystemRelayKeychainStore.defaultServiceName,
            SystemRelayKeychainStore.serviceName(bundleIdentifier: Bundle.main.bundleIdentifier)
        )
        XCTAssertTrue(SystemRelayKeychainStore.defaultServiceName.hasSuffix(".relay-configuration.v1"))
    }
}
