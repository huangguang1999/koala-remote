import XCTest
import Darwin
@testable import KoalaMacKit

final class PairingOutputFileTests: XCTestCase {
    private var tempDir: URL!

    override func setUpWithError() throws {
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("koala-pairing-out-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tempDir)
    }

    private func mode(at url: URL) throws -> mode_t {
        var info = stat()
        XCTAssertEqual(stat(url.path, &info), 0)
        return info.st_mode & 0o777
    }

    func testWritesNewFileWith0600Permissions() throws {
        let target = tempDir.appendingPathComponent("pairing.txt")
        let pairing = "koala://pair?host=127.0.0.1&port=47800&tls=0&key=\(String(repeating: "ab", count: 32))"
        // 宽松 umask 下也必须得到 0600。
        let previousUmask = umask(0)
        defer { umask(previousUmask) }

        try PairingOutputFileWriter.write(pairingURI: pairing, toPath: target.path)

        XCTAssertEqual(try String(contentsOf: target, encoding: .utf8), pairing)
        XCTAssertEqual(try mode(at: target), 0o600)
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: tempDir.path).filter { $0 != "pairing.txt" }
        XCTAssertTrue(leftovers.isEmpty, "不应留下临时文件：\(leftovers)")
    }

    func testOverwritingExistingWiderFileReplacesItWith0600AndNewContent() throws {
        let target = tempDir.appendingPathComponent("pairing.txt")
        try Data("old-content".utf8).write(to: target)
        XCTAssertEqual(chmod(target.path, 0o644), 0)
        XCTAssertEqual(try mode(at: target), 0o644)

        let pairing = "koala://pair?host=127.0.0.1&port=47800&tls=0&key=\(String(repeating: "cd", count: 32))"
        try PairingOutputFileWriter.write(pairingURI: pairing, toPath: target.path)

        XCTAssertEqual(try String(contentsOf: target, encoding: .utf8), pairing)
        XCTAssertEqual(try mode(at: target), 0o600, "替换旧的 0644 文件后仍必须是 0600")
    }

    func testMissingDirectoryFailsWithoutLeavingFilesAndErrorOmitsSecret() throws {
        let missingDir = tempDir.appendingPathComponent("does-not-exist", isDirectory: true)
        let target = missingDir.appendingPathComponent("pairing.txt")
        let pairing = "koala://pair?host=127.0.0.1&port=47800&tls=0&key=\(String(repeating: "ef", count: 32))"

        XCTAssertThrowsError(try PairingOutputFileWriter.write(pairingURI: pairing, toPath: target.path)) { error in
            let description = error.localizedDescription
            XCTAssertTrue(description.contains(missingDir.path))
            XCTAssertFalse(description.contains(String(repeating: "ef", count: 32)), "错误信息不得包含配对串密钥")
            XCTAssertFalse(description.contains("koala://"), "错误信息不得包含配对串")
            guard case PairingOutputFileError.writeFailed(let path, let reason) = error else {
                return XCTFail("预期 PairingOutputFileError.writeFailed，实际为 \(error)")
            }
            XCTAssertEqual(path, target.path)
            XCTAssertFalse(reason.isEmpty)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: target.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: missingDir.path), "不应自动创建不存在的目录")
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: tempDir.path).isEmpty)
    }

    func testDirectoryPathAsTargetFailsAndKeepsDirectory() throws {
        let directoryTarget = tempDir.appendingPathComponent("pairing-dir", isDirectory: true)
        try FileManager.default.createDirectory(at: directoryTarget, withIntermediateDirectories: true)
        let pairing = "koala://pair?host=127.0.0.1&port=47800&tls=0&key=\(String(repeating: "12", count: 32))"

        XCTAssertThrowsError(try PairingOutputFileWriter.write(pairingURI: pairing, toPath: directoryTarget.path))
        var isDirectory: ObjCBool = false
        XCTAssertTrue(FileManager.default.fileExists(atPath: directoryTarget.path, isDirectory: &isDirectory))
        XCTAssertTrue(isDirectory.boolValue)
    }
}
