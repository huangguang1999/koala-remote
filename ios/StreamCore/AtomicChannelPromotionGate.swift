import Foundation
import KoalaShared

/// 线程安全标记与预晋升暂存队列：候选链路在 `@MainActor` 胜出晋升为 `activeChannel` 前将认证后紧随到达的消息有序暂存，
/// 确保并发竞速期间败北链路绝不会触碰共享硬件解码器或状态，而胜出链路既不会丢失同包到达的 `displayConfiguration`/`relayConfiguration`/`videoParameterSets`，
/// 又在晋升后于接收队列零跳转直喂硬件解码。
final class AtomicChannelPromotionGate: @unchecked Sendable {
    enum DeliveryDisposition {
        case deliverImmediately
        case enqueued
        case rejected
    }

    private enum State {
        case pending([ProtocolMessage])
        case promoting([ProtocolMessage])
        case promoted
        case rejected
    }

    private static let maxBufferedPrePromotionMessages = 32
    private let lock = NSLock()
    private var state: State

    init(initiallyPromoted: Bool) {
        self.state = initiallyPromoted ? .promoted : .pending([])
    }

    var isPromoted: Bool {
        lock.lock()
        defer { lock.unlock() }
        if case .promoted = state { return true }
        if case .promoting = state { return true }
        return false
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
        case .promoting(var buffer):
            if buffer.count < Self.maxBufferedPrePromotionMessages {
                buffer.append(message)
                state = .promoting(buffer)
            }
            return .enqueued
        }
    }

    func promoteAndDrain() -> [ProtocolMessage] {
        lock.lock()
        defer { lock.unlock() }
        switch state {
        case .pending(let buffer):
            state = .promoting([])
            return buffer
        case .promoting, .promoted, .rejected:
            return []
        }
    }

    /// 暂存批处理完后再次原子检查；有新消息就继续排空，没有才开放网络队列直发。
    func finishPromotionDrain() -> [ProtocolMessage]? {
        lock.lock()
        defer { lock.unlock() }
        guard case .promoting(let buffer) = state else { return nil }
        if buffer.isEmpty {
            state = .promoted
            return nil
        }
        state = .promoting([])
        return buffer
    }

    func rejectAndClear() {
        lock.lock()
        state = .rejected
        lock.unlock()
    }
}
