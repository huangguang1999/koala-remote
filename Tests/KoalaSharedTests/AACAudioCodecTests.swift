import XCTest
@testable import KoalaShared

final class AACAudioCodecTests: XCTestCase {
    func testAACRoundTripPreservesSineFrequencyAndEnergy() throws {
        let sampleRate = 48_000.0
        let channelCount = 2
        let encoder = try AACAudioEncoder(sampleRate: sampleRate, channelCount: channelCount)
        let decoder = try AACAudioDecoder(configuration: encoder.configuration)
        var encodedPackets: [EncodedAACAudioPacket] = []
        let inputFrameCount = 48_000
        let framesPerPacket = Int(encoder.configuration.framesPerPacket)
        print("AAC roundtrip codec=\(encoder.configuration.codec!) framesPerPacket=\(framesPerPacket) bitRate=\(encoder.bitRate)")

        // Feed one second in non-aligned 10 ms chunks. This catches packet-size
        // assumptions and proves the encoder does not accumulate an input backlog.
        for chunkIndex in 0..<100 {
            var samples: [Float] = []
            samples.reserveCapacity(480 * channelCount)
            for frameIndex in 0..<480 {
                let absoluteIndex = Double(chunkIndex * 480 + frameIndex)
                let value = Float(0.5 * sin(2 * Double.pi * 1000 * absoluteIndex / sampleRate))
                for _ in 0..<channelCount {
                    samples.append(value)
                }
            }
            encodedPackets.append(contentsOf: try encoder.encode(
                interleavedFloatSamples: samples,
                frameCount: 480
            ))
            XCTAssertLessThan(encoder.bufferedPCMFrameCountForTesting, framesPerPacket)
        }

        let expectedPacketCount = inputFrameCount / framesPerPacket
        XCTAssertGreaterThanOrEqual(encodedPackets.count, expectedPacketCount - 3)
        XCTAssertLessThanOrEqual(encodedPackets.count, expectedPacketCount + 1)
        let expectedDuration = UInt64((Double(framesPerPacket) / sampleRate * 1_000_000_000).rounded())
        XCTAssertEqual(encodedPackets.first?.durationNanoseconds, expectedDuration)
        var decodedSamples: [Float] = []
        var decodedFrameCount = 0
        for packet in encodedPackets {
            XCTAssertFalse(packet.isSilent)
            let decoded = try decoder.decode(packet.data)
            decodedFrameCount += decoded.frameCount
            decodedSamples.append(contentsOf: decoded.interleavedFloatSamples)
        }
        XCTAssertGreaterThan(decodedFrameCount, 12 * 1024)
        XCTAssertLessThanOrEqual(abs(decodedFrameCount - inputFrameCount), 3 * framesPerPacket)

        let skipFrames = min(4096, decodedFrameCount / 4)
        let start = skipFrames * channelCount
        let end = decodedSamples.count - (decodedSamples.count - start) % channelCount
        var energy = 0.0
        var crossings = 0
        var previousSample = decodedSamples[start]
        for index in stride(from: start, to: end, by: channelCount) {
            let sample = Double(decodedSamples[index])
            energy += sample * sample
            if (previousSample <= 0 && decodedSamples[index] > 0) ||
                (previousSample >= 0 && decodedSamples[index] < 0) {
                crossings += 1
            }
            previousSample = decodedSamples[index]
        }
        let analyzedFrames = (end - start) / channelCount
        energy /= Double(analyzedFrames)
        let measuredFrequency = Double(crossings) * sampleRate / (2 * Double(analyzedFrames))
        XCTAssertGreaterThan(energy, 0.02)
        XCTAssertEqual(measuredFrequency, 1000, accuracy: 80)
    }

    func testContinuousAACRoundTripPreservesOverlapWithoutPacketBoundaryClicks() throws {
        let sampleRate = 48_000.0
        let channelCount = 2
        let inputFrameCount = 96_000
        let ideal = (0..<inputFrameCount).map {
            Float(0.5 * sin(2 * Double.pi * 1000 * Double($0) / sampleRate))
        }
        let encoder = try AACAudioEncoder(sampleRate: sampleRate, channelCount: channelCount)
        let decoder = try AACAudioDecoder(configuration: encoder.configuration)
        let framesPerPacket = Int(encoder.configuration.framesPerPacket)
        var packets: [EncodedAACAudioPacket] = []

        for chunkStart in stride(from: 0, to: inputFrameCount, by: 480) {
            let count = min(480, inputFrameCount - chunkStart)
            var interleaved: [Float] = []
            interleaved.reserveCapacity(count * channelCount)
            for index in chunkStart..<(chunkStart + count) {
                interleaved.append(contentsOf: [ideal[index], ideal[index]])
            }
            packets.append(contentsOf: try encoder.encode(
                interleavedFloatSamples: interleaved,
                frameCount: count
            ))
        }

        var decoded: [Float] = []
        for packet in packets {
            let pcm = try decoder.decode(packet.data)
            for frame in 0..<pcm.frameCount {
                decoded.append(pcm.interleavedFloatSamples[frame * channelCount])
            }
        }
        XCTAssertGreaterThan(decoded.count, 90_000)

        // Cross-correlate a decimated window to find codec delay/phase before measuring SNR.
        let maximumDelay = min(4096, decoded.count / 4)
        let searchCount = min(16_384, decoded.count - maximumDelay)
        var bestDelay = 0
        var bestCorrelation = -Double.greatestFiniteMagnitude
        for delay in 0...maximumDelay {
            var correlation = 0.0
            for index in stride(from: 0, to: searchCount, by: 8) {
                correlation += Double(decoded[delay + index]) * Double(ideal[index])
            }
            if correlation > bestCorrelation {
                bestCorrelation = correlation
                bestDelay = delay
            }
        }

        let analysisStart = bestDelay
        let analysisCount = min(48_000, decoded.count - analysisStart)
        XCTAssertGreaterThan(analysisCount, 20_000)
        var scaleNumerator = 0.0
        var idealEnergy = 0.0
        for index in 0..<analysisCount {
            let reference = Double(ideal[index])
            scaleNumerator += Double(decoded[analysisStart + index]) * reference
            idealEnergy += reference * reference
        }
        let scale = scaleNumerator / idealEnergy
        var signalEnergy = 0.0
        var noiseEnergy = 0.0
        for index in 0..<analysisCount {
            let reference = Double(ideal[index]) * scale
            let error = Double(decoded[analysisStart + index]) - reference
            signalEnergy += reference * reference
            noiseEnergy += error * error
        }
        let snr = 10 * log10(signalEnergy / max(noiseEnergy, 1e-20))
        var maximumBoundaryJump = 0.0
        for boundary in stride(from: 3 * framesPerPacket, to: decoded.count, by: framesPerPacket) {
            maximumBoundaryJump = max(
                maximumBoundaryJump,
                abs(Double(decoded[boundary] - decoded[boundary - 1]))
            )
        }
        let maximumExpectedSlope = 0.5 * 2 * Double.pi * 1000 / sampleRate
        print("AAC continuous delay=\(bestDelay) SNR=\(snr) dB maxBoundaryJump=\(maximumBoundaryJump)")
        XCTAssertGreaterThan(snr, 20)
        XCTAssertLessThanOrEqual(maximumBoundaryJump, maximumExpectedSlope * 4)
    }

    func testSilentPacketsAreMarkedForSuppression() throws {
        let encoder = try AACAudioEncoder()
        var packets: [EncodedAACAudioPacket] = []
        for _ in 0..<4 {
            packets.append(contentsOf: try encoder.encode(
                interleavedFloatSamples: [Float](repeating: 0, count: 1024 * 2),
                frameCount: 1024
            ))
        }
        XCTAssertFalse(packets.isEmpty)
        XCTAssertTrue(packets.allSatisfy(\.isSilent))
    }

    func testAudioPayloadDecoderStillRejectsTrailingBytes() {
        var payload = ProtocolMessage.audioStreamRequest(
            AudioStreamRequestPayload(isEnabled: true)
        ).encodePayload()
        payload.append(0xFF)
        XCTAssertThrowsError(
            try ProtocolMessage.decodePayload(type: .audioStreamRequest, data: payload)
        )
    }
}
