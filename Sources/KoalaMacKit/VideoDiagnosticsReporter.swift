import Foundation

/// 视频采集与编码阶段的诊断计数汇总。
internal struct VideoDiagnosticCounts: Equatable, Sendable {
    internal var backlogSkippedFrames: Int = 0
    internal var encoderDroppedMotionFrames: Int = 0
    internal var encoderDroppedRefinementFrames: Int = 0
    internal var encoderDroppedFullFrames: Int = 0
    internal var refinementRetryCount: Int = 0
    internal var stationaryFullFrameRecoveryCount: Int = 0

    internal var totalEncoderDroppedFrames: Int {
        encoderDroppedMotionFrames + encoderDroppedRefinementFrames + encoderDroppedFullFrames
    }

    internal var isZero: Bool {
        backlogSkippedFrames == 0 &&
            encoderDroppedMotionFrames == 0 &&
            encoderDroppedRefinementFrames == 0 &&
            encoderDroppedFullFrames == 0 &&
            refinementRetryCount == 0 &&
            stationaryFullFrameRecoveryCount == 0
    }

    internal func formattedLogLine() -> String {
        "[Video] 近 5 秒：发送积压跳过 \(backlogSkippedFrames) 帧，编码器丢弃 \(totalEncoderDroppedFrames) 帧（动态 \(encoderDroppedMotionFrames)、清晰 \(encoderDroppedRefinementFrames)、完整画面 \(encoderDroppedFullFrames)），清晰帧重发 \(refinementRetryCount) 次，静止后补发完整画面 \(stationaryFullFrameRecoveryCount) 次"
    }
}

/// 维护视频诊断计数并按 5 秒节流窗口汇总输出日志。
///
/// 输出规则：
/// - 运行期最多每 `minimumInterval`（默认 5 秒）输出一行；
/// - 所有计数为 0 时不输出；
/// - 有非零计数时暴露 `nextFlushDeadline` 供外部在串行队列上挂载尾随定时器，确保事件停止后约 5 秒（不超过 6 秒）内输出剩余计数；
/// - 停止采集时调用 `flushForStop()` 立即输出剩余非零计数并清零。
internal final class VideoDiagnosticsReporter {
    internal let minimumInterval: TimeInterval
    private let clock: () -> TimeInterval
    internal var onLog: ((String) -> Void)?

    internal private(set) var pendingCounts = VideoDiagnosticCounts()
    internal private(set) var nextFlushDeadline: TimeInterval?
    private var lastEmitTimestamp: TimeInterval?

    internal init(
        minimumInterval: TimeInterval = 5.0,
        clock: @escaping () -> TimeInterval = {
            Double(DispatchTime.now().uptimeNanoseconds) / 1_000_000_000.0
        },
        onLog: ((String) -> Void)? = nil
    ) {
        self.minimumInterval = minimumInterval
        self.clock = clock
        self.onLog = onLog
    }

    internal func recordBacklogSkip() {
        recordEvent { $0.backlogSkippedFrames += 1 }
    }

    internal func recordEncoderDrop(_ purpose: EncodedFramePurpose) {
        recordEvent { counts in
            switch purpose {
            case .motion:
                counts.encoderDroppedMotionFrames += 1
            case .refinement:
                counts.encoderDroppedRefinementFrames += 1
            case .fullFrame:
                counts.encoderDroppedFullFrames += 1
            }
        }
    }

    internal func recordRefinementRetry() {
        recordEvent { $0.refinementRetryCount += 1 }
    }

    internal func recordStationaryFullFrameRecovery() {
        recordEvent { $0.stationaryFullFrameRecoveryCount += 1 }
    }

    /// 若当前已到达或超过节流窗口截止时间且计数非零，则输出汇总日志并清零计数。
    @discardableResult
    internal func flushIfDue() -> String? {
        let now = clock()
        return flushIfDue(at: now)
    }

    /// 返回距离下一次到期输出还需等待的秒数；若当前无待输出计数则返回 `nil`。
    internal func remainingDelayUntilFlush() -> TimeInterval? {
        guard !pendingCounts.isZero, let deadline = nextFlushDeadline else {
            return nil
        }
        let now = clock()
        return max(0, deadline - now)
    }

    /// 停止采集时调用：若存在尚未输出的非零计数则立即输出并重置状态；全为 0 时不输出。
    @discardableResult
    internal func flushForStop() -> String? {
        nextFlushDeadline = nil
        lastEmitTimestamp = nil
        guard !pendingCounts.isZero else {
            return nil
        }
        let line = pendingCounts.formattedLogLine()
        pendingCounts = VideoDiagnosticCounts()
        onLog?(line)
        return line
    }

    /// 清空计数与节流状态（不输出）。
    internal func reset() {
        pendingCounts = VideoDiagnosticCounts()
        nextFlushDeadline = nil
        lastEmitTimestamp = nil
    }

    private func recordEvent(_ mutate: (inout VideoDiagnosticCounts) -> Void) {
        let now = clock()
        _ = flushIfDue(at: now)
        mutate(&pendingCounts)
        if nextFlushDeadline == nil, !pendingCounts.isZero {
            let windowDeadline = now + minimumInterval
            if let lastEmit = lastEmitTimestamp {
                nextFlushDeadline = max(windowDeadline, lastEmit + minimumInterval)
            } else {
                nextFlushDeadline = windowDeadline
            }
        }
    }

    private func flushIfDue(at now: TimeInterval) -> String? {
        guard !pendingCounts.isZero else {
            nextFlushDeadline = nil
            return nil
        }
        guard let deadline = nextFlushDeadline, now >= deadline else {
            return nil
        }
        let line = pendingCounts.formattedLogLine()
        pendingCounts = VideoDiagnosticCounts()
        nextFlushDeadline = nil
        lastEmitTimestamp = now
        onLog?(line)
        return line
    }
}
