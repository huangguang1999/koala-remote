import CoreVideo
import Foundation
import KoalaShared

/// 会话层使用的视频解码器接口。生产环境是 `HardwareVideoDecoder`；单测注入可控的解码器，复现换解码器期间的时序。
protocol SessionVideoDecoding: AnyObject {
    var onDecodedFrame: ((CVPixelBuffer, VideoFramePayload, UInt32, UInt64) -> Void)? { get set }
    var onDecompressionSessionCreated: (() -> Void)? { get set }
    func updateParameterSets(_ parameterSets: VideoParameterSetsPayload) throws
    @discardableResult
    func decode(_ frame: VideoFramePayload) throws -> CVPixelBuffer?
    /// 可在任意线程调用，也可与另一线程上正在进行的 `decode`、`updateParameterSets` 同时调用；作废后两者都不再解码。
    /// 会话层在 `KoalaSessionClient.decoderInvalidationQueue` 上调用它，不在主线程。
    func invalidate()
}

extension HardwareVideoDecoder: SessionVideoDecoding {}

/// 把换下来的解码器带到作废队列。解码器本身不是 `Sendable`：它的两个回调属性由主线程在创建后设置一次，没有加锁。
/// 这里可以标 `@unchecked Sendable`，因为主线程交出后不再访问这个解码器，作废队列只调用按协议可在任意线程调用的
/// `invalidate()`（`HardwareVideoDecoder` 在自己的锁内改状态）。它只是一次传递，不保存状态，用不上 actor。
struct RetiredSessionVideoDecoder: @unchecked Sendable {
    let decoder: SessionVideoDecoding
}

struct SessionReceiveGateSnapshot {
    var channel: MessageTransportChannel?
    var decoder: SessionVideoDecoding?
    var decoderGeneration: UInt64 = 0
    var isAuthenticated = false
    var diagnosticAttemptIdentifier: UInt64?
    var supportsAudio = false
    var isAudioPlaybackEnabled = false
    var shouldSuspendAudioInBackground = true
    var audioPath: SessionConnectionPath?
    var supportsFiles = false
    var isAppInBackground = false

    func allowsAuthenticatedChannel(_ channel: MessageTransportChannel) -> Bool {
        self.channel === channel && isAuthenticated
    }

    func allowsAudio(on channel: MessageTransportChannel) -> Bool {
        allowsAuthenticatedChannel(channel) && supportsAudio &&
            isAudioPlaybackEnabled && !shouldSuspendAudioInBackground
    }

    func allowsFiles(on channel: MessageTransportChannel) -> Bool {
        allowsAuthenticatedChannel(channel) && supportsFiles && !isAppInBackground
    }
}

final class SessionReceiveGateStore: @unchecked Sendable {
    private let lock = NSLock()
    private var storedSnapshot = SessionReceiveGateSnapshot()

    func update(_ snapshot: SessionReceiveGateSnapshot) {
        lock.lock()
        storedSnapshot = snapshot
        lock.unlock()
    }

    func snapshot() -> SessionReceiveGateSnapshot {
        lock.lock()
        defer { lock.unlock() }
        return storedSnapshot
    }
}
