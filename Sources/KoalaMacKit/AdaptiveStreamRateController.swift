import Foundation
import KoalaShared

/// 编码器当前生效或预设对应的目标码率与帧率参数。
public struct StreamRateParameters: Equatable, Sendable {
    public var motionBitrateBitsPerSecond: Int
    public var refinementBitrateBitsPerSecond: Int
    public var targetFramesPerSecond: Int

    public init(
        motionBitrateBitsPerSecond: Int,
        refinementBitrateBitsPerSecond: Int,
        targetFramesPerSecond: Int
    ) {
        self.motionBitrateBitsPerSecond = motionBitrateBitsPerSecond
        self.refinementBitrateBitsPerSecond = refinementBitrateBitsPerSecond
        self.targetFramesPerSecond = targetFramesPerSecond
    }
}

/// 单次客户端统计对应的网络状态分类。
public enum AdaptiveStreamNetworkCondition: String, Equatable, Sendable {
    case congested
    case healthy
    case unchanged
}

/// 实际触发码率或帧率调整的原因。
public enum AdaptiveStreamRateAdjustmentReason: String, Equatable, Sendable {
    case congested
    case recovered
}

/// 单次自适应速率评估的结果，供编码器应用参数及写入 `[RATE_ADAPT]` 调试日志。
public struct AdaptiveStreamRateDecision: Equatable, Sendable {
    public let networkCondition: AdaptiveStreamNetworkCondition
    public let adjustmentReason: AdaptiveStreamRateAdjustmentReason?
    public let didChangeRate: Bool
    public let previousParameters: StreamRateParameters
    public let targetParameters: StreamRateParameters
    public let currentRoundTripMilliseconds: Double
    public let baselineRoundTripMilliseconds: Double?
    public let localDroppedFrameCount: Int
    public let congestionThresholdMilliseconds: Double
    public let healthyThresholdMilliseconds: Double

    /// 格式化为测试日志使用的 `[RATE_ADAPT]` 单行记录。
    public func formatRateAdaptationLogLine() -> String {
        let reasonText = adjustmentReason?.rawValue ?? networkCondition.rawValue
        let baselineText = baselineRoundTripMilliseconds.map { String(format: "%.1f", $0) } ?? "none"
        return String(
            format: "[RATE_ADAPT] reason=%@ fps=%d bitrate=%d rttMs=%.1f baselineMs=%@ localDrops=%d",
            reasonText,
            targetParameters.targetFramesPerSecond,
            targetParameters.motionBitrateBitsPerSecond,
            currentRoundTripMilliseconds,
            baselineText,
            localDroppedFrameCount
        )
    }
}

/// 基于相对 RTT 基线的串流自适应速率控制器（纯值类型）。
///
/// 设计要点：
/// 1. 维护最近 `baselineWindowSize`（默认 60）个有效 RTT 样本（`rtt > 0` 且为有限值）的滑动窗口，
///    以窗口内最小值作为当前链路的 RTT 基线；`rtt <= 0`（尚未测得 RTT）的样本不计入基线，也不作为拥塞依据。
/// 2. 拥塞与健康 RTT 阈值均锚定在低延迟分界点 `baseline == 30 ms`：
///    - 拥塞阈值：`max(85.0, baseline * 1.5 + 40.0)`
///    - 健康阈值：`max(40.0, baseline * 1.25 + 2.5)`
///    当 `baseline <= 30 ms`（USB / 本地局域网）或尚无有效基线时，两项阈值精确等于旧逻辑固定阈值 `85.0 ms` / `40.0 ms`，
///    判定结果与旧代码逐一相同；当基线更高（例如远程 VPN/跨网 `150 ms`）时，阈值随基线平滑上浮（拥塞 `265 ms`、健康 `190 ms`），
///    既避免正常抖动误触发降档，又保留不小于 `45 ms` 的迟滞死区防止频繁震荡。
/// 3. 当 `rtt <= 0`（客户端尚未完成首次 RTT 测量，例如 USB 建连首秒）时，视为“暂无 RTT 信息”：
///    不作为拥塞依据，且在零丢帧时允许按健康处理，以沿用旧代码 `0 < 40` 的行为，避免改变 USB 首秒行为。
public struct AdaptiveStreamRateController: Equatable, Sendable {
    public static let defaultBaselineWindowSize: Int = 60
    public static let minimumMotionBitrateBitsPerSecond: Int = 800_000
    public static let minimumRefinementBitrateBitsPerSecond: Int = 3_000_000
    public static let minimumTargetFramesPerSecond: Int = 10
    public static let congestionMotionBitrateFactor: Double = 0.72
    public static let recoveryMotionBitrateFactor: Double = 1.25
    public static let receiverDropCongestionThreshold: UInt32 = 2
    public static let localDropCongestionThreshold: Int = 4
    public static let fixedCongestionRoundTripThresholdMilliseconds: Double = 85.0
    public static let fixedHealthyRoundTripThresholdMilliseconds: Double = 40.0
    /// 自上次拥塞以来触发速率恢复所需的累计健康统计次数。
    public static let requiredHealthySamplesSinceCongestionForRecovery: Int = 2

    public let baselineWindowSize: Int
    public private(set) var currentParameters: StreamRateParameters
    /// 自上次拥塞以来的健康统计累计次数；仅在拥塞时清零，`unchanged` 时保持不变，与旧逻辑语义一致。
    public private(set) var healthyStatisticsCountSinceCongestion: Int = 0
    private var recentValidRoundTripSamples: [Double] = []

    public init(
        initialParameters: StreamRateParameters,
        baselineWindowSize: Int = AdaptiveStreamRateController.defaultBaselineWindowSize
    ) {
        self.baselineWindowSize = max(1, baselineWindowSize)
        self.currentParameters = initialParameters
    }

    /// 最近窗口内有效 RTT 样本的最小值（毫秒）；尚无有效样本时返回 `nil`。
    public var baselineRoundTripMilliseconds: Double? {
        recentValidRoundTripSamples.min()
    }

    /// 当前窗口内已记录的有效 RTT 样本数量。
    public var validRoundTripSampleCount: Int {
        recentValidRoundTripSamples.count
    }

    /// 当前基线对应的拥塞与健康 RTT 阈值（毫秒）。
    public var currentThresholds: (congestionMilliseconds: Double, healthyMilliseconds: Double) {
        Self.thresholds(forBaselineRoundTripMilliseconds: baselineRoundTripMilliseconds)
    }

    /// 根据给定的 RTT 基线计算拥塞与健康阈值（毫秒）。
    /// 尚无有效基线或基线 `<= 30 ms` 时精确返回 `(85.0, 40.0)`。
    public static func thresholds(
        forBaselineRoundTripMilliseconds baseline: Double?
    ) -> (congestionMilliseconds: Double, healthyMilliseconds: Double) {
        guard let baseline = baseline, baseline.isFinite, baseline > 0.0 else {
            return (
                fixedCongestionRoundTripThresholdMilliseconds,
                fixedHealthyRoundTripThresholdMilliseconds
            )
        }
        let congestionThreshold = max(
            fixedCongestionRoundTripThresholdMilliseconds,
            baseline * 1.5 + 40.0
        )
        let healthyThreshold = max(
            fixedHealthyRoundTripThresholdMilliseconds,
            baseline * 1.25 + 2.5
        )
        return (congestionThreshold, healthyThreshold)
    }

    /// 重置当前速率参数、上次拥塞以来的健康统计计数与 RTT 基线窗口（用于新流启动或停止）。
    public mutating func reset(to parameters: StreamRateParameters) {
        currentParameters = parameters
        healthyStatisticsCountSinceCongestion = 0
        recentValidRoundTripSamples.removeAll(keepingCapacity: true)
    }

    /// 切换画质档位时同步新的目标参数并重置上次拥塞以来的健康统计计数，保留当前链路的 RTT 基线窗口。
    public mutating func applyPresetParameters(_ parameters: StreamRateParameters) {
        currentParameters = parameters
        healthyStatisticsCountSinceCongestion = 0
    }

    /// 根据一次客户端接收统计与本机编码前积压丢帧数计算本轮速率调整决策。
    public mutating func evaluate(
        receiverStatistics: ReceiverStatisticsPayload,
        localDroppedFrameCount: Int,
        presetParameters: StreamRateParameters
    ) -> AdaptiveStreamRateDecision {
        let currentRoundTrip = receiverStatistics.rttMilliseconds
        let hasValidRoundTrip = currentRoundTrip.isFinite && currentRoundTrip > 0.0

        // 先将有效 RTT 写入滑动窗口，再取窗口最小值作为基线：
        // - 远程高延迟建连首个样本（如 150 ms）立即建立基线，避免首秒按固定 85 ms 误降档；
        // - 已建立低基线后突发尖峰（如 150 ms -> 400 ms）不会抬高最小值，仍可立即触发拥塞判定；
        // - rtt <= 0（尚未测得）不进入窗口，避免污染基线。
        if hasValidRoundTrip {
            recentValidRoundTripSamples.append(currentRoundTrip)
            if recentValidRoundTripSamples.count > baselineWindowSize {
                recentValidRoundTripSamples.removeFirst(recentValidRoundTripSamples.count - baselineWindowSize)
            }
        }

        let baseline = baselineRoundTripMilliseconds
        let (congestionThreshold, healthyThreshold) = Self.thresholds(forBaselineRoundTripMilliseconds: baseline)

        let isRoundTripCongested = hasValidRoundTrip && currentRoundTrip > congestionThreshold
        let isCongested =
            receiverStatistics.droppedFrameCount >= Self.receiverDropCongestionThreshold ||
            localDroppedFrameCount >= Self.localDropCongestionThreshold ||
            isRoundTripCongested

        // rtt <= 0 视作“暂无 RTT 信息”，沿用旧代码 0 < 40 允许算健康的语义，避免改变 USB 建连首秒行为。
        let isRoundTripHealthy = !hasValidRoundTrip || currentRoundTrip < healthyThreshold
        let isHealthy =
            !isCongested &&
            receiverStatistics.droppedFrameCount == 0 &&
            localDroppedFrameCount == 0 &&
            isRoundTripHealthy

        let previous = currentParameters

        if isCongested {
            healthyStatisticsCountSinceCongestion = 0
            let reducedMotionBitrate = max(
                Self.minimumMotionBitrateBitsPerSecond,
                Int(Double(currentParameters.motionBitrateBitsPerSecond) * Self.congestionMotionBitrateFactor)
            )
            let reducedRefinementBitrate = max(
                reducedMotionBitrate * 2,
                Self.minimumRefinementBitrateBitsPerSecond
            )
            let reducedFramesPerSecond = Self.steppedDownFramesPerSecond(from: currentParameters.targetFramesPerSecond)
            let nextParameters = StreamRateParameters(
                motionBitrateBitsPerSecond: reducedMotionBitrate,
                refinementBitrateBitsPerSecond: reducedRefinementBitrate,
                targetFramesPerSecond: reducedFramesPerSecond
            )
            let didChange = (nextParameters != previous)
            currentParameters = nextParameters
            return AdaptiveStreamRateDecision(
                networkCondition: .congested,
                adjustmentReason: didChange ? .congested : nil,
                didChangeRate: didChange,
                previousParameters: previous,
                targetParameters: nextParameters,
                currentRoundTripMilliseconds: currentRoundTrip,
                baselineRoundTripMilliseconds: baseline,
                localDroppedFrameCount: localDroppedFrameCount,
                congestionThresholdMilliseconds: congestionThreshold,
                healthyThresholdMilliseconds: healthyThreshold
            )
        }

        if isHealthy {
            healthyStatisticsCountSinceCongestion += 1
            let isBelowPresetCeiling =
                currentParameters.motionBitrateBitsPerSecond < presetParameters.motionBitrateBitsPerSecond ||
                currentParameters.targetFramesPerSecond < presetParameters.targetFramesPerSecond

            if healthyStatisticsCountSinceCongestion >= Self.requiredHealthySamplesSinceCongestionForRecovery && isBelowPresetCeiling {
                let recoveredMotionBitrate = min(
                    presetParameters.motionBitrateBitsPerSecond,
                    Int(Double(currentParameters.motionBitrateBitsPerSecond) * Self.recoveryMotionBitrateFactor)
                )
                let recoveredFramesPerSecond = Self.steppedUpFramesPerSecond(
                    from: currentParameters.targetFramesPerSecond,
                    presetCeiling: presetParameters.targetFramesPerSecond
                )
                let nextParameters = StreamRateParameters(
                    motionBitrateBitsPerSecond: recoveredMotionBitrate,
                    refinementBitrateBitsPerSecond: presetParameters.refinementBitrateBitsPerSecond,
                    targetFramesPerSecond: recoveredFramesPerSecond
                )
                let didChange = (nextParameters != previous)
                currentParameters = nextParameters
                return AdaptiveStreamRateDecision(
                    networkCondition: .healthy,
                    adjustmentReason: didChange ? .recovered : nil,
                    didChangeRate: didChange,
                    previousParameters: previous,
                    targetParameters: nextParameters,
                    currentRoundTripMilliseconds: currentRoundTrip,
                    baselineRoundTripMilliseconds: baseline,
                    localDroppedFrameCount: localDroppedFrameCount,
                    congestionThresholdMilliseconds: congestionThreshold,
                    healthyThresholdMilliseconds: healthyThreshold
                )
            }

            return AdaptiveStreamRateDecision(
                networkCondition: .healthy,
                adjustmentReason: nil,
                didChangeRate: false,
                previousParameters: previous,
                targetParameters: previous,
                currentRoundTripMilliseconds: currentRoundTrip,
                baselineRoundTripMilliseconds: baseline,
                localDroppedFrameCount: localDroppedFrameCount,
                congestionThresholdMilliseconds: congestionThreshold,
                healthyThresholdMilliseconds: healthyThreshold
            )
        }

        // 既不拥塞也不健康（unchanged）时保持 healthyStatisticsCountSinceCongestion 不变，与旧代码语义一致。
        return AdaptiveStreamRateDecision(
            networkCondition: .unchanged,
            adjustmentReason: nil,
            didChangeRate: false,
            previousParameters: previous,
            targetParameters: previous,
            currentRoundTripMilliseconds: currentRoundTrip,
            baselineRoundTripMilliseconds: baseline,
            localDroppedFrameCount: localDroppedFrameCount,
            congestionThresholdMilliseconds: congestionThreshold,
            healthyThresholdMilliseconds: healthyThreshold
        )
    }

    private static func steppedDownFramesPerSecond(from currentFramesPerSecond: Int) -> Int {
        if currentFramesPerSecond > 30 {
            return 30
        } else if currentFramesPerSecond > 20 {
            return 20
        } else if currentFramesPerSecond > 15 {
            return 15
        } else {
            return minimumTargetFramesPerSecond // 弱网保底 10 fps，永不中断推流
        }
    }

    private static func steppedUpFramesPerSecond(
        from currentFramesPerSecond: Int,
        presetCeiling: Int
    ) -> Int {
        let stepped: Int
        if currentFramesPerSecond < 15 {
            stepped = 15
        } else if currentFramesPerSecond < 20 {
            stepped = 20
        } else if currentFramesPerSecond < 30 {
            stepped = 30
        } else {
            stepped = presetCeiling
        }
        return min(presetCeiling, stepped)
    }
}
