import Foundation

/// 单次帧编码的送达结果。
internal enum FrameEncodingOutcome: Equatable, Sendable {
    /// VideoToolbox 输出回调拿到了有效的 `CMSampleBuffer` 并调用了 `onEncodedFrame`。
    case delivered
    /// 被编码器丢弃或编码失败（`.frameDropped`、`sampleBuffer == nil`、`encodeStatus != noErr` 或 `VTCompressionSessionEncodeFrame` 返回错误）。
    case dropped
}

/// 编码帧的用途类别，用于码率切换与视频诊断日志分类计数。
internal enum EncodedFramePurpose: Equatable, Sendable {
    /// 动态变化帧（使用动态帧码率）。
    case motion
    /// 静止约 250 ms 后的清晰帧及其丢帧重发（使用清晰帧码率）。
    case refinement
    /// 完整画面关键帧，包括静止约 1 秒后的补发与立即关键帧请求（使用清晰帧码率并强制关键帧）。
    case fullFrame

    var usesRefinementBitrate: Bool {
        switch self {
        case .motion:
            return false
        case .refinement, .fullFrame:
            return true
        }
    }
}

/// 负责决策静止清晰帧重发与丢帧后静止完整画面补发的纯值状态机。
///
/// 编码器只负责在 `encoderQueue` 上按本状态机给出的 `pendingRefinement` 与 `pendingFullFrameRecovery`
/// 调度计时器、执行编码，并将编码送达或丢弃结果回传给状态机。
internal struct FinalFrameDeliveryTracker: Equatable, Sendable {
    internal typealias ScheduleID = UInt64

    internal struct Configuration: Equatable, Sendable {
        var initialRefinementDelay: TimeInterval
        var firstRefinementRetryDelay: TimeInterval
        var secondRefinementRetryDelay: TimeInterval
        var stationaryFullFrameDelay: TimeInterval
        var stationaryFullFrameRetryDelay: TimeInterval

        internal init(
            initialRefinementDelay: TimeInterval = 0.25,
            firstRefinementRetryDelay: TimeInterval = 0.10,
            secondRefinementRetryDelay: TimeInterval = 0.20,
            stationaryFullFrameDelay: TimeInterval = 1.0,
            stationaryFullFrameRetryDelay: TimeInterval = 0.30
        ) {
            self.initialRefinementDelay = initialRefinementDelay
            self.firstRefinementRetryDelay = firstRefinementRetryDelay
            self.secondRefinementRetryDelay = secondRefinementRetryDelay
            self.stationaryFullFrameDelay = stationaryFullFrameDelay
            self.stationaryFullFrameRetryDelay = stationaryFullFrameRetryDelay
        }
    }

    internal enum RefinementAttemptKind: Equatable, Sendable {
        /// 样本停止进入约 250 ms 后的初次清晰帧。
        case initial
        /// 初次清晰帧被丢后约 100 ms 的第一次重发。
        case firstRetry
        /// 第一次重发再被丢后约 200 ms 的最后一次重发（强制关键帧）。
        case secondRetry

        internal var isRetry: Bool {
            switch self {
            case .initial:
                return false
            case .firstRetry, .secondRetry:
                return true
            }
        }

        internal var forceKeyframe: Bool {
            switch self {
            case .initial, .firstRetry:
                return false
            case .secondRetry:
                return true
            }
        }
    }

    internal struct ScheduledRefinement: Equatable, Sendable {
        internal let id: ScheduleID
        internal let kind: RefinementAttemptKind
        internal let delay: TimeInterval

        internal var isRetry: Bool { kind.isRetry }
        internal var forceKeyframe: Bool { kind.forceKeyframe }
    }

    internal enum FullFrameAttemptKind: Equatable, Sendable {
        /// 发生过丢失后、画面静止约 1 秒时的初次完整画面补发。
        case initial
        /// 初次补发被丢后约 300 ms 的最后一次重发。
        case retryAfterDrop

        internal var isRetry: Bool {
            switch self {
            case .initial:
                return false
            case .retryAfterDrop:
                return true
            }
        }
    }

    internal struct ScheduledFullFrameRecovery: Equatable, Sendable {
        internal let id: ScheduleID
        internal let kind: FullFrameAttemptKind
        internal let delay: TimeInterval

        internal var isRetry: Bool { kind.isRetry }
        internal var forceKeyframe: Bool { true }
    }

    internal let configuration: Configuration
    internal private(set) var pendingRefinement: ScheduledRefinement?
    internal private(set) var pendingFullFrameRecovery: ScheduledFullFrameRecovery?
    internal private(set) var hasUnrecoveredLoss: Bool = false

    private var inFlightRefinement: RefinementAttemptKind?
    private var inFlightFullFrameRecovery: FullFrameAttemptKind?
    /// 约束同一个静止期最多只补发一次完整画面（含其失败后的单次 300 ms 重发）。
    private var hasUsedFullFrameRecoveryInCurrentStationaryPeriod: Bool = false
    private var nextScheduleID: ScheduleID = 1

    internal init(configuration: Configuration = Configuration()) {
        self.configuration = configuration
    }

    /// 停止采集或重置编码器时清空所有状态与待执行计划。
    internal mutating func reset() {
        pendingRefinement = nil
        pendingFullFrameRecovery = nil
        inFlightRefinement = nil
        inFlightFullFrameRecovery = nil
        hasUnrecoveredLoss = false
        hasUsedFullFrameRecoveryInCurrentStationaryPeriod = false
    }

    /// 有新采集样本进入 drain 时调用：取消所有未执行的重发和补发计划，并以新样本为准重新安排计划。
    internal mutating func noteNewSampleEnteredDrain() {
        pendingRefinement = nil
        pendingFullFrameRecovery = nil
        inFlightRefinement = nil
        inFlightFullFrameRecovery = nil
        hasUsedFullFrameRecoveryInCurrentStationaryPeriod = false

        pendingRefinement = makeRefinementSchedule(.initial)
        if hasUnrecoveredLoss {
            pendingFullFrameRecovery = makeFullFrameSchedule(.initial)
        }
    }

    /// 当前样本因发送队列积压被跳过（backlog skip）时调用。
    internal mutating func noteBacklogSkip() {
        hasUnrecoveredLoss = true
        scheduleInitialFullFrameRecoveryIfNeeded()
    }

    /// 记录动态帧单次编码结果。
    internal mutating func recordMotionFrameOutcome(_ outcome: FrameEncodingOutcome) {
        if outcome == .dropped {
            hasUnrecoveredLoss = true
            scheduleInitialFullFrameRecoveryIfNeeded()
        }
    }

    /// 画质档位变更时在静止画面上重新安排一次 250 ms 清晰帧。
    internal mutating func scheduleQualityPresetRefinement() {
        inFlightRefinement = nil
        pendingRefinement = makeRefinementSchedule(.initial)
    }

    /// 记录 `requestImmediateKeyframe()` 在静止画面上重编关键帧的结果。
    internal mutating func recordImmediateKeyframeOutcome(_ outcome: FrameEncodingOutcome) {
        if outcome == .dropped {
            hasUnrecoveredLoss = true
            scheduleInitialFullFrameRecoveryIfNeeded()
        }
    }

    /// 清晰帧计时器触发时认领待执行的清晰帧任务；若该计划已被新样本或重置取消，返回 `nil`。
    internal mutating func beginScheduledRefinement(id: ScheduleID) -> ScheduledRefinement? {
        guard let scheduled = pendingRefinement, scheduled.id == id else {
            return nil
        }
        pendingRefinement = nil
        inFlightRefinement = scheduled.kind
        return scheduled
    }

    /// 回传清晰帧编码结果，决定是否继续重发或安排静止后完整画面补发。
    internal mutating func completeRefinement(_ outcome: FrameEncodingOutcome) {
        guard let attempt = inFlightRefinement else { return }
        inFlightRefinement = nil

        switch outcome {
        case .delivered:
            break
        case .dropped:
            hasUnrecoveredLoss = true
            switch attempt {
            case .initial:
                pendingRefinement = makeRefinementSchedule(.firstRetry)
            case .firstRetry:
                pendingRefinement = makeRefinementSchedule(.secondRetry)
            case .secondRetry:
                // 第二次重发（强制关键帧）仍被丢弃后停止，不再继续重发清晰帧。
                break
            }
            scheduleInitialFullFrameRecoveryIfNeeded()
        }
    }

    /// 完整画面补发计时器触发时认领待执行的补发任务；若该计划已被取消，返回 `nil`。
    internal mutating func beginScheduledFullFrameRecovery(id: ScheduleID) -> ScheduledFullFrameRecovery? {
        guard let scheduled = pendingFullFrameRecovery, scheduled.id == id else {
            return nil
        }
        pendingFullFrameRecovery = nil
        inFlightFullFrameRecovery = scheduled.kind
        return scheduled
    }

    /// 回传完整画面补发的编码结果：送达则清除丢失标记；初次被丢则 300 ms 后重发一次，再丢则放弃。
    internal mutating func completeFullFrameRecovery(_ outcome: FrameEncodingOutcome) {
        guard let attempt = inFlightFullFrameRecovery else { return }
        inFlightFullFrameRecovery = nil

        switch outcome {
        case .delivered:
            hasUnrecoveredLoss = false
            hasUsedFullFrameRecoveryInCurrentStationaryPeriod = true
        case .dropped:
            switch attempt {
            case .initial:
                pendingFullFrameRecovery = makeFullFrameSchedule(.retryAfterDrop)
            case .retryAfterDrop:
                // 重发一次后仍被丢弃则放弃，同一个静止期不再补发。
                hasUnrecoveredLoss = false
                hasUsedFullFrameRecoveryInCurrentStationaryPeriod = true
            }
        }
    }

    private mutating func scheduleInitialFullFrameRecoveryIfNeeded() {
        guard hasUnrecoveredLoss,
              !hasUsedFullFrameRecoveryInCurrentStationaryPeriod,
              pendingFullFrameRecovery == nil,
              inFlightFullFrameRecovery == nil else {
            return
        }
        pendingFullFrameRecovery = makeFullFrameSchedule(.initial)
    }

    private mutating func allocateScheduleID() -> ScheduleID {
        let id = nextScheduleID
        nextScheduleID &+= 1
        if nextScheduleID == 0 {
            nextScheduleID = 1
        }
        return id
    }

    private mutating func makeRefinementSchedule(_ kind: RefinementAttemptKind) -> ScheduledRefinement {
        let delay: TimeInterval
        switch kind {
        case .initial:
            delay = configuration.initialRefinementDelay
        case .firstRetry:
            delay = configuration.firstRefinementRetryDelay
        case .secondRetry:
            delay = configuration.secondRefinementRetryDelay
        }
        return ScheduledRefinement(
            id: allocateScheduleID(),
            kind: kind,
            delay: delay
        )
    }

    private mutating func makeFullFrameSchedule(_ kind: FullFrameAttemptKind) -> ScheduledFullFrameRecovery {
        let delay: TimeInterval
        switch kind {
        case .initial:
            delay = configuration.stationaryFullFrameDelay
        case .retryAfterDrop:
            delay = configuration.stationaryFullFrameRetryDelay
        }
        return ScheduledFullFrameRecovery(
            id: allocateScheduleID(),
            kind: kind,
            delay: delay
        )
    }
}
