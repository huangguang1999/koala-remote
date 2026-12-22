import Foundation
import KoalaShared
import os

/// 跟踪单条通道的生命周期与终态失败锁存，确保同一通道在超时/waiting/failed/认证拒绝后，
/// 后续的断开回调不会覆盖已确定的失败原因，且仅当连接曾经 ready 并认证成功后才允许报「Mac 端结束了连接」。
@MainActor
final class ChannelAttemptState {
    var hasReachedReady: Bool
    var isAuthenticated: Bool = false
    /// 一旦确定终态失败，本通道暂存的消息和此后到达的消息一律丢弃，不会再被排空送去解码或显示。
    var hasResolvedTerminalFailure: Bool = false {
        didSet {
            if hasResolvedTerminalFailure {
                promotionGate.rejectAndClear()
            }
        }
    }
    var helloViewport: ViewportConfigurationPayload?
    var initialDisplaySourceTarget: DisplaySourceTarget = .virtualDisplay
    let promotionGate: AtomicChannelPromotionGate
    /// 自动选密钥的 USB 握手：本次使用的候选 Mac 与是否由 keyHint 匹配（否则为无 hint 轮换）。
    var usbAutoCandidate: MacKeyHintCandidate?
    var usbAutoUsedKeyHint: Bool = false
    var usbAutoCandidatesSnapshot: [MacKeyHintCandidate] = []
    /// 协议 11：Mac 在这条通道上发来了 `sessionTakenOver`。接收队列上写入，主线程上的断开回调读取：
    /// 通知和紧随其后的断开各自排一个主线程任务，两者谁先执行都让手机进入「已被接管」状态，不会自动重连。
    let sessionTakenOverReceived = OSAllocatedUnfairLock(initialState: false)

    /// 每条通道都从「待晋升」开始：认证结果在主线程核对通过之前，除认证挑战与认证结果外的消息只暂存不处理。
    init(hasReachedReady: Bool) {
        self.hasReachedReady = hasReachedReady
        self.promotionGate = AtomicChannelPromotionGate()
    }
}
