import Foundation
import KoalaShared

/// 跟踪单条通道的生命周期与终态失败锁存，确保同一通道在超时/waiting/failed/认证拒绝后，
/// 后续的断开回调不会覆盖已确定的失败原因，且仅当连接曾经 ready 并认证成功后才允许报「Mac 端结束了连接」。
@MainActor
final class ChannelAttemptState {
    var hasReachedReady: Bool
    var isAuthenticated: Bool = false
    var hasResolvedTerminalFailure: Bool = false
    var helloViewport: ViewportConfigurationPayload?
    var initialDisplaySourceTarget: DisplaySourceTarget = .virtualDisplay
    let promotionGate: AtomicChannelPromotionGate
    /// 自动选密钥的 USB 握手：本次使用的候选 Mac 与是否由 keyHint 匹配（否则为无 hint 轮换）。
    var usbAutoCandidate: MacKeyHintCandidate?
    var usbAutoUsedKeyHint: Bool = false
    var usbAutoCandidatesSnapshot: [MacKeyHintCandidate] = []

    init(hasReachedReady: Bool, initiallyPromoted: Bool = true) {
        self.hasReachedReady = hasReachedReady
        self.promotionGate = AtomicChannelPromotionGate(initiallyPromoted: initiallyPromoted)
    }
}
