import Network
import XCTest
import KoalaShared
@testable import KoalaMacKit

/// The Koala menu bar app looks these texts up in `mac/App/Localizable.xcstrings`, whose keys are the
/// Simplified Chinese source texts. `swift test`, like `koala-mac`, has no String Catalog, so every lookup
/// returns its key: each expected value below is the text the code produced before it went through the
/// catalog, which a Mac set to Simplified Chinese still shows.
final class MacAppLocalizedTextTests: XCTestCase {
    func testConnectionPathTitlesAreTheChineseDisplayTitles() {
        for path in SessionConnectionPath.allCases {
            XCTAssertEqual(path.localizedTitle, path.displayTitle)
        }
    }

    func testRelayStoreErrorMessagesAreTheChineseErrorDescriptions() {
        let errors: [RelayConfigurationStoreError] = [
            .emptyURL, .invalidURL, .unsupportedScheme, .missingHost, .unexpectedQueryOrFragment, .fileReadFailed,
            .invalidJSONFormat("解析失败"), .writeFailed("编码失败"),
        ]
        for error in errors {
            XCTAssertEqual(error.localizedMessage, error.errorDescription, "\(error)")
        }
    }

    func testListenerFailureTextsAreUnchanged() {
        XCTAssertEqual(
            MacStreamServer.describeListenerFailure(error: .posix(.EADDRINUSE), port: 47800),
            "端口 47800 已被占用，可能已有另一个服务正在运行。"
        )
        XCTAssertEqual(MacStreamServer.describeListenerFailure(error: .posix(.EACCES), port: 47800), "没有权限监听端口 47800。")
        XCTAssertEqual(MacStreamServer.describeListenerFailure(error: .posix(.EPERM), port: 47800), "没有权限监听端口 47800。")
        let other = NWError.posix(.ENETDOWN)
        XCTAssertEqual(
            MacStreamServer.describeListenerFailure(error: other, port: 47800),
            "监听端口 47800 失败（\(other.localizedDescription)）。"
        )
    }
}
