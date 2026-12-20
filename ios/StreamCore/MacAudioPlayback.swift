import Foundation
import AVFoundation
import OSLog
import KoalaShared

public struct MacAudioPlaybackStatistics: Equatable, Sendable {
    public var receivedFrameCount: UInt64
    public var bufferedMilliseconds: Int
    public var interruptionCount: UInt64

    public init(
        receivedFrameCount: UInt64 = 0,
        bufferedMilliseconds: Int = 0,
        interruptionCount: UInt64 = 0
    ) {
        self.receivedFrameCount = receivedFrameCount
        self.bufferedMilliseconds = bufferedMilliseconds
        self.interruptionCount = interruptionCount
    }

    public var displayText: String {
        String(localized: "已接收 \(String(receivedFrameCount)) 帧 · 缓冲 \(String(bufferedMilliseconds)) ms · 断续 \(String(interruptionCount)) 次")
    }
}

enum MacAudioJitterDecision: Equatable {
    case play(AudioFramePayload, startsPlayback: Bool)
    case underrun
}

struct MacAudioJitterBuffer {
    static let deliveryLookAheadNanoseconds: UInt64 = 30_000_000

    private struct BufferedFrame {
        var frame: AudioFramePayload
        var arrivalUptimeNanoseconds: UInt64
    }

    private(set) var statistics = MacAudioPlaybackStatistics()
    private(set) var targetDurationNanoseconds: UInt64
    private var frames: [BufferedFrame] = []
    private var bufferedDurationNanoseconds: UInt64 = 0
    private var nextFrameStartNanoseconds: UInt64?
    private var isPlaying = false
    private var hasPlayedAnyFrame = false
    private var lastPlayedSequence: UInt64?
    private var pendingLateSequence: UInt64?

    init(path: SessionConnectionPath = .lan) {
        targetDurationNanoseconds = Self.targetDuration(for: path)
    }

    static func targetDuration(for path: SessionConnectionPath) -> UInt64 {
        UInt64((path == .relay ? 0.120 : 0.060) * 1_000_000_000)
    }

    var isEmpty: Bool { frames.isEmpty }

    mutating func setTarget(path: SessionConnectionPath) {
        let target = Self.targetDuration(for: path)
        guard target != targetDurationNanoseconds else { return }
        targetDurationNanoseconds = target
        resetTimeline()
    }

    mutating func resetTimeline() {
        frames.removeAll()
        bufferedDurationNanoseconds = 0
        nextFrameStartNanoseconds = nil
        isPlaying = false
        statistics.bufferedMilliseconds = 0
        hasPlayedAnyFrame = false
        lastPlayedSequence = nil
        pendingLateSequence = nil
    }

    mutating func resetAll() {
        resetTimeline()
        statistics = MacAudioPlaybackStatistics()
    }

    mutating func enqueue(_ frame: AudioFramePayload, at arrivalUptimeNanoseconds: UInt64) {
        statistics.receivedFrameCount &+= 1
        guard frame.durationNanoseconds > 0, !frame.encodedData.isEmpty else { return }
        if let lastPlayedSequence, frame.sequenceNumber <= lastPlayedSequence { return }
        if let lastSequence = frames.last?.frame.sequenceNumber, frame.sequenceNumber <= lastSequence {
            return
        }
        if let pending = pendingLateSequence, frame.sequenceNumber >= pending {
            if frame.sequenceNumber == pending {
                statistics.interruptionCount &+= 1
            }
            // A skipped sequence denotes Mac-suppressed silence, not an underrun.
            pendingLateSequence = nil
        }
        frames.append(BufferedFrame(
            frame: frame,
            arrivalUptimeNanoseconds: arrivalUptimeNanoseconds
        ))
        bufferedDurationNanoseconds &+= frame.durationNanoseconds
        let maximumDuration = targetDurationNanoseconds + 150_000_000
        while bufferedDurationNanoseconds > maximumDuration, frames.count > 1 {
            let removed = frames.removeFirst()
            bufferedDurationNanoseconds -= min(bufferedDurationNanoseconds, removed.frame.durationNanoseconds)
        }
        updateBufferedMilliseconds()
    }

    mutating func nextFrame(at uptimeNanoseconds: UInt64) -> MacAudioJitterDecision? {
        if !isPlaying {
            let oldestFrameHasWaitedForTarget = frames.first.map { bufferedFrame in
                uptimeNanoseconds >= bufferedFrame.arrivalUptimeNanoseconds &&
                    uptimeNanoseconds - bufferedFrame.arrivalUptimeNanoseconds >= targetDurationNanoseconds
            } ?? false
            guard bufferedDurationNanoseconds >= targetDurationNanoseconds || oldestFrameHasWaitedForTarget,
                  !frames.isEmpty else {
                return nil
            }
            // AVAudioPlayerNode starts an idle schedule immediately. Align the
            // virtual timeline to that real clock and use the look-ahead only
            // for delivery, so the player receives several frames up front.
            isPlaying = true
            nextFrameStartNanoseconds = uptimeNanoseconds
        }

        guard let frameStart = nextFrameStartNanoseconds else { return nil }
        if frames.isEmpty {
            guard uptimeNanoseconds >= frameStart else { return nil }
            pendingLateSequence = (lastPlayedSequence ?? 0) + 1
            isPlaying = false
            nextFrameStartNanoseconds = nil
            hasPlayedAnyFrame = false
            return .underrun
        }
        guard uptimeNanoseconds + Self.deliveryLookAheadNanoseconds >= frameStart else {
            return nil
        }
        let startsPlayback = !hasPlayedAnyFrame
        let frame = frames.removeFirst().frame
        bufferedDurationNanoseconds -= min(bufferedDurationNanoseconds, frame.durationNanoseconds)
        nextFrameStartNanoseconds = frameStart + frame.durationNanoseconds
        hasPlayedAnyFrame = true
        lastPlayedSequence = frame.sequenceNumber
        updateBufferedMilliseconds()
        return .play(frame, startsPlayback: startsPlayback)
    }

    private mutating func updateBufferedMilliseconds() {
        statistics.bufferedMilliseconds = Int((Double(bufferedDurationNanoseconds) / 1_000_000).rounded())
    }
}

protocol MacAudioOutput: AnyObject {
    func play(samples: DecodedAACAudioSamples, fadeIn: Bool) throws
    func stop()
}

/// Serial decoder, jitter timeline and output driver. Tests disable the timer and inject a fake output.
final class MacAudioPlaybackController {
    private let queue = DispatchQueue(label: KoalaIdentifiers.queueLabel("audio.playback"), qos: .userInteractive)
    private let output: MacAudioOutput
    private let startsTimerAutomatically: Bool
    private let logger = Logger(subsystem: KoalaIdentifiers.logSubsystem, category: "audio")
    private static let idleOutputTimeoutNanoseconds: UInt64 = 5_000_000_000
    private var jitterBuffer = MacAudioJitterBuffer()
    private var decoder: AACAudioDecoder?
    private var configuration: AudioConfigurationPayload?
    private var timer: DispatchSourceTimer?
    private var isEnabled = false
    private var lastReceivedUptimeNanoseconds: UInt64?
    private var outputIsActive = false

    init(output: MacAudioOutput, startsTimerAutomatically: Bool = true) {
        self.output = output
        self.startsTimerAutomatically = startsTimerAutomatically
    }

    deinit {
        timer?.cancel()
    }

    var statistics: MacAudioPlaybackStatistics {
        queue.sync { jitterBuffer.statistics }
    }

    func setTarget(path: SessionConnectionPath) {
        queue.async {
            self.jitterBuffer.setTarget(path: path)
        }
    }

    func configure(_ configuration: AudioConfigurationPayload, path: SessionConnectionPath) {
        queue.async {
            let previousConfiguration = self.configuration
            self.configuration = configuration
            self.jitterBuffer.setTarget(path: path)
            guard configuration.isAvailable else {
                self.stopTimelineLocked(resetStatistics: false)
                self.decoder = nil
                return
            }
            if previousConfiguration != configuration {
                self.stopTimelineLocked(resetStatistics: false)
                do {
                    self.decoder = try AACAudioDecoder(configuration: configuration)
                } catch {
                    self.decoder = nil
                    self.stopTimelineLocked(resetStatistics: false)
                    return
                }
                self.jitterBuffer.resetTimeline()
            }
            self.updateTimerLocked()
        }
    }

    func setEnabled(_ enabled: Bool) {
        queue.async {
            guard self.isEnabled != enabled else { return }
            self.isEnabled = enabled
            if enabled {
                self.updateTimerLocked()
            } else {
                self.stopTimelineLocked(resetStatistics: false)
            }
        }
    }

    func receive(_ frame: AudioFramePayload) {
        let arrivalUptimeNanoseconds = DispatchTime.now().uptimeNanoseconds
        queue.async {
            guard self.isEnabled, self.decoder != nil else { return }
            self.lastReceivedUptimeNanoseconds = arrivalUptimeNanoseconds
            self.jitterBuffer.enqueue(frame, at: arrivalUptimeNanoseconds)
            self.updateTimerLocked()
        }
    }

    func resetForNewSession() {
        queue.async {
            self.configuration = nil
            self.decoder = nil
            self.isEnabled = false
            self.stopTimelineLocked(resetStatistics: true)
        }
    }

    func flushForTesting() {
        queue.sync {}
    }

    var isTimerActiveForTesting: Bool {
        queue.sync { timer != nil }
    }

    func receiveForTesting(_ frame: AudioFramePayload, now: UInt64, pumpImmediately: Bool = true) {
        queue.sync {
            guard self.isEnabled, self.decoder != nil else { return }
            self.lastReceivedUptimeNanoseconds = now
            self.jitterBuffer.enqueue(frame, at: now)
            self.updateTimerLocked()
            if pumpImmediately {
                _ = self.pumpLocked(now: now)
            }
        }
    }

    func pumpForTesting(now: UInt64) {
        queue.sync {
            _ = self.pumpLocked(now: now)
        }
    }

    private func updateTimerLocked() {
        guard startsTimerAutomatically, isEnabled, decoder != nil else { return }
        guard timer == nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now(), repeating: .milliseconds(5))
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            _ = self.pumpLocked(now: DispatchTime.now().uptimeNanoseconds)
        }
        self.timer = timer
        timer.resume()
    }

    private func stopTimerLocked() {
        timer?.cancel()
        timer = nil
    }

    private func pumpLocked(now: UInt64) -> Bool {
        guard isEnabled, decoder != nil else { return false }
        var didAdvance = false
        while let decision = jitterBuffer.nextFrame(at: now) {
            didAdvance = true
            switch decision {
            case .underrun:
                // Keep the output alive across short gaps. The next run gets a fresh
                // decoder timeline and a short fade-in, without counting suppressed
                // Mac silence as a transport interruption.
                decoder?.reset()
                break
            case .play(let frame, let startsPlayback):
                do {
                    guard let samples = try decoder?.decode(frame.encodedData), samples.frameCount > 0 else {
                        continue
                    }
                    if startsPlayback {
                        logger.log(
                            "声音开始 seq=\(frame.sequenceNumber, privacy: .public) 缓冲=\(self.jitterBuffer.statistics.bufferedMilliseconds, privacy: .public) ms"
                        )
                    }
                    try output.play(samples: samples, fadeIn: startsPlayback)
                    outputIsActive = true
                } catch {
                    decoder?.reset()
                    jitterBuffer.resetTimeline()
                    output.stop()
                    outputIsActive = false
                    stopTimerLocked()
                    return true
                }
            }
        }
        if outputIsActive,
           let lastReceivedUptimeNanoseconds,
           now >= lastReceivedUptimeNanoseconds + Self.idleOutputTimeoutNanoseconds {
            output.stop()
            outputIsActive = false
            didAdvance = true
        }
        if !outputIsActive, jitterBuffer.isEmpty {
            stopTimerLocked()
        }
        return didAdvance
    }

    private func stopTimelineLocked(resetStatistics: Bool) {
        stopTimerLocked()
        output.stop()
        outputIsActive = false
        lastReceivedUptimeNanoseconds = nil
        decoder?.reset()
        if resetStatistics {
            jitterBuffer.resetAll()
        } else {
            jitterBuffer.resetTimeline()
        }
    }
}

internal enum MacAudioSessionPreparer {
    internal static func prepareForPictureInPicture() {
        try? prepareForPlayback()
    }

    fileprivate static func prepareForPlayback() throws {
        try AVAudioSession.sharedInstance().setCategory(
            .playback,
            mode: .default,
            options: [.mixWithOthers]
        )
    }
}

/// Production output is lazy: no AVAudioEngine or audio session is created until decoded sound is played.
final class AVAudioEngineMacAudioOutput: MacAudioOutput {
    private var engine: AVAudioEngine?
    private var player: AVAudioPlayerNode?
    private var isActive = false
    private var format: AVAudioFormat?

    func play(samples: DecodedAACAudioSamples, fadeIn: Bool) throws {
        guard samples.frameCount > 0 else { return }
        let format = try outputFormat(for: samples)
        let player: AVAudioPlayerNode
        if !isActive {
            let audioSession = AVAudioSession.sharedInstance()
            try MacAudioSessionPreparer.prepareForPlayback()
            try audioSession.setActive(true)
            isActive = true
            let engine = AVAudioEngine()
            let newPlayer = AVAudioPlayerNode()
            self.engine = engine
            self.player = newPlayer
            engine.attach(newPlayer)
            engine.connect(newPlayer, to: engine.mainMixerNode, format: format)
            try engine.start()
            newPlayer.play()
            player = newPlayer
        } else if let existingPlayer = self.player {
            player = existingPlayer
        } else {
            throw AACAudioCodecError.invalidConfiguration
        }
        guard let buffer = AVAudioPCMBuffer(
            pcmFormat: format,
            frameCapacity: AVAudioFrameCount(samples.frameCount)
        ) else { return }
        buffer.frameLength = AVAudioFrameCount(samples.frameCount)
        let fadeFrameCount = fadeIn ? min(samples.frameCount, Int(samples.sampleRate * 0.003)) : 0
        for channel in 0..<samples.channelCount {
            guard let destination = buffer.floatChannelData?[channel] else { continue }
            for frame in 0..<samples.frameCount {
                let source = samples.interleavedFloatSamples[frame * samples.channelCount + channel]
                let gain = frame < fadeFrameCount ? Float(frame + 1) / Float(fadeFrameCount) : 1
                destination[frame] = source * gain
            }
        }
        player.scheduleBuffer(buffer)
    }

    func stop() {
        player?.stop()
        engine?.stop()
        player = nil
        engine = nil
        guard isActive else { return }
        isActive = false
        try? AVAudioSession.sharedInstance().setActive(false, options: [.notifyOthersOnDeactivation])
    }

    private func outputFormat(for samples: DecodedAACAudioSamples) throws -> AVAudioFormat {
        if let format,
           format.sampleRate == samples.sampleRate,
           format.channelCount == AVAudioChannelCount(samples.channelCount) {
            return format
        }
        guard let newFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: samples.sampleRate,
            channels: AVAudioChannelCount(samples.channelCount),
            interleaved: false
        ) else {
            throw AACAudioCodecError.invalidConfiguration
        }
        stop()
        self.format = newFormat
        return newFormat
    }
}
