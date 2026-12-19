import XCTest
@testable import KoalaMacKit

final class VideoDiagnosticsReporterTests: XCTestCase {
    private final class MutableClock {
        var now: TimeInterval
        init(now: TimeInterval = 0) {
            self.now = now
        }
    }

    /// 验证全部 6 项诊断计数的汇总及日志字符串格式与规范示例一致。
    func testCountsAggregationAndExactLogFormatting() {
        let clock = MutableClock(now: 10.0)
        var loggedLines: [String] = []
        let reporter = VideoDiagnosticsReporter(
            minimumInterval: 5.0,
            clock: { clock.now },
            onLog: { loggedLines.append($0) }
        )

        // 对应示例：发送积压跳过 3 帧，编码器丢弃 1 帧（动态 0、清晰 1、完整画面 0），清晰帧重发 1 次，静止后补发完整画面 1 次
        reporter.recordBacklogSkip()
        reporter.recordBacklogSkip()
        reporter.recordBacklogSkip()
        reporter.recordEncoderDrop(.refinement)
        reporter.recordRefinementRetry()
        reporter.recordStationaryFullFrameRecovery()

        XCTAssertTrue(loggedLines.isEmpty, "事件发生当下不得逐帧打日志")

        clock.now = 15.0
        reporter.flushIfDue()

        XCTAssertEqual(
            loggedLines,
            ["[Video] 近 5 秒：发送积压跳过 3 帧，编码器丢弃 1 帧（动态 0、清晰 1、完整画面 0），清晰帧重发 1 次，静止后补发完整画面 1 次"]
        )

        // 再验证三类编码器丢弃同时发生时的总数相加
        clock.now = 20.0
        reporter.recordEncoderDrop(.motion)
        reporter.recordEncoderDrop(.motion)
        reporter.recordEncoderDrop(.refinement)
        reporter.recordEncoderDrop(.fullFrame)
        reporter.recordEncoderDrop(.fullFrame)
        reporter.recordEncoderDrop(.fullFrame)

        clock.now = 25.0
        reporter.flushIfDue()

        XCTAssertEqual(loggedLines.count, 2)
        XCTAssertEqual(
            loggedLines[1],
            "[Video] 近 5 秒：发送积压跳过 0 帧，编码器丢弃 6 帧（动态 2、清晰 1、完整画面 3），清晰帧重发 0 次，静止后补发完整画面 0 次"
        )
    }

    /// 验证最多每 5 秒输出一行，且事件停止后约 5 秒（6 秒以内）通过到期刷新输出剩余计数。
    func testFiveSecondThrottlingAndTrailingFlushWithinSixSecondsAfterEventsStop() {
        let clock = MutableClock(now: 100.0)
        var emitted: [(time: TimeInterval, line: String)] = []
        let reporter = VideoDiagnosticsReporter(
            minimumInterval: 5.0,
            clock: { clock.now },
            onLog: { line in
                emitted.append((clock.now, line))
            }
        )

        // 第一轮：100.0s ~ 104.9s 内持续产生事件，期间不能输出任何日志
        for step in 0..<50 {
            clock.now = 100.0 + Double(step) * 0.1
            reporter.recordBacklogSkip()
            reporter.flushIfDue()
            XCTAssertTrue(emitted.isEmpty, "未满 5 秒节流窗口时不应输出日志（当前 t=\(clock.now)）")
        }

        // 到 105.0s 满 5 秒窗口，输出第一行（汇总 50 帧跳过）
        clock.now = 105.0
        reporter.flushIfDue()
        XCTAssertEqual(emitted.count, 1)
        XCTAssertEqual(emitted[0].time, 105.0, accuracy: 0.0001)
        XCTAssertTrue(emitted[0].line.contains("发送积压跳过 50 帧"))

        // 第二轮：105.3s 发生一次丢帧后事件彻底停止，检查剩余延迟 <= 5.0s（在 6 秒要求以内）
        clock.now = 105.3
        reporter.recordEncoderDrop(.motion)
        XCTAssertEqual(emitted.count, 1)
        guard let remainingDelay = reporter.remainingDelayUntilFlush() else {
            return XCTFail("存在未输出计数时应提供尾随刷新延迟")
        }
        XCTAssertLessThan(remainingDelay, 6.0)
        XCTAssertEqual(remainingDelay, 5.0, accuracy: 0.0001)

        // 109.9s 时距上一行（105.0s）及本批起点（105.3s）尚未满 5 秒，仍不输出
        clock.now = 109.9
        reporter.flushIfDue()
        XCTAssertEqual(emitted.count, 1)

        // 110.3s（事件停止后 5.0 秒 < 6 秒，距上一行 5.3 秒 >= 5 秒）输出剩余计数
        clock.now = 110.3
        reporter.flushIfDue()
        XCTAssertEqual(emitted.count, 2)
        XCTAssertGreaterThanOrEqual(emitted[1].time - emitted[0].time, 5.0)
        XCTAssertLessThanOrEqual(emitted[1].time - 105.3, 6.0)
        XCTAssertTrue(emitted[1].line.contains("编码器丢弃 1 帧（动态 1、清晰 0、完整画面 0）"))
    }

    /// 验证所有计数均为 0 时绝不输出日志。
    func testDoesNotOutputWhenAllCountsAreZero() {
        let clock = MutableClock(now: 0.0)
        var loggedLines: [String] = []
        let reporter = VideoDiagnosticsReporter(
            minimumInterval: 5.0,
            clock: { clock.now },
            onLog: { loggedLines.append($0) }
        )

        XCTAssertNil(reporter.remainingDelayUntilFlush())
        for timestamp in [0.0, 5.0, 10.0, 30.0] {
            clock.now = timestamp
            XCTAssertNil(reporter.flushIfDue())
        }
        XCTAssertNil(reporter.flushForStop())
        XCTAssertTrue(loggedLines.isEmpty)

        // 输出过一轮并清零后，后续无新事件时也不再输出
        clock.now = 40.0
        reporter.recordRefinementRetry()
        clock.now = 45.0
        XCTAssertNotNil(reporter.flushIfDue())
        XCTAssertEqual(loggedLines.count, 1)

        clock.now = 50.0
        XCTAssertNil(reporter.flushIfDue())
        XCTAssertNil(reporter.flushForStop())
        XCTAssertEqual(loggedLines.count, 1)
    }

    /// 验证停止采集时即使未满 5 秒也会立即输出剩余非零计数，且输出后清零不重复输出。
    func testStopFlushesRemainingNonZeroCountsImmediately() {
        let clock = MutableClock(now: 50.0)
        var loggedLines: [String] = []
        let reporter = VideoDiagnosticsReporter(
            minimumInterval: 5.0,
            clock: { clock.now },
            onLog: { loggedLines.append($0) }
        )

        reporter.recordBacklogSkip()
        reporter.recordEncoderDrop(.fullFrame)
        reporter.recordStationaryFullFrameRecovery()

        // 仅过去 1.2 秒（未满 5 秒节流窗口）即停止采集
        clock.now = 51.2
        XCTAssertNil(reporter.flushIfDue())
        XCTAssertTrue(loggedLines.isEmpty)

        let stopFlushed = reporter.flushForStop()
        XCTAssertNotNil(stopFlushed)
        XCTAssertEqual(
            loggedLines,
            ["[Video] 近 5 秒：发送积压跳过 1 帧，编码器丢弃 1 帧（动态 0、清晰 0、完整画面 1），清晰帧重发 0 次，静止后补发完整画面 1 次"]
        )
        XCTAssertTrue(reporter.pendingCounts.isZero)
        XCTAssertNil(reporter.remainingDelayUntilFlush())

        // 再次调用停止不会重复输出
        XCTAssertNil(reporter.flushForStop())
        XCTAssertEqual(loggedLines.count, 1)
    }
}
