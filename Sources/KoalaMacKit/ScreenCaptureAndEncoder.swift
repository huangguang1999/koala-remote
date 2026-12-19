import Foundation
import CoreGraphics
import CoreMedia
import CoreVideo
import ScreenCaptureKit
import VideoToolbox
import KoalaShared

/// 单调递增的采集代次。停止或重建采集时作废旧令牌，异步回调只能发布仍有效的代次。
internal final class CaptureGenerationGate {
    internal struct Token: Equatable {
        fileprivate let rawValue: UInt64
    }

    private let lock = NSLock()
    private var rawGeneration: UInt64 = 0

    internal var currentToken: Token {
        lock.lock()
        defer { lock.unlock() }
        return Token(rawValue: rawGeneration)
    }

    @discardableResult
    internal func invalidate() -> Token {
        lock.lock()
        rawGeneration &+= 1
        if rawGeneration == 0 { rawGeneration = 1 }
        let token = Token(rawValue: rawGeneration)
        lock.unlock()
        return token
    }

    internal func isCurrent(_ token: Token) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return token.rawValue == rawGeneration
    }
}

public final class ScreenCaptureAndEncoder: NSObject, SCStreamOutput, SCStreamDelegate {
    private struct PendingCaptureSample {
        let pixelBuffer: CVPixelBuffer
        let captureUptimeNanoseconds: UInt64
        let presentationMicroseconds: UInt64
        let generation: CaptureGenerationGate.Token
    }

    private let captureCallbackQueue = DispatchQueue(
        label: KoalaIdentifiers.queueLabel("scstream.capture"),
        qos: .userInteractive
    )
    private let encoderQueue = DispatchQueue(
        label: KoalaIdentifiers.queueLabel("vtencoder"),
        qos: .userInteractive
    )

    private let stateLock = NSLock()
    private let detectorLock = NSLock()
    private let captureGenerationGate = CaptureGenerationGate()
    private var streamGenerations: [ObjectIdentifier: CaptureGenerationGate.Token] = [:]
    private var tileChangeDetector = DirtyTileHashDetector(tileSize: 64)
    private var latestSampleSlot: PendingCaptureSample?
    private var isEncoderWorkerScheduled = false
    private var lastEncodedPixelBuffer: CVPixelBuffer?
    private var lastCaptureUptimeNanoseconds: UInt64 = 0
    private var lastPresentationMicroseconds: UInt64 = 0

    private var stream: SCStream?
    private var shareableDisplay: SCDisplay?
    private var compressionSession: VTCompressionSession?
    private var finalFrameTracker = FinalFrameDeliveryTracker()
    private var refinementTimerState: (id: FinalFrameDeliveryTracker.ScheduleID, timer: DispatchSourceTimer)?
    private var fullFrameRecoveryTimerState: (id: FinalFrameDeliveryTracker.ScheduleID, timer: DispatchSourceTimer)?
    private let videoDiagnostics = VideoDiagnosticsReporter()
    private var diagnosticsTimerState: (deadline: TimeInterval, timer: DispatchSourceTimer)?

    private var displayID: CGDirectDisplayID = kCGNullDirectDisplay
    private var pixelWidth: Int = 0
    private var pixelHeight: Int = 0
    public private(set) var activeCodec: VideoCodecKind = .hevc
    private var qualityPreset: VideoQualityPreset = .automatic
    private var maximumRefreshRate: Int = 60
    private var currentTargetFPS: Int = 60
    private var currentMotionBitrateBps: Int = 10_000_000
    private var currentRefinementBitrateBps: Int = 24_000_000

    private var forceNextKeyframe: Bool = true
    private var hasSentParameterSets: Bool = false
    private var lastParameterSets: VideoParameterSetsPayload?
    private var frameSequenceCounter: UInt64 = 0
    private var rateController = AdaptiveStreamRateController(
        initialParameters: StreamRateParameters(
            motionBitrateBitsPerSecond: 10_000_000,
            refinementBitrateBitsPerSecond: 24_000_000,
            targetFramesPerSecond: 60
        )
    )
    private var backlogDropCountInInterval: Int = 0

    /// Returns the number of currently unacknowledged in-flight video frames in the transport send queue.
    /// When >= 2, we drop incoming motion frames BEFORE VTCompressionSession so latency never accumulates and P-frame reference chains stay intact.
    public var inFlightSendCountProvider: (() -> Int)?

    public var onParameterSets: ((VideoParameterSetsPayload) -> Void)?
    public var onEncodedFrame: ((VideoFramePayload) -> Void)?
    /// Stage timing callback: (frameSeq, t3CaptureNs, t4EncodeStartNs, t4bEncodeDoneNs)
    public var onFrameStageTiming: ((UInt64, UInt64, UInt64, UInt64) -> Void)?
    /// 每次自适应速率控制实际调整目标帧率或码率时触发。
    public var onRateAdaptation: ((AdaptiveStreamRateDecision) -> Void)?
    /// 视频丢帧、跳过与重发补发的节流诊断日志回调（最多每 5 秒一行，全 0 不输出，停止采集时输出剩余计数）。
    public var onDiagnosticLog: ((String) -> Void)?

    public override init() {
        super.init()
        videoDiagnostics.onLog = { [weak self] line in
            self?.onDiagnosticLog?(line)
        }
    }

    deinit {
        stop()
    }

    public func start(
        displayID: CGDirectDisplayID,
        pixelWidth: Int,
        pixelHeight: Int,
        preferredCodec: VideoCodecKind = .hevc,
        qualityPreset: VideoQualityPreset = .automatic,
        maxFPS: Int = 60
    ) throws {
        stop()
        let generation = captureGenerationGate.currentToken

        self.displayID = displayID
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
        self.qualityPreset = qualityPreset
        self.maximumRefreshRate = max(10, min(120, maxFPS))

        let (baseBitrate, peakBitrate, presetFPS) = Self.targetParameters(
            preset: qualityPreset,
            pixelWidth: pixelWidth,
            pixelHeight: pixelHeight,
            maxFPS: maximumRefreshRate
        )
        let clampedPresetFPS = max(10, min(maximumRefreshRate, presetFPS))
        self.currentMotionBitrateBps = baseBitrate
        self.currentRefinementBitrateBps = peakBitrate
        self.currentTargetFPS = clampedPresetFPS
        let initialRateParameters = StreamRateParameters(
            motionBitrateBitsPerSecond: baseBitrate,
            refinementBitrateBitsPerSecond: peakBitrate,
            targetFramesPerSecond: clampedPresetFPS
        )
        stateLock.lock()
        self.forceNextKeyframe = true
        self.hasSentParameterSets = false
        self.lastParameterSets = nil
        stateLock.unlock()
        detectorLock.lock()
        self.tileChangeDetector.reset()
        detectorLock.unlock()

        // Set up VideoToolbox compression session (try preferredCodec first, fallback to H.264)
        try encoderQueue.sync {
            self.cancelDeliveryTimersOnEncoderQueue()
            self.finalFrameTracker.reset()
            self.cancelDiagnosticsTimerOnEncoderQueue()
            self.videoDiagnostics.reset()
            self.backlogDropCountInInterval = 0
            self.rateController.reset(to: initialRateParameters)
            if let session = Self.createCompressionSession(
                width: pixelWidth,
                height: pixelHeight,
                codec: preferredCodec,
                averageBitrate: baseBitrate,
                expectedFPS: clampedPresetFPS
            ) {
                self.compressionSession = session
                self.activeCodec = preferredCodec
            } else if preferredCodec != .h264,
                      let fallback = Self.createCompressionSession(
                          width: pixelWidth,
                          height: pixelHeight,
                          codec: .h264,
                          averageBitrate: baseBitrate,
                          expectedFPS: clampedPresetFPS
                      ) {
                self.compressionSession = fallback
                self.activeCodec = .h264
            } else {
                throw VideoCodecError.decompressionSessionCreationFailed(-12908)
            }
        }

        // Start ScreenCaptureKit stream solely for `displayID` with showsCursor = false using direct GCD completion handlers
        var startError: Error?
        let startSemaphore = DispatchSemaphore(value: 0)

        SCShareableContent.getExcludingDesktopWindows(true, onScreenWindowsOnly: true) { [weak self] content, error in
            guard let self = self, self.captureGenerationGate.isCurrent(generation) else {
                startSemaphore.signal()
                return
            }
            if let error = error {
                startError = error
                startSemaphore.signal()
                return
            }
            guard let matchedDisplay = content?.displays.first(where: { $0.displayID == displayID }) else {
                startError = NSError(
                    domain: "Koala.ScreenCapture",
                    code: 404,
                    userInfo: [NSLocalizedDescriptionKey: "SCShareableContent 未找到虚拟显示器 id=\(displayID)"]
                )
                startSemaphore.signal()
                return
            }
            self.stateLock.lock()
            let isCurrent = self.captureGenerationGate.isCurrent(generation)
            if isCurrent {
                self.shareableDisplay = matchedDisplay
            }
            self.stateLock.unlock()
            guard isCurrent else {
                startSemaphore.signal()
                return
            }
            let filter = SCContentFilter(display: matchedDisplay, excludingWindows: [])
            let config = Self.makeSCStreamConfiguration(
                width: pixelWidth,
                height: pixelHeight,
                fps: presetFPS
            )
            let newStream = SCStream(filter: filter, configuration: config, delegate: self)
            self.stateLock.lock()
            if self.captureGenerationGate.isCurrent(generation) {
                self.streamGenerations[ObjectIdentifier(newStream)] = generation
            }
            self.stateLock.unlock()
            do {
                try newStream.addStreamOutput(self, type: .screen, sampleHandlerQueue: self.captureCallbackQueue)
            } catch {
                startError = error
                startSemaphore.signal()
                return
            }
            newStream.startCapture { captureError in
                if let captureError = captureError {
                    startError = captureError
                } else {
                    self.stateLock.lock()
                    let isCurrent = self.captureGenerationGate.isCurrent(generation)
                    if isCurrent {
                        self.stream = newStream
                    }
                    self.stateLock.unlock()
                    if !isCurrent {
                        newStream.stopCapture { _ in }
                    }
                }
                startSemaphore.signal()
            }
        }

        let waitDeadline = Date().addingTimeInterval(15.0)
        while startSemaphore.wait(timeout: .now() + 0.02) == .timedOut {
            if Date() > waitDeadline {
                startError = NSError(
                    domain: "Koala.ScreenCapture",
                    code: 408,
                    userInfo: [NSLocalizedDescriptionKey: "SCStream startCapture 超时"]
                )
                break
            }
            if Thread.isMainThread {
                VirtualDisplayManager.pumpMainThreadBriefly(0.02)
            } else {
                VirtualDisplayManager.wakeMainApplicationEventLoop()
            }
        }
        if let error = startError {
            stop()
            throw error
        }
    }

    public func stop() {
        stateLock.lock()
        captureGenerationGate.invalidate()
        let activeStream = stream
        stream = nil
        shareableDisplay = nil
        streamGenerations.removeAll()
        latestSampleSlot = nil
        isEncoderWorkerScheduled = false
        stateLock.unlock()
        if let activeStream = activeStream {
            let sem = DispatchSemaphore(value: 0)
            activeStream.stopCapture { _ in
                sem.signal()
            }
            _ = sem.wait(timeout: .now() + 0.5)
        }

        encoderQueue.sync {
            cancelDeliveryTimersOnEncoderQueue()
            finalFrameTracker.reset()
            cancelDiagnosticsTimerOnEncoderQueue()
            _ = videoDiagnostics.flushForStop()
            backlogDropCountInInterval = 0
            rateController.reset(
                to: StreamRateParameters(
                    motionBitrateBitsPerSecond: currentMotionBitrateBps,
                    refinementBitrateBitsPerSecond: currentRefinementBitrateBps,
                    targetFramesPerSecond: currentTargetFPS
                )
            )
            if let comp = compressionSession {
                VTCompressionSessionInvalidate(comp)
                compressionSession = nil
            }
        }

        stateLock.lock()
        latestSampleSlot = nil
        isEncoderWorkerScheduled = false
        lastEncodedPixelBuffer = nil
        stateLock.unlock()

        detectorLock.lock()
        tileChangeDetector.reset()
        detectorLock.unlock()
    }

    public func requestImmediateKeyframe() {
        let generation = captureGenerationGate.currentToken
        encoderQueue.async { [weak self] in
            guard let self = self else { return }
            self.stateLock.lock()
            guard self.captureGenerationGate.isCurrent(generation) else {
                self.stateLock.unlock()
                return
            }
            self.forceNextKeyframe = true
            self.hasSentParameterSets = false
            self.stateLock.unlock()
            // If screen is currently static, re-encode last pixel buffer as an IDR keyframe right away
            if let buffer = self.lastEncodedPixelBuffer {
                let nowNs = DispatchTime.now().uptimeNanoseconds
                let nextPts = self.lastPresentationMicroseconds + 10_000
                self.lastPresentationMicroseconds = nextPts
                if let outcome = self.encodePixelBufferOnEncoderQueue(
                    buffer,
                    captureNanoseconds: nowNs,
                    presentationMicroseconds: nextPts,
                    forceKeyframe: true,
                    purpose: .fullFrame,
                    allowDropRetry: false,
                    generation: generation
                ) {
                    self.finalFrameTracker.recordImmediateKeyframeOutcome(outcome)
                    self.syncDeliveryTimersOnEncoderQueue(generation: generation)
                }
            }
        }
    }

    public func updateQualityPreset(_ newPreset: VideoQualityPreset) {
        encoderQueue.async { [weak self] in
            guard let self = self else { return }
            self.qualityPreset = newPreset
            let (baseBps, peakBps, fps) = Self.targetParameters(
                preset: newPreset,
                pixelWidth: self.pixelWidth,
                pixelHeight: self.pixelHeight,
                maxFPS: self.maximumRefreshRate
            )
            let clampedFPS = max(10, min(self.maximumRefreshRate, fps))
            self.rateController.applyPresetParameters(
                StreamRateParameters(
                    motionBitrateBitsPerSecond: baseBps,
                    refinementBitrateBitsPerSecond: peakBps,
                    targetFramesPerSecond: clampedFPS
                )
            )
            self.applyBitrateAndFPSOnEncoderQueue(
                motionBitrate: baseBps,
                refinementBitrate: peakBps,
                targetFPS: clampedFPS
            )
            let generation = self.captureGenerationGate.currentToken
            guard self.compressionSession != nil,
                  self.captureGenerationGate.isCurrent(generation) else { return }
            self.finalFrameTracker.scheduleQualityPresetRefinement()
            self.syncDeliveryTimersOnEncoderQueue(generation: generation)
        }
    }

    public func handleClientReceiverStatistics(_ stats: ReceiverStatisticsPayload) {
        encoderQueue.async { [weak self] in
            guard let self = self else { return }
            let (presetBaseBps, presetPeakBps, presetFPS) = Self.targetParameters(
                preset: self.qualityPreset,
                pixelWidth: self.pixelWidth,
                pixelHeight: self.pixelHeight,
                maxFPS: self.maximumRefreshRate
            )
            let presetParameters = StreamRateParameters(
                motionBitrateBitsPerSecond: presetBaseBps,
                refinementBitrateBitsPerSecond: presetPeakBps,
                targetFramesPerSecond: max(10, min(self.maximumRefreshRate, presetFPS))
            )

            let localDrops = self.backlogDropCountInInterval
            self.backlogDropCountInInterval = 0

            let decision = self.rateController.evaluate(
                receiverStatistics: stats,
                localDroppedFrameCount: localDrops,
                presetParameters: presetParameters
            )
            if decision.didChangeRate {
                self.applyBitrateAndFPSOnEncoderQueue(
                    motionBitrate: decision.targetParameters.motionBitrateBitsPerSecond,
                    refinementBitrate: decision.targetParameters.refinementBitrateBitsPerSecond,
                    targetFPS: decision.targetParameters.targetFramesPerSecond
                )
                self.onRateAdaptation?(decision)
            }
        }
    }

    // MARK: - SCStreamOutput

    private func captureGeneration(for stream: SCStream) -> CaptureGenerationGate.Token? {
        stateLock.lock()
        let generation = streamGenerations[ObjectIdentifier(stream)]
        stateLock.unlock()
        guard let generation, captureGenerationGate.isCurrent(generation) else { return nil }
        return generation
    }

    public func stream(
        _ stream: SCStream,
        didOutputSampleBuffer sampleBuffer: CMSampleBuffer,
        of outputType: SCStreamOutputType
    ) {
        guard outputType == .screen,
              CMSampleBufferIsValid(sampleBuffer),
              let generation = captureGeneration(for: stream) else { return }

        // Inspect ScreenCaptureKit frame status & dirty rects — skip .idle / empty-dirty frames while keeping
        // full-pixel tile hashing over every dirty tile so small updates (menu bar clock, single character, cursor) never drop.
        let frameInfo: NSDictionary? = {
            guard let rawAttachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as NSArray? else {
                return nil
            }
            return rawAttachments.firstObject as? NSDictionary
        }()

        if let info = frameInfo,
           let statusNum = info[SCStreamFrameInfo.status.rawValue] as? NSNumber,
           let status = SCFrameStatus(rawValue: statusNum.intValue),
           status != .complete {
            return
        }

        stateLock.lock()
        let mustForceEncode = !hasSentParameterSets || forceNextKeyframe
        stateLock.unlock()

        var rawDirtyRects: [CGRect]? = nil
        if let info = frameInfo,
           let dirtyArray = info[SCStreamFrameInfo.dirtyRects.rawValue] as? NSArray {
            if dirtyArray.count == 0 {
                if !mustForceEncode {
                    return
                }
                // Force initial/keyframe capture to build a full baseline tile table.
                rawDirtyRects = nil
            } else {
                rawDirtyRects = DirtyRectCoordinateMapper.parseDirtyRects(from: dirtyArray)
            }
        }

        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }

        let contentRect = DirtyRectCoordinateMapper.decodeRect(
            from: frameInfo?[SCStreamFrameInfo.contentRect.rawValue]
        )
        let contentScale = (frameInfo?[SCStreamFrameInfo.contentScale.rawValue] as? NSNumber).map { CGFloat($0.doubleValue) }
        let scaleFactor = (frameInfo?[SCStreamFrameInfo.scaleFactor.rawValue] as? NSNumber).map { CGFloat($0.doubleValue) }
        let mappedDirtyRects = DirtyRectCoordinateMapper.mapToPixelRects(
            rawDirtyRects: rawDirtyRects,
            contentRect: contentRect,
            contentScale: contentScale,
            scaleFactor: scaleFactor,
            pixelWidth: CVPixelBufferGetWidth(pixelBuffer),
            pixelHeight: CVPixelBufferGetHeight(pixelBuffer)
        )

        detectorLock.lock()
        let hasPixelChange = tileChangeDetector.detectChanges(
            in: pixelBuffer,
            dirtyPixelRects: mappedDirtyRects
        )
        detectorLock.unlock()

        if !hasPixelChange && !mustForceEncode {
            return
        }

        let captureNs = DispatchTime.now().uptimeNanoseconds
        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        let ptsUs: UInt64 = pts.isNumeric
            ? UInt64(max(0, CMTimeConvertScale(pts, timescale: 1_000_000, method: .default).value))
            : (captureNs / 1_000)

        // Single-slot overwrite: always keep ONLY the newest frame!
        stateLock.lock()
        guard captureGenerationGate.isCurrent(generation) else {
            stateLock.unlock()
            return
        }
        latestSampleSlot = PendingCaptureSample(
            pixelBuffer: pixelBuffer,
            captureUptimeNanoseconds: captureNs,
            presentationMicroseconds: ptsUs,
            generation: generation
        )
        let shouldSchedule = !isEncoderWorkerScheduled
        if shouldSchedule {
            isEncoderWorkerScheduled = true
        }
        stateLock.unlock()

        if shouldSchedule {
            encoderQueue.async { [weak self] in
                self?.drainLatestSampleOnEncoderQueue()
            }
        }
    }

    private func drainLatestSampleOnEncoderQueue() {
        while true {
            stateLock.lock()
            guard let sample = latestSampleSlot else {
                isEncoderWorkerScheduled = false
                stateLock.unlock()
                return
            }
            latestSampleSlot = nil
            stateLock.unlock()
            guard captureGenerationGate.isCurrent(sample.generation) else { continue }

            self.lastEncodedPixelBuffer = sample.pixelBuffer
            self.lastCaptureUptimeNanoseconds = sample.captureUptimeNanoseconds
            let monotonicPts = max(self.lastPresentationMicroseconds + 1_000, sample.presentationMicroseconds)
            self.lastPresentationMicroseconds = monotonicPts

            // 有新样本进入 drain：取消所有未执行的重发和补发计划，以新样本为准
            cancelDeliveryTimersOnEncoderQueue()
            finalFrameTracker.noteNewSampleEnteredDrain()

            // Drop motion frames BEFORE encoding if network send queue is backed up (except first keyframe)
            let inFlight = inFlightSendCountProvider?() ?? 0
            stateLock.lock()
            let needsKeyframe = forceNextKeyframe || !hasSentParameterSets
            let sentParamSets = hasSentParameterSets
            stateLock.unlock()
            if !needsKeyframe && sentParamSets && inFlight >= 2 {
                backlogDropCountInInterval += 1
                videoDiagnostics.recordBacklogSkip()
                syncDiagnosticsTimerOnEncoderQueue(generation: sample.generation)
                finalFrameTracker.noteBacklogSkip()
                syncDeliveryTimersOnEncoderQueue(generation: sample.generation)
                continue
            }

            stateLock.lock()
            let forceIDR = forceNextKeyframe || !hasSentParameterSets
            forceNextKeyframe = false
            stateLock.unlock()

            _ = encodePixelBufferOnEncoderQueue(
                sample.pixelBuffer,
                captureNanoseconds: sample.captureUptimeNanoseconds,
                presentationMicroseconds: monotonicPts,
                forceKeyframe: forceIDR,
                purpose: .motion,
                allowDropRetry: true,
                generation: sample.generation
            )
            if captureGenerationGate.isCurrent(sample.generation) {
                syncDeliveryTimersOnEncoderQueue(generation: sample.generation)
            }
        }
    }

    private func cancelDeliveryTimersOnEncoderQueue() {
        refinementTimerState?.timer.cancel()
        refinementTimerState = nil
        fullFrameRecoveryTimerState?.timer.cancel()
        fullFrameRecoveryTimerState = nil
    }

    private func syncDeliveryTimersOnEncoderQueue(generation: CaptureGenerationGate.Token) {
        guard captureGenerationGate.isCurrent(generation) else {
            cancelDeliveryTimersOnEncoderQueue()
            return
        }

        if let plan = finalFrameTracker.pendingRefinement {
            if refinementTimerState?.id != plan.id {
                refinementTimerState?.timer.cancel()
                let timer = DispatchSource.makeTimerSource(queue: encoderQueue)
                let delayMicroseconds = max(0, Int((plan.delay * 1_000_000).rounded()))
                timer.schedule(deadline: .now() + .microseconds(delayMicroseconds))
                let scheduleID = plan.id
                timer.setEventHandler { [weak self] in
                    guard let self = self,
                          self.captureGenerationGate.isCurrent(generation) else { return }
                    self.handleRefinementTimerFiredOnEncoderQueue(
                        scheduleID: scheduleID,
                        generation: generation
                    )
                }
                refinementTimerState = (id: scheduleID, timer: timer)
                timer.resume()
            }
        } else {
            refinementTimerState?.timer.cancel()
            refinementTimerState = nil
        }

        if let plan = finalFrameTracker.pendingFullFrameRecovery {
            if fullFrameRecoveryTimerState?.id != plan.id {
                fullFrameRecoveryTimerState?.timer.cancel()
                let timer = DispatchSource.makeTimerSource(queue: encoderQueue)
                let delayMicroseconds = max(0, Int((plan.delay * 1_000_000).rounded()))
                timer.schedule(deadline: .now() + .microseconds(delayMicroseconds))
                let scheduleID = plan.id
                timer.setEventHandler { [weak self] in
                    guard let self = self,
                          self.captureGenerationGate.isCurrent(generation) else { return }
                    self.handleFullFrameRecoveryTimerFiredOnEncoderQueue(
                        scheduleID: scheduleID,
                        generation: generation
                    )
                }
                fullFrameRecoveryTimerState = (id: scheduleID, timer: timer)
                timer.resume()
            }
        } else {
            fullFrameRecoveryTimerState?.timer.cancel()
            fullFrameRecoveryTimerState = nil
        }
    }

    private func handleRefinementTimerFiredOnEncoderQueue(
        scheduleID: FinalFrameDeliveryTracker.ScheduleID,
        generation: CaptureGenerationGate.Token
    ) {
        guard captureGenerationGate.isCurrent(generation),
              let request = finalFrameTracker.beginScheduledRefinement(id: scheduleID) else {
            syncDeliveryTimersOnEncoderQueue(generation: generation)
            return
        }
        refinementTimerState = nil

        guard let pixelBuffer = self.lastEncodedPixelBuffer else {
            syncDeliveryTimersOnEncoderQueue(generation: generation)
            return
        }

        if request.isRetry {
            videoDiagnostics.recordRefinementRetry()
            syncDiagnosticsTimerOnEncoderQueue(generation: generation)
        }

        let nowNs = DispatchTime.now().uptimeNanoseconds
        let nextPts = self.lastPresentationMicroseconds + 16_667
        self.lastPresentationMicroseconds = nextPts
        // 初次与第一次重发按清晰帧码率编码残差 P 帧（尚未发过参数集时除外），避免低延迟码率控制桶溢出；
        // 第二次重发按状态机决定强制关键帧。
        self.stateLock.lock()
        let needsParamSets = !self.hasSentParameterSets
        self.stateLock.unlock()

        guard let outcome = encodePixelBufferOnEncoderQueue(
            pixelBuffer,
            captureNanoseconds: nowNs,
            presentationMicroseconds: nextPts,
            forceKeyframe: request.forceKeyframe || needsParamSets,
            purpose: .refinement,
            allowDropRetry: false,
            generation: generation
        ) else {
            return
        }
        finalFrameTracker.completeRefinement(outcome)
        syncDeliveryTimersOnEncoderQueue(generation: generation)
    }

    private func handleFullFrameRecoveryTimerFiredOnEncoderQueue(
        scheduleID: FinalFrameDeliveryTracker.ScheduleID,
        generation: CaptureGenerationGate.Token
    ) {
        guard captureGenerationGate.isCurrent(generation),
              let request = finalFrameTracker.beginScheduledFullFrameRecovery(id: scheduleID) else {
            syncDeliveryTimersOnEncoderQueue(generation: generation)
            return
        }
        fullFrameRecoveryTimerState = nil

        guard let pixelBuffer = self.lastEncodedPixelBuffer else {
            syncDeliveryTimersOnEncoderQueue(generation: generation)
            return
        }

        videoDiagnostics.recordStationaryFullFrameRecovery()
        syncDiagnosticsTimerOnEncoderQueue(generation: generation)

        let nowNs = DispatchTime.now().uptimeNanoseconds
        let nextPts = self.lastPresentationMicroseconds + 16_667
        self.lastPresentationMicroseconds = nextPts

        guard let outcome = encodePixelBufferOnEncoderQueue(
            pixelBuffer,
            captureNanoseconds: nowNs,
            presentationMicroseconds: nextPts,
            forceKeyframe: request.forceKeyframe,
            purpose: .fullFrame,
            allowDropRetry: false,
            generation: generation
        ) else {
            return
        }
        finalFrameTracker.completeFullFrameRecovery(outcome)
        syncDeliveryTimersOnEncoderQueue(generation: generation)
    }

    private func cancelDiagnosticsTimerOnEncoderQueue() {
        diagnosticsTimerState?.timer.cancel()
        diagnosticsTimerState = nil
    }

    private func syncDiagnosticsTimerOnEncoderQueue(generation: CaptureGenerationGate.Token) {
        guard captureGenerationGate.isCurrent(generation),
              let deadline = videoDiagnostics.nextFlushDeadline,
              let remainingDelay = videoDiagnostics.remainingDelayUntilFlush() else {
            cancelDiagnosticsTimerOnEncoderQueue()
            return
        }

        if let existing = diagnosticsTimerState, existing.deadline == deadline {
            return
        }

        diagnosticsTimerState?.timer.cancel()
        let timer = DispatchSource.makeTimerSource(queue: encoderQueue)
        // 额外留 1 ms 余量，确保唤醒时单调时钟已越过截止时间
        let delayMicroseconds = max(1_000, Int((remainingDelay * 1_000_000).rounded(.up)) + 1_000)
        timer.schedule(
            deadline: .now() + .microseconds(delayMicroseconds),
            leeway: .milliseconds(100)
        )
        timer.setEventHandler { [weak self] in
            guard let self = self,
                  self.captureGenerationGate.isCurrent(generation) else { return }
            self.diagnosticsTimerState = nil
            _ = self.videoDiagnostics.flushIfDue()
            self.syncDiagnosticsTimerOnEncoderQueue(generation: generation)
        }
        diagnosticsTimerState = (deadline: deadline, timer: timer)
        timer.resume()
    }

    @discardableResult
    private func encodePixelBufferOnEncoderQueue(
        _ pixelBuffer: CVPixelBuffer,
        captureNanoseconds: UInt64,
        presentationMicroseconds: UInt64,
        forceKeyframe: Bool,
        purpose: EncodedFramePurpose,
        allowDropRetry: Bool = true,
        generation: CaptureGenerationGate.Token
    ) -> FrameEncodingOutcome? {
        guard let firstOutcome = encodeSingleFrameOnEncoderQueue(
            pixelBuffer,
            captureNanoseconds: captureNanoseconds,
            presentationMicroseconds: presentationMicroseconds,
            forceKeyframe: forceKeyframe,
            purpose: purpose,
            generation: generation
        ) else {
            return nil
        }

        if purpose == .motion {
            finalFrameTracker.recordMotionFrameOutcome(firstOutcome)
        }

        // Fallback guard: if hardware low-latency CBR ever dropped a genuine motion frame after a bitrate spike,
        // immediately re-submit once with forced sync so first-scroll/first-click latency never waits 250ms.
        if allowDropRetry && purpose == .motion && firstOutcome == .dropped {
            let retryPts = self.lastPresentationMicroseconds + 8_333
            self.lastPresentationMicroseconds = retryPts
            guard let retryOutcome = encodeSingleFrameOnEncoderQueue(
                pixelBuffer,
                captureNanoseconds: captureNanoseconds,
                presentationMicroseconds: retryPts,
                forceKeyframe: true,
                purpose: .motion,
                generation: generation
            ) else {
                return nil
            }
            finalFrameTracker.recordMotionFrameOutcome(retryOutcome)
            return retryOutcome
        }

        return firstOutcome
    }

    private func encodeSingleFrameOnEncoderQueue(
        _ pixelBuffer: CVPixelBuffer,
        captureNanoseconds: UInt64,
        presentationMicroseconds: UInt64,
        forceKeyframe: Bool,
        purpose: EncodedFramePurpose,
        generation: CaptureGenerationGate.Token
    ) -> FrameEncodingOutcome? {
        guard captureGenerationGate.isCurrent(generation),
              let session = compressionSession else { return nil }

        let usesRefinementBitrate = purpose.usesRefinementBitrate
        if usesRefinementBitrate {
            VTSessionSetProperty(
                session,
                key: kVTCompressionPropertyKey_AverageBitRate,
                value: NSNumber(value: currentRefinementBitrateBps)
            )
        }

        var frameOptions: [CFString: Any] = [:]
        if forceKeyframe {
            frameOptions[kVTEncodeFrameOptionKey_ForceKeyFrame] = kCFBooleanTrue
        }
        let optionsCF = frameOptions.isEmpty ? nil : (frameOptions as CFDictionary)
        let pts = CMTime(value: CMTimeValue(presentationMicroseconds), timescale: 1_000_000)
        var infoFlags = VTEncodeInfoFlags()
        let codec = self.activeCodec
        let encodeStartNs = DispatchTime.now().uptimeNanoseconds
        var wasDroppedInCallback = false
        var didDeliverEncodedFrame = false

        let status = VTCompressionSessionEncodeFrame(
            session,
            imageBuffer: pixelBuffer,
            presentationTimeStamp: pts,
            duration: .invalid,
            frameProperties: optionsCF,
            infoFlagsOut: &infoFlags
        ) { [weak self] encodeStatus, callbackFlags, encodedSampleBuffer in
            guard let self = self, self.captureGenerationGate.isCurrent(generation) else { return }
            if callbackFlags.contains(.frameDropped) || encodedSampleBuffer == nil || encodeStatus != noErr {
                wasDroppedInCallback = true
                return
            }
            guard let encodedSampleBuffer = encodedSampleBuffer,
                  CMSampleBufferDataIsReady(encodedSampleBuffer) else {
                wasDroppedInCallback = true
                return
            }
            let encodeDoneNs = DispatchTime.now().uptimeNanoseconds

            let isSyncKeyframe = Self.isSampleBufferKeyframe(encodedSampleBuffer)
            self.stateLock.lock()
            let needsParameterSets = !self.hasSentParameterSets
            if self.captureGenerationGate.isCurrent(generation),
               (isSyncKeyframe || needsParameterSets),
               let formatDesc = CMSampleBufferGetFormatDescription(encodedSampleBuffer),
               let extracted = try? VideoFormatUtilities.extractParameterSets(from: formatDesc, codec: codec),
               self.lastParameterSets != extracted || needsParameterSets {
                self.lastParameterSets = extracted
                self.hasSentParameterSets = true
                self.onParameterSets?(extracted)
            }
            self.stateLock.unlock()

            guard let blockBuffer = CMSampleBufferGetDataBuffer(encodedSampleBuffer) else {
                wasDroppedInCallback = true
                return
            }
            let byteLength = CMBlockBufferGetDataLength(blockBuffer)
            guard byteLength > 0 else {
                wasDroppedInCallback = true
                return
            }
            var rawPayload = Data(count: byteLength)
            let copyStatus = rawPayload.withUnsafeMutableBytes { rawPtr -> OSStatus in
                guard let base = rawPtr.baseAddress else { return -1 }
                return CMBlockBufferCopyDataBytes(
                    blockBuffer,
                    atOffset: 0,
                    dataLength: byteLength,
                    destination: base
                )
            }
            guard copyStatus == kCMBlockBufferNoErr else {
                wasDroppedInCallback = true
                return
            }
            guard self.captureGenerationGate.isCurrent(generation) else { return }

            self.stateLock.lock()
            guard self.captureGenerationGate.isCurrent(generation) else {
                self.stateLock.unlock()
                return
            }
            self.frameSequenceCounter += 1
            let seq = self.frameSequenceCounter
            let frameMessage = VideoFramePayload(
                codec: codec,
                frameSequenceNumber: seq,
                captureTimestampNanoseconds: captureNanoseconds,
                presentationTimestampMicroseconds: presentationMicroseconds,
                isKeyframe: isSyncKeyframe,
                isRefinementFrame: usesRefinementBitrate,
                avccOrHvccData: rawPayload
            )
            self.onFrameStageTiming?(seq, captureNanoseconds, encodeStartNs, encodeDoneNs)
            self.onEncodedFrame?(frameMessage)
            didDeliverEncodedFrame = true
            self.stateLock.unlock()
        }

        // 假定 VTCompressionSessionEncodeFrame 的输出回调在 VTCompressionSessionCompleteFrames 返回前已同步执行完毕
        //（与原有同步读取 wasDroppedByRateControl 的假定保持一致）。
        if status == noErr {
            VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: pts)
        }

        if usesRefinementBitrate {
            VTSessionSetProperty(
                session,
                key: kVTCompressionPropertyKey_AverageBitRate,
                value: NSNumber(value: currentMotionBitrateBps)
            )
        }

        guard captureGenerationGate.isCurrent(generation) else {
            return nil
        }

        if status != noErr || infoFlags.contains(.frameDropped) || wasDroppedInCallback || !didDeliverEncodedFrame {
            videoDiagnostics.recordEncoderDrop(purpose)
            syncDiagnosticsTimerOnEncoderQueue(generation: generation)
            return .dropped
        }
        return .delivered
    }

    private func applyBitrateAndFPSOnEncoderQueue(
        motionBitrate: Int,
        refinementBitrate: Int,
        targetFPS: Int
    ) {
        let clampedFPS = max(10, min(maximumRefreshRate, targetFPS))
        let fpsChanged = (clampedFPS != currentTargetFPS)
        currentMotionBitrateBps = motionBitrate
        currentRefinementBitrateBps = refinementBitrate
        currentTargetFPS = clampedFPS

        if let session = compressionSession {
            VTSessionSetProperty(
                session,
                key: kVTCompressionPropertyKey_AverageBitRate,
                value: NSNumber(value: motionBitrate)
            )
            VTSessionSetProperty(
                session,
                key: kVTCompressionPropertyKey_ExpectedFrameRate,
                value: NSNumber(value: clampedFPS)
            )
        }

        if fpsChanged, let activeStream = stream {
            let newCfg = Self.makeSCStreamConfiguration(
                width: pixelWidth,
                height: pixelHeight,
                fps: clampedFPS
            )
            activeStream.updateConfiguration(newCfg) { _ in }
        }
    }

    private static func isSampleBufferKeyframe(_ sampleBuffer: CMSampleBuffer) -> Bool {
        guard let rawAttachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as NSArray?,
              let first = rawAttachments.firstObject as? NSDictionary else {
            return true
        }
        let notSync = (first[kCMSampleAttachmentKey_NotSync] as? NSNumber)?.boolValue ?? false
        return !notSync
    }

    private static func makeSCStreamConfiguration(width: Int, height: Int, fps: Int) -> SCStreamConfiguration {
        let config = SCStreamConfiguration()
        config.width = width
        config.height = height
        config.showsCursor = false // Local zero-latency pointer drawn on phone!
        config.pixelFormat = kCVPixelFormatType_32BGRA
        config.queueDepth = 4
        // Poll at up to 120Hz when not throttled by weak network (>=60fps) to minimize compositor latching delay
        let captureRate = (fps >= 60) ? max(120, fps) : max(10, fps)
        config.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(captureRate))
        return config
    }

    private static func createCompressionSession(
        width: Int,
        height: Int,
        codec: VideoCodecKind,
        averageBitrate: Int,
        expectedFPS: Int
    ) -> VTCompressionSession? {
        let cmCodec: CMVideoCodecType = (codec == .hevc) ? kCMVideoCodecType_HEVC : kCMVideoCodecType_H264
        let specification: [CFString: Any] = [
            kVTVideoEncoderSpecification_EnableLowLatencyRateControl: kCFBooleanTrue as Any,
            kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder: kCFBooleanTrue as Any
        ]
        var sessionOut: VTCompressionSession?
        let status = VTCompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            width: Int32(width),
            height: Int32(height),
            codecType: cmCodec,
            encoderSpecification: specification as CFDictionary,
            imageBufferAttributes: nil,
            compressedDataAllocator: nil,
            outputCallback: nil,
            refcon: nil,
            compressionSessionOut: &sessionOut
        )
        guard status == noErr, let session = sessionOut else {
            return nil
        }

        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MaxFrameDelayCount, value: NSNumber(value: 0))
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_PrioritizeEncodingSpeedOverQuality, value: kCFBooleanTrue)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AverageBitRate, value: NSNumber(value: averageBitrate))
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ExpectedFrameRate, value: NSNumber(value: expectedFPS))
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MaxKeyFrameInterval, value: NSNumber(value: expectedFPS * 4))
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, value: NSNumber(value: 4.0))
        if codec == .hevc {
            VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ProfileLevel, value: kVTProfileLevel_HEVC_Main_AutoLevel)
        } else {
            VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ProfileLevel, value: kVTProfileLevel_H264_High_AutoLevel)
        }
        VTCompressionSessionPrepareToEncodeFrames(session)
        return session
    }

    internal static func targetParameters(
        preset: VideoQualityPreset,
        pixelWidth: Int,
        pixelHeight: Int,
        maxFPS: Int
    ) -> (motionBps: Int, refinementBps: Int, fps: Int) {
        let pixelScale = max(0.6, Double(pixelWidth * pixelHeight) / Double(1052 * 2136))
        switch preset {
        case .automatic:
            return (
                Int(8_000_000.0 * pixelScale),
                Int(22_000_000.0 * pixelScale),
                maxFPS
            )
        case .crispText:
            return (
                Int(16_000_000.0 * pixelScale),
                Int(32_000_000.0 * pixelScale),
                min(60, maxFPS)
            )
        case .dataSaver:
            return (
                Int(2_500_000.0 * pixelScale),
                Int(9_000_000.0 * pixelScale),
                min(30, maxFPS)
            )
        }
    }
}
