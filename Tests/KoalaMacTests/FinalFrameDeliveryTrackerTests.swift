import XCTest
@testable import KoalaMacKit

final class FinalFrameDeliveryTrackerTests: XCTestCase {

    /// 清晰帧（250 ms）被丢后：100 ms 后第一次重发（非强制关键帧），再丢则 200 ms 后第二次重发（强制关键帧），再丢后停止重试。
    func testRefinementDropRetriesTwiceWithSecondForcedKeyframeThenStops() {
        var tracker = FinalFrameDeliveryTracker()

        tracker.noteNewSampleEnteredDrain()
        tracker.recordMotionFrameOutcome(.delivered)

        // 初次清晰帧：250 ms，非重发，不强制关键帧
        guard let initialPlan = tracker.pendingRefinement else {
            return XCTFail("应安排初次 250 ms 清晰帧")
        }
        XCTAssertEqual(initialPlan.kind, .initial)
        XCTAssertEqual(initialPlan.delay, 0.25, accuracy: 0.0001)
        XCTAssertFalse(initialPlan.isRetry)
        XCTAssertFalse(initialPlan.forceKeyframe)
        XCTAssertNil(tracker.pendingFullFrameRecovery)

        // 初次清晰帧被编码器丢掉 -> 100 ms 后第一次重发
        XCTAssertNotNil(tracker.beginScheduledRefinement(id: initialPlan.id))
        tracker.completeRefinement(.dropped)

        guard let firstRetry = tracker.pendingRefinement else {
            return XCTFail("初次清晰帧被丢后应安排 100 ms 第一次重发")
        }
        XCTAssertEqual(firstRetry.kind, .firstRetry)
        XCTAssertEqual(firstRetry.delay, 0.10, accuracy: 0.0001)
        XCTAssertTrue(firstRetry.isRetry)
        XCTAssertFalse(firstRetry.forceKeyframe)
        XCTAssertTrue(tracker.hasUnrecoveredLoss)

        // 第一次重发又被丢 -> 200 ms 后第二次重发，且强制关键帧
        XCTAssertNotNil(tracker.beginScheduledRefinement(id: firstRetry.id))
        tracker.completeRefinement(.dropped)

        guard let secondRetry = tracker.pendingRefinement else {
            return XCTFail("第一次重发被丢后应安排 200 ms 第二次强制关键帧重发")
        }
        XCTAssertEqual(secondRetry.kind, .secondRetry)
        XCTAssertEqual(secondRetry.delay, 0.20, accuracy: 0.0001)
        XCTAssertTrue(secondRetry.isRetry)
        XCTAssertTrue(secondRetry.forceKeyframe)

        // 第二次重发再被丢 -> 清晰帧重发停止，不能无限重试
        XCTAssertNotNil(tracker.beginScheduledRefinement(id: secondRetry.id))
        tracker.completeRefinement(.dropped)
        XCTAssertNil(tracker.pendingRefinement, "第二次清晰帧重发失败后必须停止清晰帧重试")
    }

    /// 清晰帧第一次重发送达后立即停止后续清晰帧重试。
    func testRefinementFirstRetryDeliveredStopsFurtherRefinementRetries() {
        var tracker = FinalFrameDeliveryTracker()

        tracker.noteNewSampleEnteredDrain()
        tracker.recordMotionFrameOutcome(.delivered)

        guard let initialPlan = tracker.pendingRefinement else {
            return XCTFail("缺少初次清晰帧计划")
        }
        _ = tracker.beginScheduledRefinement(id: initialPlan.id)
        tracker.completeRefinement(.dropped)

        guard let firstRetry = tracker.pendingRefinement else {
            return XCTFail("缺少第一次清晰帧重发计划")
        }
        _ = tracker.beginScheduledRefinement(id: firstRetry.id)
        tracker.completeRefinement(.delivered)

        XCTAssertNil(tracker.pendingRefinement, "清晰帧重发送达后不应再安排第二次清晰帧重发")
    }

    /// 在清晰帧重发或完整画面补发重发执行之前来了新采集样本时，旧的重发与补发计划均被取消，以新样本为准。
    func testNewSampleCancelsPendingRefinementRetryAndFullFrameRecoveryPlans() {
        var tracker = FinalFrameDeliveryTracker()

        tracker.noteNewSampleEnteredDrain()
        tracker.recordMotionFrameOutcome(.delivered)

        // 初次清晰帧被丢，产生待执行的 100 ms 清晰帧重发与 1.0 s 完整画面补发计划
        guard let initialRefinement = tracker.pendingRefinement else {
            return XCTFail("缺少初次清晰帧计划")
        }
        _ = tracker.beginScheduledRefinement(id: initialRefinement.id)
        tracker.completeRefinement(.dropped)

        guard let staleRefinementRetry = tracker.pendingRefinement,
              let staleFullFramePlan = tracker.pendingFullFrameRecovery else {
            return XCTFail("应存在待执行的清晰帧重发与完整画面补发计划")
        }
        XCTAssertTrue(staleRefinementRetry.isRetry)

        // 在重发触发前，新采集样本进入 drain
        tracker.noteNewSampleEnteredDrain()
        tracker.recordMotionFrameOutcome(.delivered)

        // 旧的重发计划 ID 与旧补发计划 ID 均已失效
        XCTAssertNil(tracker.beginScheduledRefinement(id: staleRefinementRetry.id))
        XCTAssertNil(tracker.beginScheduledFullFrameRecovery(id: staleFullFramePlan.id))

        // 当前计划以新样本为准：回到 250 ms 初次清晰帧（非重发），以及从新样本重新起算的 1.0 s 补发
        guard let freshRefinement = tracker.pendingRefinement,
              let freshFullFrame = tracker.pendingFullFrameRecovery else {
            return XCTFail("新样本应重新建立当前计划")
        }
        XCTAssertNotEqual(freshRefinement.id, staleRefinementRetry.id)
        XCTAssertEqual(freshRefinement.kind, .initial)
        XCTAssertFalse(freshRefinement.isRetry)
        XCTAssertEqual(freshRefinement.delay, 0.25, accuracy: 0.0001)

        XCTAssertNotEqual(freshFullFrame.id, staleFullFramePlan.id)
        XCTAssertEqual(freshFullFrame.kind, .initial)
        XCTAssertEqual(freshFullFrame.delay, 1.0, accuracy: 0.0001)

        // 再验证：在 300 ms 补发重发等待期间来了新样本，300 ms 重发计划同样被取消
        _ = tracker.beginScheduledFullFrameRecovery(id: freshFullFrame.id)
        tracker.completeFullFrameRecovery(.dropped)
        guard let staleRecoveryRetry = tracker.pendingFullFrameRecovery else {
            return XCTFail("初次补发被丢后应存在 300 ms 重发计划")
        }
        XCTAssertEqual(staleRecoveryRetry.kind, .retryAfterDrop)

        tracker.noteNewSampleEnteredDrain()
        XCTAssertNil(tracker.beginScheduledFullFrameRecovery(id: staleRecoveryRetry.id))
        XCTAssertEqual(tracker.pendingFullFrameRecovery?.kind, .initial)
        XCTAssertEqual(tracker.pendingFullFrameRecovery?.delay ?? 0, 1.0, accuracy: 0.0001)
    }

    /// 一轮变化中发生过丢失（backlog skip、动态帧丢弃或清晰帧丢弃）时，静止 1 秒补发一次完整画面，
    /// 补发成功后清掉丢失标记，且同一个静止期最多补发一次。
    func testBurstWithLossRecoversFullFrameOnceAfterOneSecondAndClearsLossFlag() {
        var tracker = FinalFrameDeliveryTracker()

        // 第 1 帧发生 backlog skip；第 2 帧正常送达；250 ms 清晰帧也正常送达
        tracker.noteNewSampleEnteredDrain()
        tracker.noteBacklogSkip()
        XCTAssertTrue(tracker.hasUnrecoveredLoss)

        tracker.noteNewSampleEnteredDrain()
        tracker.recordMotionFrameOutcome(.delivered)
        XCTAssertTrue(tracker.hasUnrecoveredLoss, "同一轮 burst 中后续样本送达不能抹掉此前的丢失标记")

        if let refinement = tracker.pendingRefinement {
            _ = tracker.beginScheduledRefinement(id: refinement.id)
            tracker.completeRefinement(.delivered)
        }

        // 画面静止 1 秒后应触发一次强制关键帧完整画面补发
        guard let fullFramePlan = tracker.pendingFullFrameRecovery else {
            return XCTFail("本轮发生过 backlog skip，静止 1 秒后应补发完整画面")
        }
        XCTAssertEqual(fullFramePlan.kind, .initial)
        XCTAssertEqual(fullFramePlan.delay, 1.0, accuracy: 0.0001)
        XCTAssertTrue(fullFramePlan.forceKeyframe)
        XCTAssertFalse(fullFramePlan.isRetry)

        XCTAssertNotNil(tracker.beginScheduledFullFrameRecovery(id: fullFramePlan.id))
        tracker.completeFullFrameRecovery(.delivered)

        // 补发成功后清掉丢失标记，无后续补发计划
        XCTAssertFalse(tracker.hasUnrecoveredLoss)
        XCTAssertNil(tracker.pendingFullFrameRecovery)

        // 同一个静止期内（无新采集样本），即使切画质触发的清晰帧被丢，也不会在同一个静止期补发第二次完整画面
        tracker.scheduleQualityPresetRefinement()
        if let presetRefinement = tracker.pendingRefinement {
            _ = tracker.beginScheduledRefinement(id: presetRefinement.id)
            tracker.completeRefinement(.dropped)
        }
        XCTAssertNil(tracker.pendingFullFrameRecovery, "同一个静止期最多只能补发一次完整画面")

        // 验证动态帧被编码器丢弃（即使随后的立即重发送达）同样会触发静止 1 秒补发
        var motionDropTracker = FinalFrameDeliveryTracker()
        motionDropTracker.noteNewSampleEnteredDrain()
        motionDropTracker.recordMotionFrameOutcome(.dropped)
        motionDropTracker.recordMotionFrameOutcome(.delivered)
        XCTAssertTrue(motionDropTracker.hasUnrecoveredLoss)
        XCTAssertEqual(motionDropTracker.pendingFullFrameRecovery?.delay ?? 0, 1.0, accuracy: 0.0001)
    }

    /// 一轮变化中没有任何丢失（无 backlog skip、动态帧与清晰帧均正常送达）时，不安排完整画面补发。
    func testBurstWithoutAnyLossDoesNotScheduleFullFrameRecovery() {
        var tracker = FinalFrameDeliveryTracker()

        for _ in 0..<5 {
            tracker.noteNewSampleEnteredDrain()
            tracker.recordMotionFrameOutcome(.delivered)
            XCTAssertFalse(tracker.hasUnrecoveredLoss)
            XCTAssertNil(tracker.pendingFullFrameRecovery)
        }

        guard let refinement = tracker.pendingRefinement else {
            return XCTFail("最后一个样本后应有 250 ms 清晰帧计划")
        }
        XCTAssertNotNil(tracker.beginScheduledRefinement(id: refinement.id))
        tracker.completeRefinement(.delivered)

        XCTAssertFalse(tracker.hasUnrecoveredLoss)
        XCTAssertNil(tracker.pendingRefinement)
        XCTAssertNil(tracker.pendingFullFrameRecovery, "无任何丢失时不得补发完整画面")
    }

    /// 静止 1 秒补发完整画面被丢时，300 ms 后重发一次，若仍被丢则放弃，不再继续重试。
    func testFullFrameRecoveryDropRetriesOnceAfter300msThenGivesUp() {
        var tracker = FinalFrameDeliveryTracker()

        tracker.noteNewSampleEnteredDrain()
        tracker.recordMotionFrameOutcome(.dropped)

        guard let initialRecovery = tracker.pendingFullFrameRecovery else {
            return XCTFail("动态帧被丢后应安排 1.0 s 完整画面补发")
        }
        XCTAssertEqual(initialRecovery.kind, .initial)
        XCTAssertEqual(initialRecovery.delay, 1.0, accuracy: 0.0001)
        XCTAssertTrue(initialRecovery.forceKeyframe)

        // 初次补发被编码器丢掉 -> 300 ms 后重发一次
        XCTAssertNotNil(tracker.beginScheduledFullFrameRecovery(id: initialRecovery.id))
        tracker.completeFullFrameRecovery(.dropped)
        XCTAssertTrue(tracker.hasUnrecoveredLoss, "初次补发失败尚未成功前丢失标记仍存在")

        guard let retryRecovery = tracker.pendingFullFrameRecovery else {
            return XCTFail("初次补发被丢后应安排 300 ms 重发")
        }
        XCTAssertEqual(retryRecovery.kind, .retryAfterDrop)
        XCTAssertEqual(retryRecovery.delay, 0.30, accuracy: 0.0001)
        XCTAssertTrue(retryRecovery.isRetry)
        XCTAssertTrue(retryRecovery.forceKeyframe)

        // 300 ms 重发再次被丢 -> 放弃，不再安排任何补发
        XCTAssertNotNil(tracker.beginScheduledFullFrameRecovery(id: retryRecovery.id))
        tracker.completeFullFrameRecovery(.dropped)

        XCTAssertNil(tracker.pendingFullFrameRecovery, "补发重发一次仍失败后必须放弃")
        XCTAssertFalse(tracker.hasUnrecoveredLoss)
    }

    /// 停止采集或重置后，所有未执行计划与丢失状态均被清空。
    func testResetClearsAllPendingSchedulesAndLossFlags() {
        var tracker = FinalFrameDeliveryTracker()

        tracker.noteNewSampleEnteredDrain()
        tracker.noteBacklogSkip()

        guard let refinement = tracker.pendingRefinement,
              let fullFrame = tracker.pendingFullFrameRecovery else {
            return XCTFail("应存在待执行的清晰帧与补发计划")
        }
        _ = tracker.beginScheduledRefinement(id: refinement.id)
        tracker.completeRefinement(.dropped)
        guard let refinementRetry = tracker.pendingRefinement else {
            return XCTFail("应存在清晰帧重发计划")
        }

        tracker.reset()

        XCTAssertFalse(tracker.hasUnrecoveredLoss)
        XCTAssertNil(tracker.pendingRefinement)
        XCTAssertNil(tracker.pendingFullFrameRecovery)
        XCTAssertNil(tracker.beginScheduledRefinement(id: refinementRetry.id))
        XCTAssertNil(tracker.beginScheduledFullFrameRecovery(id: fullFrame.id))

        // 重置后新的一轮无丢失变化不会受旧状态影响
        tracker.noteNewSampleEnteredDrain()
        tracker.recordMotionFrameOutcome(.delivered)
        XCTAssertFalse(tracker.hasUnrecoveredLoss)
        XCTAssertNil(tracker.pendingFullFrameRecovery)
    }
}
