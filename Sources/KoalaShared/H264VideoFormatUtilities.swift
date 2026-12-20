import Foundation
import CoreMedia
import CoreVideo
import VideoToolbox

public enum VideoCodecError: Error, LocalizedError {
    case formatDescriptionExtractionFailed(OSStatus)
    case formatDescriptionCreationFailed(OSStatus)
    case blockBufferCreationFailed(OSStatus)
    case sampleBufferCreationFailed(OSStatus)
    case decompressionSessionCreationFailed(OSStatus)
    case decodeFrameFailed(OSStatus)
    case missingFormatDescription

    public var errorDescription: String? {
        switch self {
        case .formatDescriptionExtractionFailed(let status):
            return "提取视频参数集失败（OSStatus=\(status)）"
        case .formatDescriptionCreationFailed(let status):
            return "创建 CMVideoFormatDescription 失败（OSStatus=\(status)）"
        case .blockBufferCreationFailed(let status):
            return "创建 CMBlockBuffer 失败（OSStatus=\(status)）"
        case .sampleBufferCreationFailed(let status):
            return "创建 CMSampleBuffer 失败（OSStatus=\(status)）"
        case .decompressionSessionCreationFailed(let status):
            return "创建 VTDecompressionSession 失败（OSStatus=\(status)）"
        case .decodeFrameFailed(let status):
            return "VideoToolbox 解码失败（OSStatus=\(status)）"
        case .missingFormatDescription:
            return "尚未收到视频参数集（VPS/SPS/PPS）"
        }
    }
}

public enum VideoFormatUtilities {
    public static func extractParameterSets(
        from formatDescription: CMFormatDescription,
        codec: VideoCodecKind
    ) throws -> VideoParameterSetsPayload {
        var parameterSetCount: Int = 0
        var nalHeaderLength: Int32 = 4

        let countStatus: OSStatus
        switch codec {
        case .hevc:
            countStatus = CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(
                formatDescription,
                parameterSetIndex: 0,
                parameterSetPointerOut: nil,
                parameterSetSizeOut: nil,
                parameterSetCountOut: &parameterSetCount,
                nalUnitHeaderLengthOut: &nalHeaderLength
            )
        case .h264:
            countStatus = CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
                formatDescription,
                parameterSetIndex: 0,
                parameterSetPointerOut: nil,
                parameterSetSizeOut: nil,
                parameterSetCountOut: &parameterSetCount,
                nalUnitHeaderLengthOut: &nalHeaderLength
            )
        }

        let minimumCount = (codec == .hevc) ? 3 : 2
        guard countStatus == noErr, parameterSetCount >= minimumCount else {
            throw VideoCodecError.formatDescriptionExtractionFailed(countStatus)
        }

        var sets: [Data] = []
        sets.reserveCapacity(parameterSetCount)

        for index in 0..<parameterSetCount {
            var pointer: UnsafePointer<UInt8>?
            var size: Int = 0
            let status: OSStatus
            switch codec {
            case .hevc:
                status = CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(
                    formatDescription,
                    parameterSetIndex: index,
                    parameterSetPointerOut: &pointer,
                    parameterSetSizeOut: &size,
                    parameterSetCountOut: nil,
                    nalUnitHeaderLengthOut: nil
                )
            case .h264:
                status = CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
                    formatDescription,
                    parameterSetIndex: index,
                    parameterSetPointerOut: &pointer,
                    parameterSetSizeOut: &size,
                    parameterSetCountOut: nil,
                    nalUnitHeaderLengthOut: nil
                )
            }
            guard status == noErr, let validPointer = pointer, size > 0 else {
                throw VideoCodecError.formatDescriptionExtractionFailed(status)
            }
            sets.append(Data(bytes: validPointer, count: size))
        }

        return VideoParameterSetsPayload(
            codec: codec,
            parameterSets: sets,
            nalUnitHeaderLength: UInt8(clamping: nalHeaderLength)
        )
    }

    public static func makeVideoFormatDescription(from payload: VideoParameterSetsPayload) throws -> CMVideoFormatDescription {
        let minimumCount = (payload.codec == .hevc) ? 3 : 2
        guard payload.parameterSets.count >= minimumCount else {
            throw VideoCodecError.formatDescriptionCreationFailed(-12712)
        }

        let byteArrays: [[UInt8]] = payload.parameterSets.map { Array($0) }
        var pointers: [UnsafePointer<UInt8>] = []
        var sizes: [Int] = []
        pointers.reserveCapacity(byteArrays.count)
        sizes.reserveCapacity(byteArrays.count)

        var formatDescriptionOut: CMFormatDescription?
        let status: OSStatus = withExtendedLifetime(byteArrays) {
            for array in byteArrays {
                array.withUnsafeBufferPointer { buf in
                    if let base = buf.baseAddress {
                        pointers.append(base)
                        sizes.append(buf.count)
                    }
                }
            }
            switch payload.codec {
            case .hevc:
                return CMVideoFormatDescriptionCreateFromHEVCParameterSets(
                    allocator: kCFAllocatorDefault,
                    parameterSetCount: pointers.count,
                    parameterSetPointers: pointers,
                    parameterSetSizes: sizes,
                    nalUnitHeaderLength: Int32(payload.nalUnitHeaderLength),
                    extensions: nil,
                    formatDescriptionOut: &formatDescriptionOut
                )
            case .h264:
                return CMVideoFormatDescriptionCreateFromH264ParameterSets(
                    allocator: kCFAllocatorDefault,
                    parameterSetCount: pointers.count,
                    parameterSetPointers: pointers,
                    parameterSetSizes: sizes,
                    nalUnitHeaderLength: Int32(payload.nalUnitHeaderLength),
                    formatDescriptionOut: &formatDescriptionOut
                )
            }
        }

        guard status == noErr, let formatDescription = formatDescriptionOut else {
            throw VideoCodecError.formatDescriptionCreationFailed(status)
        }
        return formatDescription
    }

    public static func makeSampleBuffer(
        encodedData: Data,
        formatDescription: CMVideoFormatDescription,
        presentationTimestampMicroseconds: UInt64,
        isKeyframe: Bool
    ) throws -> CMSampleBuffer {
        var blockBufferOut: CMBlockBuffer?
        let dataLength = encodedData.count

        let allocStatus = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,
            blockLength: dataLength,
            blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: dataLength,
            flags: 0,
            blockBufferOut: &blockBufferOut
        )
        guard allocStatus == kCMBlockBufferNoErr, let blockBuffer = blockBufferOut else {
            throw VideoCodecError.blockBufferCreationFailed(allocStatus)
        }

        let replaceStatus = encodedData.withUnsafeBytes { rawBuffer -> OSStatus in
            guard let baseAddress = rawBuffer.baseAddress else { return -1 }
            return CMBlockBufferReplaceDataBytes(
                with: baseAddress,
                blockBuffer: blockBuffer,
                offsetIntoDestination: 0,
                dataLength: dataLength
            )
        }
        guard replaceStatus == kCMBlockBufferNoErr else {
            throw VideoCodecError.blockBufferCreationFailed(replaceStatus)
        }

        var timing = CMSampleTimingInfo(
            duration: .invalid,
            presentationTimeStamp: CMTime(
                value: CMTimeValue(presentationTimestampMicroseconds),
                timescale: 1_000_000
            ),
            decodeTimeStamp: .invalid
        )
        var sampleSize = dataLength
        var sampleBufferOut: CMSampleBuffer?

        let sampleStatus = CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault,
            dataBuffer: blockBuffer,
            formatDescription: formatDescription,
            sampleCount: 1,
            sampleTimingEntryCount: 1,
            sampleTimingArray: &timing,
            sampleSizeEntryCount: 1,
            sampleSizeArray: &sampleSize,
            sampleBufferOut: &sampleBufferOut
        )
        guard sampleStatus == noErr, let sampleBuffer = sampleBufferOut else {
            throw VideoCodecError.sampleBufferCreationFailed(sampleStatus)
        }

        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: true),
           CFArrayGetCount(attachments) > 0 {
            let dict = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(
                dict,
                Unmanaged.passUnretained(kCMSampleAttachmentKey_NotSync).toOpaque(),
                Unmanaged.passUnretained(isKeyframe ? kCFBooleanFalse : kCFBooleanTrue).toOpaque()
            )
            CFDictionarySetValue(
                dict,
                Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                Unmanaged.passUnretained(kCFBooleanTrue).toOpaque()
            )
        }

        return sampleBuffer
    }
}

public final class HardwareVideoDecoder {
    private let lock = NSLock()
    private var isInvalidated = false
    private var activeCodec: VideoCodecKind?
    private var formatDescription: CMVideoFormatDescription?
    private var decompressionSession: VTDecompressionSession?

    /// Callback parameters: (decodedPixelBuffer, sourceFrame, decodeElapsedMicroseconds, decodeFinishedUptimeNanoseconds)
    public var onDecodedFrame: ((CVPixelBuffer, VideoFramePayload, UInt32, UInt64) -> Void)?
    /// 同步运行在解码调用队列；只用于轻量诊断，不传递码流或图像内容。
    public var onDecompressionSessionCreated: (() -> Void)?
    internal var didCreateFormatDescriptionForTesting: (() -> Void)?
    /// 单测用：`decode` 已在锁内取到解码会话、尚未真正解码时同步回调。
    internal var didCaptureDecodeSessionForTesting: (() -> Void)?

    public init() {}

    deinit {
        invalidate()
    }

    public func invalidate() {
        lock.lock()
        isInvalidated = true
        let existing = decompressionSession
        decompressionSession = nil
        formatDescription = nil
        activeCodec = nil
        lock.unlock()
        if let session = existing {
            VTDecompressionSessionInvalidate(session)
        }
    }

    public func updateParameterSets(_ parameterSets: VideoParameterSetsPayload) throws {
        lock.lock()
        if isInvalidated {
            lock.unlock()
            return
        }
        lock.unlock()

        let newFormat = try VideoFormatUtilities.makeVideoFormatDescription(from: parameterSets)
        didCreateFormatDescriptionForTesting?()
        lock.lock()
        defer { lock.unlock() }

        guard !isInvalidated else { return }

        if let session = decompressionSession,
           activeCodec == parameterSets.codec,
           VTDecompressionSessionCanAcceptFormatDescription(session, formatDescription: newFormat) {
            self.formatDescription = newFormat
            return
        }

        if let oldSession = decompressionSession {
            VTDecompressionSessionInvalidate(oldSession)
            decompressionSession = nil
        }

        let pixelBufferAttributes: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: Int(kCVPixelFormatType_32BGRA),
            kCVPixelBufferIOSurfacePropertiesKey: [:] as [String: Any]
        ]

        var sessionOut: VTDecompressionSession?
        let status = VTDecompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            formatDescription: newFormat,
            decoderSpecification: nil,
            imageBufferAttributes: pixelBufferAttributes as CFDictionary,
            outputCallback: nil,
            decompressionSessionOut: &sessionOut
        )
        guard status == noErr, let createdSession = sessionOut else {
            throw VideoCodecError.decompressionSessionCreationFailed(status)
        }
        VTSessionSetProperty(createdSession, key: kVTDecompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        self.activeCodec = parameterSets.codec
        self.formatDescription = newFormat
        self.decompressionSession = createdSession
        onDecompressionSessionCreated?()
    }

    public func currentFormatDescription() -> CMVideoFormatDescription? {
        lock.lock()
        defer { lock.unlock() }
        return formatDescription
    }

    @discardableResult
    public func decode(_ frame: VideoFramePayload) throws -> CVPixelBuffer? {
        lock.lock()
        if isInvalidated {
            lock.unlock()
            return nil
        }
        guard let currentFormat = formatDescription, let session = decompressionSession else {
            lock.unlock()
            throw VideoCodecError.missingFormatDescription
        }
        lock.unlock()
        didCaptureDecodeSessionForTesting?()

        let decodeStartNanoseconds = DispatchTime.now().uptimeNanoseconds
        let sampleBuffer = try VideoFormatUtilities.makeSampleBuffer(
            encodedData: frame.avccOrHvccData,
            formatDescription: currentFormat,
            presentationTimestampMicroseconds: frame.presentationTimestampMicroseconds,
            isKeyframe: frame.isKeyframe
        )

        var decodedPixelBuffer: CVPixelBuffer?
        var infoFlags = VTDecodeInfoFlags()
        let callback = self.onDecodedFrame

        let status = VTDecompressionSessionDecodeFrame(
            session,
            sampleBuffer: sampleBuffer,
            flags: [],
            infoFlagsOut: &infoFlags
        ) { decodeStatus, _, imageBuffer, _, _ in
            guard decodeStatus == noErr, let pixelBuffer = imageBuffer else {
                return
            }
            let finishedNanoseconds = DispatchTime.now().uptimeNanoseconds
            let elapsedMicroseconds = UInt32(
                clamping: (finishedNanoseconds >= decodeStartNanoseconds)
                    ? (finishedNanoseconds - decodeStartNanoseconds) / 1_000
                    : 0
            )
            decodedPixelBuffer = pixelBuffer
            callback?(pixelBuffer, frame, elapsedMicroseconds, finishedNanoseconds)
        }

        guard status == noErr else {
            lock.lock()
            let wasInvalidatedWhileDecoding = isInvalidated
            lock.unlock()
            // 解码途中被作废时，失败来自作废本身：与作废后再调用 decode 一样返回 nil，不报解码错误。
            if wasInvalidatedWhileDecoding {
                return nil
            }
            throw VideoCodecError.decodeFrameFailed(status)
        }
        VTDecompressionSessionWaitForAsynchronousFrames(session)
        return decodedPixelBuffer
    }
}
