import CoreGraphics
import Foundation
import KoalaShared
import XCTest
@testable import KoalaMacKit

private final class FakeVirtualDisplayInstance: VirtualDisplayInstance {
    let displayID: CGDirectDisplayID
    private let onInvalidate: (CGDirectDisplayID) -> Void
    private(set) var isInvalidated = false

    init(displayID: CGDirectDisplayID, onInvalidate: @escaping (CGDirectDisplayID) -> Void) {
        self.displayID = displayID
        self.onInvalidate = onInvalidate
    }

    func invalidate() {
        guard !isInvalidated else { return }
        isInvalidated = true
        onInvalidate(displayID)
    }
}

private final class FakeDisplayEnvironment: VirtualDisplayDriving, DisplayArrangementControlling, @unchecked Sendable {
    enum RecordedTransactionCall: Equatable {
        case begin
        case configureOrigin(displayID: CGDirectDisplayID, x: Int32, y: Int32)
        case complete(optionRawValue: UInt32)
        case cancel
    }

    private let lock = NSLock()

    var runtimeSupported = true
    var nextVirtualDisplayID: CGDirectDisplayID = 900
    var failInPlaceModeSwitch = false

    /// 当前在线显示器列表（按顺序维护）。
    var displays: [DisplayArrangementSnapshotItem] = []
    private var modesByDisplayID: [CGDirectDisplayID: VirtualDisplayModeSnapshot] = [:]

    /// 模拟创建虚拟显示器或切换模式时 macOS 自动打乱显示器位置的钩子。
    var onVirtualDisplayActivated: ((_ virtualDisplayID: CGDirectDisplayID, _ spec: ComputedVirtualDisplaySpec, _ displays: inout [DisplayArrangementSnapshotItem]) -> Void)?

    /// 模拟销毁虚拟显示器时 macOS 改变实体屏位置的钩子。
    var onVirtualDisplayInvalidated: ((_ invalidatedDisplayID: CGDirectDisplayID, _ displays: inout [DisplayArrangementSnapshotItem]) -> Void)?

    /// 事务错误注入。
    var beginError: CGError = .success
    var configureOriginErrorsByStepIndex: [Int: CGError] = [:]
    var completeError: CGError = .success

    /// 若 > 0，则 complete 成功后前 N 次快照查询仍返回提交前的旧位置，第 N+1 次起才反映提交后的新位置。
    var deferredSettleReadsRemaining = 0
    private var preCommitDisplaysForDeferredSettle: [DisplayArrangementSnapshotItem]?

    private var nextTokenID: UInt64 = 1
    private var activeTokenID: UInt64?
    private var stagedMoves: [DisplayOriginAdjustment] = []

    private(set) var recordedCalls: [RecordedTransactionCall] = []
    private(set) var transactionThreadIsMainRecords: [Bool] = []
    private(set) var createdParametersHistory: [VirtualDisplayCreationParameters] = []

    init(initialDisplays: [DisplayArrangementSnapshotItem]) {
        self.displays = initialDisplays
    }

    func resetRecordedTransactionCalls() {
        lock.lock()
        defer { lock.unlock() }
        recordedCalls.removeAll()
        transactionThreadIsMainRecords.removeAll()
    }

    func snapshotRecordedCalls() -> [RecordedTransactionCall] {
        lock.lock()
        defer { lock.unlock() }
        return recordedCalls
    }

    func snapshotTransactionThreadRecords() -> [Bool] {
        lock.lock()
        defer { lock.unlock() }
        return transactionThreadIsMainRecords
    }

    func currentOrigin(of displayID: CGDirectDisplayID) -> DisplayOriginPoint? {
        lock.lock()
        defer { lock.unlock() }
        return displays.first(where: { $0.displayID == displayID })?.originPoint
    }

    func mutateDisplays(_ body: (inout [DisplayArrangementSnapshotItem]) -> Void) {
        lock.lock()
        defer { lock.unlock() }
        body(&displays)
    }

    // MARK: - VirtualDisplayDriving

    func isRuntimeSupported() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return runtimeSupported
    }

    func createDisplay(_ parameters: VirtualDisplayCreationParameters) -> (any VirtualDisplayInstance)? {
        lock.lock()
        let assignedID = nextVirtualDisplayID
        nextVirtualDisplayID += 1
        createdParametersHistory.append(parameters)
        displays.append(
            DisplayArrangementSnapshotItem(
                displayID: assignedID,
                bounds: CGRect(x: 0, y: 0, width: 526, height: 1056),
                isKoalaVirtualDisplay: parameters.vendorID == VirtualDisplayManager.koalaVirtualDisplayVendorID,
                isMirrorSubordinate: false
            )
        )
        lock.unlock()

        return FakeVirtualDisplayInstance(displayID: assignedID) { [weak self] id in
            guard let self else { return }
            self.lock.lock()
            self.displays.removeAll { $0.displayID == id }
            self.modesByDisplayID.removeValue(forKey: id)
            let hook = self.onVirtualDisplayInvalidated
            if let hook {
                hook(id, &self.displays)
            }
            self.lock.unlock()
        }
    }

    func activateModesOnMainThread(on instance: any VirtualDisplayInstance, spec: ComputedVirtualDisplaySpec) -> Bool {
        activateMode(on: instance, spec: spec)
    }

    func activateModesFromBackground(on instance: any VirtualDisplayInstance, spec: ComputedVirtualDisplaySpec) -> Bool {
        activateMode(on: instance, spec: spec)
    }

    private func activateMode(on instance: any VirtualDisplayInstance, spec: ComputedVirtualDisplaySpec) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if modesByDisplayID[instance.displayID] != nil && failInPlaceModeSwitch {
            return false
        }
        modesByDisplayID[instance.displayID] = VirtualDisplayModeSnapshot(
            width: Int(spec.logicalWidth),
            height: Int(spec.logicalHeight),
            pixelWidth: Int(spec.pixelWidth),
            pixelHeight: Int(spec.pixelHeight),
            refreshRate: spec.refreshRate
        )
        if let idx = displays.firstIndex(where: { $0.displayID == instance.displayID }) {
            let oldOrigin = displays[idx].bounds.origin
            displays[idx].bounds = CGRect(
                origin: oldOrigin,
                size: CGSize(width: Double(spec.logicalWidth), height: Double(spec.logicalHeight))
            )
        }
        onVirtualDisplayActivated?(instance.displayID, spec, &displays)
        return true
    }

    func currentDisplayMode(displayID: CGDirectDisplayID) -> VirtualDisplayModeSnapshot? {
        lock.lock()
        defer { lock.unlock() }
        return modesByDisplayID[displayID]
    }

    // MARK: - DisplayArrangementControlling

    func activeDisplaysSnapshot(excluding excludedDisplayID: CGDirectDisplayID) -> [DisplayArrangementSnapshotItem] {
        lock.lock()
        defer { lock.unlock() }
        let source: [DisplayArrangementSnapshotItem]
        if deferredSettleReadsRemaining > 0, let preCommit = preCommitDisplaysForDeferredSettle {
            deferredSettleReadsRemaining -= 1
            source = preCommit
        } else {
            preCommitDisplaysForDeferredSettle = nil
            source = displays
        }
        return source.filter { item in
            excludedDisplayID == kCGNullDirectDisplay || item.displayID != excludedDisplayID
        }
    }

    func displayBounds(of displayID: CGDirectDisplayID) -> CGRect {
        lock.lock()
        defer { lock.unlock() }
        return displays.first(where: { $0.displayID == displayID })?.bounds ?? .zero
    }

    func beginConfiguration() -> DisplayConfigurationBeginResult {
        lock.lock()
        defer { lock.unlock() }
        transactionThreadIsMainRecords.append(Thread.isMainThread)
        recordedCalls.append(.begin)
        guard beginError == .success else {
            return .failure(beginError)
        }
        let tokenID = nextTokenID
        nextTokenID += 1
        activeTokenID = tokenID
        stagedMoves = []
        return .success(DisplayConfigurationToken(fakeID: tokenID))
    }

    func configureDisplayOrigin(
        _ token: DisplayConfigurationToken,
        displayID: CGDirectDisplayID,
        x: Int32,
        y: Int32
    ) -> CGError {
        lock.lock()
        defer { lock.unlock() }
        transactionThreadIsMainRecords.append(Thread.isMainThread)
        let stepIndex = stagedMoves.count
        recordedCalls.append(.configureOrigin(displayID: displayID, x: x, y: y))
        guard activeTokenID == token.fakeID else {
            return .illegalArgument
        }
        if let injectedError = configureOriginErrorsByStepIndex[stepIndex], injectedError != .success {
            return injectedError
        }
        stagedMoves.append(DisplayOriginAdjustment(displayID: displayID, origin: DisplayOriginPoint(x: x, y: y)))
        return .success
    }

    func completeConfiguration(
        _ token: DisplayConfigurationToken,
        option: CGConfigureOption
    ) -> CGError {
        lock.lock()
        defer { lock.unlock() }
        transactionThreadIsMainRecords.append(Thread.isMainThread)
        recordedCalls.append(.complete(optionRawValue: option.rawValue))
        guard activeTokenID == token.fakeID else {
            return .illegalArgument
        }
        activeTokenID = nil
        guard completeError == .success else {
            stagedMoves.removeAll()
            return completeError
        }
        if deferredSettleReadsRemaining > 0 {
            preCommitDisplaysForDeferredSettle = displays
        }
        for move in stagedMoves {
            if let idx = displays.firstIndex(where: { $0.displayID == move.displayID }) {
                displays[idx].bounds.origin = move.origin.cgPoint
            }
        }
        stagedMoves.removeAll()
        return .success
    }

    @discardableResult
    func cancelConfiguration(_ token: DisplayConfigurationToken) -> CGError {
        lock.lock()
        defer { lock.unlock() }
        transactionThreadIsMainRecords.append(Thread.isMainThread)
        recordedCalls.append(.cancel)
        guard activeTokenID == token.fakeID else {
            return .illegalArgument
        }
        activeTokenID = nil
        stagedMoves.removeAll()
        return .success
    }
}

private final class FakePostDestroyScheduler: @unchecked Sendable {
    struct ScheduledItem {
        let delay: TimeInterval
        let work: () -> Void
    }

    private let lock = NSLock()
    private(set) var items: [ScheduledItem] = []

    func schedule(delay: TimeInterval, work: @escaping () -> Void) {
        lock.lock()
        items.append(ScheduledItem(delay: delay, work: work))
        lock.unlock()
    }

    func drainAllOnMainThread() {
        lock.lock()
        let pending = items
        items.removeAll()
        lock.unlock()
        for item in pending {
            if Thread.isMainThread {
                item.work()
            } else {
                DispatchQueue.main.sync(execute: item.work)
            }
        }
    }
}

final class VirtualDisplayPlacementTests: XCTestCase {
    // 用户的真实三屏布局：
    // 1. 内置屏主屏 (0, 0, 1728, 1117)
    // 2. 外接横屏在内置屏上方 (0, -1080, 1920, 1080)
    // 3. 外接竖屏在左侧 (-1080, -998, 1080, 1920)
    private func makeUserThreeDisplaySnapshot() -> [DisplayArrangementSnapshotItem] {
        [
            DisplayArrangementSnapshotItem(
                displayID: 1,
                bounds: CGRect(x: 0, y: 0, width: 1728, height: 1117)
            ),
            DisplayArrangementSnapshotItem(
                displayID: 2,
                bounds: CGRect(x: 0, y: -1080, width: 1920, height: 1080)
            ),
            DisplayArrangementSnapshotItem(
                displayID: 3,
                bounds: CGRect(x: -1080, y: -998, width: 1080, height: 1920)
            )
        ]
    }

    /// 对应 526x1056 逻辑尺寸的视口（440x883.34 @2x 大字档 -> 526x1056 pt）。
    private func makePortrait526x1056Viewport() -> ViewportConfigurationPayload {
        ViewportConfigurationPayload(
            availableWidthPoints: 526,
            availableHeightPoints: 1056,
            screenScale: 2.0,
            orientation: .portrait,
            displaySizeTier: .largeText,
            preferredRefreshRate: 60.0
        )
    }

    // MARK: - 1. 规划函数测试

    func testDefaultVirtualDisplayNameIsKoala() {
        XCTAssertEqual(VirtualDisplayManager.defaultDisplayName, "Koala")
    }

    func testTargetOriginPlacesVirtualDisplayOutsideUserThreeDisplayLayoutWithoutIntersection() {
        let snapshot = makeUserThreeDisplaySnapshot()
        let virtualSize = CGSize(width: 526, height: 1056)

        let origin = VirtualDisplayPlacementPlanner.targetOrigin(
            forVirtualDisplaySize: virtualSize,
            among: snapshot
        )
        XCTAssertEqual(origin, DisplayOriginPoint(x: 1920, y: -1080))

        let virtualBounds = CGRect(origin: origin.cgPoint, size: virtualSize)
        for physical in snapshot {
            XCTAssertFalse(
                virtualBounds.intersects(physical.bounds),
                "虚拟屏矩形 \(virtualBounds) 不应与实体屏 \(physical.displayID) (\(physical.bounds)) 相交"
            )
        }
    }

    func testTargetOriginForSingleDisplayPlacesAtRightTopEdge() {
        let single = [
            DisplayArrangementSnapshotItem(
                displayID: 1,
                bounds: CGRect(x: 0, y: 0, width: 1728, height: 1117)
            )
        ]
        let virtualSize = CGSize(width: 526, height: 1068)
        let origin = VirtualDisplayPlacementPlanner.targetOrigin(
            forVirtualDisplaySize: virtualSize,
            among: single
        )
        XCTAssertEqual(origin, DisplayOriginPoint(x: 1728, y: 0))
        let virtualBounds = CGRect(origin: origin.cgPoint, size: virtualSize)
        XCTAssertFalse(virtualBounds.intersects(single[0].bounds))
    }

    func testTargetOriginWhenVirtualDisplayIsTallerThanRightmostDisplayStillDoesNotIntersectAnyDisplay() {
        let snapshot = makeUserThreeDisplaySnapshot()
        // 虚拟屏高 1390，超过最右侧外接横屏高度 1080，向下延伸到 y = 310（与内置屏 y 区间重叠，但 x = 1920 > 1728）
        let tallVirtualSize = CGSize(width: 684, height: 1390)

        let origin = VirtualDisplayPlacementPlanner.targetOrigin(
            forVirtualDisplaySize: tallVirtualSize,
            among: snapshot
        )
        XCTAssertEqual(origin, DisplayOriginPoint(x: 1920, y: -1080))

        let virtualBounds = CGRect(origin: origin.cgPoint, size: tallVirtualSize)
        for physical in snapshot {
            XCTAssertFalse(virtualBounds.intersects(physical.bounds))
        }
    }

    func testTargetOriginTieBreaksTiedRightmostDisplaysBySmallestMinY() {
        // 两块屏的 maxX 都是 1920：故意把 minY 较大的 (minY = 0) 放前面，minY 较小的 (minY = -1080) 放后面
        let snapshot = [
            DisplayArrangementSnapshotItem(
                displayID: 10,
                bounds: CGRect(x: 192, y: 0, width: 1728, height: 1117)
            ),
            DisplayArrangementSnapshotItem(
                displayID: 11,
                bounds: CGRect(x: 0, y: -1080, width: 1920, height: 1080)
            )
        ]
        let virtualSize = CGSize(width: 526, height: 1056)

        let origin = VirtualDisplayPlacementPlanner.targetOrigin(
            forVirtualDisplaySize: virtualSize,
            among: snapshot
        )
        XCTAssertEqual(origin, DisplayOriginPoint(x: 1920, y: -1080))

        let virtualBounds = CGRect(origin: origin.cgPoint, size: virtualSize)
        for item in snapshot {
            XCTAssertFalse(virtualBounds.intersects(item.bounds))
        }
    }

    func testTargetOriginIgnoresMirrorSubordinateDisplays() {
        let snapshot = [
            DisplayArrangementSnapshotItem(
                displayID: 1,
                bounds: CGRect(x: 0, y: 0, width: 1728, height: 1117),
                isKoalaVirtualDisplay: false,
                isMirrorSubordinate: false
            ),
            // 镜像从属屏虽然 maxX=3000 更大、minY=-1200 更小，但必须被忽略
            DisplayArrangementSnapshotItem(
                displayID: 2,
                bounds: CGRect(x: 440, y: -1200, width: 2560, height: 1440),
                isKoalaVirtualDisplay: false,
                isMirrorSubordinate: true
            )
        ]
        let origin = VirtualDisplayPlacementPlanner.targetOrigin(
            forVirtualDisplaySize: CGSize(width: 526, height: 1056),
            among: snapshot
        )
        XCTAssertEqual(origin, DisplayOriginPoint(x: 1728, y: 0))
    }

    // MARK: - 2. 还原计划测试

    func testPlacementPlanRestoresOnlyMovedOnlineNonKoalaNonMirrorDisplaysAndIncludesVirtualTarget() {
        var preSnapshot = makeUserThreeDisplaySnapshot()
        // 额外加入：
        // - #4 稍后被拔掉离线的外接屏（原本在最左侧，maxX = -1080，不影响最右 maxX = 1920）
        // - #5 同机另一个 serve 实例创建的 0x5053 虚拟屏（位置变了也不还原）
        // - #6 镜像从属屏（位置变了也不还原）
        preSnapshot.append(
            DisplayArrangementSnapshotItem(
                displayID: 4,
                bounds: CGRect(x: -2160, y: -998, width: 1080, height: 1920)
            )
        )
        preSnapshot.append(
            DisplayArrangementSnapshotItem(
                displayID: 5,
                bounds: CGRect(x: -526, y: -1500, width: 526, height: 1056),
                isKoalaVirtualDisplay: true,
                isMirrorSubordinate: false
            )
        )
        preSnapshot.append(
            DisplayArrangementSnapshotItem(
                displayID: 6,
                bounds: CGRect(x: 0, y: 0, width: 1728, height: 1117),
                isKoalaVirtualDisplay: false,
                isMirrorSubordinate: true
            )
        )

        // macOS 插入本实例虚拟屏 (#99) 到 (-526, 0) 之后：
        // - #1 内置屏未动 (0, 0)
        // - #2 上方横屏未动 (0, -1080)
        // - #3 左侧竖屏被推到 (-1606, -998) —— 唯一应当还原的实体屏
        // - #4 已离线（不在 currentDisplays 中）
        // - #5 另一个 0x5053 虚拟屏位置变到 (-1052, -1500) —— 不应还原
        // - #6 镜像从属屏位置变到 (-526, 0) —— 不应还原
        let currentDisplays: [DisplayArrangementSnapshotItem] = [
            DisplayArrangementSnapshotItem(
                displayID: 1,
                bounds: CGRect(x: 0, y: 0, width: 1728, height: 1117)
            ),
            DisplayArrangementSnapshotItem(
                displayID: 2,
                bounds: CGRect(x: 0, y: -1080, width: 1920, height: 1080)
            ),
            DisplayArrangementSnapshotItem(
                displayID: 3,
                bounds: CGRect(x: -1606, y: -998, width: 1080, height: 1920)
            ),
            DisplayArrangementSnapshotItem(
                displayID: 5,
                bounds: CGRect(x: -1052, y: -1500, width: 526, height: 1056),
                isKoalaVirtualDisplay: true,
                isMirrorSubordinate: false
            ),
            DisplayArrangementSnapshotItem(
                displayID: 6,
                bounds: CGRect(x: -526, y: 0, width: 1728, height: 1117),
                isKoalaVirtualDisplay: false,
                isMirrorSubordinate: true
            ),
            DisplayArrangementSnapshotItem(
                displayID: 99,
                bounds: CGRect(x: -526, y: 0, width: 526, height: 1056),
                isKoalaVirtualDisplay: true,
                isMirrorSubordinate: false
            )
        ]

        let plan = VirtualDisplayPlacementPlanner.makePlacementPlan(
            preSnapshot: preSnapshot,
            currentDisplays: currentDisplays,
            virtualDisplayID: 99,
            virtualDisplaySize: CGSize(width: 526, height: 1056)
        )

        XCTAssertEqual(plan.virtualDisplayID, 99)
        XCTAssertEqual(plan.virtualDisplayOrigin, DisplayOriginPoint(x: 1920, y: -1080))
        XCTAssertEqual(
            plan.entityRestorations,
            [DisplayOriginAdjustment(displayID: 3, origin: DisplayOriginPoint(x: -1080, y: -998))]
        )
    }

    // MARK: - 3. 配置事务流程测试（成功顺序、等待生效、失败取消且不抛错）

    func testConfigureOnMainThreadRunsForSessionTransactionWaitsForSettleAndUpdatesBounds() throws {
        let env = FakeDisplayEnvironment(initialDisplays: makeUserThreeDisplaySnapshot())
        env.deferredSettleReadsRemaining = 2
        env.onVirtualDisplayActivated = { virtualID, spec, displays in
            // 模拟 macOS 把新建的虚拟屏插到 (-526, 0)，并把左侧竖屏 (#3) 往左推 526pt 到 (-1606, -998)
            if let vIdx = displays.firstIndex(where: { $0.displayID == virtualID }) {
                displays[vIdx].bounds = CGRect(
                    x: -Double(spec.logicalWidth),
                    y: 0,
                    width: Double(spec.logicalWidth),
                    height: Double(spec.logicalHeight)
                )
            }
            if let leftIdx = displays.firstIndex(where: { $0.displayID == 3 }) {
                displays[leftIdx].bounds.origin = CGPoint(x: -1606, y: -998)
            }
        }

        var mainPollSteps = 0
        var logs: [String] = []
        let hooks = VirtualDisplayTimingHooks(
            now: { Date() },
            waitAfterDestroyOnMainThread: {},
            waitAfterDestroyOnBackgroundThread: {},
            waitAfterFailedActivationOnMainThread: {},
            placementPollStepOnMainThread: { mainPollSteps += 1 },
            placementPollStepOnBackgroundThread: { XCTFail("主线程路径不应走后台等待钩子") },
            scheduleOnMainAfter: { _, _ in }
        )

        let manager = VirtualDisplayManager(
            displayDriver: env,
            arrangementController: env,
            timingHooks: hooks,
            logHandler: { logs.append($0) }
        )

        let runConfigure = {
            try manager.configure(
                for: self.makePortrait526x1056Viewport(),
                activeCodec: .hevc,
                displayName: VirtualDisplayManager.defaultDisplayName
            )
        }
        let payload: DisplayConfigurationPayload
        if Thread.isMainThread {
            payload = try runConfigure()
        } else {
            payload = try DispatchQueue.main.sync(execute: runConfigure)
        }

        XCTAssertEqual(payload.displayIdentifier, 900)
        XCTAssertEqual(payload.logicalWidth, 526)
        XCTAssertEqual(payload.logicalHeight, 1056)
        XCTAssertEqual(
            env.snapshotRecordedCalls(),
            [
                .begin,
                .configureOrigin(displayID: 900, x: 1920, y: -1080),
                .configureOrigin(displayID: 3, x: -1080, y: -998),
                .complete(optionRawValue: CGConfigureOption.forSession.rawValue)
            ]
        )
        XCTAssertGreaterThanOrEqual(mainPollSteps, 1)
        XCTAssertEqual(manager.currentBounds(), CGRect(x: 1920, y: -1080, width: 526, height: 1056))
        XCTAssertEqual(env.currentOrigin(of: 3), DisplayOriginPoint(x: -1080, y: -998))
        XCTAssertEqual(
            logs,
            ["[Display] 虚拟显示器放在全部显示器右侧 origin=(1920,-1080)，还原了 1 块被移动的实体屏"]
        )
    }

    func testConfigureFromBackgroundThreadCommitsTransactionOnMainThreadAndPollsOnBackgroundThread() throws {
        let env = FakeDisplayEnvironment(initialDisplays: makeUserThreeDisplaySnapshot())
        env.deferredSettleReadsRemaining = 2
        env.onVirtualDisplayActivated = { virtualID, spec, displays in
            if let vIdx = displays.firstIndex(where: { $0.displayID == virtualID }) {
                displays[vIdx].bounds = CGRect(
                    x: -Double(spec.logicalWidth),
                    y: 0,
                    width: Double(spec.logicalWidth),
                    height: Double(spec.logicalHeight)
                )
            }
            if let leftIdx = displays.firstIndex(where: { $0.displayID == 3 }) {
                displays[leftIdx].bounds.origin = CGPoint(x: -1606, y: -998)
            }
        }

        let lock = NSLock()
        var backgroundPollThreadIsMainRecords: [Bool] = []
        var logs: [String] = []
        let hooks = VirtualDisplayTimingHooks(
            now: { Date() },
            waitAfterDestroyOnMainThread: {},
            waitAfterDestroyOnBackgroundThread: {},
            waitAfterFailedActivationOnMainThread: {},
            placementPollStepOnMainThread: { XCTFail("后台路径不应在主线程上阻塞轮询") },
            placementPollStepOnBackgroundThread: {
                lock.lock()
                backgroundPollThreadIsMainRecords.append(Thread.isMainThread)
                lock.unlock()
            },
            scheduleOnMainAfter: { _, _ in }
        )

        let manager = VirtualDisplayManager(
            displayDriver: env,
            arrangementController: env,
            timingHooks: hooks,
            logHandler: { message in
                lock.lock()
                logs.append(message)
                lock.unlock()
            }
        )

        let finished = expectation(description: "background configure finished")
        var capturedResult: Result<DisplayConfigurationPayload, Error>?
        DispatchQueue.global(qos: .userInitiated).async {
            capturedResult = Result {
                try manager.configure(
                    for: self.makePortrait526x1056Viewport(),
                    activeCodec: .hevc
                )
            }
            finished.fulfill()
        }
        wait(for: [finished], timeout: 5.0)

        let payload = try XCTUnwrap(capturedResult).get()
        XCTAssertEqual(payload.displayIdentifier, 900)
        XCTAssertEqual(
            env.snapshotRecordedCalls(),
            [
                .begin,
                .configureOrigin(displayID: 900, x: 1920, y: -1080),
                .configureOrigin(displayID: 3, x: -1080, y: -998),
                .complete(optionRawValue: CGConfigureOption.forSession.rawValue)
            ]
        )
        // 配置事务必须在主线程执行
        XCTAssertTrue(env.snapshotTransactionThreadRecords().allSatisfy { $0 == true })
        // 等待生效轮询必须在后台线程执行，不能阻塞主线程
        XCTAssertFalse(backgroundPollThreadIsMainRecords.isEmpty)
        XCTAssertTrue(backgroundPollThreadIsMainRecords.allSatisfy { $0 == false })
        XCTAssertEqual(manager.currentBounds(), CGRect(x: 1920, y: -1080, width: 526, height: 1056))
        XCTAssertEqual(
            logs,
            ["[Display] 虚拟显示器放在全部显示器右侧 origin=(1920,-1080)，还原了 1 块被移动的实体屏"]
        )
    }

    func testConfigureCancelsTransactionAndDoesNotThrowWhenConfigureOriginFails() throws {
        // 子场景 A：虚拟屏 CGConfigureDisplayOrigin 失败 -> 调用 cancel，不调后续还原与 complete，configure 不抛错
        do {
            let env = FakeDisplayEnvironment(initialDisplays: makeUserThreeDisplaySnapshot())
            env.configureOriginErrorsByStepIndex = [0: .illegalArgument]
            env.onVirtualDisplayActivated = { virtualID, _, displays in
                if let vIdx = displays.firstIndex(where: { $0.displayID == virtualID }) {
                    displays[vIdx].bounds.origin = CGPoint(x: -526, y: 0)
                }
                if let leftIdx = displays.firstIndex(where: { $0.displayID == 3 }) {
                    displays[leftIdx].bounds.origin = CGPoint(x: -1606, y: -998)
                }
            }
            var logs: [String] = []
            let manager = VirtualDisplayManager(
                displayDriver: env,
                arrangementController: env,
                timingHooks: VirtualDisplayTimingHooks(
                    now: { Date() },
                    waitAfterDestroyOnMainThread: {},
                    waitAfterDestroyOnBackgroundThread: {},
                    waitAfterFailedActivationOnMainThread: {},
                    placementPollStepOnMainThread: {},
                    placementPollStepOnBackgroundThread: {},
                    scheduleOnMainAfter: { _, _ in }
                ),
                logHandler: { logs.append($0) }
            )

            let payload = try manager.configure(for: makePortrait526x1056Viewport(), activeCodec: .hevc)
            XCTAssertEqual(payload.displayIdentifier, 900)
            XCTAssertEqual(
                env.snapshotRecordedCalls(),
                [
                    .begin,
                    .configureOrigin(displayID: 900, x: 1920, y: -1080),
                    .cancel
                ]
            )
            XCTAssertEqual(
                logs,
                ["[Display] 摆放虚拟显示器失败：\(CGError.illegalArgument.rawValue)，排列由 macOS 决定"]
            )
        }

        // 子场景 B：实体屏还原那步 CGConfigureDisplayOrigin 失败 -> 调用 cancel，不调 complete，configure 不抛错
        do {
            let env = FakeDisplayEnvironment(initialDisplays: makeUserThreeDisplaySnapshot())
            env.configureOriginErrorsByStepIndex = [1: .failure]
            env.onVirtualDisplayActivated = { virtualID, _, displays in
                if let vIdx = displays.firstIndex(where: { $0.displayID == virtualID }) {
                    displays[vIdx].bounds.origin = CGPoint(x: -526, y: 0)
                }
                if let leftIdx = displays.firstIndex(where: { $0.displayID == 3 }) {
                    displays[leftIdx].bounds.origin = CGPoint(x: -1606, y: -998)
                }
            }
            var logs: [String] = []
            let manager = VirtualDisplayManager(
                displayDriver: env,
                arrangementController: env,
                timingHooks: VirtualDisplayTimingHooks(
                    now: { Date() },
                    waitAfterDestroyOnMainThread: {},
                    waitAfterDestroyOnBackgroundThread: {},
                    waitAfterFailedActivationOnMainThread: {},
                    placementPollStepOnMainThread: {},
                    placementPollStepOnBackgroundThread: {},
                    scheduleOnMainAfter: { _, _ in }
                ),
                logHandler: { logs.append($0) }
            )

            let payload = try manager.configure(for: makePortrait526x1056Viewport(), activeCodec: .hevc)
            XCTAssertEqual(payload.displayIdentifier, 900)
            XCTAssertEqual(
                env.snapshotRecordedCalls(),
                [
                    .begin,
                    .configureOrigin(displayID: 900, x: 1920, y: -1080),
                    .configureOrigin(displayID: 3, x: -1080, y: -998),
                    .cancel
                ]
            )
            XCTAssertEqual(
                logs,
                ["[Display] 摆放虚拟显示器失败：\(CGError.failure.rawValue)，排列由 macOS 决定"]
            )
        }

        // 子场景 C：CGBeginDisplayConfiguration 失败 -> configure 仍不抛错并打失败日志
        do {
            let env = FakeDisplayEnvironment(initialDisplays: makeUserThreeDisplaySnapshot())
            env.beginError = .cannotComplete
            var logs: [String] = []
            let manager = VirtualDisplayManager(
                displayDriver: env,
                arrangementController: env,
                timingHooks: VirtualDisplayTimingHooks(
                    now: { Date() },
                    waitAfterDestroyOnMainThread: {},
                    waitAfterDestroyOnBackgroundThread: {},
                    waitAfterFailedActivationOnMainThread: {},
                    placementPollStepOnMainThread: {},
                    placementPollStepOnBackgroundThread: {},
                    scheduleOnMainAfter: { _, _ in }
                ),
                logHandler: { logs.append($0) }
            )

            let payload = try manager.configure(for: makePortrait526x1056Viewport(), activeCodec: .hevc)
            XCTAssertEqual(payload.displayIdentifier, 900)
            XCTAssertEqual(env.snapshotRecordedCalls(), [.begin])
            XCTAssertEqual(
                logs,
                ["[Display] 摆放虚拟显示器失败：\(CGError.cannotComplete.rawValue)，排列由 macOS 决定"]
            )
        }

        // 子场景 D：CGCompleteDisplayConfiguration 失败 -> 句柄已终结，configure 仍不抛错并打失败日志
        do {
            let env = FakeDisplayEnvironment(initialDisplays: makeUserThreeDisplaySnapshot())
            env.completeError = .rangeCheck
            var logs: [String] = []
            let manager = VirtualDisplayManager(
                displayDriver: env,
                arrangementController: env,
                timingHooks: VirtualDisplayTimingHooks(
                    now: { Date() },
                    waitAfterDestroyOnMainThread: {},
                    waitAfterDestroyOnBackgroundThread: {},
                    waitAfterFailedActivationOnMainThread: {},
                    placementPollStepOnMainThread: {},
                    placementPollStepOnBackgroundThread: {},
                    scheduleOnMainAfter: { _, _ in }
                ),
                logHandler: { logs.append($0) }
            )

            let payload = try manager.configure(for: makePortrait526x1056Viewport(), activeCodec: .hevc)
            XCTAssertEqual(payload.displayIdentifier, 900)
            XCTAssertEqual(
                env.snapshotRecordedCalls(),
                [
                    .begin,
                    .configureOrigin(displayID: 900, x: 1920, y: -1080),
                    .complete(optionRawValue: CGConfigureOption.forSession.rawValue)
                ]
            )
            XCTAssertEqual(
                logs,
                ["[Display] 摆放虚拟显示器失败：\(CGError.rangeCheck.rawValue)，排列由 macOS 决定"]
            )
        }
    }

    func testPlacementSettleWaitStopsAtTimeoutWithoutThrowing() throws {
        let env = FakeDisplayEnvironment(initialDisplays: makeUserThreeDisplaySnapshot())
        // 模拟提交后 bounds 一直没有同步到位（deferredSettleReadsRemaining 远大于轮询次数）
        env.deferredSettleReadsRemaining = 100
        env.onVirtualDisplayActivated = { virtualID, _, displays in
            if let vIdx = displays.firstIndex(where: { $0.displayID == virtualID }) {
                displays[vIdx].bounds.origin = CGPoint(x: -526, y: 0)
            }
        }

        var simulatedNow = Date(timeIntervalSince1970: 1_000_000)
        var pollSteps = 0
        let manager = VirtualDisplayManager(
            displayDriver: env,
            arrangementController: env,
            timingHooks: VirtualDisplayTimingHooks(
                now: { simulatedNow },
                waitAfterDestroyOnMainThread: {},
                waitAfterDestroyOnBackgroundThread: {},
                waitAfterFailedActivationOnMainThread: {},
                placementPollStepOnMainThread: {
                    pollSteps += 1
                    simulatedNow = simulatedNow.addingTimeInterval(0.4)
                },
                placementPollStepOnBackgroundThread: {},
                scheduleOnMainAfter: { _, _ in }
            ),
            logHandler: { _ in }
        )

        let payload = try manager.configure(for: makePortrait526x1056Viewport(), activeCodec: .hevc)
        XCTAssertEqual(payload.displayIdentifier, 900)
        // 0.4s * 4 = 1.6s >= 1.5s，最多轮询 4 步即退出
        XCTAssertEqual(pollSteps, 4)
    }

    // MARK: - 4. 销毁后检查测试

    func testPostDestroyCheckDoesNotRestoreWhenNewVirtualDisplayCreatedDuringDelay() throws {
        let env = FakeDisplayEnvironment(initialDisplays: makeUserThreeDisplaySnapshot())
        let scheduler = FakePostDestroyScheduler()
        let manager = VirtualDisplayManager(
            displayDriver: env,
            arrangementController: env,
            timingHooks: VirtualDisplayTimingHooks(
                now: { Date() },
                waitAfterDestroyOnMainThread: {},
                waitAfterDestroyOnBackgroundThread: {},
                waitAfterFailedActivationOnMainThread: {},
                placementPollStepOnMainThread: {},
                placementPollStepOnBackgroundThread: {},
                scheduleOnMainAfter: { delay, work in
                    scheduler.schedule(delay: delay, work: work)
                }
            ),
            logHandler: { _ in }
        )

        _ = try manager.configure(for: makePortrait526x1056Viewport(), activeCodec: .hevc)
        manager.destroy()
        XCTAssertEqual(scheduler.items.count, 1)
        XCTAssertEqual(scheduler.items[0].delay, 0.5, accuracy: 0.001)

        // 模拟销毁后某块实体屏位置变了，但 0.5 秒到期前又新建了虚拟屏
        env.mutateDisplays { displays in
            if let idx = displays.firstIndex(where: { $0.displayID == 3 }) {
                displays[idx].bounds.origin = CGPoint(x: -1606, y: -998)
            }
        }
        _ = try manager.configure(for: makePortrait526x1056Viewport(), activeCodec: .hevc)
        env.resetRecordedTransactionCalls()

        // 触发之前排队的 0.5 秒检查任务：由于期间新建了虚拟屏，必须跳过还原
        scheduler.drainAllOnMainThread()
        XCTAssertTrue(env.snapshotRecordedCalls().isEmpty)
    }

    func testPostDestroyCheckDoesNotInvokeConfigurationWhenPhysicalPositionsUnchanged() throws {
        let env = FakeDisplayEnvironment(initialDisplays: makeUserThreeDisplaySnapshot())
        let scheduler = FakePostDestroyScheduler()
        var logs: [String] = []
        let manager = VirtualDisplayManager(
            displayDriver: env,
            arrangementController: env,
            timingHooks: VirtualDisplayTimingHooks(
                now: { Date() },
                waitAfterDestroyOnMainThread: {},
                waitAfterDestroyOnBackgroundThread: {},
                waitAfterFailedActivationOnMainThread: {},
                placementPollStepOnMainThread: {},
                placementPollStepOnBackgroundThread: {},
                scheduleOnMainAfter: { delay, work in
                    scheduler.schedule(delay: delay, work: work)
                }
            ),
            logHandler: { logs.append($0) }
        )

        _ = try manager.configure(for: makePortrait526x1056Viewport(), activeCodec: .hevc)
        env.resetRecordedTransactionCalls()
        logs.removeAll()

        manager.destroy()
        XCTAssertEqual(scheduler.items.count, 1)

        // 实体屏位置全部与最后一次快照一致 -> 不应调用任何显示器配置事务，也不打日志
        scheduler.drainAllOnMainThread()
        XCTAssertTrue(env.snapshotRecordedCalls().isEmpty)
        XCTAssertTrue(logs.isEmpty)
    }

    func testPostDestroyCheckRestoresMovedPhysicalDisplayWhenPositionChanged() throws {
        let env = FakeDisplayEnvironment(initialDisplays: makeUserThreeDisplaySnapshot())
        env.onVirtualDisplayInvalidated = { _, displays in
            // 模拟虚拟显示器销毁后 macOS 把左侧竖屏移歪到 (-1606, -998)
            if let idx = displays.firstIndex(where: { $0.displayID == 3 }) {
                displays[idx].bounds.origin = CGPoint(x: -1606, y: -998)
            }
        }
        let scheduler = FakePostDestroyScheduler()
        var logs: [String] = []
        let manager = VirtualDisplayManager(
            displayDriver: env,
            arrangementController: env,
            timingHooks: VirtualDisplayTimingHooks(
                now: { Date() },
                waitAfterDestroyOnMainThread: {},
                waitAfterDestroyOnBackgroundThread: {},
                waitAfterFailedActivationOnMainThread: {},
                placementPollStepOnMainThread: {},
                placementPollStepOnBackgroundThread: {},
                scheduleOnMainAfter: { delay, work in
                    scheduler.schedule(delay: delay, work: work)
                }
            ),
            logHandler: { logs.append($0) }
        )

        _ = try manager.configure(for: makePortrait526x1056Viewport(), activeCodec: .hevc)
        env.resetRecordedTransactionCalls()
        logs.removeAll()

        manager.destroy()
        XCTAssertEqual(env.currentOrigin(of: 3), DisplayOriginPoint(x: -1606, y: -998))

        scheduler.drainAllOnMainThread()
        XCTAssertEqual(
            env.snapshotRecordedCalls(),
            [
                .begin,
                .configureOrigin(displayID: 3, x: -1080, y: -998),
                .complete(optionRawValue: CGConfigureOption.forSession.rawValue)
            ]
        )
        XCTAssertEqual(env.currentOrigin(of: 3), DisplayOriginPoint(x: -1080, y: -998))
        XCTAssertEqual(logs.count, 1)
    }

    func testPostDestroyDeferredTaskUsesWeakReferenceAndDoesNotExtendManagerLifetime() throws {
        let env = FakeDisplayEnvironment(initialDisplays: makeUserThreeDisplaySnapshot())
        let scheduler = FakePostDestroyScheduler()
        weak var weakManager: VirtualDisplayManager?

        try autoreleasepool {
            let manager = VirtualDisplayManager(
                displayDriver: env,
                arrangementController: env,
                timingHooks: VirtualDisplayTimingHooks(
                    now: { Date() },
                    waitAfterDestroyOnMainThread: {},
                    waitAfterDestroyOnBackgroundThread: {},
                    waitAfterFailedActivationOnMainThread: {},
                    placementPollStepOnMainThread: {},
                    placementPollStepOnBackgroundThread: {},
                    scheduleOnMainAfter: { delay, work in
                        scheduler.schedule(delay: delay, work: work)
                    }
                ),
                logHandler: { _ in }
            )
            weakManager = manager
            _ = try manager.configure(for: makePortrait526x1056Viewport(), activeCodec: .hevc)
            manager.destroy()
            XCTAssertEqual(scheduler.items.count, 1)
        }

        // 延迟任务尚未执行前，manager 必须已被立即释放（没有被延迟闭包强引用延长生命周期）
        XCTAssertNil(weakManager)

        env.resetRecordedTransactionCalls()
        scheduler.drainAllOnMainThread()
        XCTAssertTrue(env.snapshotRecordedCalls().isEmpty)
    }

    func testReconfigureExcludesOwnActiveDisplayFromSnapshotOnInPlaceResizeAndRebuild() throws {
        let env = FakeDisplayEnvironment(initialDisplays: makeUserThreeDisplaySnapshot())
        let scheduler = FakePostDestroyScheduler()
        let manager = VirtualDisplayManager(
            displayDriver: env,
            arrangementController: env,
            timingHooks: VirtualDisplayTimingHooks(
                now: { Date() },
                waitAfterDestroyOnMainThread: {},
                waitAfterDestroyOnBackgroundThread: {},
                waitAfterFailedActivationOnMainThread: {},
                placementPollStepOnMainThread: {},
                placementPollStepOnBackgroundThread: {},
                scheduleOnMainAfter: { delay, work in
                    scheduler.schedule(delay: delay, work: work)
                }
            ),
            logHandler: { _ in }
        )

        // 第一次建竖屏 (#900) -> 放在 (1920, -1080)，此时 #900 自身 maxX 已达 2446
        _ = try manager.configure(for: makePortrait526x1056Viewport(), activeCodec: .hevc)
        XCTAssertEqual(manager.currentBounds(), CGRect(x: 1920, y: -1080, width: 526, height: 1056))

        // 第二次原位改尺寸为横屏：快照排除了自身 activeDisplayID (#900)，目标 origin 仍为 (1920, -1080) 而非 2446
        let landscapeViewport = ViewportConfigurationPayload(
            availableWidthPoints: 1056,
            availableHeightPoints: 526,
            screenScale: 2.0,
            orientation: .landscape,
            displaySizeTier: .largeText,
            preferredRefreshRate: 60.0
        )
        let inPlacePayload = try manager.configure(for: landscapeViewport, activeCodec: .hevc)
        XCTAssertEqual(inPlacePayload.displayIdentifier, 900)
        XCTAssertEqual(manager.currentBounds(), CGRect(x: 1920, y: -1080, width: 1056, height: 526))

        // 第三次模拟原位切模式失败触发重建 (#901，serialCounter 递增)：同样排除旧 #900，且内部重建不误排销毁后检查
        env.failInPlaceModeSwitch = true
        let widenedPayload = try manager.configure(
            for: makePortrait526x1056Viewport(),
            activeCodec: .hevc,
            minimumLogicalWidth: 740
        )
        XCTAssertEqual(widenedPayload.displayIdentifier, 901)
        XCTAssertEqual(env.createdParametersHistory.map(\.serialNumber), [2, 3])
        XCTAssertEqual(manager.currentBounds()?.origin, CGPoint(x: 1920, y: -1080))
        XCTAssertTrue(scheduler.items.isEmpty)
    }
}
