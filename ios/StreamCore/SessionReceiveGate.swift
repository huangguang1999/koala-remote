import Foundation
import KoalaShared

struct SessionReceiveGateSnapshot {
    var channel: MessageTransportChannel?
    var decoder: HardwareVideoDecoder?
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
