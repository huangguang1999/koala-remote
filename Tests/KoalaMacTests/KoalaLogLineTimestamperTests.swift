import XCTest
import Darwin
@testable import KoalaMacKit

final class KoalaLogLineTimestamperTests: XCTestCase {
    private let fixedTimeZone = TimeZone(secondsFromGMT: 8 * 3600)!

    private func makeFixedDate(
        year: Int = 2026,
        month: Int = 12,
        day: Int = 18,
        hour: Int = 14,
        minute: Int = 3,
        second: Int = 5,
        millisecond: Int = 123
    ) -> Date {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = fixedTimeZone
        var components = DateComponents()
        components.year = year
        components.month = month
        components.day = day
        components.hour = hour
        components.minute = minute
        components.second = second
        components.nanosecond = millisecond * 1_000_000
        return calendar.date(from: components)!
    }

    /// 覆盖：一块数据在行中间断开，直到遇到 0x0A 才拼成完整行加时间戳写出。
    func testChunkSplitInMiddleOfLineBuffersUntilNewline() {
        var timestamper = KoalaLogLineTimestamper(timeZone: fixedTimeZone)
        let t1 = makeFixedDate(second: 5, millisecond: 100)
        let t2 = makeFixedDate(second: 5, millisecond: 250)

        let out1 = timestamper.processChunk(Data("[Session] 客户端".utf8), timestamp: t1)
        XCTAssertTrue(out1.isEmpty, "未遇到换行符前应缓存不完整半行")
        XCTAssertTrue(timestamper.hasPendingPartialLine)

        let out2 = timestamper.processChunk(Data("已连接\n".utf8), timestamp: t2)
        XCTAssertFalse(timestamper.hasPendingPartialLine)
        XCTAssertEqual(
            String(decoding: out2, as: UTF8.self),
            "[12-18 14:03:05.250] [Session] 客户端已连接\n"
        )
        XCTAssertTrue(timestamper.flushRemaining(timestamp: t2).isEmpty)
    }

    /// 覆盖：数据块恰好断开在多字节 UTF-8 字符（3 字节中文与 4 字节 Emoji）中间，不产生任何乱码替换符。
    func testChunkSplitInsideMultibyteUTF8CharactersPreservesExactBytes() {
        var timestamper = KoalaLogLineTimestamper(timeZone: fixedTimeZone)
        let timestamp = makeFixedDate(month: 12, day: 18, hour: 14, minute: 3, second: 5, millisecond: 123)

        let originalLine = "手机屏🐨状态🖥️正常\n"
        let fullBytes = Array(originalLine.utf8)
        // "随" 为 3 字节 (0..<3)，"🐨" 为 4 字节；故意在每个多字节字符内部逐段切开
        let cutOffsets = [0, 1, 2, 5, 7, 10, 12, 15, 18, fullBytes.count]

        var collected = Data()
        for index in 0..<(cutOffsets.count - 1) {
            let slice = Data(fullBytes[cutOffsets[index]..<cutOffsets[index + 1]])
            collected.append(timestamper.processChunk(slice, timestamp: timestamp))
        }

        let decoded = String(decoding: collected, as: UTF8.self)
        XCTAssertFalse(decoded.contains("\u{FFFD}"), "不得因跨块切分损坏多字节 UTF-8 字符")
        XCTAssertEqual(decoded, "[12-18 14:03:05.123] 手机屏🐨状态🖥️正常\n")
    }

    /// 覆盖：单块数据内包含多行，以及包含空行（连续 0x0A）。
    func testMultipleLinesAndEmptyLinesInSingleChunk() {
        var timestamper = KoalaLogLineTimestamper(timeZone: fixedTimeZone)
        let timestamp = makeFixedDate(month: 1, day: 5, hour: 9, minute: 7, second: 2, millisecond: 8)

        let input = Data("第一行\n\n第三行\n\n".utf8)
        let output = timestamper.processChunk(input, timestamp: timestamp)

        XCTAssertEqual(
            String(decoding: output, as: UTF8.self),
            "[01-05 09:07:02.008] 第一行\n" +
            "[01-05 09:07:02.008] \n" +
            "[01-05 09:07:02.008] 第三行\n" +
            "[01-05 09:07:02.008] \n"
        )
        XCTAssertFalse(timestamper.hasPendingPartialLine)
        XCTAssertTrue(timestamper.flushRemaining(timestamp: timestamp).isEmpty)
    }

    /// 覆盖：结束时存在未以换行结尾的剩余半行，关闭刷新时将其补上时间戳写出。
    func testFlushRemainingWritesTrailingPartialLineOnClose() {
        var timestamper = KoalaLogLineTimestamper(timeZone: fixedTimeZone)
        let t1 = makeFixedDate(second: 10, millisecond: 111)
        let t2 = makeFixedDate(second: 10, millisecond: 999)

        let firstOut = timestamper.processChunk(Data("完整行\n末尾半行无换行".utf8), timestamp: t1)
        XCTAssertEqual(
            String(decoding: firstOut, as: UTF8.self),
            "[12-18 14:03:10.111] 完整行\n"
        )
        XCTAssertTrue(timestamper.hasPendingPartialLine)

        let flushed = timestamper.flushRemaining(timestamp: t2)
        XCTAssertEqual(
            String(decoding: flushed, as: UTF8.self),
            "[12-18 14:03:10.999] 末尾半行无换行"
        )
        XCTAssertFalse(timestamper.hasPendingPartialLine)
        XCTAssertTrue(timestamper.flushRemaining(timestamp: t2).isEmpty)
    }

    /// 覆盖：从一对独立 POSIX 管道读数据并加时间戳写进临时文件（不重定向测试进程自身的 stdout）。
    func testPipeRelayReadsFromPipeAndWritesTimestampedLinesToTemporaryFile() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("koala-log-timestamper-pipe-test-\(UUID().uuidString)", isDirectory: true)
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
        var pipeWriteFD = pipeFDs[1]
        defer {
            if pipeWriteFD >= 0 {
                close(pipeWriteFD)
            }
        }

        let fixedDate = makeFixedDate(month: 12, day: 18, hour: 14, minute: 3, second: 5, millisecond: 123)
        let relayFinished = expectation(description: "后台管道日志转发线程完成")

        KoalaLogRedirector.startTimestampingPipeRelay(
            pipeReadFD: pipeReadFD,
            outputFileFD: outputFD,
            timeZone: fixedTimeZone,
            now: { fixedDate },
            onCompletion: { relayFinished.fulfill() }
        )

        func writeChunk(_ bytes: [UInt8]) {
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
        }

        let utf8LineBytes = Array("[Video] 清晰帧重发 1 次🐨\n\n第二行\n残留半行".utf8)
        // 在 UTF-8 多字节字符中间拆成两段写入管道，短暂休眠确保后台线程发生分次 read
        let splitIndex = Array("[Video] 清晰".utf8).count - 1
        writeChunk(Array(utf8LineBytes[0..<splitIndex]))
        usleep(15_000)
        writeChunk(Array(utf8LineBytes[splitIndex..<utf8LineBytes.count]))

        // 关闭写端触发 EOF
        close(pipeWriteFD)
        pipeWriteFD = -1

        wait(for: [relayFinished], timeout: 5.0)

        let writtenText = try String(contentsOf: logFileURL, encoding: .utf8)
        let expected =
            "[12-18 14:03:05.123] [Video] 清晰帧重发 1 次🐨\n" +
            "[12-18 14:03:05.123] \n" +
            "[12-18 14:03:05.123] 第二行\n" +
            "[12-18 14:03:05.123] 残留半行"
        XCTAssertEqual(writtenText, expected)
    }

    /// 覆盖：关闭写端并等待转发完成时，没有末尾换行的最后半行也能带时间戳写进文件，且写端被 `/dev/null` 覆盖后继续写入不会出错也不会污染日志。
    func testCloseWriteEndAndWaitFlushesTrailingHalfLineWithoutNewline() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("koala-log-timestamper-drain-halfline-\(UUID().uuidString)", isDirectory: true)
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
        defer {
            if pipeWriteFD >= 0 {
                close(pipeWriteFD)
            }
        }

        let fixedDate = makeFixedDate(month: 12, day: 18, hour: 15, minute: 30, second: 0, millisecond: 456)
        let relay = KoalaLogRedirector.startTimestampingPipeRelay(
            pipeReadFD: pipeReadFD,
            outputFileFD: outputFD,
            timeZone: fixedTimeZone,
            now: { fixedDate }
        )

        let payload = Array(
            ("[Koala] 正在归还虚拟显示器上的窗口...\n" +
             "[Koala] 虚拟显示器已销毁，服务已干净退出。").utf8
        )
        payload.withUnsafeBytes { rawBuffer in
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

        let completed = relay.closeWriteEndAndWait(writeFD: pipeWriteFD, timeout: 2.0)
        XCTAssertTrue(completed, "管道写端无其他引用时应在读到 EOF 并写完最后半行后立即返回 true")

        // 验证写端已被 dup2 到 /dev/null：后续写入不会报 EBADF/EPIPE，也不会进入日志文件
        let lateBytes = Array("退出收尾之后的额外写入\n".utf8)
        let lateWritten = lateBytes.withUnsafeBytes { rawBuffer -> Int in
            guard let base = rawBuffer.baseAddress else { return -1 }
            return Darwin.write(pipeWriteFD, base, rawBuffer.count)
        }
        XCTAssertEqual(lateWritten, lateBytes.count, "写端被 /dev/null 覆盖后继续写入应静默成功")

        let writtenText = try String(contentsOf: logFileURL, encoding: .utf8)
        let expected =
            "[12-18 15:30:00.456] [Koala] 正在归还虚拟显示器上的窗口...\n" +
            "[12-18 15:30:00.456] [Koala] 虚拟显示器已销毁，服务已干净退出。"
        XCTAssertEqual(writtenText, expected)
    }

    /// 覆盖：当有另一个 fd 一直持有管道写端导致 EOF 不到来时，关闭写端并等待会在超时后返回 false，不会卡死。
    func testCloseWriteEndAndWaitReturnsAfterTimeoutWhenAnotherFDHoldsWriteEnd() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("koala-log-timestamper-drain-timeout-\(UUID().uuidString)", isDirectory: true)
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
        var extraHoldingWriteFD = dup(pipeWriteFD)
        XCTAssertGreaterThanOrEqual(extraHoldingWriteFD, 0)
        defer {
            if extraHoldingWriteFD >= 0 {
                close(extraHoldingWriteFD)
            }
            if pipeWriteFD >= 0 {
                close(pipeWriteFD)
            }
        }

        let fixedDate = makeFixedDate(month: 12, day: 18, hour: 15, minute: 31, second: 12, millisecond: 789)
        let relay = KoalaLogRedirector.startTimestampingPipeRelay(
            pipeReadFD: pipeReadFD,
            outputFileFD: outputFD,
            timeZone: fixedTimeZone,
            now: { fixedDate }
        )

        let payload = Array("退出前完整行\n被持有的未换行半行".utf8)
        payload.withUnsafeBytes { rawBuffer in
            guard let base = rawBuffer.baseAddress else { return }
            let written = Darwin.write(pipeWriteFD, base, rawBuffer.count)
            XCTAssertEqual(written, rawBuffer.count)
        }

        let timeout: TimeInterval = 0.12
        let startUptime = ProcessInfo.processInfo.systemUptime
        let completed = relay.closeWriteEndAndWait(writeFD: pipeWriteFD, timeout: timeout)
        let elapsed = ProcessInfo.processInfo.systemUptime - startUptime

        XCTAssertFalse(completed, "存在其他 fd 持有写端导致读不到 EOF 时，应在超时后返回 false")
        XCTAssertGreaterThanOrEqual(elapsed, timeout * 0.85, "应等待至接近指定超时时间")
        XCTAssertLessThan(elapsed, 1.5, "超时后必须及时返回，不能卡死")

        // 清理额外持有的写端 fd，确认原 pipeWriteFD 已脱离管道，关闭额外 fd 即可触发 EOF 并让后台线程干净退出
        close(extraHoldingWriteFD)
        extraHoldingWriteFD = -1
        XCTAssertTrue(relay.waitForCompletion(timeout: 2.0))

        let writtenText = try String(contentsOf: logFileURL, encoding: .utf8)
        XCTAssertEqual(
            writtenText,
            "[12-18 15:31:12.789] 退出前完整行\n" +
            "[12-18 15:31:12.789] 被持有的未换行半行"
        )
    }
}
