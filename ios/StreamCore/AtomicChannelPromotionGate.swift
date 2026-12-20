import Foundation
import KoalaShared

/// 线程安全标记与预晋升暂存队列：通道在 `@MainActor` 核对服务端 HMAC 并晋升为 `activeChannel` 之前，把除认证挑战与认证结果以外的消息按到达顺序暂存。
/// 竞速候选链路（局域网、中继）和单通道路径（USB 本机回环、无中继的 Bonjour）用同一套规则：
/// 认证前收到的视频不会送去解码或显示，败北或被拒的通道绝不会触碰共享硬件解码器或状态；
/// 认证成功的通道既不会丢失同包到达的 `displayConfiguration`/`relayConfiguration`/`videoParameterSets`，又在晋升后于接收队列零跳转直喂硬件解码。
/// 暂存最多 `maxBufferedPrePromotionMessages` 条，超出的消息直接丢弃。
///
/// 状态：`pending`（等待核对）→ `draining`（已核对，接收队列正在逐条交付暂存消息）→ `promoted`（暂存已交付完，接收队列直接投递），
/// 任何时候都可能进入 `rejected`。`draining` 期间新到的消息继续追加到暂存队列末尾，所以排空结束前到达的消息不会越过暂存消息；
/// 只有排空方在锁内发现队列已空时才切换到 `promoted`，此后新到的消息才直接投递。
final class AtomicChannelPromotionGate: @unchecked Sendable {
    enum DeliveryDisposition {
        case deliverImmediately
        case enqueued
        case rejected
    }

    private enum State {
        case pending([ProtocolMessage])
        case draining([ProtocolMessage])
        case promoted
        case rejected
    }

    private static let maxBufferedPrePromotionMessages = 32
    private let lock = NSLock()
    private var state: State

    init() {
        self.state = .pending([])
    }

    /// 服务端 HMAC 已核对（排空中或已晋升）；视频只在此后交给解码器。
    var isPromoted: Bool {
        lock.lock()
        defer { lock.unlock() }
        switch state {
        case .draining, .promoted:
            return true
        case .pending, .rejected:
            return false
        }
    }

    func enqueueIfPending(_ message: ProtocolMessage) -> DeliveryDisposition {
        lock.lock()
        defer { lock.unlock() }
        switch state {
        case .promoted:
            return .deliverImmediately
        case .rejected:
            return .rejected
        case .pending(var buffer):
            if buffer.count < Self.maxBufferedPrePromotionMessages {
                buffer.append(message)
                state = .pending(buffer)
            }
            return .enqueued
        case .draining(var buffer):
            if buffer.count < Self.maxBufferedPrePromotionMessages {
                buffer.append(message)
                state = .draining(buffer)
            }
            return .enqueued
        }
    }

    /// 主线程核对服务端 HMAC 后调用：`pending` 转为 `draining`。已被拒绝或已开始排空时返回 false。
    func beginDraining() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard case .pending(let buffer) = state else { return false }
        state = .draining(buffer)
        return true
    }

    /// 排空方调用：取出最早的一条暂存消息；队列为空时在同一次加锁内切换为 `promoted` 并返回 nil。被拒绝后返回 nil。
    func takeNextHeldMessage() -> ProtocolMessage? {
        lock.lock()
        defer { lock.unlock() }
        guard case .draining(var buffer) = state else { return nil }
        guard !buffer.isEmpty else {
            state = .promoted
            return nil
        }
        let next = buffer.removeFirst()
        state = .draining(buffer)
        return next
    }

    /// 在 `queue` 上按到达顺序逐条交付暂存消息，直到切换为 `promoted`。调用方必须已经 `beginDraining()` 成功。
    /// `deliver` 在锁外执行；排空方是同一时刻唯一交付本通道消息的地方。
    func drainHeldMessages(on queue: DispatchQueue, deliver: @escaping (ProtocolMessage) -> Void) {
        queue.async {
            while let message = self.takeNextHeldMessage() {
                deliver(message)
            }
        }
    }

    func rejectAndClear() {
        lock.lock()
        state = .rejected
        lock.unlock()
    }
}
