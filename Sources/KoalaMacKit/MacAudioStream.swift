import Foundation
import CoreMedia
import CoreGraphics
import ScreenCaptureKit
import KoalaShared

struct MacAudioPCMSample {
    var interleavedFloatSamples: [Float]
    var frameCount: Int
    var captureTimestampNanoseconds: UInt64
}

protocol MacAudioCaptureSource: AnyObject {
    var onAudioSamples: ((MacAudioPCMSample) -> Void)? { get set }
    var onFailure: ((Error) -> Void)? { get set }
    func start(completion: @escaping (Error?) -> Void)
    func stop()
}

/// Coordinates per-session audio requests independently from the video stream.
/// All mutable state lives on `queue`; tests inject a fake source and never create ScreenCaptureKit objects.
final class MacAudioSessionController {
    var onConfiguration: (([UUID], AudioConfigurationPayload) -> Void)?
    var onAudioFrame: (([UUID], AudioFramePayload) -> Void)?
    var onLog: ((String) -> Void)?

    private let isAudioEnabled: Bool
    private let captureSourceFactory: () -> MacAudioCaptureSource
    private let encoderFactory: () throws -> AACAudioEncoder
    private let queue = DispatchQueue(label: KoalaIdentifiers.queueLabel("audio.controller"), qos: .userInitiated)
    private var requestedSessionIDs: Set<UUID> = []
    private var unavailableReasonBySession: [UUID: String] = [:]
    private var source: MacAudioCaptureSource?
    private var encoder: AACAudioEncoder?
    private var currentConfiguration: AudioConfigurationPayload?
    private var isStarting = false
    private var isRunning = false
    private var generation: UInt64 = 0
    private var nextSequenceNumber: UInt64 = 1
    private var isSendingAudioRun = false
    private var trailingSilenceDurationNanoseconds: UInt64 = 0
    private static let silenceHangoverNanoseconds: UInt64 = 300_000_000

    init(
        isAudioEnabled: Bool = true,
        captureSourceFactory: @escaping () -> MacAudioCaptureSource = {
            ScreenCaptureMacAudioCaptureSource()
        },
        encoderFactory: @escaping () throws -> AACAudioEncoder = {
            try AACAudioEncoder(preferredCodec: .aacELD)
        }
    ) {
        self.isAudioEnabled = isAudioEnabled
        self.captureSourceFactory = captureSourceFactory
        self.encoderFactory = encoderFactory
    }

    func setAudioRequested(_ isRequested: Bool, for sessionIdentifier: UUID) {
        queue.async { [weak self] in
            guard let self else { return }
            if isRequested {
                self.requestedSessionIDs.insert(sessionIdentifier)
                if !self.isAudioEnabled {
                    let reason = "Mac 已通过 --no-audio 关闭声音"
                    self.unavailableReasonBySession[sessionIdentifier] = reason
                    self.onConfiguration?([sessionIdentifier], AudioConfigurationPayload(unavailableReason: reason))
                    return
                }
                if let reason = self.unavailableReasonBySession[sessionIdentifier] {
                    self.onConfiguration?([sessionIdentifier], AudioConfigurationPayload(unavailableReason: reason))
                    return
                }
                if self.isRunning, let configuration = self.currentConfiguration {
                    self.onConfiguration?([sessionIdentifier], configuration)
                }
            } else {
                self.requestedSessionIDs.remove(sessionIdentifier)
            }
            self.reconcileCapture()
        }
    }

    func removeSession(_ sessionIdentifier: UUID) {
        queue.async { [weak self] in
            guard let self else { return }
            self.requestedSessionIDs.remove(sessionIdentifier)
            self.unavailableReasonBySession.removeValue(forKey: sessionIdentifier)
            self.reconcileCapture()
        }
    }

    func stopAll() {
        queue.sync {
            requestedSessionIDs.removeAll()
            unavailableReasonBySession.removeAll()
            stopCapture(logStop: true)
        }
    }

    func flushForTesting() {
        queue.sync {}
        queue.sync {}
    }

    private var activeRecipientIDs: [UUID] {
        requestedSessionIDs.filter { unavailableReasonBySession[$0] == nil }
            .sorted { $0.uuidString < $1.uuidString }
    }

    private func reconcileCapture() {
        let recipients = activeRecipientIDs
        if recipients.isEmpty {
            stopCapture(logStop: true)
        } else if source == nil {
            startCapture()
        }
    }

    private func startCapture() {
        guard source == nil, !activeRecipientIDs.isEmpty else { return }
        do {
            let encoder = try encoderFactory()
            let source = captureSourceFactory()
            generation &+= 1
            let startGeneration = generation
            self.encoder = encoder
            self.source = source
            self.currentConfiguration = nil
            self.isStarting = true
            self.isRunning = false
            self.nextSequenceNumber = 1
            self.isSendingAudioRun = false
            self.trailingSilenceDurationNanoseconds = 0
            onLog?("[Audio] 开始采集")

            source.onAudioSamples = { [weak self] sample in
                self?.queue.async { [weak self] in
                    self?.handle(sample, generation: startGeneration)
                }
            }
            source.onFailure = { [weak self] error in
                self?.queue.async { [weak self] in
                    self?.handleCaptureFailure(error.localizedDescription, generation: startGeneration)
                }
            }
            source.start { [weak self] error in
                self?.queue.async { [weak self] in
                    guard let self, self.generation == startGeneration else { return }
                    if let error {
                        self.handleCaptureFailure(error.localizedDescription, generation: startGeneration)
                        return
                    }
                    self.isStarting = false
                    self.isRunning = true
                    self.currentConfiguration = encoder.configuration
                    let recipients = self.activeRecipientIDs
                    if recipients.isEmpty {
                        self.stopCapture(logStop: true)
                    } else {
                        self.onConfiguration?(recipients, encoder.configuration)
                    }
                }
            }
        } catch {
            handleCaptureFailure(error.localizedDescription, generation: generation)
        }
    }

    private func stopCapture(logStop: Bool) {
        guard let source else { return }
        generation &+= 1
        source.onAudioSamples = nil
        source.onFailure = nil
        source.stop()
        self.source = nil
        encoder = nil
        currentConfiguration = nil
        isStarting = false
        isRunning = false
        if logStop {
            onLog?("[Audio] 停止采集")
        }
    }

    private func handleCaptureFailure(_ reason: String, generation failedGeneration: UInt64) {
        guard failedGeneration == generation else { return }
        let recipients = activeRecipientIDs
        let unavailableConfiguration = AudioConfigurationPayload(unavailableReason: reason)
        for identifier in recipients {
            unavailableReasonBySession[identifier] = reason
        }
        if source != nil {
            stopCapture(logStop: false)
        }
        onLog?("[Audio] 采集失败：\(reason)")
        if !recipients.isEmpty {
            onConfiguration?(recipients, unavailableConfiguration)
        }
    }

    private func handle(_ sample: MacAudioPCMSample, generation sampleGeneration: UInt64) {
        guard sampleGeneration == generation,
              isRunning,
              let encoder,
              !activeRecipientIDs.isEmpty else { return }
        do {
            let packets = try encoder.encode(
                interleavedFloatSamples: sample.interleavedFloatSamples,
                frameCount: sample.frameCount
            )
            var timestamp = sample.captureTimestampNanoseconds
            for packet in packets {
                defer { timestamp &+= packet.durationNanoseconds }
                let sequenceNumber = nextSequenceNumber
                nextSequenceNumber &+= 1
                if packet.isSilent {
                    guard isSendingAudioRun,
                          trailingSilenceDurationNanoseconds + packet.durationNanoseconds <=
                            Self.silenceHangoverNanoseconds else {
                        isSendingAudioRun = false
                        continue
                    }
                    trailingSilenceDurationNanoseconds += packet.durationNanoseconds
                } else {
                    if !isSendingAudioRun {
                        onLog?("[Audio] 声音开始 seq=\(sequenceNumber)")
                    }
                    isSendingAudioRun = true
                    trailingSilenceDurationNanoseconds = 0
                }
                let recipients = activeRecipientIDs
                guard !recipients.isEmpty else { continue }
                onAudioFrame?(
                    recipients,
                    AudioFramePayload(
                        sequenceNumber: sequenceNumber,
                        captureTimestampNanoseconds: timestamp,
                        durationNanoseconds: packet.durationNanoseconds,
                        encodedData: packet.data
                    )
                )
            }
        } catch {
            handleCaptureFailure(error.localizedDescription, generation: sampleGeneration)
        }
    }
}

/// Production-only audio source. It owns a separate SCStream and adds no screen output.
final class ScreenCaptureMacAudioCaptureSource: NSObject, MacAudioCaptureSource, SCStreamOutput, SCStreamDelegate {
    var onAudioSamples: ((MacAudioPCMSample) -> Void)?
    var onFailure: ((Error) -> Void)?

    private let sampleQueue = DispatchQueue(label: KoalaIdentifiers.queueLabel("audio.capture"), qos: .userInteractive)
    private var stream: SCStream?

    func start(completion: @escaping (Error?) -> Void) {
        guard stream == nil else {
            completion(nil)
            return
        }
        SCShareableContent.getExcludingDesktopWindows(true, onScreenWindowsOnly: true) { [weak self] content, error in
            guard let self else { return }
            if let error {
                completion(error)
                return
            }
            let mainDisplayIdentifier = CGMainDisplayID()
            guard let display = content?.displays.first(where: { $0.displayID == mainDisplayIdentifier }) else {
                completion(Self.makeError("SCShareableContent 未找到主显示器"))
                return
            }
            let filter = SCContentFilter(display: display, excludingWindows: [])
            let configuration = SCStreamConfiguration()
            configuration.capturesAudio = true
            configuration.excludesCurrentProcessAudio = true
            configuration.sampleRate = 48_000
            configuration.channelCount = 2
            configuration.width = 2
            configuration.height = 2
            // Audio output callbacks are independent of this minimal video cadence.
            configuration.minimumFrameInterval = CMTime(value: 1, timescale: 1)
            let stream = SCStream(filter: filter, configuration: configuration, delegate: self)
            do {
                try stream.addStreamOutput(self, type: .audio, sampleHandlerQueue: self.sampleQueue)
            } catch {
                completion(error)
                return
            }
            stream.startCapture { [weak self] error in
                guard let self else { return }
                if let error {
                    completion(error)
                } else {
                    self.stream = stream
                    completion(nil)
                }
            }
        }
    }

    func stop() {
        guard let stream else { return }
        self.stream = nil
        stream.stopCapture { _ in }
    }

    func stream(
        _ stream: SCStream,
        didOutputSampleBuffer sampleBuffer: CMSampleBuffer,
        of outputType: SCStreamOutputType
    ) {
        guard outputType == .audio,
              let onAudioSamples,
              CMSampleBufferDataIsReady(sampleBuffer),
              let formatDescription = CMSampleBufferGetFormatDescription(sampleBuffer),
              let description = CMAudioFormatDescriptionGetStreamBasicDescription(formatDescription) else {
            return
        }
        let asbd = description.pointee
        guard asbd.mFormatID == kAudioFormatLinearPCM,
              asbd.mFormatFlags & kAudioFormatFlagIsFloat != 0,
              asbd.mBitsPerChannel == 32,
              asbd.mSampleRate == 48_000,
              asbd.mChannelsPerFrame == 2 else {
            onFailure?(Self.makeError("ScreenCaptureKit 返回了不支持的 PCM 格式"))
            return
        }
        let channelCount = Int(asbd.mChannelsPerFrame)
        let frameCount = CMSampleBufferGetNumSamples(sampleBuffer)
        guard frameCount > 0 else { return }
        let isNonInterleaved = asbd.mFormatFlags & kAudioFormatFlagIsNonInterleaved != 0
        let bufferCount = isNonInterleaved ? channelCount : 1
        let bufferListByteCount = MemoryLayout<AudioBufferList>.size +
            max(0, bufferCount - 1) * MemoryLayout<AudioBuffer>.size
        let rawBufferList = UnsafeMutableRawPointer.allocate(
            byteCount: bufferListByteCount,
            alignment: 16
        )
        defer { rawBufferList.deallocate() }
        let bufferListPointer = rawBufferList.assumingMemoryBound(to: AudioBufferList.self)
        var blockBuffer: CMBlockBuffer?
        let status = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sampleBuffer,
            bufferListSizeNeededOut: nil,
            bufferListOut: bufferListPointer,
            bufferListSize: bufferListByteCount,
            blockBufferAllocator: nil,
            blockBufferMemoryAllocator: nil,
            flags: 0,
            blockBufferOut: &blockBuffer
        )
        guard status == noErr else {
            onFailure?(Self.makeError("读取系统声音 PCM 失败：\(status)"))
            return
        }
        let buffers = UnsafeMutableAudioBufferListPointer(bufferListPointer)
        var interleaved: [Float] = []
        interleaved.reserveCapacity(frameCount * channelCount)
        for frameIndex in 0..<frameCount {
            for channelIndex in 0..<channelCount {
                let bufferIndex = isNonInterleaved ? channelIndex : 0
                guard let data = buffers[bufferIndex].mData else {
                    onFailure?(Self.makeError("系统声音 PCM 缓冲区为空"))
                    return
                }
                let sampleIndex = isNonInterleaved ? frameIndex : frameIndex * channelCount + channelIndex
                let pointer = data.assumingMemoryBound(to: Float.self)
                interleaved.append(pointer[sampleIndex])
            }
        }
        onAudioSamples(
            MacAudioPCMSample(
                interleavedFloatSamples: interleaved,
                frameCount: frameCount,
                captureTimestampNanoseconds: DispatchTime.now().uptimeNanoseconds
            )
        )
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        onFailure?(error)
    }

    private static func makeError(_ message: String) -> NSError {
        NSError(
            domain: "Koala.MacAudio",
            code: 1,
            userInfo: [NSLocalizedDescriptionKey: message]
        )
    }
}
