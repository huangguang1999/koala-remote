import CoreGraphics
import Foundation
import XCTest
@testable import KoalaMacKit
@testable import KoalaShared

final class FullscreenWindowPullTests: XCTestCase {
    private let virtualBounds = CGRect(x: -430, y: 0, width: 430, height: 932)
    private let virtualTargetRect = CGRect(x: -430, y: 30, width: 430, height: 902)
    private let externalScreenBounds = CGRect(x: 0, y: -1080, width: 1920, height: 1080)
    private let externalWindowedFrame = CGRect(x: 240, y: -920, width: 1280, height: 800)

    func testApplyFrameSetSucceededWithoutMovingReturnsSetButNotLandedAndPullLeavesNoRecord() {
        // 复现真机现象：外接屏全屏或被锁位置窗口，kAXPositionAttribute 不可设置返回失败，
        // kAXSizeAttribute 返回成功，但读回 frame 仍在原屏不动。
        let immovableFrame = externalScreenBounds
        var applyLogs: [String] = []
        let stuckOperations = WindowFrameOperations(
            readFrame: { immovableFrame },
            setSize: { _ in true },
            setPosition: { _ in false },
            sleep: { _ in }
        )

        let outcome = WindowAndApplicationManager.applyQuartzFrameToAXWindow(
            targetRect: virtualTargetRect,
            operations: stuckOperations,
            retryDelay: 0.15,
            logSink: { applyLogs.append($0) }
        )
        XCTAssertEqual(outcome, .setButNotLanded)
        XCTAssertEqual(
            applyLogs,
            ["[Window] 窗口没有移动：设置接口返回成功，但读回位置仍是 (x=0, y=-1080, w=1920, h=1080)"]
        )

        // 所有设置接口都失败时返回 .failed
        let deadOperations = WindowFrameOperations(
            readFrame: { nil },
            setSize: { _ in false },
            setPosition: { _ in false },
            sleep: { _ in }
        )
        XCTAssertEqual(
            WindowAndApplicationManager.applyQuartzFrameToAXWindow(
                targetRect: virtualTargetRect,
                operations: deadOperations,
                retryDelay: 0,
                logSink: { _ in }
            ),
            .failed
        )

        // 通过拉取路径验证：返回失败、不留 pulledWindows 记录、提示文案明确说明应用窗口没能移到手机屏
        let manager = WindowAndApplicationManager()
        var pullLogs: [String] = []
        let pullOutcome = manager.pullSimulatedAXWindowForTesting(
            windowIdentifier: 6101,
            ownerProcessIdentifier: 12739,
            applicationName: "SampleApp",
            windowTitle: "SampleApp",
            virtualBounds: virtualBounds,
            targetRect: virtualTargetRect,
            operations: stuckOperations,
            logSink: { pullLogs.append($0) }
        )
        XCTAssertFalse(pullOutcome.pullResult.moved)
        XCTAssertEqual(pullOutcome.pullResult.minimumWidth, 0)
        XCTAssertEqual(pullOutcome.activateMessage, "SampleApp 的窗口没能移到手机屏")
        XCTAssertEqual(pullOutcome.moveMessage, "SampleApp 的窗口没能移到手机屏")
        XCTAssertTrue(manager.pulledWindowIdentifiersForTesting().isEmpty, "没移成时不能留下 pulledWindows 记录")
        XCTAssertTrue(
            pullLogs.contains("[Window] 窗口没有移动：设置接口返回成功，但读回位置仍是 (x=0, y=-1080, w=1920, h=1080)")
        )
    }

    func testNormalWindowPullLandsAndRecordsOriginalFrameAndWideWindowAnchoredTopLeftCountsAsLanded() {
        let manager = WindowAndApplicationManager()

        // 1. 普通窗口正常移到虚拟屏：返回成功并记录原窗口位置尺寸
        let initialNormalFrame = CGRect(x: 320, y: 180, width: 960, height: 680)
        var normalFrame = initialNormalFrame
        let normalOps = WindowFrameOperations(
            readFrame: { normalFrame },
            setSize: { size in
                normalFrame.size = size
                return true
            },
            setPosition: { origin in
                normalFrame.origin = origin
                return true
            },
            sleep: { _ in }
        )

        let normalOutcome = manager.pullSimulatedAXWindowForTesting(
            windowIdentifier: 6201,
            ownerProcessIdentifier: 4101,
            applicationName: "备忘录",
            windowTitle: "工作记录",
            virtualBounds: virtualBounds,
            targetRect: virtualTargetRect,
            operations: normalOps
        )
        XCTAssertTrue(normalOutcome.pullResult.moved)
        XCTAssertEqual(normalOutcome.pullResult.minimumWidth, 0)
        XCTAssertEqual(normalOutcome.activateMessage, "已激活并铺满手机屏")
        XCTAssertEqual(normalOutcome.moveMessage, "窗口移动完成")
        XCTAssertEqual(normalFrame, virtualTargetRect)

        let normalSnapshot = manager.pulledWindowSnapshotForTesting(windowIdentifier: 6201)
        XCTAssertEqual(normalSnapshot?.originalQuartzFrame, initialNormalFrame)
        XCTAssertEqual(normalSnapshot?.wasFullScreen, false)
        XCTAssertEqual(normalSnapshot?.minimumWidth, 0)

        // 2. 最小宽度大于虚拟屏目标宽度的窗口（例如最小宽度 920 > 430，中心点 midX = +30 落在虚拟屏右边界 0 之外），
        //    锚定在虚拟屏左上角 (-430, 30) 时，(minX + 10, midY) = (-420, 481) 在目标矩形内，算 landed。
        let initialWideFrame = CGRect(x: 480, y: 140, width: 1100, height: 760)
        var wideFrame = initialWideFrame
        let minimumEnforcedWidth: CGFloat = 920
        let wideOps = WindowFrameOperations(
            readFrame: { wideFrame },
            setSize: { size in
                wideFrame.size = CGSize(width: max(size.width, minimumEnforcedWidth), height: size.height)
                return true
            },
            setPosition: { origin in
                wideFrame.origin = origin
                return true
            },
            sleep: { _ in }
        )

        let directOutcome = WindowAndApplicationManager.applyQuartzFrameToAXWindow(
            targetRect: virtualTargetRect,
            operations: wideOps,
            retryDelay: 0,
            logSink: { _ in }
        )
        XCTAssertEqual(directOutcome, .landed)

        wideFrame = initialWideFrame
        let widePullOutcome = manager.pullSimulatedAXWindowForTesting(
            windowIdentifier: 6202,
            ownerProcessIdentifier: 4102,
            applicationName: "系统设置",
            windowTitle: "显示器",
            virtualBounds: virtualBounds,
            targetRect: virtualTargetRect,
            operations: wideOps
        )
        XCTAssertTrue(widePullOutcome.pullResult.moved)
        XCTAssertEqual(widePullOutcome.pullResult.minimumWidth, Double(minimumEnforcedWidth))
        let wideSnapshot = manager.pulledWindowSnapshotForTesting(windowIdentifier: 6202)
        XCTAssertEqual(wideSnapshot?.originalQuartzFrame, initialWideFrame)
        XCTAssertEqual(wideSnapshot?.wasFullScreen, false)
        XCTAssertEqual(wideSnapshot?.minimumWidth, Double(minimumEnforcedWidth))
    }

    func testFullScreenWindowExitsFullScreenWaitsForSettablePositionRecordsWindowedFrameAndPullsSuccessfully() {
        let manager = WindowAndApplicationManager()
        var currentFrame = externalScreenBounds
        var isFullScreen = true
        var isPositionSettable = false
        var pollSleepsAfterExitRequest = 0
        var events: [String] = []
        var logs: [String] = []

        let operations = WindowFrameOperations(
            readFrame: { currentFrame },
            setSize: { size in
                events.append("setSize")
                if isFullScreen {
                    return true
                }
                currentFrame.size = CGSize(width: max(size.width, 550), height: size.height)
                return true
            },
            setPosition: { origin in
                events.append(isPositionSettable ? "setPosition" : "setPositionWhileLocked")
                guard isPositionSettable else { return false }
                currentFrame.origin = origin
                return true
            },
            sleep: { duration in
                let formatted = String(format: "sleep(%.2f)", duration)
                events.append(formatted)
                if abs(duration - 0.1) < 0.01 {
                    pollSleepsAfterExitRequest += 1
                    // 第 2 次轮询：AXFullScreen 变为 false、窗口缩回窗口化尺寸，但位置属性尚未解锁
                    if pollSleepsAfterExitRequest == 2 {
                        isFullScreen = false
                        currentFrame = self.externalWindowedFrame
                    }
                    // 第 4 次轮询：kAXPositionAttribute 变为可设置
                    if pollSleepsAfterExitRequest == 4 {
                        isPositionSettable = true
                    }
                }
            },
            readFullScreen: { isFullScreen },
            isFullScreenSettable: { true },
            setFullScreen: { value in
                events.append("setFullScreen(\(value))")
                return true
            },
            isPositionSettable: { isPositionSettable }
        )

        let outcome = manager.pullSimulatedAXWindowForTesting(
            windowIdentifier: 6301,
            ownerProcessIdentifier: 12739,
            applicationName: "SampleApp",
            windowTitle: "SampleApp 工作台",
            virtualBounds: virtualBounds,
            targetRect: virtualTargetRect,
            operations: operations,
            logSink: { logs.append($0) }
        )

        XCTAssertTrue(outcome.pullResult.moved)
        XCTAssertEqual(outcome.pullResult.minimumWidth, 550)
        XCTAssertEqual(outcome.activateMessage, "已激活并铺满手机屏")
        XCTAssertTrue(logs.contains("[Window] SampleApp 的窗口处于全屏，先退出全屏"))
        XCTAssertFalse(events.contains("setPositionWhileLocked"), "位置变成可设置之前不能调用 setPosition")

        // 核对顺序：先 setFullScreen(false)，经过 4 次 0.1s 轮询，再等 0.3s 动画结束，之后才开始设位置和尺寸
        let expectedPrefix = [
            "setFullScreen(false)",
            "sleep(0.10)",
            "sleep(0.10)",
            "sleep(0.10)",
            "sleep(0.10)",
            "sleep(0.30)",
            "setPosition"
        ]
        XCTAssertEqual(Array(events.prefix(expectedPrefix.count)), expectedPrefix)

        let snapshot = manager.pulledWindowSnapshotForTesting(windowIdentifier: 6301)
        XCTAssertEqual(snapshot?.originalQuartzFrame, externalWindowedFrame, "应记录退出全屏后的窗口化 frame，而不是全屏整屏 frame")
        XCTAssertEqual(snapshot?.wasFullScreen, true)
        XCTAssertEqual(snapshot?.minimumWidth, 550)
    }

    func testFullScreenWindowExitUnsettableOrTimeoutFailsWithoutRecordAndReturnsFullScreenNotice() {
        let expectedNotice = "SampleApp 正在全屏显示，没能退出全屏。请先在 Mac 上退出全屏再试"

        // 1. AXFullScreen 不可设置：立即返回失败、不轮询、不建记录、提示含「全屏」
        let unsettableManager = WindowAndApplicationManager()
        var unsettableSleeps: [TimeInterval] = []
        var unsettableMutatedFrame = false
        let unsettableOps = WindowFrameOperations(
            readFrame: { self.externalScreenBounds },
            setSize: { _ in unsettableMutatedFrame = true; return true },
            setPosition: { _ in unsettableMutatedFrame = true; return false },
            sleep: { unsettableSleeps.append($0) },
            readFullScreen: { true },
            isFullScreenSettable: { false },
            setFullScreen: { _ in false },
            isPositionSettable: { false }
        )

        let unsettableOutcome = unsettableManager.pullSimulatedAXWindowForTesting(
            windowIdentifier: 6401,
            ownerProcessIdentifier: 12739,
            applicationName: "SampleApp",
            windowTitle: "SampleApp",
            virtualBounds: virtualBounds,
            targetRect: virtualTargetRect,
            operations: unsettableOps
        )
        XCTAssertFalse(unsettableOutcome.pullResult.moved)
        XCTAssertEqual(unsettableOutcome.activateMessage, expectedNotice)
        XCTAssertEqual(unsettableOutcome.moveMessage, expectedNotice)
        XCTAssertTrue(unsettableOutcome.activateMessage.contains("全屏"))
        XCTAssertTrue(unsettableSleeps.isEmpty, "属性不可设置时不应空等 2.5 秒")
        XCTAssertFalse(unsettableMutatedFrame, "退出全屏失败后不应尝试设置窗口 frame")
        XCTAssertTrue(unsettableManager.pulledWindowIdentifiersForTesting().isEmpty)

        // 2. AXFullScreen 可设置，初始处于全屏，setFullScreen(false) 后即便 AXFullScreen 已变 false，
        //    但 2.5 秒内位置一直未变为可设置（超时）：失败、不建记录、提示含「全屏」
        let timeoutManager = WindowAndApplicationManager()
        var timeoutIsFullScreen = true
        var timeoutSleeps: [TimeInterval] = []
        var timeoutMutatedFrame = false
        var timeoutLogs: [String] = []
        let timeoutOps = WindowFrameOperations(
            readFrame: { self.externalScreenBounds },
            setSize: { _ in timeoutMutatedFrame = true; return true },
            setPosition: { _ in timeoutMutatedFrame = true; return false },
            sleep: { timeoutSleeps.append($0) },
            readFullScreen: { timeoutIsFullScreen },
            isFullScreenSettable: { true },
            setFullScreen: { targetFullScreen in
                timeoutIsFullScreen = targetFullScreen
                return true
            },
            isPositionSettable: { false }
        )

        let timeoutOutcome = timeoutManager.pullSimulatedAXWindowForTesting(
            windowIdentifier: 6402,
            ownerProcessIdentifier: 12739,
            applicationName: "SampleApp",
            windowTitle: "SampleApp",
            virtualBounds: virtualBounds,
            targetRect: virtualTargetRect,
            operations: timeoutOps,
            logSink: { timeoutLogs.append($0) }
        )
        XCTAssertFalse(timeoutOutcome.pullResult.moved)
        XCTAssertEqual(timeoutOutcome.activateMessage, expectedNotice)
        XCTAssertTrue(timeoutOutcome.activateMessage.contains("全屏"))
        XCTAssertTrue(timeoutLogs.contains("[Window] SampleApp 的窗口处于全屏，先退出全屏"))
        let totalSlept = timeoutSleeps.reduce(0, +)
        XCTAssertEqual(totalSlept, 2.5, accuracy: 0.05)
        XCTAssertFalse(timeoutSleeps.contains(where: { abs($0 - 0.3) < 0.01 }), "超时未退出时不应走 0.3 秒动画收尾等待")
        XCTAssertFalse(timeoutMutatedFrame)
        XCTAssertTrue(timeoutManager.pulledWindowIdentifiersForTesting().isEmpty)

        // 3. setFullScreen(false) 返回成功但 AXFullScreen 读回一直保持 true（超时）：同样失败且不建记录
        let stuckFullScreenManager = WindowAndApplicationManager()
        var stuckSleeps: [TimeInterval] = []
        let stuckFullScreenOps = WindowFrameOperations(
            readFrame: { self.externalScreenBounds },
            setSize: { _ in true },
            setPosition: { _ in false },
            sleep: { stuckSleeps.append($0) },
            readFullScreen: { true },
            isFullScreenSettable: { true },
            setFullScreen: { _ in true },
            isPositionSettable: { false }
        )
        let stuckOutcome = stuckFullScreenManager.pullSimulatedAXWindowForTesting(
            windowIdentifier: 6403,
            ownerProcessIdentifier: 12739,
            applicationName: "SampleApp",
            windowTitle: "SampleApp",
            virtualBounds: virtualBounds,
            targetRect: virtualTargetRect,
            operations: stuckFullScreenOps
        )
        XCTAssertFalse(stuckOutcome.pullResult.moved)
        XCTAssertEqual(stuckOutcome.activateMessage, expectedNotice)
        XCTAssertEqual(stuckSleeps.reduce(0, +), 2.5, accuracy: 0.05)
        XCTAssertTrue(stuckFullScreenManager.pulledWindowIdentifiersForTesting().isEmpty)
    }

    func testRestorePulledWindowsRestoresWindowedFrameThenReEntersFullScreenOnlyForWasFullScreenWindows() {
        let manager = WindowAndApplicationManager()

        // 窗口 7101：拉取前处于全屏
        var fsWindowFrame = externalScreenBounds
        var fsState = true
        var fsPosSettable = false
        var fsEvents: [String] = []
        let fsOps = WindowFrameOperations(
            readFrame: { fsWindowFrame },
            setSize: { size in
                fsEvents.append("setSize(\(Int(size.width))x\(Int(size.height)))")
                fsWindowFrame.size = size
                return true
            },
            setPosition: { origin in
                fsEvents.append("setPosition(\(Int(origin.x)),\(Int(origin.y)))")
                guard fsPosSettable else { return false }
                fsWindowFrame.origin = origin
                return true
            },
            sleep: { _ in },
            readFullScreen: { fsState },
            isFullScreenSettable: { true },
            setFullScreen: { targetFS in
                fsEvents.append("setFullScreen(\(targetFS))")
                fsState = targetFS
                if targetFS {
                    fsPosSettable = false
                    // 验证恢复全屏时窗口已经先回到外接屏上的窗口化位置，不在虚拟屏上
                    XCTAssertFalse(fsWindowFrame.intersects(self.virtualBounds))
                    XCTAssertEqual(fsWindowFrame, self.externalWindowedFrame)
                    fsWindowFrame = self.externalScreenBounds
                } else {
                    fsPosSettable = true
                    fsWindowFrame = self.externalWindowedFrame
                }
                return true
            },
            isPositionSettable: { fsPosSettable }
        )

        // 窗口 7102：普通非全屏窗口
        let initialNormalFrame = CGRect(x: 400, y: 220, width: 900, height: 640)
        var normalWindowFrame = initialNormalFrame
        var normalSetFullScreenCalls: [Bool] = []
        let normalOps = WindowFrameOperations(
            readFrame: { normalWindowFrame },
            setSize: { size in
                normalWindowFrame.size = size
                return true
            },
            setPosition: { origin in
                normalWindowFrame.origin = origin
                return true
            },
            sleep: { _ in },
            readFullScreen: { false },
            isFullScreenSettable: { true },
            setFullScreen: { value in
                normalSetFullScreenCalls.append(value)
                return true
            },
            isPositionSettable: { true }
        )

        XCTAssertTrue(
            manager.pullSimulatedAXWindowForTesting(
                windowIdentifier: 7101,
                ownerProcessIdentifier: 5101,
                applicationName: "SampleApp",
                windowTitle: "SampleApp 主窗口",
                virtualBounds: virtualBounds,
                targetRect: virtualTargetRect,
                operations: fsOps
            ).pullResult.moved
        )
        XCTAssertTrue(
            manager.pullSimulatedAXWindowForTesting(
                windowIdentifier: 7102,
                ownerProcessIdentifier: 5102,
                applicationName: "访达",
                windowTitle: "下载",
                virtualBounds: virtualBounds,
                targetRect: virtualTargetRect,
                operations: normalOps
            ).pullResult.moved
        )

        fsEvents.removeAll()
        var restoreLogs: [String] = []
        let movedIDs = manager.restorePulledWindowsForTesting(
            virtualBounds: virtualBounds,
            fallbackFrameProvider: { size in CGRect(x: 500, y: 300, width: size.width, height: size.height) },
            logSink: { restoreLogs.append($0) }
        )

        XCTAssertEqual(movedIDs, [7101, 7102])
        XCTAssertEqual(
            fsEvents,
            ["setSize(1280x800)", "setPosition(240,-920)", "setFullScreen(true)"],
            "wasFullScreen 的窗口必须先恢复到窗口化尺寸和位置，确认离开虚拟屏后再设 AXFullScreen=true"
        )
        XCTAssertTrue(fsState)
        XCTAssertEqual(fsWindowFrame, externalScreenBounds)
        XCTAssertTrue(
            restoreLogs.contains("[Window] 已把 SampleApp 主窗口 (id=7101) 放回原处并恢复全屏"),
            "应按现有窗口标签格式输出恢复全屏日志，实际日志：\(restoreLogs)"
        )
        XCTAssertEqual(normalWindowFrame, initialNormalFrame)
        XCTAssertTrue(normalSetFullScreenCalls.isEmpty, "非全屏窗口恢复时不能调用 setFullScreen")
    }

    func testRestorePulledWindowsSkipsFullScreenWhenStillOnVirtualAndCapsConfirmationAtOnePointFiveSeconds() {
        // 保护 1：如果窗口恢复后仍与虚拟屏重叠，绝不在虚拟屏上设 AXFullScreen=true
        let stuckManager = WindowAndApplicationManager()
        var stuckSetFullScreenCalled = false
        let stillOnVirtualOps = WindowFrameOperations(
            readFrame: { self.virtualTargetRect },
            setSize: { _ in true },
            setPosition: { _ in true },
            sleep: { _ in },
            readFullScreen: { false },
            setFullScreen: { _ in
                stuckSetFullScreenCalled = true
                return true
            }
        )
        stuckManager.seedPulledWindowForTesting(
            windowIdentifier: 7201,
            ownerProcessIdentifier: 5201,
            applicationName: "SampleApp",
            windowTitle: "卡在手机屏窗口",
            originalQuartzFrame: externalWindowedFrame,
            wasFullScreen: true,
            simulatedOperations: stillOnVirtualOps
        )
        _ = stuckManager.restorePulledWindowsForTesting(
            virtualBounds: virtualBounds,
            fallbackFrameProvider: { size in CGRect(x: 500, y: 300, width: size.width, height: size.height) }
        )
        XCTAssertFalse(stuckSetFullScreenCalled, "窗口仍与虚拟屏重叠时不能调用 setFullScreen(true)")

        // 保护 2：恢复全屏确认最多等待 1.5 秒，超时只打日志，不阻塞后续窗口恢复
        let slowConfirmManager = WindowAndApplicationManager()
        var firstFrame = virtualTargetRect
        var secondFrame = virtualTargetRect
        var firstSleeps: [TimeInterval] = []
        var logs: [String] = []
        let slowFullScreenOps = WindowFrameOperations(
            readFrame: { firstFrame },
            setSize: { firstFrame.size = $0; return true },
            setPosition: { firstFrame.origin = $0; return true },
            sleep: { firstSleeps.append($0) },
            readFullScreen: { false }, // 模拟 macOS 一直未在 1.5 秒内把 AXFullScreen 标成 true
            setFullScreen: { _ in true }
        )
        let secondNormalOps = WindowFrameOperations(
            readFrame: { secondFrame },
            setSize: { secondFrame.size = $0; return true },
            setPosition: { secondFrame.origin = $0; return true },
            sleep: { _ in }
        )
        let secondTarget = CGRect(x: 600, y: 240, width: 800, height: 600)
        slowConfirmManager.seedPulledWindowForTesting(
            windowIdentifier: 7202,
            ownerProcessIdentifier: 5202,
            applicationName: "SampleApp",
            windowTitle: "动画慢窗口",
            originalQuartzFrame: externalWindowedFrame,
            wasFullScreen: true,
            simulatedOperations: slowFullScreenOps
        )
        slowConfirmManager.seedPulledWindowForTesting(
            windowIdentifier: 7203,
            ownerProcessIdentifier: 5203,
            applicationName: "备忘录",
            windowTitle: "后续窗口",
            originalQuartzFrame: secondTarget,
            wasFullScreen: false,
            simulatedOperations: secondNormalOps
        )

        let moved = slowConfirmManager.restorePulledWindowsForTesting(
            virtualBounds: virtualBounds,
            fallbackFrameProvider: { size in CGRect(x: 500, y: 300, width: size.width, height: size.height) },
            logSink: { logs.append($0) }
        )
        XCTAssertEqual(moved, [7202, 7203], "前一个窗口恢复全屏确认超时不应影响后续窗口恢复")
        XCTAssertEqual(firstSleeps.reduce(0, +), 1.5, accuracy: 0.05)
        XCTAssertEqual(secondFrame, secondTarget)
        XCTAssertFalse(logs.isEmpty)
    }

    func testRefitPulledWindowsKeepsSetButNotLandedRecordAndRemovesFailedRecord() {
        let manager = WindowAndApplicationManager()
        let widenedTargetRect = CGRect(x: -550, y: 30, width: 550, height: 902)

        // 9101：仍在虚拟屏上正常重新铺满（landed） -> 保留记录
        var landedFrame = virtualTargetRect
        let landedOps = WindowFrameOperations(
            readFrame: { landedFrame },
            setSize: { landedFrame.size = $0; return true },
            setPosition: { landedFrame.origin = $0; return true },
            sleep: { _ in }
        )

        // 9102：设置有返回成功但读回位置不在虚拟屏（setButNotLanded） -> 保留记录
        let offScreenFrame = externalWindowedFrame
        let setButNotLandedOps = WindowFrameOperations(
            readFrame: { offScreenFrame },
            setSize: { _ in true },
            setPosition: { _ in false },
            sleep: { _ in }
        )

        // 9103：所有设置接口都返回失败（failed，窗口已关闭或进程退出） -> 删除记录
        let failedOps = WindowFrameOperations(
            readFrame: { nil },
            setSize: { _ in false },
            setPosition: { _ in false },
            sleep: { _ in }
        )

        manager.seedPulledWindowForTesting(
            windowIdentifier: 9101,
            ownerProcessIdentifier: 6101,
            applicationName: "备忘录",
            windowTitle: "仍在手机屏",
            originalQuartzFrame: CGRect(x: 100, y: 100, width: 700, height: 500),
            wasFullScreen: false,
            simulatedOperations: landedOps
        )
        manager.seedPulledWindowForTesting(
            windowIdentifier: 9102,
            ownerProcessIdentifier: 6102,
            applicationName: "SampleApp",
            windowTitle: "被挪走但仍存活",
            originalQuartzFrame: externalWindowedFrame,
            wasFullScreen: true,
            simulatedOperations: setButNotLandedOps
        )
        manager.seedPulledWindowForTesting(
            windowIdentifier: 9103,
            ownerProcessIdentifier: 6103,
            applicationName: "Safari",
            windowTitle: "已关闭窗口",
            originalQuartzFrame: CGRect(x: 300, y: 200, width: 900, height: 600),
            wasFullScreen: false,
            simulatedOperations: failedOps
        )

        manager.refitPulledWindowsForTesting(targetRect: widenedTargetRect)

        XCTAssertEqual(
            manager.pulledWindowIdentifiersForTesting(),
            [9101, 9102],
            "refitPulledWindows 应只删除 failed 记录，保留 landed 和 setButNotLanded 记录"
        )
        XCTAssertEqual(landedFrame, widenedTargetRect)
        let keptSnapshot = manager.pulledWindowSnapshotForTesting(windowIdentifier: 9102)
        XCTAssertEqual(keptSnapshot?.originalQuartzFrame, externalWindowedFrame)
        XCTAssertEqual(keptSnapshot?.wasFullScreen, true)
    }

    func testRepullRecentlyRestoredWindowsPreservesWasFullScreenAcrossDisconnectAndReconnect() {
        let manager = WindowAndApplicationManager()
        var currentFrame = externalScreenBounds
        var isFullScreen = true
        var isPositionSettable = false
        var fullScreenTransitions: [Bool] = []

        let operations = WindowFrameOperations(
            readFrame: { currentFrame },
            setSize: { size in
                guard !isFullScreen else { return true }
                currentFrame.size = size
                return true
            },
            setPosition: { origin in
                guard isPositionSettable else { return false }
                currentFrame.origin = origin
                return true
            },
            sleep: { _ in },
            readFullScreen: { isFullScreen },
            isFullScreenSettable: { true },
            setFullScreen: { targetFullScreen in
                fullScreenTransitions.append(targetFullScreen)
                isFullScreen = targetFullScreen
                if targetFullScreen {
                    isPositionSettable = false
                    // 模拟 macOS 1.5s 确认时尚处于窗口化或刚开始放大，稍后扩满整块外接屏
                    currentFrame = self.externalScreenBounds
                } else {
                    isPositionSettable = true
                    currentFrame = self.externalWindowedFrame
                }
                return true
            },
            isPositionSettable: { isPositionSettable }
        )

        // 第 1 次拉取：外接屏全屏 -> 退出全屏 -> 移到虚拟屏
        let firstPull = manager.pullSimulatedAXWindowForTesting(
            windowIdentifier: 9201,
            ownerProcessIdentifier: 12739,
            applicationName: "SampleApp",
            windowTitle: "SampleApp",
            virtualBounds: virtualBounds,
            targetRect: virtualTargetRect,
            operations: operations
        )
        XCTAssertTrue(firstPull.pullResult.moved)
        XCTAssertEqual(manager.pulledWindowSnapshotForTesting(windowIdentifier: 9201)?.wasFullScreen, true)
        XCTAssertEqual(
            manager.pulledWindowSnapshotForTesting(windowIdentifier: 9201)?.originalQuartzFrame,
            externalWindowedFrame
        )

        // 第 1 次断开：放回外接屏窗口化位置并恢复全屏，写入 recentlyRestoredWindows
        let restoredIDs = manager.restorePulledWindowsForTesting(
            virtualBounds: virtualBounds,
            recordForReconnect: true,
            fallbackFrameProvider: { size in CGRect(x: 500, y: 300, width: size.width, height: size.height) }
        )
        XCTAssertEqual(restoredIDs, [9201])
        XCTAssertTrue(isFullScreen)
        XCTAssertEqual(currentFrame, externalScreenBounds)

        let recentSnapshot = manager.recentlyRestoredWindowSnapshotForTesting(windowIdentifier: 9201)
        XCTAssertEqual(recentSnapshot?.wasFullScreen, true, "recentlyRestoredWindows 必须保留 wasFullScreen")
        XCTAssertEqual(recentSnapshot?.originalQuartzFrame, externalWindowedFrame)

        // 重连后自动拉回：窗口此时又是全屏，走同样的退出全屏流程拉回虚拟屏，并继续保留 wasFullScreen=true
        let broughtBack = manager.repullRecentlyRestoredWindowsForTesting(
            virtualBounds: virtualBounds,
            targetRect: virtualTargetRect,
            isPersonAway: true
        )
        XCTAssertEqual(broughtBack, 1)
        XCTAssertFalse(isFullScreen)
        XCTAssertEqual(currentFrame, virtualTargetRect)
        XCTAssertTrue(manager.recentlyRestoredWindowIdentifiersForTesting().isEmpty)

        let repulledSnapshot = manager.pulledWindowSnapshotForTesting(windowIdentifier: 9201)
        XCTAssertEqual(repulledSnapshot?.wasFullScreen, true, "重连拉回后新记录仍须保留 wasFullScreen=true")
        XCTAssertEqual(repulledSnapshot?.originalQuartzFrame, externalWindowedFrame)
        XCTAssertEqual(fullScreenTransitions, [false, true, false])

        // 第 2 次断开：依然能放回原窗口化位置并再次恢复全屏
        let secondRestoredIDs = manager.restorePulledWindowsForTesting(
            virtualBounds: virtualBounds,
            recordForReconnect: true,
            fallbackFrameProvider: { size in CGRect(x: 500, y: 300, width: size.width, height: size.height) }
        )
        XCTAssertEqual(secondRestoredIDs, [9201])
        XCTAssertTrue(isFullScreen)
        XCTAssertEqual(fullScreenTransitions, [false, true, false, true])

        // 补充验证：断开时 1.5s 内全屏动画尚未把 frame 扩到整屏（记录的是窗口化 frame），
        // 重连前动画才完成扩满同块外接屏 -> 重连拉回仍能识别并保留 wasFullScreen=true。
        let delayedAnimManager = WindowAndApplicationManager()
        var delayedFrame = externalScreenBounds
        var delayedFS = true
        var delayedPosSettable = false
        var expandImmediatelyOnSetFullScreen = false
        let delayedOps = WindowFrameOperations(
            readFrame: { delayedFrame },
            setSize: { size in
                guard !delayedFS else { return true }
                delayedFrame.size = size
                return true
            },
            setPosition: { origin in
                guard delayedPosSettable else { return false }
                delayedFrame.origin = origin
                return true
            },
            sleep: { _ in },
            readFullScreen: { delayedFS },
            isFullScreenSettable: { true },
            setFullScreen: { targetFS in
                if targetFS {
                    // 断开恢复时先返回 true，但模拟 1.5s 轮询期间 AXFullScreen 与整屏尺寸稍后才落定
                    if expandImmediatelyOnSetFullScreen {
                        delayedFS = true
                        delayedPosSettable = false
                        delayedFrame = self.externalScreenBounds
                    }
                } else {
                    delayedFS = false
                    delayedPosSettable = true
                    delayedFrame = self.externalWindowedFrame
                }
                return true
            },
            isPositionSettable: { delayedPosSettable }
        )

        XCTAssertTrue(
            delayedAnimManager.pullSimulatedAXWindowForTesting(
                windowIdentifier: 9202,
                ownerProcessIdentifier: 12740,
                applicationName: "SampleApp",
                windowTitle: "SampleApp",
                virtualBounds: virtualBounds,
                targetRect: virtualTargetRect,
                operations: delayedOps
            ).pullResult.moved
        )
        _ = delayedAnimManager.restorePulledWindowsForTesting(
            virtualBounds: virtualBounds,
            recordForReconnect: true,
            fallbackFrameProvider: { size in CGRect(x: 500, y: 300, width: size.width, height: size.height) }
        )
        // 断开恢复返回后，动画才完成：窗口在同块外接屏上进入全屏
        delayedFS = true
        delayedPosSettable = false
        delayedFrame = externalScreenBounds
        expandImmediatelyOnSetFullScreen = true

        let delayedBroughtBack = delayedAnimManager.repullRecentlyRestoredWindowsForTesting(
            virtualBounds: virtualBounds,
            targetRect: virtualTargetRect,
            isPersonAway: true
        )
        XCTAssertEqual(delayedBroughtBack, 1)
        XCTAssertEqual(
            delayedAnimManager.pulledWindowSnapshotForTesting(windowIdentifier: 9202)?.wasFullScreen,
            true
        )
        XCTAssertEqual(
            delayedAnimManager.pulledWindowSnapshotForTesting(windowIdentifier: 9202)?.originalQuartzFrame,
            externalWindowedFrame
        )
    }

    func testFailedSubsequentPullPreservesExistingPulledWindowRecord() {
        let manager = WindowAndApplicationManager()
        var seededFrame = virtualTargetRect
        let seededOps = WindowFrameOperations(
            readFrame: { seededFrame },
            setSize: { size in
                seededFrame.size = size
                return true
            },
            setPosition: { origin in
                seededFrame.origin = origin
                return true
            },
            sleep: { _ in }
        )

        // 先放一条已拉到手机屏、带外接屏原始 frame 的记录（使用模拟 AX 操作）
        manager.seedPulledWindowForTesting(
            windowIdentifier: 9301,
            ownerProcessIdentifier: 12741,
            applicationName: "SampleApp",
            windowTitle: "SampleApp 主窗口",
            originalQuartzFrame: externalWindowedFrame,
            wasFullScreen: false,
            simulatedOperations: seededOps
        )
        let initialSnapshot = manager.pulledWindowSnapshotForTesting(windowIdentifier: 9301)
        XCTAssertNotNil(initialSnapshot)

        // 失败情况 1：设置接口返回成功但窗口没移动（setButNotLanded）
        let setButNotLandedOps = WindowFrameOperations(
            readFrame: { self.externalScreenBounds },
            setSize: { _ in true },
            setPosition: { _ in false },
            sleep: { _ in }
        )
        let notLandedPull = manager.pullSimulatedAXWindowForTesting(
            windowIdentifier: 9301,
            ownerProcessIdentifier: 12741,
            applicationName: "SampleApp",
            windowTitle: "SampleApp 主窗口",
            virtualBounds: virtualBounds,
            targetRect: virtualTargetRect,
            operations: setButNotLandedOps
        )
        XCTAssertFalse(notLandedPull.pullResult.moved)
        XCTAssertEqual(notLandedPull.activateMessage, "SampleApp 的窗口没能移到手机屏")
        let afterNotLanded = manager.pulledWindowSnapshotForTesting(windowIdentifier: 9301)
        XCTAssertNotNil(afterNotLanded, "再次拉取没移成时，已有的 pulledWindows 记录不能被删掉")
        XCTAssertEqual(afterNotLanded?.originalQuartzFrame, externalWindowedFrame)
        XCTAssertEqual(afterNotLanded?.wasFullScreen, false)
        XCTAssertEqual(afterNotLanded, initialSnapshot)

        // 失败情况 2：窗口处于全屏且退不出全屏（不可设置与轮询超时）
        let stuckFullScreenUnsettableOps = WindowFrameOperations(
            readFrame: { self.virtualBounds },
            setSize: { _ in true },
            setPosition: { _ in false },
            sleep: { _ in },
            readFullScreen: { true },
            isFullScreenSettable: { false },
            setFullScreen: { _ in false },
            isPositionSettable: { false }
        )
        let fullScreenUnsettablePull = manager.pullSimulatedAXWindowForTesting(
            windowIdentifier: 9301,
            ownerProcessIdentifier: 12741,
            applicationName: "SampleApp",
            windowTitle: "SampleApp 主窗口",
            virtualBounds: virtualBounds,
            targetRect: virtualTargetRect,
            operations: stuckFullScreenUnsettableOps
        )
        XCTAssertFalse(fullScreenUnsettablePull.pullResult.moved)
        XCTAssertEqual(
            fullScreenUnsettablePull.activateMessage,
            "SampleApp 正在全屏显示，没能退出全屏。请先在 Mac 上退出全屏再试"
        )
        let afterFullScreenFailure = manager.pulledWindowSnapshotForTesting(windowIdentifier: 9301)
        XCTAssertNotNil(afterFullScreenFailure, "退出全屏失败时，已有的 pulledWindows 记录不能被删掉")
        XCTAssertEqual(afterFullScreenFailure?.originalQuartzFrame, externalWindowedFrame)
        XCTAssertEqual(afterFullScreenFailure?.wasFullScreen, false)
        XCTAssertEqual(afterFullScreenFailure, initialSnapshot)

        // 同时验证原本 wasFullScreen = true 的已有记录在两种失败下同样保持原样
        manager.seedPulledWindowForTesting(
            windowIdentifier: 9302,
            ownerProcessIdentifier: 12742,
            applicationName: "SampleApp",
            windowTitle: "SampleApp 全屏拉取窗口",
            originalQuartzFrame: externalWindowedFrame,
            wasFullScreen: true,
            simulatedOperations: seededOps
        )
        let initialFullScreenSeedSnapshot = manager.pulledWindowSnapshotForTesting(windowIdentifier: 9302)

        let stuckFullScreenTimeoutOps = WindowFrameOperations(
            readFrame: { self.virtualBounds },
            setSize: { _ in true },
            setPosition: { _ in false },
            sleep: { _ in },
            readFullScreen: { true },
            isFullScreenSettable: { true },
            setFullScreen: { _ in true },
            isPositionSettable: { false }
        )
        XCTAssertFalse(
            manager.pullSimulatedAXWindowForTesting(
                windowIdentifier: 9302,
                ownerProcessIdentifier: 12742,
                applicationName: "SampleApp",
                windowTitle: "SampleApp 全屏拉取窗口",
                virtualBounds: virtualBounds,
                targetRect: virtualTargetRect,
                operations: setButNotLandedOps
            ).pullResult.moved
        )
        XCTAssertEqual(
            manager.pulledWindowSnapshotForTesting(windowIdentifier: 9302)?.originalQuartzFrame,
            externalWindowedFrame
        )
        XCTAssertEqual(
            manager.pulledWindowSnapshotForTesting(windowIdentifier: 9302)?.wasFullScreen,
            true
        )

        XCTAssertFalse(
            manager.pullSimulatedAXWindowForTesting(
                windowIdentifier: 9302,
                ownerProcessIdentifier: 12742,
                applicationName: "SampleApp",
                windowTitle: "SampleApp 全屏拉取窗口",
                virtualBounds: virtualBounds,
                targetRect: virtualTargetRect,
                operations: stuckFullScreenTimeoutOps
            ).pullResult.moved
        )
        let afterTimeoutSnapshot = manager.pulledWindowSnapshotForTesting(windowIdentifier: 9302)
        XCTAssertNotNil(afterTimeoutSnapshot)
        XCTAssertEqual(afterTimeoutSnapshot?.originalQuartzFrame, externalWindowedFrame)
        XCTAssertEqual(afterTimeoutSnapshot?.wasFullScreen, true)
        XCTAssertEqual(afterTimeoutSnapshot, initialFullScreenSeedSnapshot)
    }

    func testSelectPrimaryOrdinaryWindowSkipsLeadingAXApplicationAndPicksFirstStandardOrDialogWindow() {
        // 1. 纯选择函数验证：第一个是 AXApplication、第二个是标准窗口、第三个也是标准窗口 -> 按原顺序选第二个
        let candidates = [
            AXWindowCandidate(element: "app-self", role: "AXApplication", subrole: nil),
            AXWindowCandidate(element: "standard-1", role: "AXWindow", subrole: "AXStandardWindow"),
            AXWindowCandidate(element: "standard-2", role: "AXWindow", subrole: "AXStandardWindow")
        ]
        XCTAssertEqual(
            WindowAndApplicationManager.selectPrimaryOrdinaryWindow(from: candidates),
            "standard-1"
        )

        // 对话框子角色（AXDialog）同样属于普通可移动窗口，浮动面板则跳过
        let dialogCandidates = [
            AXWindowCandidate(element: "floating", role: "AXWindow", subrole: "AXFloatingWindow"),
            AXWindowCandidate(element: "dialog-1", role: "AXWindow", subrole: "AXDialog")
        ]
        XCTAssertEqual(
            WindowAndApplicationManager.selectPrimaryOrdinaryWindow(from: dialogCandidates),
            "dialog-1"
        )

        // 2. 端到端激活拉取路径验证：绝不触碰排在前面的 AXApplication 元素，而是移动第二个标准窗口
        let manager = WindowAndApplicationManager()
        var bogusSetAttempted = false
        let bogusAppElementOps = WindowFrameOperations(
            readFrame: { nil },
            setSize: { _ in
                bogusSetAttempted = true
                return false
            },
            setPosition: { _ in
                bogusSetAttempted = true
                return false
            },
            sleep: { _ in }
        )

        var realWindowFrame = externalWindowedFrame
        let realWindowOps = WindowFrameOperations(
            readFrame: { realWindowFrame },
            setSize: { size in
                realWindowFrame.size = size
                return true
            },
            setPosition: { origin in
                realWindowFrame.origin = origin
                return true
            },
            sleep: { _ in }
        )

        var sleptIntervals: [TimeInterval] = []
        let outcome = manager.activateAndPullSimulatedApplicationForTesting(
            processIdentifier: 12739,
            bundleIdentifier: "com.example.samplehost.desktop",
            applicationName: "SampleApp",
            virtualBounds: virtualBounds,
            targetRect: virtualTargetRect,
            readCandidates: {
                [
                    AXWindowCandidate(
                        element: .init(
                            windowIdentifier: 9400,
                            windowTitle: "应用元素本身",
                            operations: bogusAppElementOps
                        ),
                        role: "AXApplication",
                        subrole: nil
                    ),
                    AXWindowCandidate(
                        element: .init(
                            windowIdentifier: 9401,
                            windowTitle: "SampleApp 主窗口",
                            operations: realWindowOps
                        ),
                        role: "AXWindow",
                        subrole: "AXStandardWindow"
                    )
                ]
            },
            sleep: { sleptIntervals.append($0) }
        )

        XCTAssertTrue(outcome.response.succeeded)
        XCTAssertEqual(outcome.response.message, "已激活并铺满手机屏")
        XCTAssertFalse(bogusSetAttempted, "不能拿排在前面的 AXApplication 元素去设置位置或尺寸")
        XCTAssertEqual(realWindowFrame, virtualTargetRect)
        XCTAssertTrue(sleptIntervals.isEmpty, "第一次读取就命中标准窗口时不应额外等待")
        XCTAssertEqual(manager.pulledWindowIdentifiersForTesting(), [9401])
        XCTAssertEqual(
            manager.pulledWindowSnapshotForTesting(windowIdentifier: 9401)?.originalQuartzFrame,
            externalWindowedFrame
        )
    }

    func testActivateAndPullPollsUpToOnePointFiveSecondsAndFailsWithClearNoticeAndTitleFreeDiagnosticWhenOnlyNonOrdinaryElementsExist() {
        let deadOps = WindowFrameOperations(
            readFrame: { nil },
            setSize: { _ in false },
            setPosition: { _ in false },
            sleep: { _ in }
        )

        // 情况 1：真机复现——列表里只有 1 个 AXApplication 元素
        let manager1 = WindowAndApplicationManager()
        var sleeps1: [TimeInterval] = []
        var logs1: [String] = []
        var readCount1 = 0
        let secretTitle1 = "私密项目文档标题_绝不能进日志"

        let outcome1 = manager1.activateAndPullSimulatedApplicationForTesting(
            processIdentifier: 12739,
            bundleIdentifier: "com.example.samplehost.desktop",
            applicationName: "SampleApp",
            virtualBounds: virtualBounds,
            targetRect: virtualTargetRect,
            timeout: 1.5,
            pollInterval: 0.1,
            readCandidates: {
                readCount1 += 1
                return [
                    AXWindowCandidate(
                        element: .init(
                            windowIdentifier: 37114,
                            windowTitle: secretTitle1,
                            operations: deadOps
                        ),
                        role: "AXApplication",
                        subrole: nil
                    )
                ]
            },
            sleep: { sleeps1.append($0) },
            logSink: { logs1.append($0) }
        )

        XCTAssertFalse(outcome1.response.succeeded)
        XCTAssertEqual(
            outcome1.response.message,
            "SampleApp 已激活，但辅助功能里找不到它的窗口，暂时没法移到手机屏"
        )
        let totalSlept1 = sleeps1.reduce(0, +)
        XCTAssertEqual(totalSlept1, 1.5, accuracy: 0.001, "应轮询满 1.5 秒才判定找不到标准窗口")
        XCTAssertGreaterThanOrEqual(readCount1, 15)
        XCTAssertEqual(
            logs1,
            ["[Window] com.example.samplehost.desktop 的辅助功能窗口列表里没有标准窗口（共 1 个元素：AXApplication）"]
        )
        XCTAssertFalse(
            logs1.joined(separator: "\n").contains(secretTitle1),
            "诊断日志只允许写元素数量和角色/子角色，绝不能包含窗口标题"
        )
        XCTAssertTrue(manager1.pulledWindowIdentifiersForTesting().isEmpty)

        // 情况 2：列表里只有 AXApplication 和浮动面板（非标准、非对话框子角色）
        let manager2 = WindowAndApplicationManager()
        var sleeps2: [TimeInterval] = []
        var logs2: [String] = []
        let secretTitle2 = "悬浮速记面板秘密标题"

        let outcome2 = manager2.activateAndPullSimulatedApplicationForTesting(
            processIdentifier: 12740,
            bundleIdentifier: "com.example.samplehost.desktop",
            applicationName: "SampleApp",
            virtualBounds: virtualBounds,
            targetRect: virtualTargetRect,
            timeout: 1.5,
            pollInterval: 0.1,
            readCandidates: {
                [
                    AXWindowCandidate(
                        element: .init(
                            windowIdentifier: 37115,
                            windowTitle: secretTitle1,
                            operations: deadOps
                        ),
                        role: "AXApplication",
                        subrole: nil
                    ),
                    AXWindowCandidate(
                        element: .init(
                            windowIdentifier: 37116,
                            windowTitle: secretTitle2,
                            operations: deadOps
                        ),
                        role: "AXWindow",
                        subrole: "AXFloatingWindow"
                    )
                ]
            },
            sleep: { sleeps2.append($0) },
            logSink: { logs2.append($0) }
        )

        XCTAssertFalse(outcome2.response.succeeded)
        XCTAssertEqual(
            outcome2.response.message,
            "SampleApp 已激活，但辅助功能里找不到它的窗口，暂时没法移到手机屏"
        )
        XCTAssertEqual(sleeps2.reduce(0, +), 1.5, accuracy: 0.001)
        XCTAssertEqual(
            logs2,
            ["[Window] com.example.samplehost.desktop 的辅助功能窗口列表里没有标准窗口（共 2 个元素：AXApplication, AXWindow/AXFloatingWindow）"]
        )
        let combinedLogs2 = logs2.joined(separator: "\n")
        XCTAssertFalse(combinedLogs2.contains(secretTitle1))
        XCTAssertFalse(combinedLogs2.contains(secretTitle2))
        XCTAssertTrue(manager2.pulledWindowIdentifiersForTesting().isEmpty)
    }

    func testActivateAndPullFindsStandardWindowAppearingOnThirdPollWithoutWaitingFullTimeout() {
        let manager = WindowAndApplicationManager()
        var windowFrame = externalWindowedFrame
        let windowOps = WindowFrameOperations(
            readFrame: { windowFrame },
            setSize: { size in
                windowFrame.size = size
                return true
            },
            setPosition: { origin in
                windowFrame.origin = origin
                return true
            },
            sleep: { _ in }
        )

        var readCount = 0
        var sleptIntervals: [TimeInterval] = []
        var logs: [String] = []

        let outcome = manager.activateAndPullSimulatedApplicationForTesting(
            processIdentifier: 12739,
            bundleIdentifier: "com.example.samplehost.desktop",
            applicationName: "SampleApp",
            virtualBounds: virtualBounds,
            targetRect: virtualTargetRect,
            timeout: 1.5,
            pollInterval: 0.1,
            readCandidates: {
                readCount += 1
                if readCount < 3 {
                    // 第 1 次、第 2 次读取为空（模拟应用刚激活正在切空间或从隐藏恢复）
                    return []
                }
                // 第 3 次读取出现标准窗口
                return [
                    AXWindowCandidate(
                        element: .init(
                            windowIdentifier: 9501,
                            windowTitle: "SampleApp 主窗口",
                            operations: windowOps
                        ),
                        role: "AXWindow",
                        subrole: "AXStandardWindow"
                    )
                ]
            },
            sleep: { sleptIntervals.append($0) },
            logSink: { logs.append($0) }
        )

        XCTAssertTrue(outcome.response.succeeded)
        XCTAssertEqual(outcome.response.message, "已激活并铺满手机屏")
        XCTAssertEqual(readCount, 3, "第 3 次读取出现标准窗口后应立即选中停止轮询")
        XCTAssertEqual(sleptIntervals.count, 2, "第 3 次读取即命中，中间只应等待 2 次 0.1 秒")
        let totalSlept = sleptIntervals.reduce(0, +)
        XCTAssertEqual(totalSlept, 0.2, accuracy: 0.001)
        XCTAssertLessThan(totalSlept, 1.5, "命中后不能等满 1.5 秒")
        XCTAssertEqual(windowFrame, virtualTargetRect)
        XCTAssertTrue(logs.isEmpty, "成功找到窗口时不应打印找不到窗口的诊断日志")
        XCTAssertEqual(manager.pulledWindowIdentifiersForTesting(), [9501])
    }

    func testFullScreenExitWaitsUntilWindowReappearsInApplicationWindowsBeforeReadingWindowedFrameAndMoving() {
        // 复现全屏退出时序 1：setFullScreen(false) 后 readFullScreen 很快变成 false、
        // 位置属性也变为可设置，但前 6 次轮询全屏退出过渡尚未结束（列表中只有 AXUnknown，原窗口未回到列表），
        // 到第 7 次轮询过渡才结束并恢复为窗口化尺寸。
        let manager = WindowAndApplicationManager()
        let transitionalFrame = CGRect(x: 0, y: 0, width: 2560, height: 1440)
        var currentFrame = transitionalFrame
        var isFullScreen = true
        var isPositionSettable = false
        var transitionFinished = true
        var transitionCheckCount = 0
        var settledAfterTransition = false
        var mutationAttemptedBeforeTransitionAndSettle = false
        var sleptIntervals: [TimeInterval] = []

        let operations = WindowFrameOperations(
            readFrame: { currentFrame },
            setSize: { size in
                if !transitionFinished || !settledAfterTransition {
                    mutationAttemptedBeforeTransitionAndSettle = true
                }
                currentFrame.size = size
                return true
            },
            setPosition: { origin in
                if !transitionFinished || !settledAfterTransition {
                    mutationAttemptedBeforeTransitionAndSettle = true
                }
                currentFrame.origin = origin
                return true
            },
            sleep: { duration in
                sleptIntervals.append(duration)
                if transitionFinished && abs(duration - 0.3) < 0.001 {
                    settledAfterTransition = true
                }
            },
            readFullScreen: { isFullScreen },
            isFullScreenSettable: { true },
            setFullScreen: { targetFullScreen in
                if !targetFullScreen {
                    // 模拟 0.05s 内 AXFullScreen 已变 false 且位置可设置，但全屏过渡尚未结束
                    isFullScreen = false
                    isPositionSettable = true
                    transitionFinished = false
                }
                return true
            },
            isPositionSettable: { isPositionSettable },
            isFullScreenTransitionFinished: {
                transitionCheckCount += 1
                if transitionCheckCount >= 7 {
                    transitionFinished = true
                    currentFrame = self.externalWindowedFrame
                }
                return transitionFinished
            }
        )

        let outcome = manager.pullSimulatedAXWindowForTesting(
            windowIdentifier: 9601,
            ownerProcessIdentifier: 13801,
            applicationName: "文本编辑",
            windowTitle: "未命名",
            virtualBounds: virtualBounds,
            targetRect: virtualTargetRect,
            operations: operations
        )

        XCTAssertTrue(outcome.pullResult.moved)
        XCTAssertEqual(outcome.activateMessage, "已激活并铺满手机屏")
        XCTAssertEqual(transitionCheckCount, 7, "应持续轮询到全屏退出过渡结束为止")
        XCTAssertFalse(
            mutationAttemptedBeforeTransitionAndSettle,
            "setPosition 和 setSize 只能在全屏过渡结束并完成 0.3 秒稳定等待之后才调用"
        )
        XCTAssertEqual(sleptIntervals.count, 7, "6 次 0.1 秒过渡轮询 + 1 次 0.3 秒退出动画稳定等待")
        XCTAssertEqual(sleptIntervals.last ?? 0, 0.3, accuracy: 0.001)
        XCTAssertEqual(currentFrame, virtualTargetRect)

        let snapshot = manager.pulledWindowSnapshotForTesting(windowIdentifier: 9601)
        XCTAssertEqual(
            snapshot?.originalQuartzFrame,
            externalWindowedFrame,
            "originalQuartzFrame 必须在全屏过渡结束并等完 0.3 秒之后读取窗口化尺寸，不能记成过渡画面尺寸"
        )
        XCTAssertEqual(snapshot?.wasFullScreen, true)
    }

    func testFullScreenExitProceedsAfterTimeoutWithWarningLogWhenExitedAndPositionSettableButNeverRelisted() {
        let manager = WindowAndApplicationManager()
        var currentFrame = externalScreenBounds
        var isFullScreen = true
        var isPositionSettable = false
        var sleptIntervals: [TimeInterval] = []
        var logs: [String] = []

        let operations = WindowFrameOperations(
            readFrame: { currentFrame },
            setSize: { size in
                currentFrame.size = size
                return true
            },
            setPosition: { origin in
                currentFrame.origin = origin
                return true
            },
            sleep: { sleptIntervals.append($0) },
            readFullScreen: { isFullScreen },
            isFullScreenSettable: { true },
            setFullScreen: { targetFullScreen in
                if !targetFullScreen {
                    isFullScreen = false
                    isPositionSettable = true
                    currentFrame = self.externalWindowedFrame
                }
                return true
            },
            isPositionSettable: { isPositionSettable },
            isFullScreenTransitionFinished: { false }
        )

        let outcome = manager.pullSimulatedAXWindowForTesting(
            windowIdentifier: 9602,
            ownerProcessIdentifier: 13802,
            applicationName: "文本编辑",
            windowTitle: "未命名",
            virtualBounds: virtualBounds,
            targetRect: virtualTargetRect,
            operations: operations,
            logSink: { logs.append($0) }
        )

        XCTAssertTrue(outcome.pullResult.moved, "已退出全屏且位置可设置时，2.5 秒内过渡未结束仍应继续尝试移动")
        XCTAssertEqual(outcome.activateMessage, "已激活并铺满手机屏")
        XCTAssertEqual(sleptIntervals.reduce(0, +), 2.5, accuracy: 0.001)
        XCTAssertTrue(
            logs.contains("[Window] 文本编辑 的窗口退出全屏后 2.5 秒内过渡没有结束，仍尝试移动"),
            "应打印超时过渡没有结束仍尝试移动的日志，实际日志：\(logs)"
        )
        XCTAssertEqual(currentFrame, virtualTargetRect)

        let snapshot = manager.pulledWindowSnapshotForTesting(windowIdentifier: 9602)
        XCTAssertEqual(snapshot?.originalQuartzFrame, externalWindowedFrame)
        XCTAssertEqual(snapshot?.wasFullScreen, true)
    }

    func testFullScreenExitStillFailsWithUnchangedNoticeWhenRemainingFullScreen() {
        let manager = WindowAndApplicationManager()
        var setAttempted = false
        var sleptIntervals: [TimeInterval] = []
        var logs: [String] = []

        let stillFullScreenOps = WindowFrameOperations(
            readFrame: { self.externalScreenBounds },
            setSize: { _ in
                setAttempted = true
                return true
            },
            setPosition: { _ in
                setAttempted = true
                return true
            },
            sleep: { sleptIntervals.append($0) },
            readFullScreen: { true },
            isFullScreenSettable: { true },
            setFullScreen: { _ in true },
            isPositionSettable: { true },
            isFullScreenTransitionFinished: { true }
        )

        let outcome = manager.pullSimulatedAXWindowForTesting(
            windowIdentifier: 9603,
            ownerProcessIdentifier: 13803,
            applicationName: "文本编辑",
            windowTitle: "未命名",
            virtualBounds: virtualBounds,
            targetRect: virtualTargetRect,
            operations: stillFullScreenOps,
            logSink: { logs.append($0) }
        )

        XCTAssertFalse(outcome.pullResult.moved)
        XCTAssertEqual(
            outcome.activateMessage,
            "文本编辑 正在全屏显示，没能退出全屏。请先在 Mac 上退出全屏再试"
        )
        XCTAssertEqual(sleptIntervals.reduce(0, +), 2.5, accuracy: 0.001)
        XCTAssertFalse(setAttempted, "未退出全屏时不能尝试移动或调整窗口尺寸")
        XCTAssertFalse(
            logs.joined(separator: "\n").contains("过渡没有结束"),
            "仍处于全屏时不应打印过渡没有结束的继续移动日志"
        )
        XCTAssertTrue(manager.pulledWindowIdentifiersForTesting().isEmpty)
    }

    func testIsFullScreenTransitionFinishedPurePredicateCoversAllWindowListCombinations() {
        // 1. [原窗口/标准窗口, 其他/Unknown] -> 未结束（Koala 激活路径真机复现的并存状态）
        XCTAssertFalse(
            WindowAndApplicationManager.isFullScreenTransitionFinished(
                in: [
                    FullScreenTransitionWindowEntry(isTargetWindow: true, subrole: "AXStandardWindow"),
                    FullScreenTransitionWindowEntry(isTargetWindow: false, subrole: "AXUnknown")
                ]
            )
        )

        // 2. [其他/Unknown] -> 未结束
        XCTAssertFalse(
            WindowAndApplicationManager.isFullScreenTransitionFinished(
                in: [
                    FullScreenTransitionWindowEntry(isTargetWindow: false, subrole: "AXUnknown")
                ]
            )
        )

        // 3. [原窗口/标准窗口] -> 已结束
        XCTAssertTrue(
            WindowAndApplicationManager.isFullScreenTransitionFinished(
                in: [
                    FullScreenTransitionWindowEntry(isTargetWindow: true, subrole: "AXStandardWindow")
                ]
            )
        )

        // 4. [原窗口/标准窗口, 其他/浮动面板] -> 已结束
        XCTAssertTrue(
            WindowAndApplicationManager.isFullScreenTransitionFinished(
                in: [
                    FullScreenTransitionWindowEntry(isTargetWindow: true, subrole: "AXStandardWindow"),
                    FullScreenTransitionWindowEntry(isTargetWindow: false, subrole: "AXFloatingWindow")
                ]
            )
        )

        // 5. 空列表 -> 未结束
        XCTAssertFalse(
            WindowAndApplicationManager.isFullScreenTransitionFinished(in: [])
        )

        // 6. 没有 Unknown 但原窗口不在列表里 -> 未结束
        XCTAssertFalse(
            WindowAndApplicationManager.isFullScreenTransitionFinished(
                in: [
                    FullScreenTransitionWindowEntry(isTargetWindow: false, subrole: "AXStandardWindow")
                ]
            )
        )
    }

    func testFullScreenExitWaitsUntilAXUnknownPlaceholderDisappearsEvenWhenTargetWindowStaysInList() {
        // 复现 Studio serve 20ms 逐帧追踪现象：
        // activate + kAXMinimizedAttribute=false + setFullScreen(false) 后，
        // 原窗口元素一直留在列表里、readFullScreen 已为 false、位置也可设置、frame 已缩回窗口化尺寸，
        // 但列表里同时多出一个 AXUnknown 过渡元素，直到第 6 次轮询 AXUnknown 消失后过渡才真正结束。
        let manager = WindowAndApplicationManager()
        var currentFrame = externalScreenBounds
        var isFullScreen = true
        var isPositionSettable = false
        var currentWindowEntries: [FullScreenTransitionWindowEntry] = [
            FullScreenTransitionWindowEntry(isTargetWindow: true, subrole: "AXStandardWindow")
        ]
        var pollCount = 0
        var settledAfterTransition = false
        var setPositionOrSizeCalledTooEarly = false
        var sleptIntervals: [TimeInterval] = []

        let operations = WindowFrameOperations(
            readFrame: { currentFrame },
            setSize: { size in
                let finished = WindowAndApplicationManager.isFullScreenTransitionFinished(in: currentWindowEntries)
                if !finished || !settledAfterTransition {
                    setPositionOrSizeCalledTooEarly = true
                }
                currentFrame.size = size
                return true
            },
            setPosition: { origin in
                let finished = WindowAndApplicationManager.isFullScreenTransitionFinished(in: currentWindowEntries)
                if !finished || !settledAfterTransition {
                    setPositionOrSizeCalledTooEarly = true
                }
                currentFrame.origin = origin
                return true
            },
            sleep: { duration in
                sleptIntervals.append(duration)
                if WindowAndApplicationManager.isFullScreenTransitionFinished(in: currentWindowEntries),
                   abs(duration - 0.3) < 0.001 {
                    settledAfterTransition = true
                }
            },
            readFullScreen: { isFullScreen },
            isFullScreenSettable: { true },
            setFullScreen: { targetFullScreen in
                if !targetFullScreen {
                    isFullScreen = false
                    isPositionSettable = true
                    currentFrame = self.externalWindowedFrame
                    // 原窗口仍在列表里，但同时存在 AXUnknown 过渡元素
                    currentWindowEntries = [
                        FullScreenTransitionWindowEntry(isTargetWindow: true, subrole: "AXStandardWindow"),
                        FullScreenTransitionWindowEntry(isTargetWindow: false, subrole: "AXUnknown")
                    ]
                }
                return true
            },
            isPositionSettable: { isPositionSettable },
            isFullScreenTransitionFinished: {
                pollCount += 1
                if pollCount >= 6 {
                    // 第 6 次轮询时 AXUnknown 过渡元素消失，只剩原窗口
                    currentWindowEntries = [
                        FullScreenTransitionWindowEntry(isTargetWindow: true, subrole: "AXStandardWindow")
                    ]
                }
                return WindowAndApplicationManager.isFullScreenTransitionFinished(in: currentWindowEntries)
            }
        )

        let outcome = manager.pullSimulatedAXWindowForTesting(
            windowIdentifier: 9701,
            ownerProcessIdentifier: 13901,
            applicationName: "文本编辑",
            windowTitle: "未命名",
            virtualBounds: virtualBounds,
            targetRect: virtualTargetRect,
            operations: operations
        )

        XCTAssertTrue(outcome.pullResult.moved)
        XCTAssertEqual(outcome.activateMessage, "已激活并铺满手机屏")
        XCTAssertEqual(pollCount, 6, "原窗口虽一直在列表里，仍须等到 AXUnknown 消失（第 6 次轮询）才算过渡结束")
        XCTAssertFalse(
            setPositionOrSizeCalledTooEarly,
            "设置位置和尺寸只允许发生在 AXUnknown 消失、过渡结束并完成 0.3 秒稳定等待之后"
        )
        XCTAssertEqual(sleptIntervals.count, 6, "5 次 0.1 秒轮询 + 1 次 0.3 秒稳定等待")
        XCTAssertEqual(sleptIntervals.last ?? 0, 0.3, accuracy: 0.001)
        XCTAssertEqual(currentFrame, virtualTargetRect)

        let snapshot = manager.pulledWindowSnapshotForTesting(windowIdentifier: 9701)
        XCTAssertEqual(snapshot?.originalQuartzFrame, externalWindowedFrame)
        XCTAssertEqual(snapshot?.wasFullScreen, true)
    }
}
