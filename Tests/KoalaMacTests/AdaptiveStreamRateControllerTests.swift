import XCTest
import KoalaShared
@testable import KoalaMacKit

final class AdaptiveStreamRateControllerTests: XCTestCase {
    private func makeStats(
        droppedFrameCount: UInt32 = 0,
        rttMilliseconds: Double
    ) -> ReceiverStatisticsPayload {
        ReceiverStatisticsPayload(
            intervalMilliseconds: 1_000,
            receivedFrameCount: 60,
            droppedFrameCount: droppedFrameCount,
            averageDecodeMicroseconds: 1_200,
            p95DecodeMicroseconds: 2_100,
            rttMilliseconds: rttMilliseconds
        )
    }

    private func makePreset(
        motionBitrate: Int = 8_000_000,
        refinementBitrate: Int = 22_000_000,
        targetFramesPerSecond: Int = 60
    ) -> StreamRateParameters {
        StreamRateParameters(
            motionBitrateBitsPerSecond: motionBitrate,
            refinementBitrateBitsPerSecond: refinementBitrate,
            targetFramesPerSecond: targetFramesPerSecond
        )
    }

    func testLowLatencyUSBBaselineThresholdsAndClassification() {
        let preset = makePreset(motionBitrate: 8_000_000, refinementBitrate: 22_000_000, targetFramesPerSecond: 60)
        var controller = AdaptiveStreamRateController(initialParameters: preset)

        // 建立 USB ~3 ms 基线
        for rtt in [3.2, 3.0, 3.5] {
            let decision = controller.evaluate(
                receiverStatistics: makeStats(rttMilliseconds: rtt),
                localDroppedFrameCount: 0,
                presetParameters: preset
            )
            XCTAssertEqual(decision.networkCondition, .healthy)
            XCTAssertFalse(decision.didChangeRate)
        }
        XCTAssertEqual(controller.baselineRoundTripMilliseconds, 3.0)
        XCTAssertEqual(controller.currentThresholds.congestionMilliseconds, 85.0)
        XCTAssertEqual(controller.currentThresholds.healthyMilliseconds, 40.0)

        // RTT 90 ms -> 拥塞降档
        let congestedDecision = controller.evaluate(
            receiverStatistics: makeStats(rttMilliseconds: 90.0),
            localDroppedFrameCount: 0,
            presetParameters: preset
        )
        XCTAssertEqual(congestedDecision.networkCondition, .congested)
        XCTAssertEqual(congestedDecision.adjustmentReason, .congested)
        XCTAssertTrue(congestedDecision.didChangeRate)
        XCTAssertEqual(congestedDecision.targetParameters.targetFramesPerSecond, 30)
        XCTAssertEqual(congestedDecision.targetParameters.motionBitrateBitsPerSecond, Int(8_000_000.0 * 0.72))
        XCTAssertEqual(
            congestedDecision.targetParameters.refinementBitrateBitsPerSecond,
            max(Int(8_000_000.0 * 0.72) * 2, 3_000_000)
        )

        // RTT 50 ms -> 介于 40~85 ms 之间，保持不变
        let unchangedDecision = controller.evaluate(
            receiverStatistics: makeStats(rttMilliseconds: 50.0),
            localDroppedFrameCount: 0,
            presetParameters: preset
        )
        XCTAssertEqual(unchangedDecision.networkCondition, .unchanged)
        XCTAssertNil(unchangedDecision.adjustmentReason)
        XCTAssertFalse(unchangedDecision.didChangeRate)
        XCTAssertEqual(unchangedDecision.targetParameters.targetFramesPerSecond, 30)

        // RTT 30 ms -> 健康；自上次拥塞以来累计两次健康才恢复
        let firstHealthy = controller.evaluate(
            receiverStatistics: makeStats(rttMilliseconds: 30.0),
            localDroppedFrameCount: 0,
            presetParameters: preset
        )
        XCTAssertEqual(firstHealthy.networkCondition, .healthy)
        XCTAssertFalse(firstHealthy.didChangeRate)
        XCTAssertEqual(firstHealthy.targetParameters.targetFramesPerSecond, 30)

        let secondHealthy = controller.evaluate(
            receiverStatistics: makeStats(rttMilliseconds: 30.0),
            localDroppedFrameCount: 0,
            presetParameters: preset
        )
        XCTAssertEqual(secondHealthy.networkCondition, .healthy)
        XCTAssertEqual(secondHealthy.adjustmentReason, .recovered)
        XCTAssertTrue(secondHealthy.didChangeRate)
        XCTAssertEqual(secondHealthy.targetParameters.targetFramesPerSecond, 60)
        XCTAssertEqual(
            secondHealthy.targetParameters.motionBitrateBitsPerSecond,
            Int(Double(congestedDecision.targetParameters.motionBitrateBitsPerSecond) * 1.25)
        )
        XCTAssertEqual(secondHealthy.targetParameters.refinementBitrateBitsPerSecond, preset.refinementBitrateBitsPerSecond)
    }

    func testBaselineAtOrBelow30MillisecondsMatchesLegacyDecisionsCaseByCase() {
        let preset = makePreset()
        let baselines: [Double] = [0.5, 3.0, 15.0, 20.0, 25.0, 30.0]
        let probeRTTs: [Double] = [0.0, 3.0, 39.9, 40.0, 45.0, 50.0, 85.0, 85.1, 90.0, 150.0]
        let receiverDropCases: [UInt32] = [0, 1, 2]
        let localDropCases: [Int] = [0, 3, 4]

        for baseline in baselines {
            let thresholds = AdaptiveStreamRateController.thresholds(forBaselineRoundTripMilliseconds: baseline)
            XCTAssertEqual(thresholds.congestionMilliseconds, 85.0, "baseline=\(baseline) 拥塞阈值应精确等于旧阈值 85 ms")
            XCTAssertEqual(thresholds.healthyMilliseconds, 40.0, "baseline=\(baseline) 健康阈值应精确等于旧阈值 40 ms")

            for receiverDrops in receiverDropCases {
                for localDrops in localDropCases {
                    for rtt in probeRTTs {
                        var controller = AdaptiveStreamRateController(initialParameters: preset)
                        // 预先注入低延迟基线样本
                        _ = controller.evaluate(
                            receiverStatistics: makeStats(rttMilliseconds: baseline),
                            localDroppedFrameCount: 0,
                            presetParameters: preset
                        )

                        let decision = controller.evaluate(
                            receiverStatistics: makeStats(droppedFrameCount: receiverDrops, rttMilliseconds: rtt),
                            localDroppedFrameCount: localDrops,
                            presetParameters: preset
                        )

                        let legacyCongested = receiverDrops >= 2 || localDrops >= 4 || rtt > 85.0
                        let legacyHealthy = !legacyCongested && receiverDrops == 0 && localDrops == 0 && rtt < 40.0
                        let expectedCondition: AdaptiveStreamNetworkCondition = legacyCongested
                            ? .congested
                            : (legacyHealthy ? .healthy : .unchanged)

                        XCTAssertEqual(
                            decision.networkCondition,
                            expectedCondition,
                            "baseline=\(baseline) receiverDrops=\(receiverDrops) localDrops=\(localDrops) rtt=\(rtt) 应与旧判定完全一致"
                        )
                    }
                }
            }
        }
    }

    func testRemote150msBaselineJitterDoesNotStepDownAndRecoversFrom10FPS() {
        let preset = makePreset(motionBitrate: 8_000_000, refinementBitrate: 22_000_000, targetFramesPerSecond: 120)
        var steadyController = AdaptiveStreamRateController(initialParameters: preset)
        let jitterPattern: [Double] = [150.0, 145.0, 160.0, 140.0, 168.0, 155.0, 142.0, 170.0, 152.0, 148.0]

        // 连续 120 个 140–170 ms 波动样本，全程不触发降档
        for index in 0..<120 {
            let rtt = jitterPattern[index % jitterPattern.count]
            let decision = steadyController.evaluate(
                receiverStatistics: makeStats(rttMilliseconds: rtt),
                localDroppedFrameCount: 0,
                presetParameters: preset
            )
            XCTAssertEqual(decision.networkCondition, .healthy, "第 \(index) 个远程抖动样本 rtt=\(rtt) 不应误判拥塞")
            XCTAssertFalse(decision.didChangeRate)
            XCTAssertEqual(steadyController.currentParameters, preset)
        }

        // 若此前已降档至 10 fps / 800 kbps，在同样 140–170 ms 远程波动下会按阶梯恢复到预设上限
        let floored = StreamRateParameters(
            motionBitrateBitsPerSecond: 800_000,
            refinementBitrateBitsPerSecond: 3_000_000,
            targetFramesPerSecond: 10
        )
        var recoveringController = AdaptiveStreamRateController(initialParameters: floored)

        var observedFPSAfterRecovery: [Int] = []
        for index in 0..<25 {
            let rtt = jitterPattern[index % jitterPattern.count]
            let decision = recoveringController.evaluate(
                receiverStatistics: makeStats(rttMilliseconds: rtt),
                localDroppedFrameCount: 0,
                presetParameters: preset
            )
            XCTAssertEqual(decision.networkCondition, .healthy)
            if index == 0 {
                // 第 1 次健康统计不立即恢复
                XCTAssertFalse(decision.didChangeRate)
                XCTAssertEqual(recoveringController.currentParameters.targetFramesPerSecond, 10)
            } else if decision.didChangeRate {
                XCTAssertEqual(decision.adjustmentReason, .recovered)
                observedFPSAfterRecovery.append(decision.targetParameters.targetFramesPerSecond)
            }
        }

        // 阶梯顺序：10 -> 15 -> 20 -> 30 -> 120（之后继续按 *1.25 恢复码率直至预设上限）
        XCTAssertEqual(Array(observedFPSAfterRecovery.prefix(4)), [15, 20, 30, 120])
        XCTAssertEqual(recoveringController.currentParameters, preset)
    }

    func testRemote150msBaselineSpikeTo400msTriggersCongestion() {
        let preset = makePreset(motionBitrate: 8_000_000, refinementBitrate: 22_000_000, targetFramesPerSecond: 60)
        var controller = AdaptiveStreamRateController(initialParameters: preset)

        for _ in 0..<10 {
            _ = controller.evaluate(
                receiverStatistics: makeStats(rttMilliseconds: 150.0),
                localDroppedFrameCount: 0,
                presetParameters: preset
            )
        }
        XCTAssertEqual(controller.baselineRoundTripMilliseconds, 150.0)
        XCTAssertEqual(controller.currentThresholds.congestionMilliseconds, 265.0)
        XCTAssertEqual(controller.currentThresholds.healthyMilliseconds, 190.0)

        // 中间带 200 ms -> unchanged
        let middleDecision = controller.evaluate(
            receiverStatistics: makeStats(rttMilliseconds: 200.0),
            localDroppedFrameCount: 0,
            presetParameters: preset
        )
        XCTAssertEqual(middleDecision.networkCondition, .unchanged)
        XCTAssertFalse(middleDecision.didChangeRate)

        // 突刺 400 ms (> 265 ms) -> 拥塞降档
        let spikeDecision = controller.evaluate(
            receiverStatistics: makeStats(rttMilliseconds: 400.0),
            localDroppedFrameCount: 0,
            presetParameters: preset
        )
        XCTAssertEqual(spikeDecision.networkCondition, .congested)
        XCTAssertEqual(spikeDecision.adjustmentReason, .congested)
        XCTAssertTrue(spikeDecision.didChangeRate)
        XCTAssertEqual(spikeDecision.baselineRoundTripMilliseconds, 150.0)
        XCTAssertEqual(spikeDecision.targetParameters.targetFramesPerSecond, 30)
        XCTAssertEqual(spikeDecision.targetParameters.motionBitrateBitsPerSecond, Int(8_000_000.0 * 0.72))
    }

    func testLocalDropsTriggerCongestionRegardlessOfRTTAndFloorAt10FPS() {
        let preset = makePreset(motionBitrate: 8_000_000, refinementBitrate: 22_000_000, targetFramesPerSecond: 60)
        var controller = AdaptiveStreamRateController(initialParameters: preset)

        // 即使 RTT 很低（2 ms）且接收端零丢帧，localDrops >= 4 也立即判定拥塞
        var fpsProgression: [Int] = []
        for _ in 0..<15 {
            let decision = controller.evaluate(
                receiverStatistics: makeStats(droppedFrameCount: 0, rttMilliseconds: 2.0),
                localDroppedFrameCount: 4,
                presetParameters: preset
            )
            XCTAssertEqual(decision.networkCondition, .congested)
            fpsProgression.append(decision.targetParameters.targetFramesPerSecond)
            XCTAssertGreaterThanOrEqual(decision.targetParameters.targetFramesPerSecond, 10)
            XCTAssertGreaterThanOrEqual(decision.targetParameters.motionBitrateBitsPerSecond, 800_000)
        }

        // 前四步帧率阶梯：60 -> 30 -> 20 -> 15 -> 10
        XCTAssertEqual(Array(fpsProgression.prefix(4)), [30, 20, 15, 10])
        XCTAssertEqual(controller.currentParameters.targetFramesPerSecond, 10)
        XCTAssertEqual(controller.currentParameters.motionBitrateBitsPerSecond, 800_000)
        XCTAssertEqual(controller.currentParameters.refinementBitrateBitsPerSecond, 3_000_000)

        // 触底后继续拥塞不再低于 10 fps / 800 kbps，也不重复上报速率变更
        let flooredAgain = controller.evaluate(
            receiverStatistics: makeStats(droppedFrameCount: 3, rttMilliseconds: 2.0),
            localDroppedFrameCount: 6,
            presetParameters: preset
        )
        XCTAssertEqual(flooredAgain.networkCondition, .congested)
        XCTAssertFalse(flooredAgain.didChangeRate)
        XCTAssertNil(flooredAgain.adjustmentReason)
        XCTAssertEqual(flooredAgain.targetParameters.targetFramesPerSecond, 10)
        XCTAssertEqual(flooredAgain.targetParameters.motionBitrateBitsPerSecond, 800_000)
    }

    func testZeroOrNegativeRTTExcludedFromBaselineAndPreservesFirstSecondHealthyBehavior() {
        let preset = makePreset(motionBitrate: 8_000_000, refinementBitrate: 22_000_000, targetFramesPerSecond: 60)
        let reduced = StreamRateParameters(
            motionBitrateBitsPerSecond: 4_000_000,
            refinementBitrateBitsPerSecond: 8_000_000,
            targetFramesPerSecond: 30
        )
        var controller = AdaptiveStreamRateController(initialParameters: reduced)

        // 尚无有效基线时退回固定阈值 85 / 40
        XCTAssertNil(controller.baselineRoundTripMilliseconds)
        XCTAssertEqual(controller.currentThresholds.congestionMilliseconds, 85.0)
        XCTAssertEqual(controller.currentThresholds.healthyMilliseconds, 40.0)

        // rtt == 0 与负数不计入基线、不作为拥塞依据，零丢帧时按健康处理
        let zeroDecision1 = controller.evaluate(
            receiverStatistics: makeStats(rttMilliseconds: 0.0),
            localDroppedFrameCount: 0,
            presetParameters: preset
        )
        XCTAssertEqual(zeroDecision1.networkCondition, .healthy)
        XCTAssertNil(controller.baselineRoundTripMilliseconds)
        XCTAssertEqual(controller.validRoundTripSampleCount, 0)

        let negativeDecision = controller.evaluate(
            receiverStatistics: makeStats(rttMilliseconds: -3.0),
            localDroppedFrameCount: 0,
            presetParameters: preset
        )
        XCTAssertEqual(negativeDecision.networkCondition, .healthy)
        XCTAssertTrue(negativeDecision.didChangeRate)
        XCTAssertEqual(negativeDecision.adjustmentReason, .recovered)
        XCTAssertNil(controller.baselineRoundTripMilliseconds)
        XCTAssertEqual(controller.validRoundTripSampleCount, 0)

        // 建立 150 ms 有效基线后再来 rtt == 0，不会拉低基线
        _ = controller.evaluate(
            receiverStatistics: makeStats(rttMilliseconds: 150.0),
            localDroppedFrameCount: 0,
            presetParameters: preset
        )
        XCTAssertEqual(controller.baselineRoundTripMilliseconds, 150.0)
        XCTAssertEqual(controller.validRoundTripSampleCount, 1)

        _ = controller.evaluate(
            receiverStatistics: makeStats(rttMilliseconds: 0.0),
            localDroppedFrameCount: 0,
            presetParameters: preset
        )
        XCTAssertEqual(controller.baselineRoundTripMilliseconds, 150.0)
        XCTAssertEqual(controller.validRoundTripSampleCount, 1)
    }

    func testSwitchingFromRemote150msToUSB3msUpdatesBaselineAfter60Samples() {
        let preset = makePreset()
        var controller = AdaptiveStreamRateController(initialParameters: preset)

        // 远程 150 ms 持续 60 个样本
        for _ in 0..<60 {
            let decision = controller.evaluate(
                receiverStatistics: makeStats(rttMilliseconds: 150.0),
                localDroppedFrameCount: 0,
                presetParameters: preset
            )
            XCTAssertEqual(decision.networkCondition, .healthy)
        }
        XCTAssertEqual(controller.baselineRoundTripMilliseconds, 150.0)
        XCTAssertEqual(controller.validRoundTripSampleCount, 60)

        // 切回 USB（3 ms）超过 60 个样本后，旧远程样本完全滑出窗口，基线稳定在 3 ms
        for _ in 0..<65 {
            let decision = controller.evaluate(
                receiverStatistics: makeStats(rttMilliseconds: 3.0),
                localDroppedFrameCount: 0,
                presetParameters: preset
            )
            XCTAssertEqual(decision.networkCondition, .healthy)
        }
        XCTAssertEqual(controller.baselineRoundTripMilliseconds, 3.0)
        XCTAssertEqual(controller.validRoundTripSampleCount, 60)
        XCTAssertEqual(controller.currentThresholds.congestionMilliseconds, 85.0)
        XCTAssertEqual(controller.currentThresholds.healthyMilliseconds, 40.0)

        // 此时 90 ms 再次判定为拥塞
        let usbSpike = controller.evaluate(
            receiverStatistics: makeStats(rttMilliseconds: 90.0),
            localDroppedFrameCount: 0,
            presetParameters: preset
        )
        XCTAssertEqual(usbSpike.networkCondition, .congested)
        XCTAssertTrue(usbSpike.didChangeRate)

        // 反向验证：再切回远程 150 ms 超过 60 个样本后，旧 USB 3 ms 滑出窗口，基线回到 150 ms
        for _ in 0..<61 {
            _ = controller.evaluate(
                receiverStatistics: makeStats(rttMilliseconds: 150.0),
                localDroppedFrameCount: 0,
                presetParameters: preset
            )
        }
        XCTAssertEqual(controller.baselineRoundTripMilliseconds, 150.0)
        XCTAssertEqual(controller.currentThresholds.congestionMilliseconds, 265.0)
    }

    func testRateAdaptationLogLineFormattingAndTestLogGating() throws {
        // 1. CLI 参数解析：未传 --test-log 时 enableTestLog == false，传入后为 true
        guard case .options(let defaultOptions) = try MacServerOptions.parseServeArguments([]) else {
            return XCTFail("预期解析出默认 MacServerOptions")
        }
        XCTAssertFalse(defaultOptions.enableTestLog)

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("koala-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let enabledLogPath = tempDir.appendingPathComponent("rate-adapt-enabled.log").path
        let disabledLogPath = tempDir.appendingPathComponent("rate-adapt-disabled.log").path

        guard case .options(let testLogOptions) = try MacServerOptions.parseServeArguments(["--test-log", enabledLogPath]) else {
            return XCTFail("预期解析出带 --test-log 的 MacServerOptions")
        }
        XCTAssertTrue(testLogOptions.enableTestLog)
        XCTAssertEqual(testLogOptions.testLogPath, enabledLogPath)

        XCTAssertThrowsError(try MacServerOptions.parseServeArguments(["--test-log"])) { error in
            XCTAssertEqual(error as? MacServerOptions.ServeArgumentsParseError, .missingValue("--test-log"))
        }

        // 2. 构造一次降档、一次无变化、一次恢复决策，校验日志格式化内容
        let preset = makePreset(motionBitrate: 8_000_000, refinementBitrate: 22_000_000, targetFramesPerSecond: 60)
        var controller = AdaptiveStreamRateController(initialParameters: preset)
        _ = controller.evaluate(
            receiverStatistics: makeStats(rttMilliseconds: 150.0),
            localDroppedFrameCount: 0,
            presetParameters: preset
        )
        let congestedDecision = controller.evaluate(
            receiverStatistics: makeStats(rttMilliseconds: 400.0),
            localDroppedFrameCount: 1,
            presetParameters: preset
        )
        XCTAssertEqual(
            congestedDecision.formatRateAdaptationLogLine(),
            "[RATE_ADAPT] reason=congested fps=30 bitrate=5760000 rttMs=400.0 baselineMs=150.0 localDrops=1"
        )

        let firstHealthyDecision = controller.evaluate(
            receiverStatistics: makeStats(rttMilliseconds: 150.0),
            localDroppedFrameCount: 0,
            presetParameters: preset
        )
        XCTAssertFalse(firstHealthyDecision.didChangeRate)

        let recoveredDecision = controller.evaluate(
            receiverStatistics: makeStats(rttMilliseconds: 155.0),
            localDroppedFrameCount: 0,
            presetParameters: preset
        )
        XCTAssertEqual(
            recoveredDecision.formatRateAdaptationLogLine(),
            "[RATE_ADAPT] reason=recovered fps=60 bitrate=7200000 rttMs=155.0 baselineMs=150.0 localDrops=0"
        )

        // 尚无基线时（rtt == 0 且本地丢帧触发拥塞），baselineMs 输出 none
        var noBaselineController = AdaptiveStreamRateController(initialParameters: preset)
        let noBaselineCongestion = noBaselineController.evaluate(
            receiverStatistics: makeStats(rttMilliseconds: 0.0),
            localDroppedFrameCount: 4,
            presetParameters: preset
        )
        XCTAssertEqual(
            noBaselineCongestion.formatRateAdaptationLogLine(),
            "[RATE_ADAPT] reason=congested fps=30 bitrate=5760000 rttMs=0.0 baselineMs=none localDrops=4"
        )

        // 3. 验证服务端未开 --test-log 不创建也不写入测试日志
        let disabledServer = MacStreamServer(
            options: MacServerOptions(
                testLogPath: disabledLogPath,
                enableTestLog: false,
                dataDirectoryPath: tempDir.path
            )
        )
        disabledServer.configureRateAdaptationLoggerIfNeeded()
        disabledServer.recordRateAdaptation(congestedDecision)
        disabledServer.flushRateAdaptationLoggerForTesting()
        XCTAssertFalse(FileManager.default.fileExists(atPath: disabledLogPath))

        // 4. 验证服务端开启 --test-log 时仅对实际变更追加 [RATE_ADAPT] 行
        let enabledServer = MacStreamServer(
            options: MacServerOptions(
                testLogPath: enabledLogPath,
                enableTestLog: true,
                dataDirectoryPath: tempDir.path
            )
        )
        enabledServer.configureRateAdaptationLoggerIfNeeded()
        enabledServer.recordRateAdaptation(congestedDecision)
        enabledServer.recordRateAdaptation(firstHealthyDecision) // didChangeRate == false，不应写入
        enabledServer.recordRateAdaptation(recoveredDecision)
        enabledServer.flushRateAdaptationLoggerForTesting()

        let logContents = try String(contentsOfFile: enabledLogPath, encoding: .utf8)
        let lines = logContents.split(separator: "\n").map(String.init)
        XCTAssertEqual(lines.count, 2)
        XCTAssertTrue(lines[0].contains("[RATE_ADAPT] reason=congested fps=30 bitrate=5760000 rttMs=400.0 baselineMs=150.0 localDrops=1"))
        XCTAssertTrue(lines[1].contains("[RATE_ADAPT] reason=recovered fps=60 bitrate=7200000 rttMs=155.0 baselineMs=150.0 localDrops=0"))
    }

    func testUnchangedDoesNotResetHealthyCountWhileCongestionDoes() {
        let preset = makePreset(motionBitrate: 8_000_000, refinementBitrate: 22_000_000, targetFramesPerSecond: 60)

        // 场景 A：低基线（~3 ms）且已降档到 30 fps，序列「健康、不变、健康」在第 3 个样本恢复一级
        var controllerA = AdaptiveStreamRateController(initialParameters: preset)
        _ = controllerA.evaluate(
            receiverStatistics: makeStats(rttMilliseconds: 3.0),
            localDroppedFrameCount: 0,
            presetParameters: preset
        )
        let steppedDownA = controllerA.evaluate(
            receiverStatistics: makeStats(rttMilliseconds: 90.0),
            localDroppedFrameCount: 0,
            presetParameters: preset
        )
        XCTAssertEqual(steppedDownA.targetParameters.targetFramesPerSecond, 30)
        XCTAssertEqual(controllerA.healthyStatisticsCountSinceCongestion, 0)

        // 1. 健康（30 ms）：计数 -> 1，不恢复
        let stepA1 = controllerA.evaluate(
            receiverStatistics: makeStats(rttMilliseconds: 30.0),
            localDroppedFrameCount: 0,
            presetParameters: preset
        )
        XCTAssertEqual(stepA1.networkCondition, .healthy)
        XCTAssertFalse(stepA1.didChangeRate)
        XCTAssertEqual(controllerA.healthyStatisticsCountSinceCongestion, 1)
        XCTAssertEqual(controllerA.currentParameters.targetFramesPerSecond, 30)

        // 2. 不变（50 ms）：计数保持为 1（不清零），不调整
        let stepA2 = controllerA.evaluate(
            receiverStatistics: makeStats(rttMilliseconds: 50.0),
            localDroppedFrameCount: 0,
            presetParameters: preset
        )
        XCTAssertEqual(stepA2.networkCondition, .unchanged)
        XCTAssertFalse(stepA2.didChangeRate)
        XCTAssertEqual(controllerA.healthyStatisticsCountSinceCongestion, 1)
        XCTAssertEqual(controllerA.currentParameters.targetFramesPerSecond, 30)

        // 3. 健康（30 ms）：计数 -> 2，立即恢复一级（30 -> 60 fps）
        let stepA3 = controllerA.evaluate(
            receiverStatistics: makeStats(rttMilliseconds: 30.0),
            localDroppedFrameCount: 0,
            presetParameters: preset
        )
        XCTAssertEqual(stepA3.networkCondition, .healthy)
        XCTAssertEqual(stepA3.adjustmentReason, .recovered)
        XCTAssertTrue(stepA3.didChangeRate)
        XCTAssertEqual(controllerA.healthyStatisticsCountSinceCongestion, 2)
        XCTAssertEqual(stepA3.targetParameters.targetFramesPerSecond, 60)
        XCTAssertEqual(
            stepA3.targetParameters.motionBitrateBitsPerSecond,
            Int(Double(steppedDownA.targetParameters.motionBitrateBitsPerSecond) * 1.25)
        )
        XCTAssertEqual(stepA3.targetParameters.refinementBitrateBitsPerSecond, preset.refinementBitrateBitsPerSecond)

        // 场景 B：低基线（~3 ms）且已降档到 30 fps，序列「健康、拥塞、健康」不恢复
        var controllerB = AdaptiveStreamRateController(initialParameters: preset)
        _ = controllerB.evaluate(
            receiverStatistics: makeStats(rttMilliseconds: 3.0),
            localDroppedFrameCount: 0,
            presetParameters: preset
        )
        _ = controllerB.evaluate(
            receiverStatistics: makeStats(rttMilliseconds: 90.0),
            localDroppedFrameCount: 0,
            presetParameters: preset
        )
        XCTAssertEqual(controllerB.currentParameters.targetFramesPerSecond, 30)

        // 1. 健康（30 ms）：计数 -> 1
        let stepB1 = controllerB.evaluate(
            receiverStatistics: makeStats(rttMilliseconds: 30.0),
            localDroppedFrameCount: 0,
            presetParameters: preset
        )
        XCTAssertEqual(stepB1.networkCondition, .healthy)
        XCTAssertFalse(stepB1.didChangeRate)
        XCTAssertEqual(controllerB.healthyStatisticsCountSinceCongestion, 1)

        // 2. 拥塞（90 ms）：计数清零，继续降档（30 -> 20 fps）
        let stepB2 = controllerB.evaluate(
            receiverStatistics: makeStats(rttMilliseconds: 90.0),
            localDroppedFrameCount: 0,
            presetParameters: preset
        )
        XCTAssertEqual(stepB2.networkCondition, .congested)
        XCTAssertTrue(stepB2.didChangeRate)
        XCTAssertEqual(controllerB.healthyStatisticsCountSinceCongestion, 0)
        XCTAssertEqual(stepB2.targetParameters.targetFramesPerSecond, 20)

        // 3. 健康（30 ms）：计数仅回到 1，不会恢复
        let stepB3 = controllerB.evaluate(
            receiverStatistics: makeStats(rttMilliseconds: 30.0),
            localDroppedFrameCount: 0,
            presetParameters: preset
        )
        XCTAssertEqual(stepB3.networkCondition, .healthy)
        XCTAssertFalse(stepB3.didChangeRate)
        XCTAssertNil(stepB3.adjustmentReason)
        XCTAssertEqual(controllerB.healthyStatisticsCountSinceCongestion, 1)
        XCTAssertEqual(controllerB.currentParameters.targetFramesPerSecond, 20)
    }

    func testLowLatencyMixedSequenceMatchesLegacyReferenceImplementationStepByStep() {
        // 照抄旧 ScreenCaptureAndEncoder.handleClientReceiverStatistics 固定阈值逻辑的参考实现
        struct LegacyRateControlState {
            var currentMotionBitrateBps: Int
            var currentRefinementBitrateBps: Int
            var currentTargetFPS: Int
            var healthyStatsStreak: Int = 0

            mutating func step(
                receiverDrops: UInt32,
                localDrops: Int,
                rttMilliseconds: Double,
                presetBaseBps: Int,
                presetPeakBps: Int,
                presetFPS: Int
            ) -> StreamRateParameters {
                let congested = receiverDrops >= 2 || localDrops >= 4 || rttMilliseconds > 85.0
                if congested {
                    healthyStatsStreak = 0
                    let reducedBps = max(800_000, Int(Double(currentMotionBitrateBps) * 0.72))
                    let reducedFPS: Int
                    if currentTargetFPS > 30 {
                        reducedFPS = 30
                    } else if currentTargetFPS > 20 {
                        reducedFPS = 20
                    } else if currentTargetFPS > 15 {
                        reducedFPS = 15
                    } else {
                        reducedFPS = 10
                    }
                    currentMotionBitrateBps = reducedBps
                    currentRefinementBitrateBps = max(reducedBps * 2, 3_000_000)
                    currentTargetFPS = reducedFPS
                } else if receiverDrops == 0 && localDrops == 0 && rttMilliseconds < 40.0 {
                    healthyStatsStreak += 1
                    if healthyStatsStreak >= 2 &&
                        (currentMotionBitrateBps < presetBaseBps || currentTargetFPS < presetFPS) {
                        let recoveredBps = min(presetBaseBps, Int(Double(currentMotionBitrateBps) * 1.25))
                        let recoveredFPS: Int
                        if currentTargetFPS < 15 {
                            recoveredFPS = 15
                        } else if currentTargetFPS < 20 {
                            recoveredFPS = 20
                        } else if currentTargetFPS < 30 {
                            recoveredFPS = 30
                        } else {
                            recoveredFPS = presetFPS
                        }
                        currentMotionBitrateBps = recoveredBps
                        currentRefinementBitrateBps = presetPeakBps
                        currentTargetFPS = recoveredFPS
                    }
                }
                return StreamRateParameters(
                    motionBitrateBitsPerSecond: currentMotionBitrateBps,
                    refinementBitrateBitsPerSecond: currentRefinementBitrateBps,
                    targetFramesPerSecond: currentTargetFPS
                )
            }
        }

        let preset = makePreset(motionBitrate: 8_000_000, refinementBitrate: 22_000_000, targetFramesPerSecond: 120)
        var controller = AdaptiveStreamRateController(initialParameters: preset)
        var legacy = LegacyRateControlState(
            currentMotionBitrateBps: preset.motionBitrateBitsPerSecond,
            currentRefinementBitrateBps: preset.refinementBitrateBitsPerSecond,
            currentTargetFPS: preset.targetFramesPerSecond
        )

        // 混合序列（基线始终 <= 30 ms）：覆盖 0 ms、3/30/50/85/90 ms、localDrops 0/2/4、receiverDrops 0/1/2
        let mixedSequence: [(receiverDrops: UInt32, localDrops: Int, rtt: Double)] = [
            (0, 0, 0.0),   // USB 首秒尚未测得 RTT（按健康处理，不入基线）
            (0, 0, 3.0),   // 建立 3 ms 基线
            (0, 0, 90.0),  // RTT 拥塞：120 -> 30
            (0, 0, 30.0),  // 健康 #1
            (0, 0, 50.0),  // 不变（不重置健康计数）
            (0, 0, 30.0),  // 健康 #2 -> 恢复一级（30 -> 120）
            (0, 4, 3.0),   // localDrops=4 拥塞：120 -> 30
            (2, 0, 3.0),   // receiverDrops=2 拥塞：30 -> 20
            (0, 0, 90.0),  // RTT 拥塞：20 -> 15
            (0, 4, 0.0),   // rtt=0 + localDrops=4 拥塞：15 -> 10
            (2, 4, 90.0),  // 持续拥塞继续降码率（10 fps 保底）
            (0, 0, 30.0),  // 健康 #1（不恢复）
            (1, 0, 3.0),   // receiverDrops=1 不变（不重置健康计数）
            (0, 0, 0.0),   // rtt=0 健康 #2 -> 恢复 10 -> 15
            (0, 2, 3.0),   // localDrops=2 不变（不重置健康计数）
            (0, 0, 30.0),  // 健康 #3 -> 恢复 15 -> 20
            (0, 0, 85.0),  // RTT=85.0 边界不变
            (0, 0, 30.0),  // 健康 #4 -> 恢复 20 -> 30
            (0, 0, 90.0),  // 中途拥塞：计数清零，30 -> 20
            (0, 0, 30.0),  // 健康 #1（刚清零，不恢复）
            (0, 0, 50.0),  // 不变
            (0, 0, 30.0),  // 健康 #2 -> 恢复 20 -> 30
            (0, 0, 30.0),  // 健康 #3 -> 恢复 30 -> 120
            (0, 0, 3.0),   // 继续恢复码率
            (0, 0, 3.0),   // 继续恢复码率
            (0, 0, 3.0),   // 继续恢复码率
            (0, 0, 3.0),   // 继续恢复码率
            (0, 0, 3.0),   // 达到预设上限
        ]

        for (index, sample) in mixedSequence.enumerated() {
            let decision = controller.evaluate(
                receiverStatistics: makeStats(
                    droppedFrameCount: sample.receiverDrops,
                    rttMilliseconds: sample.rtt
                ),
                localDroppedFrameCount: sample.localDrops,
                presetParameters: preset
            )
            let expected = legacy.step(
                receiverDrops: sample.receiverDrops,
                localDrops: sample.localDrops,
                rttMilliseconds: sample.rtt,
                presetBaseBps: preset.motionBitrateBitsPerSecond,
                presetPeakBps: preset.refinementBitrateBitsPerSecond,
                presetFPS: preset.targetFramesPerSecond
            )

            XCTAssertEqual(
                decision.targetParameters,
                expected,
                "第 \(index) 步 (receiverDrops=\(sample.receiverDrops), localDrops=\(sample.localDrops), rtt=\(sample.rtt)) 新旧逻辑输出的帧率或码率不一致"
            )
        }
    }
}
