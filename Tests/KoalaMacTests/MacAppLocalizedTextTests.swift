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

    /// macOS 27 renamed the Accessibility page of System Settings; the setup window shows the name of the
    /// macOS it runs on.
    func testAccessibilityPageNameFollowsTheMacOSVersion() {
        XCTAssertEqual(SystemSettingsPageName.accessibility(macOSMajorVersion: 26), "辅助功能")
        XCTAssertEqual(SystemSettingsPageName.accessibility(macOSMajorVersion: 27), "设备控制和数据访问")
        XCTAssertEqual(SystemSettingsPageName.accessibility(macOSMajorVersion: 28), "设备控制和数据访问")
    }

    func testRelayStoreErrorMessagesAreTheChineseErrorDescriptions() {
        let errors: [RelayConfigurationStoreError] = [
            .emptyURL, .invalidURL, .unsupportedScheme, .missingHost, .unexpectedQueryOrFragment, .fileReadFailed,
            .writeFailed("编码失败"),
        ] + Self.relayJSONProblems.map { .invalidJSONFormat($0) }
        for error in errors {
            XCTAssertEqual(error.localizedMessage, error.errorDescription, "\(error)")
        }
        for problem in Self.relayJSONProblems {
            XCTAssertEqual(problem.localizedMessage, problem.chineseText, "\(problem)")
        }
    }

    /// The store words a failed save in the app's language; here, as in `koala-mac`, that is the Chinese text
    /// it wrote before.
    func testRelayStoreWriteFailureDetailIsUnchanged() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("KoalaMacAppLocalizedText-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let blockingFile = directory.appendingPathComponent("not-a-directory")
        try Data().write(to: blockingFile)
        let store = RelayConfigurationFileStore(
            fileURL: blockingFile.appendingPathComponent("config").appendingPathComponent("relay.json")
        )
        XCTAssertThrowsError(try store.save(url: "wss://relay.example.com", tokenInput: nil)) { error in
            XCTAssertEqual(error as? RelayConfigurationStoreError, .writeFailed("无法创建配置目录"))
            XCTAssertEqual((error as? RelayConfigurationStoreError)?.localizedMessage, "保存中继配置失败：无法创建配置目录")
        }
    }

    /// What the menu bar app shows when `MacStreamServer.start()` fails is, on a Mac set to Simplified
    /// Chinese, the error's own description, which `koala-mac serve` prints.
    func testServerStartFailureTextsAreTheErrorDescriptions() {
        let errors: [Error] = [
            PairingSecurityError.keyTooShort(byteCount: 1234),
            PairingSecurityError.randomGenerationFailed(-25300),
            PairingSecurityError.fileOperationFailed("open(/tmp/koala/pairing.key): Permission denied"),
            TransportError.invalidPort(0),
            TransportError.missingSecretForTLS,
            PairingSecurityError.invalidSessionNonce,
            NWError.posix(.EADDRINUSE),
            CocoaError(.fileWriteNoPermission),
        ]
        for error in errors {
            XCTAssertEqual(MacStreamServer.localizedStartFailure(error), error.localizedDescription, "\(error)")
        }
        XCTAssertEqual(
            MacStreamServer.localizedStartFailure(PairingSecurityError.keyTooShort(byteCount: 1234)),
            "配对密钥长度不足：1234 字节（最少需要 16 字节 / 128 位）"
        )
        XCTAssertEqual(MacStreamServer.localizedStartFailure(TransportError.invalidPort(0)), "非法端口号：0")
    }

    private static let relayJSONProblems: [RelayJSONProblem] = [
        .missingField("url"), .typeMismatch(fieldPath: "url"), .typeMismatch(fieldPath: ""),
        .valueMissing(fieldPath: "token"), .valueMissing(fieldPath: ""), .notAJSONObject, .unparsable,
    ]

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
