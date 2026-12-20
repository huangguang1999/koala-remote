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
    func invalidate()
}

extension HardwareVideoDecoder: SessionVideoDecoding {}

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
