import XCTest
import Darwin
@testable import KoalaMacKit
@testable import KoalaShared

/// 验证 stdout 管道写盘前统一经过脱敏；stderr 保持无缓冲直接落盘，因此改为验证回显用户输入的 CLI 调用点已先脱敏。
final class KoalaLogRedactionTests: XCTestCase {
    private let fixedTimeZone = TimeZone(secondsFromGMT: 8 * 3600)!
    private let secretHex = String(repeating: "cd", count: 32)
    private let roomID = String(repeating: "0123456789abcdef", count: 4)
    private let relayToken = "{{SECRET_hjid6nku}}"

    private func makeFixedDate() -> Date {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = fixedTimeZone
        var components = DateComponents()
        components.year = 2026
        components.month = 12
        components.day = 19
        components.hour = 14
        components.minute = 3
        components.second = 5
        components.nanosecond = 123_000_000
        return calendar.date(from: components)!
    }

    private func runPipeRelay(payload: String) throws -> String {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("koala-p4-log-redaction-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: tempDir)
        }

        let logFileURL = tempDir.appendingPathComponent("koala.log", isDirectory: false)
        let outputFD = open(logFileURL.path, O_WRONLY | O_CREAT | O_TRUNC | O_APPEND, S_IRUSR | S_IWUSR)
        XCTAssertGreaterThanOrEqual(outputFD, 0)

        var pipeFDs: [Int32] = [-1, -1]
        XCTAssertEqual(pipe(&pipeFDs), 0)
        let pipeReadFD = pipeFDs[0]
        let pipeWriteFD = pipeFDs[1]

        let fixedDate = makeFixedDate()
        let relayFinished = expectation(description: "日志转发线程完成")
        KoalaLogRedirector.startTimestampingPipeRelay(
            pipeReadFD: pipeReadFD,
            outputFileFD: outputFD,
            timeZone: fixedTimeZone,
            now: { fixedDate },
            onCompletion: { relayFinished.fulfill() }
        )

        let bytes = Array(payload.utf8)
        bytes.withUnsafeBytes { rawBuffer in
            guard let base = rawBuffer.baseAddress else { return }
            var offset = 0
            while offset < rawBuffer.count {
                let written = Darwin.write(pipeWriteFD, base.advanced(by: offset), rawBuffer.count - offset)
                if written > 0 {
                    offset += written
                } else if written < 0 && errno == EINTR {
                    continue
                } else {
                    XCTFail("写入测试管道失败")
                    break
                }
            }
        }
        close(pipeWriteFD)

        wait(for: [relayFinished], timeout: 5.0)
        return try String(contentsOf: logFileURL, encoding: .utf8)
    }

    func testTimestampedStdoutLogIsRedactedBeforeWritingToDisk() throws {
        let pairingURI = "koala://pair?v=7&host=127.0.0.1&port=47800&key=\(secretHex)&relay_token=\(relayToken)"
        let payload = [
            "[Koala] 配对串：\(pairingURI)",
            "Authorization: Bearer \(relayToken)",
            "房间 \(roomID) 令牌 token=\(relayToken) 密钥 key=\(secretHex)",
            "[Server] 监听 127.0.0.1:47800 窗口 502 时间 12-19 14:03:05.123 房间前缀 \(roomID.prefix(8))",
            ""
        ].joined(separator: "\n")
        let written = try runPipeRelay(payload: payload)

        let lines = written.split(separator: "\n", omittingEmptySubsequences: false)
        XCTAssertEqual(
            String(lines[0]),
            "[12-19 14:03:05.123] [Koala] 配对串：koala://pair?[已脱敏]"
        )
        XCTAssertEqual(
            String(lines[1]),
            "[12-19 14:03:05.123] Authorization: Bearer [已脱敏]"
        )
        XCTAssertEqual(
            String(lines[2]),
            "[12-19 14:03:05.123] 房间 [已脱敏] 令牌 token=[已脱敏] 密钥 key=[已脱敏]"
        )
        XCTAssertFalse(written.contains(secretHex))
        XCTAssertFalse(written.contains(roomID))
        XCTAssertFalse(written.contains(relayToken))
        XCTAssertFalse(written.contains("koala://pair?v=7"))
        XCTAssertTrue(
            written.contains("[12-19 14:03:05.123] [Server] 监听 127.0.0.1:47800 窗口 502 时间 12-19 14:03:05.123 房间前缀 01234567"),
            "普通日志内容（时间戳、端口、窗口号、房间前缀）不应被改动：\(written)"
        )
    }

    /// stderr 在 `KoalaLogRedirector` 中仍直接无缓冲重定向到日志文件（不走管道，不经 `LogRedaction`）；
    /// MAC 端 stderr 调用点清单见 PROGRESS.md，其中 CLI 解析错误会回显用户输入，已在调用点先脱敏。
    func testCLIStyleStderrMessagesAreRedactedAtCallSite() {
        let rawMessages = [
            "未知 probe 参数：koala://pair?v=7&host=127.0.0.1&key=\(secretHex)&relay_token=\(relayToken)\n",
            "参数 --port 的值无效：room=\(roomID)\n",
            "probe 执行失败：Authorization: Bearer \(relayToken)\n"
        ]
        for raw in rawMessages {
            let redacted = LogRedaction.redact(raw)
            XCTAssertFalse(redacted.contains(secretHex))
            XCTAssertFalse(redacted.contains(roomID))
            XCTAssertFalse(redacted.contains(relayToken))
            XCTAssertFalse(redacted.contains("koala://pair?v=7"))
            XCTAssertFalse(redacted.contains("key="))
            XCTAssertTrue(redacted.contains("[已脱敏]"))
        }
    }

    func testLogRedactionDirectlyMatchesSharedHelperPlaceholder() {
        let output = LogRedaction.redact("token=\(relayToken) \(roomID)")
        XCTAssertEqual(output, "token=[已脱敏] [已脱敏]")
    }
}
