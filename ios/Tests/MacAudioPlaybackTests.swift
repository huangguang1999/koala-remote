import XCTest
import KoalaShared
@testable import Koala

final class FakeMacAudioOutput: MacAudioOutput {
    var currentUptimeNanoseconds: UInt64 = 0
    private(set) var playedFrameCounts: [Int] = []
    private(set) var fadeInValues: [Bool] = []
    private(set) var deliveryTimesNanoseconds: [UInt64] = []
    private(set) var remainingAfterDeliveryNanoseconds: [UInt64] = []
    private(set) var didDeliverAfterQueuedContentEnded = false
    private var queuedContentEndNanoseconds: UInt64?
    private(set) var stopCount = 0

    func play(samples: DecodedAACAudioSamples, fadeIn: Bool) throws {
        playedFrameCounts.append(samples.frameCount)
        fadeInValues.append(fadeIn)
        deliveryTimesNanoseconds.append(currentUptimeNanoseconds)
        if let queuedContentEndNanoseconds, currentUptimeNanoseconds > queuedContentEndNanoseconds {
            didDeliverAfterQueuedContentEnded = true
        }
        let startTime = max(currentUptimeNanoseconds, queuedContentEndNanoseconds ?? 0)
        let duration = UInt64(
            (Double(samples.frameCount) * 1_000_000_000 / samples.sampleRate).rounded()
        )
        let endTime = startTime + duration
        queuedContentEndNanoseconds = endTime
        remainingAfterDeliveryNanoseconds.append(endTime - currentUptimeNanoseconds)
    }

    func stop() {
        stopCount += 1
        queuedContentEndNanoseconds = nil
    }
}

final class MacAudioPlaybackTests: XCTestCase {
    func testJitterBufferStartsAfterTargetRebuffersAndTruncatesOldestFrames() {
        var buffer = MacAudioJitterBuffer(path: .usb)
        let duration = 20_000_000 as UInt64
        buffer.enqueue(makeFrame(1, duration: duration), at: 0)
        XCTAssertNil(buffer.nextFrame(at: 0))
        buffer.enqueue(makeFrame(2, duration: duration), at: 0)
        XCTAssertNil(buffer.nextFrame(at: 0))
        buffer.enqueue(makeFrame(3, duration: duration), at: 0)

        guard case .play(let first, let startsPlayback)? = buffer.nextFrame(at: 0) else {
            return XCTFail("攒满完整 60 ms 后应立即开始交付")
        }
        XCTAssertEqual(first.sequenceNumber, 1)
        XCTAssertTrue(startsPlayback)
        XCTAssertEqual(playedSequence(buffer.nextFrame(at: 0)), 2, "30 ms 提前量应在启动时连续交付多帧")
        XCTAssertNil(buffer.nextFrame(at: 0))
        XCTAssertEqual(playedSequence(buffer.nextFrame(at: 10_000_000)), 3)
        XCTAssertNil(buffer.nextFrame(at: 50_000_000), "尚未到实际播放开始时间不算断流")
        XCTAssertEqual(buffer.nextFrame(at: 60_000_000), .underrun)
        XCTAssertEqual(buffer.statistics.interruptionCount, 0, "只有下一连续帧真正到达后才能判定迟到")

        buffer.enqueue(makeFrame(4, duration: duration), at: 100_000_000)
        XCTAssertEqual(buffer.statistics.interruptionCount, 1)
        buffer.enqueue(makeFrame(5, duration: duration), at: 100_000_000)
        XCTAssertNil(buffer.nextFrame(at: 100_000_000), "断流后必须重新攒满完整目标")
        buffer.enqueue(makeFrame(6, duration: duration), at: 100_000_000)
        XCTAssertEqual(playedSequence(buffer.nextFrame(at: 100_000_000)), 4)
        XCTAssertEqual(playedSequence(buffer.nextFrame(at: 100_000_000)), 5)
        XCTAssertEqual(playedSequence(buffer.nextFrame(at: 110_000_000)), 6)

        var relayBuffer = MacAudioJitterBuffer(path: .relay)
        for sequence in 1...20 {
            relayBuffer.enqueue(makeFrame(UInt64(sequence), duration: duration), at: 0)
        }
        XCTAssertEqual(relayBuffer.statistics.receivedFrameCount, 20)
        XCTAssertLessThanOrEqual(relayBuffer.statistics.bufferedMilliseconds, 270)
        XCTAssertEqual(playedSequence(relayBuffer.nextFrame(at: 0)), 8, "超长后应丢弃最旧帧")
    }

    func testPlaybackControllerDeliversFramesThirtyMillisecondsBeforeTheirStartTime() throws {
        let fixture = try makeEncodedFrames(count: 8)
        let output = FakeMacAudioOutput()
        let controller = MacAudioPlaybackController(output: output, startsTimerAutomatically: false)
        controller.configure(fixture.configuration, path: .usb)
        controller.setEnabled(true)
        controller.flushForTesting()

        controller.receiveForTesting(fixture.frames[0], now: 0)
        controller.receiveForTesting(fixture.frames[1], now: 0)
        XCTAssertTrue(output.playedFrameCounts.isEmpty, "预缓冲不足时不能激活输出")
        for frame in fixture.frames.dropFirst(2) {
            controller.receiveForTesting(frame, now: 0)
        }
        XCTAssertEqual(output.deliveryTimesNanoseconds.count, 3, "攒满 60 ms 后应立即交付约三帧")
        let startupDeliveryCount = output.deliveryTimesNanoseconds.count

        let duration = fixture.frames[0].durationNanoseconds
        for index in 1..<fixture.frames.count {
            let now = UInt64(index) * duration
            output.currentUptimeNanoseconds = now
            controller.pumpForTesting(now: now)
        }
        XCTAssertEqual(output.deliveryTimesNanoseconds.count, fixture.frames.count)
        for (index, frame) in fixture.frames.enumerated() {
            let deliveredAt = output.deliveryTimesNanoseconds[index]
            let scheduledStart = UInt64(index) * frame.durationNanoseconds
            let expectedDelivery = index < startupDeliveryCount
                ? 0
                : UInt64(index - startupDeliveryCount + 1) * duration
            XCTAssertEqual(deliveredAt, expectedDelivery)
            XCTAssertLessThanOrEqual(deliveredAt, scheduledStart)
            XCTAssertLessThanOrEqual(
                scheduledStart,
                deliveredAt + MacAudioJitterBuffer.deliveryLookAheadNanoseconds,
                "每帧都必须在自己的播放时间前约 30 ms 内交付"
            )
        }
        for remaining in output.remainingAfterDeliveryNanoseconds.dropFirst(startupDeliveryCount) {
            XCTAssertGreaterThanOrEqual(
                remaining + 1_000_000,
                2 * duration,
                "启动后每次交付都应让播放器保持至少约两帧未播内容"
            )
        }
        XCTAssertFalse(output.didDeliverAfterQueuedContentEnded, "交付不能晚于播放器已排队内容的结束时间")
        XCTAssertEqual(output.fadeInValues.first, true)
        XCTAssertEqual(controller.statistics.receivedFrameCount, 8)
        XCTAssertEqual(controller.statistics.interruptionCount, 0)
        let stopCountBeforeDisable = output.stopCount
        controller.setEnabled(false)
        controller.flushForTesting()
        XCTAssertEqual(output.stopCount, stopCountBeforeDisable + 1, "明确关闭时仍在播放的输出必须立即停止")
    }

    func testThreePacketShortSoundStartsAfterOldestFrameWaitsForPathTarget() throws {
        let fixture = try makeEncodedFrames(count: 3)
        let duration = fixture.frames[0].durationNanoseconds
        for (path, targetMilliseconds) in [(SessionConnectionPath.usb, 60), (SessionConnectionPath.relay, 120)] {
            let output = FakeMacAudioOutput()
            let controller = MacAudioPlaybackController(output: output, startsTimerAutomatically: false)
            controller.configure(fixture.configuration, path: path)
            controller.setEnabled(true)
            controller.flushForTesting()
            for (index, frame) in fixture.frames.enumerated() {
                controller.receiveForTesting(frame, now: UInt64(index) * duration)
            }
            XCTAssertTrue(output.playedFrameCounts.isEmpty, "32 ms 短音不能仅凭缓冲时长开播")

            let target = UInt64(targetMilliseconds) * 1_000_000
            controller.pumpForTesting(now: target - 1)
            XCTAssertTrue(output.playedFrameCounts.isEmpty, "最早帧等待不足目标时仍应继续缓冲")
            output.currentUptimeNanoseconds = target
            controller.pumpForTesting(now: target)
            XCTAssertEqual(output.playedFrameCounts.count, 3, "\(path) 短音到等待上限后必须全部交付")
            XCTAssertEqual(output.deliveryTimesNanoseconds, [target, target, target])
            XCTAssertFalse(output.didDeliverAfterQueuedContentEnded)
            controller.setEnabled(false)
            controller.flushForTesting()
        }
    }

    func testRandomTimerJitterNeverStarvesSimulatedPlayerForTwoSeconds() throws {
        let fixture = try makeEncodedFrames(count: 190)
        let output = FakeMacAudioOutput()
        let controller = MacAudioPlaybackController(output: output, startsTimerAutomatically: false)
        controller.configure(fixture.configuration, path: .usb)
        controller.setEnabled(true)
        controller.flushForTesting()
        let duration = fixture.frames[0].durationNanoseconds
        var startupDeliveryCount: Int?

        for (index, frame) in fixture.frames.enumerated() {
            let arrivalTime = UInt64(index) * duration
            controller.receiveForTesting(frame, now: arrivalTime, pumpImmediately: false)
            let randomTimerDelay = UInt64.random(in: 0...5) * 1_000_000
            let pumpTime = arrivalTime + randomTimerDelay
            output.currentUptimeNanoseconds = pumpTime
            controller.pumpForTesting(now: pumpTime)
            if startupDeliveryCount == nil, !output.playedFrameCounts.isEmpty {
                startupDeliveryCount = output.playedFrameCounts.count
            }
        }

        var drainIndex = 1
        while output.playedFrameCounts.count < fixture.frames.count, drainIndex <= 10 {
            let pumpTime = UInt64(fixture.frames.count - 1 + drainIndex) * duration
                + UInt64.random(in: 0...5) * 1_000_000
            output.currentUptimeNanoseconds = pumpTime
            controller.pumpForTesting(now: pumpTime)
            drainIndex += 1
        }

        let initialDeliveryCount = try XCTUnwrap(startupDeliveryCount)
        XCTAssertGreaterThanOrEqual(initialDeliveryCount, 2, "启动时应把多帧一起交给播放器")
        XCTAssertEqual(output.playedFrameCounts.count, fixture.frames.count)
        for remaining in output.remainingAfterDeliveryNanoseconds.dropFirst(initialDeliveryCount) {
            XCTAssertGreaterThanOrEqual(
                remaining + 1_000_000,
                2 * duration,
                "定时器随机晚 0～5 ms 时，交付后仍需保有约两帧以上"
            )
        }
        XCTAssertFalse(output.didDeliverAfterQueuedContentEnded, "连续两秒内不能出现播放器空白")
        XCTAssertEqual(controller.statistics.interruptionCount, 0)
    }

    func testShortGapKeepsOutputAliveAndOnlyContinuousLateFrameCountsAsInterruption() throws {
        let fixture = try makeEncodedFrames(count: 12)
        let output = FakeMacAudioOutput()
        let controller = MacAudioPlaybackController(output: output, startsTimerAutomatically: false)
        controller.configure(fixture.configuration, path: .usb)
        controller.setEnabled(true)
        controller.flushForTesting()
        startSixFrames(fixture.frames, controller: controller, output: output)
        let stopCountBeforeGap = output.stopCount

        let duration = fixture.frames[0].durationNanoseconds
        let underrunTime = 6 * duration
        output.currentUptimeNanoseconds = underrunTime
        controller.pumpForTesting(now: underrunTime)
        XCTAssertEqual(output.stopCount, stopCountBeforeGap, "短停顿只重新预缓冲，不能拆掉输出")
        XCTAssertEqual(controller.statistics.interruptionCount, 0)

        let resumeTime = underrunTime + 100_000_000
        output.currentUptimeNanoseconds = resumeTime
        for frame in fixture.frames[6...11] {
            controller.receiveForTesting(frame, now: resumeTime)
        }
        XCTAssertEqual(output.stopCount, stopCountBeforeGap)
        XCTAssertEqual(controller.statistics.interruptionCount, 1, "连续序号 7 在应播时间后才到达，应计一次断续")
        XCTAssertEqual(output.playedFrameCounts.count, 9)
        XCTAssertEqual(output.fadeInValues[6], true, "恢复播放的首帧需要淡入")
    }

    func testSequenceJumpFromSuppressedSilenceDoesNotCountAsInterruption() throws {
        let fixture = try makeEncodedFrames(count: 14)
        let output = FakeMacAudioOutput()
        let controller = MacAudioPlaybackController(output: output, startsTimerAutomatically: false)
        controller.configure(fixture.configuration, path: .usb)
        controller.setEnabled(true)
        controller.flushForTesting()
        startSixFrames(fixture.frames, controller: controller, output: output)
        let stopCountBeforeGap = output.stopCount

        let duration = fixture.frames[0].durationNanoseconds
        let underrunTime = 6 * duration
        controller.pumpForTesting(now: underrunTime)
        let resumeTime = underrunTime + 100_000_000
        output.currentUptimeNanoseconds = resumeTime
        for frame in fixture.frames[8...13] {
            controller.receiveForTesting(frame, now: resumeTime)
        }
        XCTAssertEqual(controller.statistics.interruptionCount, 0, "序号 7、8 是 Mac 抑制的静音包，不属于网络断续")
        XCTAssertEqual(output.playedFrameCounts.count, 9)
        XCTAssertEqual(output.stopCount, stopCountBeforeGap)
    }

    func testOutputStopsOnlyAfterFiveSecondsWithoutNewFrames() throws {
        let fixture = try makeEncodedFrames(count: 6)
        let output = FakeMacAudioOutput()
        let controller = MacAudioPlaybackController(output: output, startsTimerAutomatically: false)
        controller.configure(fixture.configuration, path: .usb)
        controller.setEnabled(true)
        controller.flushForTesting()
        startSixFrames(fixture.frames, controller: controller, output: output)
        let stopCountBeforeIdle = output.stopCount

        controller.pumpForTesting(now: 4_999_999_999)
        XCTAssertEqual(output.stopCount, stopCountBeforeIdle, "五秒阈值前即使断流也保持输出")
        controller.pumpForTesting(now: 5_000_000_000)
        XCTAssertEqual(output.stopCount, stopCountBeforeIdle + 1)
        controller.pumpForTesting(now: 6_000_000_000)
        XCTAssertEqual(output.stopCount, stopCountBeforeIdle + 1, "已停止的输出不能重复停止")
    }

    func testIdleEmptyBufferStopsTimerAndNewFrameRestartsIt() throws {
        let fixture = try makeEncodedFrames(count: 7)
        let output = FakeMacAudioOutput()
        let controller = MacAudioPlaybackController(output: output)
        controller.configure(fixture.configuration, path: .usb)
        controller.setEnabled(true)
        controller.flushForTesting()
        let now = DispatchTime.now().uptimeNanoseconds
        for frame in fixture.frames.prefix(6) {
            output.currentUptimeNanoseconds = now
            controller.receiveForTesting(frame, now: now)
        }
        controller.flushForTesting()
        XCTAssertTrue(controller.isTimerActiveForTesting, "有输出或待播帧时 5 ms 定时器应保持运行")

        controller.pumpForTesting(now: now + 5_000_000_000)
        XCTAssertFalse(controller.isTimerActiveForTesting, "输出已空闲停止且缓冲为空时必须取消定时器")

        let resumeTime = now + 5_001_000_000
        output.currentUptimeNanoseconds = resumeTime
        controller.receiveForTesting(fixture.frames[6], now: resumeTime, pumpImmediately: false)
        XCTAssertTrue(controller.isTimerActiveForTesting, "收到新帧必须重新启动定时器")
        controller.setEnabled(false)
        controller.flushForTesting()
        XCTAssertFalse(controller.isTimerActiveForTesting)
    }

    private func makeEncodedFrames(count: Int) throws -> (
        configuration: AudioConfigurationPayload,
        frames: [AudioFramePayload]
    ) {
        let encoder = try AACAudioEncoder()
        let framesPerPacket = Int(encoder.configuration.framesPerPacket)
        var packets: [EncodedAACAudioPacket] = []
        var block = 0
        while packets.count < count, block < count + 4 {
            var samples: [Float] = []
            for index in 0..<framesPerPacket {
                let value = Float(0.4 * sin(Double(block * framesPerPacket + index) * 2 * Double.pi * 1000 / 48_000))
                samples.append(contentsOf: [value, value])
            }
            packets.append(contentsOf: try encoder.encode(interleavedFloatSamples: samples, frameCount: framesPerPacket))
            block += 1
        }
        XCTAssertEqual(packets.count, count)
        var captureTimestamp: UInt64 = 0
        let frames = packets.prefix(count).enumerated().map { index, packet -> AudioFramePayload in
            defer { captureTimestamp += packet.durationNanoseconds }
            return AudioFramePayload(
                sequenceNumber: UInt64(index + 1),
                captureTimestampNanoseconds: captureTimestamp,
                durationNanoseconds: packet.durationNanoseconds,
                encodedData: packet.data
            )
        }
        return (encoder.configuration, frames)
    }

    private func startSixFrames(
        _ frames: [AudioFramePayload],
        controller: MacAudioPlaybackController,
        output: FakeMacAudioOutput
    ) {
        for frame in frames.prefix(6) {
            controller.receiveForTesting(frame, now: 0)
        }
        let duration = frames[0].durationNanoseconds
        for index in 1...3 {
            let now = UInt64(index) * duration
            output.currentUptimeNanoseconds = now
            controller.pumpForTesting(now: now)
        }
        XCTAssertEqual(output.playedFrameCounts.count, 6)
        XCTAssertEqual(controller.statistics.interruptionCount, 0)
    }

    private func makeFrame(_ sequence: UInt64, duration: UInt64) -> AudioFramePayload {
        AudioFramePayload(
            sequenceNumber: sequence,
            captureTimestampNanoseconds: 0,
            durationNanoseconds: duration,
            encodedData: Data([0x01])
        )
    }
    private func playedSequence(_ decision: MacAudioJitterDecision?) -> UInt64? {
        guard case .play(let frame, _)? = decision else { return nil }
        return frame.sequenceNumber
    }
}
