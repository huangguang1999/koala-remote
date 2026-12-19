import Foundation
import AudioToolbox

public enum AACAudioCodecError: Error, Equatable {
    case invalidConfiguration
    case converterCreationFailed(codec: AudioCodecKind, status: OSStatus)
    case conversionFailed(OSStatus)
}

public struct EncodedAACAudioPacket: Equatable, Sendable {
    public var data: Data
    public var durationNanoseconds: UInt64
    public var isSilent: Bool

    public init(data: Data, durationNanoseconds: UInt64, isSilent: Bool) {
        self.data = data
        self.durationNanoseconds = durationNanoseconds
        self.isSilent = isSilent
    }
}

public struct DecodedAACAudioSamples: Equatable, Sendable {
    public var interleavedFloatSamples: [Float]
    public var frameCount: Int
    public var sampleRate: Double
    public var channelCount: Int

    public init(
        interleavedFloatSamples: [Float],
        frameCount: Int,
        sampleRate: Double,
        channelCount: Int
    ) {
        self.interleavedFloatSamples = interleavedFloatSamples
        self.frameCount = frameCount
        self.sampleRate = sampleRate
        self.channelCount = channelCount
    }
}

private let aacInputExhaustedStatus: OSStatus = 0x50414B45 // "PAKE": private need-more-input marker

private struct AACEncoderInputContext {
    var bufferList: UnsafeMutablePointer<AudioBufferList>
    var packetCount: UInt32
    var wasConsumed = false
}

private let aacEncoderInputCallback: AudioConverterComplexInputDataProc = {
    _, ioNumberDataPackets, ioData, _, userData in
    guard let userData else { return -50 }
    let context = userData.assumingMemoryBound(to: AACEncoderInputContext.self)
    guard !context.pointee.wasConsumed else {
        ioNumberDataPackets.pointee = 0
        return aacInputExhaustedStatus
    }
    context.pointee.wasConsumed = true
    ioNumberDataPackets.pointee = context.pointee.packetCount
    ioData.pointee = context.pointee.bufferList.pointee
    return noErr
}

private struct AACDecoderInputContext {
    var bufferList: UnsafeMutablePointer<AudioBufferList>
    var packetDescription: UnsafeMutablePointer<AudioStreamPacketDescription>
    var wasConsumed = false
}

private let aacDecoderInputCallback: AudioConverterComplexInputDataProc = {
    _, ioNumberDataPackets, ioData, outPacketDescriptions, userData in
    guard let userData else { return -50 }
    let context = userData.assumingMemoryBound(to: AACDecoderInputContext.self)
    guard !context.pointee.wasConsumed else {
        ioNumberDataPackets.pointee = 0
        return aacInputExhaustedStatus
    }
    context.pointee.wasConsumed = true
    ioNumberDataPackets.pointee = 1
    ioData.pointee = context.pointee.bufferList.pointee
    outPacketDescriptions?.pointee = context.pointee.packetDescription
    return noErr
}

private func makePCMStreamDescription(sampleRate: Double, channelCount: Int) -> AudioStreamBasicDescription {
    let bytesPerFrame = UInt32(channelCount * MemoryLayout<Float>.size)
    return AudioStreamBasicDescription(
        mSampleRate: sampleRate,
        mFormatID: kAudioFormatLinearPCM,
        mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
        mBytesPerPacket: bytesPerFrame,
        mFramesPerPacket: 1,
        mBytesPerFrame: bytesPerFrame,
        mChannelsPerFrame: UInt32(channelCount),
        mBitsPerChannel: 32,
        mReserved: 0
    )
}

private func makeAACStreamDescription(
    codec: AudioCodecKind,
    sampleRate: Double,
    channelCount: Int,
    framesPerPacket: UInt32
) -> AudioStreamBasicDescription {
    AudioStreamBasicDescription(
        mSampleRate: sampleRate,
        mFormatID: codec == .aacELD ? kAudioFormatMPEG4AAC_ELD : kAudioFormatMPEG4AAC,
        mFormatFlags: 0,
        mBytesPerPacket: 0,
        mFramesPerPacket: framesPerPacket,
        mBytesPerFrame: 0,
        mChannelsPerFrame: UInt32(channelCount),
        mBitsPerChannel: 0,
        mReserved: 0
    )
}

private func applyMagicCookie(_ cookie: Data, to converter: AudioConverterRef) throws {
    guard !cookie.isEmpty else { return }
    let status = cookie.withUnsafeBytes { bytes in
        guard let baseAddress = bytes.baseAddress else { return OSStatus(-50) }
        return AudioConverterSetProperty(
            converter,
            kAudioConverterDecompressionMagicCookie,
            UInt32(bytes.count),
            UnsafeMutableRawPointer(mutating: baseAddress)
        )
    }
    guard status == noErr else { throw AACAudioCodecError.conversionFailed(status) }
}

/// Stateful PCM-to-AAC encoder. Input is interleaved Float32 PCM and output is one compressed packet per 1024 PCM frames.
public final class AACAudioEncoder {
    public let configuration: AudioConfigurationPayload
    public let silenceThreshold: Float
    public let bitRate: Int

    private let sampleRate: Double
    private let channelCount: Int
    private let framesPerPacket: Int
    private let converter: AudioConverterRef
    private var pendingSamples: [Float] = []
    private var pendingSilenceFlags: [Bool] = []

    public init(
        sampleRate: Double = 48_000,
        channelCount: Int = 2,
        preferredCodec: AudioCodecKind = .aacELD,
        silenceThreshold: Float = 0.000_01
    ) throws {
        guard sampleRate >= 8_000, sampleRate <= 96_000, (1...8).contains(channelCount) else {
            throw AACAudioCodecError.invalidConfiguration
        }
        self.sampleRate = sampleRate
        self.channelCount = channelCount
        self.silenceThreshold = silenceThreshold

        let codecs: [AudioCodecKind] = preferredCodec == .aacLC ? [.aacLC] : [.aacELD, .aacLC]
        var lastStatus: OSStatus = -50
        var selectedConverter: AudioConverterRef?
        var selectedCodec = preferredCodec
        var inputDescription = makePCMStreamDescription(sampleRate: sampleRate, channelCount: channelCount)
        for codec in codecs {
            var outputDescription = makeAACStreamDescription(
                codec: codec,
                sampleRate: sampleRate,
                channelCount: channelCount,
                framesPerPacket: 0
            )
            var converter: AudioConverterRef?
            let status = AudioConverterNew(&inputDescription, &outputDescription, &converter)
            if status == noErr, let converter {
                selectedConverter = converter
                selectedCodec = codec
                break
            }
            lastStatus = status
        }
        guard let converter = selectedConverter else {
            throw AACAudioCodecError.converterCreationFailed(codec: preferredCodec, status: lastStatus)
        }
        self.converter = converter

        var bitRate: UInt32 = selectedCodec == .aacELD ? 64_000 : 96_000
        AudioConverterSetProperty(
            converter,
            kAudioConverterEncodeBitRate,
            UInt32(MemoryLayout<UInt32>.size),
            &bitRate
        )

        var actualOutputDescription = AudioStreamBasicDescription()
        var descriptionSize = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        let descriptionStatus = AudioConverterGetProperty(
            converter,
            kAudioConverterCurrentOutputStreamDescription,
            &descriptionSize,
            &actualOutputDescription
        )
        guard descriptionStatus == noErr, actualOutputDescription.mFramesPerPacket > 0 else {
            AudioConverterDispose(converter)
            throw AACAudioCodecError.conversionFailed(descriptionStatus)
        }
        self.framesPerPacket = Int(actualOutputDescription.mFramesPerPacket)

        var actualBitRate = bitRate
        var bitRateSize = UInt32(MemoryLayout<UInt32>.size)
        if AudioConverterGetProperty(
            converter,
            kAudioConverterEncodeBitRate,
            &bitRateSize,
            &actualBitRate
        ) != noErr {
            actualBitRate = bitRate
        }
        self.bitRate = Int(actualBitRate)

        var cookieSize: UInt32 = 0
        let cookieStatus = AudioConverterGetPropertyInfo(
            converter,
            kAudioConverterCompressionMagicCookie,
            &cookieSize,
            nil
        )
        var cookie = Data()
        if cookieStatus == noErr, cookieSize > 0 {
            var bytes = [UInt8](repeating: 0, count: Int(cookieSize))
            let status = AudioConverterGetProperty(
                converter,
                kAudioConverterCompressionMagicCookie,
                &cookieSize,
                &bytes
            )
            if status == noErr {
                cookie = Data(bytes.prefix(Int(cookieSize)))
            }
        }
        self.configuration = AudioConfigurationPayload(
            codec: selectedCodec,
            sampleRate: sampleRate,
            channelCount: UInt16(channelCount),
            framesPerPacket: actualOutputDescription.mFramesPerPacket,
            configurationData: cookie
        )
    }

    deinit {
        AudioConverterDispose(converter)
    }

    internal var bufferedPCMFrameCountForTesting: Int {
        pendingSamples.count / channelCount
    }

    public func encode(interleavedFloatSamples: [Float], frameCount: Int) throws -> [EncodedAACAudioPacket] {
        guard frameCount >= 0,
              interleavedFloatSamples.count >= frameCount * channelCount else {
            throw AACAudioCodecError.invalidConfiguration
        }
        pendingSamples.append(contentsOf: interleavedFloatSamples.prefix(frameCount * channelCount))
        let blockSampleCount = framesPerPacket * channelCount
        var packets: [EncodedAACAudioPacket] = []
        while pendingSamples.count >= blockSampleCount {
            let block = Array(pendingSamples.prefix(blockSampleCount))
            pendingSamples.removeFirst(blockSampleCount)
            let peak = block.reduce(Float(0)) { max($0, abs($1)) }
            pendingSilenceFlags.append(peak < silenceThreshold)
            if let data = try encodeBlock(block) {
                let isSilent = pendingSilenceFlags.isEmpty ? false : pendingSilenceFlags.removeFirst()
                packets.append(
                    EncodedAACAudioPacket(
                        data: data,
                        durationNanoseconds: UInt64((Double(framesPerPacket) / sampleRate * 1_000_000_000).rounded()),
                        isSilent: isSilent
                    )
                )
            }
        }
        return packets
    }

    private func encodeBlock(_ samples: [Float]) throws -> Data? {
        var samples = samples
        return try samples.withUnsafeMutableBytes { rawSamples in
            var inputBuffer = AudioBuffer(
                mNumberChannels: UInt32(channelCount),
                mDataByteSize: UInt32(rawSamples.count),
                mData: rawSamples.baseAddress
            )
            var inputBufferList = AudioBufferList(mNumberBuffers: 1, mBuffers: inputBuffer)
            inputBuffer.mData = nil
            return try withUnsafeMutablePointer(to: &inputBufferList) { inputBufferListPointer in
                var inputContext = AACEncoderInputContext(
                    bufferList: inputBufferListPointer,
                    packetCount: UInt32(framesPerPacket)
                )
                var outputBytes = [UInt8](repeating: 0, count: 16 * 1024)
                return try outputBytes.withUnsafeMutableBytes { rawOutput in
                    var outputBuffer = AudioBuffer(
                        mNumberChannels: UInt32(channelCount),
                        mDataByteSize: UInt32(rawOutput.count),
                        mData: rawOutput.baseAddress
                    )
                    var outputBufferList = AudioBufferList(mNumberBuffers: 1, mBuffers: outputBuffer)
                    outputBuffer.mData = nil
                    var packetDescription = AudioStreamPacketDescription()
                    var outputPacketCount: UInt32 = 1
                    let status = AudioConverterFillComplexBuffer(
                        converter,
                        aacEncoderInputCallback,
                        &inputContext,
                        &outputPacketCount,
                        &outputBufferList,
                        &packetDescription
                    )
                    guard status == noErr || status == aacInputExhaustedStatus else {
                        throw AACAudioCodecError.conversionFailed(status)
                    }
                    guard outputPacketCount > 0, outputBufferList.mBuffers.mDataByteSize > 0 else { return nil }
                    return Data(rawOutput.prefix(Int(outputBufferList.mBuffers.mDataByteSize)))
                }
            }
        }
    }
}

/// Stateful AAC-to-PCM decoder used by the phone and by macOS round-trip tests.
public final class AACAudioDecoder {
    public let configuration: AudioConfigurationPayload
    private let converter: AudioConverterRef
    private let channelCount: Int
    private let framesPerPacket: Int

    public init(configuration: AudioConfigurationPayload) throws {
        guard let codec = configuration.codec,
              configuration.sampleRate >= 8_000,
              configuration.sampleRate <= 96_000,
              (1...8).contains(Int(configuration.channelCount)),
              configuration.framesPerPacket > 0 else {
            throw AACAudioCodecError.invalidConfiguration
        }
        self.configuration = configuration
        self.channelCount = Int(configuration.channelCount)
        self.framesPerPacket = Int(configuration.framesPerPacket)
        var inputDescription = makeAACStreamDescription(
            codec: codec,
            sampleRate: configuration.sampleRate,
            channelCount: channelCount,
            framesPerPacket: configuration.framesPerPacket
        )
        var outputDescription = makePCMStreamDescription(
            sampleRate: configuration.sampleRate,
            channelCount: channelCount
        )
        var converter: AudioConverterRef?
        let status = AudioConverterNew(&inputDescription, &outputDescription, &converter)
        guard status == noErr, let converter else {
            throw AACAudioCodecError.converterCreationFailed(codec: codec, status: status)
        }
        self.converter = converter
        try applyMagicCookie(configuration.configurationData, to: converter)
    }

    deinit {
        AudioConverterDispose(converter)
    }

    public func reset() {
        AudioConverterReset(converter)
    }

    public func decode(_ encodedData: Data) throws -> DecodedAACAudioSamples {
        guard !encodedData.isEmpty else {
            return DecodedAACAudioSamples(
                interleavedFloatSamples: [],
                frameCount: 0,
                sampleRate: configuration.sampleRate,
                channelCount: channelCount
            )
        }
        return try encodedData.withUnsafeBytes { rawInput in
            var inputBuffer = AudioBuffer(
                mNumberChannels: UInt32(channelCount),
                mDataByteSize: UInt32(rawInput.count),
                mData: UnsafeMutableRawPointer(mutating: rawInput.baseAddress)
            )
            var inputBufferList = AudioBufferList(mNumberBuffers: 1, mBuffers: inputBuffer)
            inputBuffer.mData = nil
            return try withUnsafeMutablePointer(to: &inputBufferList) { inputBufferListPointer in
                var packetDescription = AudioStreamPacketDescription(
                    mStartOffset: 0,
                    mVariableFramesInPacket: 0,
                    mDataByteSize: UInt32(rawInput.count)
                )
                var inputContext = withUnsafeMutablePointer(to: &packetDescription) {
                    AACDecoderInputContext(bufferList: inputBufferListPointer, packetDescription: $0)
                }
                var outputSamples = [Float](
                    repeating: 0,
                    count: framesPerPacket * channelCount * 2
                )
                return try outputSamples.withUnsafeMutableBytes { rawOutput in
                    var outputBuffer = AudioBuffer(
                        mNumberChannels: UInt32(channelCount),
                        mDataByteSize: UInt32(rawOutput.count),
                        mData: rawOutput.baseAddress
                    )
                    var outputBufferList = AudioBufferList(mNumberBuffers: 1, mBuffers: outputBuffer)
                    outputBuffer.mData = nil
                    var outputFrameCount: UInt32 = UInt32(framesPerPacket * 2)
                    let status = AudioConverterFillComplexBuffer(
                        converter,
                        aacDecoderInputCallback,
                        &inputContext,
                        &outputFrameCount,
                        &outputBufferList,
                        nil
                    )
                    guard status == noErr || status == aacInputExhaustedStatus else {
                        throw AACAudioCodecError.conversionFailed(status)
                    }
                    let sampleCount = Int(outputFrameCount) * channelCount
                    let pointer = rawOutput.baseAddress!.assumingMemoryBound(to: Float.self)
                    let samples = Array(UnsafeBufferPointer(start: pointer, count: sampleCount))
                    return DecodedAACAudioSamples(
                        interleavedFloatSamples: samples,
                        frameCount: Int(outputFrameCount),
                        sampleRate: configuration.sampleRate,
                        channelCount: channelCount
                    )
                }
            }
        }
    }
}
