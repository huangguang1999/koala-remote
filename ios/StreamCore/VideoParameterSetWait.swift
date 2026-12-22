import Foundation

/// 一个解码器在收到第一组视频参数集之前，缺参数集而解不了的帧怎么处理。
///
/// 切换显示内容或重连时，手机换上新解码器（`KoalaSessionClient.replaceDecoder`）。Mac 在等手机 ready 期间
/// 丢掉了新画面的参数集，ready 之后要等补发的关键帧才再发参数集；这中间编出的 P 帧会先到新解码器，
/// 解码只会得到 `VideoCodecError.missingFormatDescription`。这样的帧静默丢弃：不计入解码失败，也不立即
/// 请求关键帧，因为带参数集的关键帧马上就到。2026-12-22 真机日志里两次切换各出现一次这样的失败
/// （`decodeFailed ... status=-1`），每次都多请求了一个关键帧。
///
/// 为了不一直等下去，从第一帧被丢弃算起，同一个窗口里丢够 `maximumDroppedFrames` 帧，或者过了
/// `maximumWaitNanoseconds`，就请求一次关键帧，然后清空窗口；下一帧被丢弃时开始下一个窗口。
/// 帧不再到达时（画面静止，Mac 不发帧），由每秒一次的统计节拍检查时间上限，所以最晚约 2 秒补一次请求。
/// 一个窗口只请求一次，Mac 不回应也不会连续请求。
///
/// 参数集到过一次之后（无论 `updateParameterSets` 成功与否），缺参数集的失败照旧计数并请求关键帧。
///
/// 纯值类型，不加锁；`KoalaSessionClient` 在 `statsLock` 里读写它，接收队列和主线程都会用到。
struct VideoParameterSetWait: Equatable {
    /// 30 帧：60 fps 下约 0.5 秒，30 fps 下约 1 秒，与时间上限同一量级，远多于正常空档里的 1 帧。
    static let maximumDroppedFrames = 30
    /// 1 秒：Mac 在 ready 后立即补编关键帧，正常空档只有一两个帧间隔（60 fps 约 17 毫秒）；
    /// 1 秒足够容纳慢网络上的排队，又短到画面卡住时用户不必等太久。
    static let maximumWaitNanoseconds: UInt64 = 1_000_000_000

    enum FrameDecision: Equatable {
        /// 已收到过参数集：照旧计入解码失败并请求关键帧。
        case reportDecodeFailure
        /// 还没收到参数集：丢弃这一帧，不计数，也不请求关键帧。
        case dropSilently
        /// 还没收到参数集，且已到帧数或时间上限：丢弃这一帧，请求一次关键帧。
        case dropAndRequestKeyframe
    }

    /// 它属于哪一代解码器（`KoalaSessionClient.decoderGeneration`）。
    let generation: UInt64
    private(set) var hasReceivedParameterSets = false
    /// 收到参数集之前一共丢了几帧，只用于日志。
    private(set) var droppedFrameCount: UInt64 = 0
    private var framesInWindow = 0
    private var windowStartUptimeNs: UInt64?

    init(generation: UInt64) {
        self.generation = generation
    }

    /// 参数集到达。第一次到达时返回此前丢了几帧，之后返回 nil。
    mutating func recordParameterSets() -> UInt64? {
        guard !hasReceivedParameterSets else { return nil }
        hasReceivedParameterSets = true
        framesInWindow = 0
        windowStartUptimeNs = nil
        return droppedFrameCount
    }

    /// 一帧因缺参数集（`missingFormatDescription`）解不了时调用。
    mutating func decideForFrameMissingParameterSets(nowUptimeNs: UInt64) -> FrameDecision {
        guard !hasReceivedParameterSets else { return .reportDecodeFailure }
        droppedFrameCount &+= 1
        framesInWindow += 1
        let windowStart = windowStartUptimeNs ?? nowUptimeNs
        windowStartUptimeNs = windowStart
        if framesInWindow >= Self.maximumDroppedFrames
            || Self.elapsed(from: windowStart, to: nowUptimeNs) >= Self.maximumWaitNanoseconds {
            clearWindow()
            return .dropAndRequestKeyframe
        }
        return .dropSilently
    }

    /// 每秒的统计节拍调用：窗口里最早被丢弃的帧已等满时间上限、参数集仍没到时返回 true，并清空窗口。
    mutating func shouldRequestKeyframeOnTelemetryTick(nowUptimeNs: UInt64) -> Bool {
        guard !hasReceivedParameterSets, let windowStart = windowStartUptimeNs,
              Self.elapsed(from: windowStart, to: nowUptimeNs) >= Self.maximumWaitNanoseconds else {
            return false
        }
        clearWindow()
        return true
    }

    private mutating func clearWindow() {
        framesInWindow = 0
        windowStartUptimeNs = nil
    }

    private static func elapsed(from start: UInt64, to now: UInt64) -> UInt64 {
        now >= start ? now - start : 0
    }
}
