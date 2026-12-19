import ApplicationServices
import CoreGraphics
import Foundation
import XCTest
@testable import KoalaMacKit
@testable import KoalaShared

final class OverflowingPanelWideningTests: XCTestCase {
    private let portraitVirtualBounds = CGRect(x: -526, y: 0, width: 526, height: 1068)

    // MARK: - OverflowingPanelPlanner Pure Unit Tests

    func testAttachedSheetPushesMainWindowRightAndWidensAfterTwoSnapshotsWithoutRepeating() {
        var planner = OverflowingPanelPlanner()

        // 复现真机测量：NSOpenPanel beginSheetModal 宽 837 pt，左边对齐手机屏左边缘 (-526)，
        // 主窗口 (id=100) 被 macOS 往右推 155 pt 到 x=-371。
        let pushedPrimaryWindow = OverflowingPanelPlanner.WindowEntry(
            windowID: 100,
            ownerPID: 4200,
            ownerName: "TestApp",
            bounds: CGRect(x: -371, y: 25, width: 526, height: 1043),
            layer: 0
        )
        let attachedSheet = OverflowingPanelPlanner.WindowEntry(
            windowID: 200,
            ownerPID: 4200,
            ownerName: "TestApp",
            bounds: CGRect(x: -526, y: 55, width: 837, height: 520),
            layer: 0
        )

        let preWidenSnapshot = OverflowingPanelPlanner.Snapshot(
            virtualDisplayBounds: portraitVirtualBounds,
            currentDisplayLogicalWidth: 526,
            requiredMinimumLogicalWidth: 0,
            pulledApplicationPIDs: [4200],
            pulledWindowIdentifiers: [100],
            windows: [pushedPrimaryWindow, attachedSheet]
        )

        // 防抖：第 1 次快照不放宽
        XCTAssertEqual(planner.evaluate(preWidenSnapshot), .none)

        // 连续第 2 次快照请求临时放宽：837 + 16 = 853 -> 取偶数 854
        XCTAssertEqual(
            planner.evaluate(preWidenSnapshot),
            .widen(
                OverflowingPanelPlanner.WidenRequest(
                    targetLogicalWidth: 854,
                    panelWidth: 837,
                    panelWindowID: 200,
                    panelOwnerPID: 4200
                )
            )
        )
        XCTAssertTrue(planner.isTemporarilyWidened)
        XCTAssertEqual(planner.activeTemporaryLogicalWidth, 854)

        // 放宽生效后：手机屏变为 854 宽，主窗口重新铺满 854，挂着的 837 面板居中显示在手机屏内。
        // 同一个面板宽度未增加时，既不能重复请求放宽，也不能误判为“已无面板”而提前缩回 526。
        let widenedBounds = CGRect(x: -854, y: 0, width: 854, height: 1420)
        let refittedPrimary = OverflowingPanelPlanner.WindowEntry(
            windowID: 100,
            ownerPID: 4200,
            ownerName: "TestApp",
            bounds: CGRect(x: -854, y: 25, width: 854, height: 1395)
        )
        let centeredSheet = OverflowingPanelPlanner.WindowEntry(
            windowID: 200,
            ownerPID: 4200,
            ownerName: "TestApp",
            bounds: CGRect(x: -845.5, y: 55, width: 837, height: 520)
        )
        let postWidenSnapshot = OverflowingPanelPlanner.Snapshot(
            virtualDisplayBounds: widenedBounds,
            currentDisplayLogicalWidth: 854,
            requiredMinimumLogicalWidth: 0,
            pulledApplicationPIDs: [4200],
            pulledWindowIdentifiers: [100],
            windows: [refittedPrimary, centeredSheet]
        )
        for _ in 0..<4 {
            XCTAssertEqual(planner.evaluate(postWidenSnapshot), .none)
        }
        XCTAssertTrue(planner.isTemporarilyWidened)

        // 如果期间弹出更宽的面板（960 pt -> 960 + 16 = 976 pt），连续 2 次快照后可以再放宽一次
        let widerSheet = OverflowingPanelPlanner.WindowEntry(
            windowID: 201,
            ownerPID: 4200,
            ownerName: "TestApp",
            bounds: CGRect(x: -854, y: 55, width: 960, height: 600)
        )
        let widerSnapshot = OverflowingPanelPlanner.Snapshot(
            virtualDisplayBounds: widenedBounds,
            currentDisplayLogicalWidth: 854,
            requiredMinimumLogicalWidth: 0,
            pulledApplicationPIDs: [4200],
            pulledWindowIdentifiers: [100],
            windows: [refittedPrimary, centeredSheet, widerSheet]
        )
        XCTAssertEqual(planner.evaluate(widerSnapshot), .none)
        XCTAssertEqual(
            planner.evaluate(widerSnapshot),
            .widen(
                OverflowingPanelPlanner.WidenRequest(
                    targetLogicalWidth: 976,
                    panelWidth: 960,
                    panelWindowID: 201,
                    panelOwnerPID: 4200
                )
            )
        )
    }

    func testStandalonePanelAndOpenAndSavePanelServiceTriggerWidening() {
        // 1. 独立面板（NSOpenPanel.begin，同一 pid 的单独窗口，831 pt 宽 -> 831 + 16 = 847 -> 848 pt）
        var standalonePlanner = OverflowingPanelPlanner()
        let primary = OverflowingPanelPlanner.WindowEntry(
            windowID: 100,
            ownerPID: 5100,
            ownerName: "DemoApp",
            bounds: portraitVirtualBounds
        )
        let standaloneOpenPanel = OverflowingPanelPlanner.WindowEntry(
            windowID: 301,
            ownerPID: 5100,
            ownerName: "DemoApp",
            bounds: CGRect(x: -526, y: 80, width: 831, height: 540)
        )
        let standaloneSnapshot = OverflowingPanelPlanner.Snapshot(
            virtualDisplayBounds: portraitVirtualBounds,
            currentDisplayLogicalWidth: 526,
            requiredMinimumLogicalWidth: 0,
            pulledApplicationPIDs: [5100],
            pulledWindowIdentifiers: [100],
            windows: [primary, standaloneOpenPanel]
        )
        XCTAssertEqual(standalonePlanner.evaluate(standaloneSnapshot), .none)
        XCTAssertEqual(
            standalonePlanner.evaluate(standaloneSnapshot),
            .widen(
                OverflowingPanelPlanner.WidenRequest(
                    targetLogicalWidth: 848,
                    panelWidth: 831,
                    panelWindowID: 301,
                    panelOwnerPID: 5100
                )
            )
        )

        // 2. owner 为 Open and Save Panel Service 的面板（786 pt 宽 -> 786 + 16 = 802 pt）
        var servicePlanner = OverflowingPanelPlanner()
        let panelServiceWindow = OverflowingPanelPlanner.WindowEntry(
            windowID: 302,
            ownerPID: 9999,
            ownerName: "Open and Save Panel Service",
            bounds: CGRect(x: -526, y: 60, width: 786, height: 500)
        )
        let serviceSnapshot = OverflowingPanelPlanner.Snapshot(
            virtualDisplayBounds: portraitVirtualBounds,
            currentDisplayLogicalWidth: 526,
            requiredMinimumLogicalWidth: 0,
            pulledApplicationPIDs: [5100],
            pulledWindowIdentifiers: [100],
            windows: [primary, panelServiceWindow]
        )
        XCTAssertEqual(servicePlanner.evaluate(serviceSnapshot), .none)
        XCTAssertEqual(
            servicePlanner.evaluate(serviceSnapshot),
            .widen(
                OverflowingPanelPlanner.WidenRequest(
                    targetLogicalWidth: 802,
                    panelWidth: 786,
                    panelWindowID: 302,
                    panelOwnerPID: 9999
                )
            )
        )
    }

    func testNoOverflowAndSingleSnapshotDebounceDoNotTriggerAction() {
        var planner = OverflowingPanelPlanner()
        let primary = OverflowingPanelPlanner.WindowEntry(
            windowID: 100,
            ownerPID: 4200,
            bounds: portraitVirtualBounds
        )
        // 子窗口宽 480 <= 526，右边缘仅超出 1.5 pt（不超过 2 pt 阈值）：不应触发放宽
        let fittingDialog = OverflowingPanelPlanner.WindowEntry(
            windowID: 205,
            ownerPID: 4200,
            bounds: CGRect(x: -478.5, y: 120, width: 480, height: 320)
        )
        let noOverflowSnapshot = OverflowingPanelPlanner.Snapshot(
            virtualDisplayBounds: portraitVirtualBounds,
            currentDisplayLogicalWidth: 526,
            requiredMinimumLogicalWidth: 0,
            pulledApplicationPIDs: [4200],
            pulledWindowIdentifiers: [100],
            windows: [primary, fittingDialog]
        )
        for _ in 0..<4 {
            XCTAssertEqual(planner.evaluate(noOverflowSnapshot), .none)
        }

        // 只出现 1 次超出快照就消失：防抖计数清零，下次再只出现 1 次仍不放宽
        let overflowingPanel = OverflowingPanelPlanner.WindowEntry(
            windowID: 206,
            ownerPID: 4200,
            bounds: CGRect(x: -526, y: 80, width: 800, height: 500)
        )
        let singleOverflowSnapshot = OverflowingPanelPlanner.Snapshot(
            virtualDisplayBounds: portraitVirtualBounds,
            currentDisplayLogicalWidth: 526,
            requiredMinimumLogicalWidth: 0,
            pulledApplicationPIDs: [4200],
            pulledWindowIdentifiers: [100],
            windows: [primary, overflowingPanel]
        )
        XCTAssertEqual(planner.evaluate(singleOverflowSnapshot), .none)
        XCTAssertEqual(planner.evaluate(noOverflowSnapshot), .none)
        XCTAssertEqual(planner.evaluate(singleOverflowSnapshot), .none)
        XCTAssertFalse(planner.isTemporarilyWidened)
    }

    func testPanelCloseRequiresTwoConsecutiveClearSnapshotsBeforeRestoring() {
        var planner = OverflowingPanelPlanner()
        let primary526 = OverflowingPanelPlanner.WindowEntry(
            windowID: 100,
            ownerPID: 4200,
            bounds: portraitVirtualBounds
        )
        let sheet = OverflowingPanelPlanner.WindowEntry(
            windowID: 200,
            ownerPID: 4200,
            bounds: CGRect(x: -526, y: 55, width: 837, height: 520)
        )
        let openSnapshot = OverflowingPanelPlanner.Snapshot(
            virtualDisplayBounds: portraitVirtualBounds,
            currentDisplayLogicalWidth: 526,
            requiredMinimumLogicalWidth: 0,
            pulledApplicationPIDs: [4200],
            pulledWindowIdentifiers: [100],
            windows: [primary526, sheet]
        )
        XCTAssertEqual(planner.evaluate(openSnapshot), .none)
        guard case .widen = planner.evaluate(openSnapshot) else {
            return XCTFail("连续 2 次快照后应请求临时放宽")
        }

        let widenedBounds = CGRect(x: -854, y: 0, width: 854, height: 1420)
        let primary854 = OverflowingPanelPlanner.WindowEntry(
            windowID: 100,
            ownerPID: 4200,
            bounds: widenedBounds
        )
        let centeredSheet = OverflowingPanelPlanner.WindowEntry(
            windowID: 200,
            ownerPID: 4200,
            bounds: CGRect(x: -845.5, y: 55, width: 837, height: 520)
        )
        let clearOnWidenedSnapshot = OverflowingPanelPlanner.Snapshot(
            virtualDisplayBounds: widenedBounds,
            currentDisplayLogicalWidth: 854,
            requiredMinimumLogicalWidth: 0,
            pulledApplicationPIDs: [4200],
            pulledWindowIdentifiers: [100],
            windows: [primary854]
        )
        let stillOpenOnWidenedSnapshot = OverflowingPanelPlanner.Snapshot(
            virtualDisplayBounds: widenedBounds,
            currentDisplayLogicalWidth: 854,
            requiredMinimumLogicalWidth: 0,
            pulledApplicationPIDs: [4200],
            pulledWindowIdentifiers: [100],
            windows: [primary854, centeredSheet]
        )

        // 只消失 1 次快照后又出现：不能恢复，且清零恢复计数
        XCTAssertEqual(planner.evaluate(clearOnWidenedSnapshot), .none)
        XCTAssertEqual(planner.evaluate(stillOpenOnWidenedSnapshot), .none)
        XCTAssertEqual(planner.evaluate(clearOnWidenedSnapshot), .none)

        // 真正关闭后第 2 次连续干净快照：触发恢复到 526
        XCTAssertEqual(
            planner.evaluate(clearOnWidenedSnapshot),
            .restore(
                OverflowingPanelPlanner.RestoreRequest(
                    targetLogicalWidth: 526,
                    previousTemporaryLogicalWidth: 854,
                    triggeringPanelWidth: 837,
                    triggeringPanelWindowID: 200
                )
            )
        )
        XCTAssertFalse(planner.isTemporarilyWidened)
        XCTAssertEqual(planner.evaluate(clearOnWidenedSnapshot), .none)
    }

    func testRestoreReturnsToBaseMinimumWidth740InsteadOf526() {
        var planner = OverflowingPanelPlanner()
        let base740Bounds = CGRect(x: -740, y: 0, width: 740, height: 1420)
        let primary740 = OverflowingPanelPlanner.WindowEntry(
            windowID: 100,
            ownerPID: 4200,
            bounds: CGRect(x: -691.5, y: 25, width: 740, height: 1395)
        )
        let sheet837 = OverflowingPanelPlanner.WindowEntry(
            windowID: 210,
            ownerPID: 4200,
            bounds: CGRect(x: -740, y: 55, width: 837, height: 520)
        )

        let openSnapshot = OverflowingPanelPlanner.Snapshot(
            virtualDisplayBounds: base740Bounds,
            currentDisplayLogicalWidth: 740,
            requiredMinimumLogicalWidth: 740,
            pulledApplicationPIDs: [4200],
            pulledWindowIdentifiers: [100],
            windows: [primary740, sheet837]
        )
        XCTAssertEqual(planner.evaluate(openSnapshot), .none)
        XCTAssertEqual(
            planner.evaluate(openSnapshot),
            .widen(
                OverflowingPanelPlanner.WidenRequest(
                    targetLogicalWidth: 854,
                    panelWidth: 837,
                    panelWindowID: 210,
                    panelOwnerPID: 4200
                )
            )
        )

        let widenedBounds = CGRect(x: -854, y: 0, width: 854, height: 1420)
        let primary854 = OverflowingPanelPlanner.WindowEntry(
            windowID: 100,
            ownerPID: 4200,
            bounds: widenedBounds
        )
        let closedSnapshot = OverflowingPanelPlanner.Snapshot(
            virtualDisplayBounds: widenedBounds,
            currentDisplayLogicalWidth: 854,
            requiredMinimumLogicalWidth: 740,
            pulledApplicationPIDs: [4200],
            pulledWindowIdentifiers: [100],
            windows: [primary854]
        )
        XCTAssertEqual(planner.evaluate(closedSnapshot), .none)
        XCTAssertEqual(
            planner.evaluate(closedSnapshot),
            .restore(
                OverflowingPanelPlanner.RestoreRequest(
                    targetLogicalWidth: 740,
                    previousTemporaryLogicalWidth: 854,
                    triggeringPanelWidth: 837,
                    triggeringPanelWindowID: 210
                )
            )
        )
    }

    func testCeiling1420NotifiesOnlyOnceAndDoesNotSpamEveryTick() {
        var planner = OverflowingPanelPlanner()
        let ceilingBounds = CGRect(x: -1420, y: 0, width: 1420, height: 1420)
        let primary = OverflowingPanelPlanner.WindowEntry(
            windowID: 100,
            ownerPID: 4200,
            bounds: ceilingBounds
        )
        let oversizedPanel = OverflowingPanelPlanner.WindowEntry(
            windowID: 501,
            ownerPID: 4200,
            bounds: CGRect(x: -1420, y: 60, width: 1560, height: 700)
        )
        let snapshot = OverflowingPanelPlanner.Snapshot(
            virtualDisplayBounds: ceilingBounds,
            currentDisplayLogicalWidth: 1420,
            requiredMinimumLogicalWidth: 1420,
            viewportBaseLogicalWidth: 1420,
            pulledApplicationPIDs: [4200],
            pulledWindowIdentifiers: [100],
            windows: [primary, oversizedPanel]
        )

        XCTAssertEqual(planner.evaluate(snapshot), .none)
        XCTAssertEqual(
            planner.evaluate(snapshot),
            .notifyCeilingExceeded(
                OverflowingPanelPlanner.CeilingNotice(
                    panelWidth: 1560,
                    panelWindowID: 501,
                    panelOwnerPID: 4200,
                    ceilingLogicalWidth: 1420
                )
            )
        )
        // 后续每 0.5 秒轮询都不能重复刷提示
        for _ in 0..<8 {
            XCTAssertEqual(planner.evaluate(snapshot), .none)
        }
    }

    func testCandidateFilteringExcludesPrimaryWindowOtherAppsSmallWindowsNonLayerZeroAndDisjointWindows() {
        var planner = OverflowingPanelPlanner()

        // 1. 拉取记录里的主窗口本身即使更宽或右边缘超出，也不算面板候选
        let oversizedPrimaryItself = OverflowingPanelPlanner.WindowEntry(
            windowID: 100,
            ownerPID: 4200,
            ownerName: "PulledApp",
            bounds: CGRect(x: -526, y: 0, width: 900, height: 1068),
            layer: 0
        )
        // 2. 其他未拉取应用的窗口即使跨到手机屏上，也不算候选
        let unrelatedAppWindow = OverflowingPanelPlanner.WindowEntry(
            windowID: 601,
            ownerPID: 8888,
            ownerName: "Safari",
            bounds: CGRect(x: -500, y: 40, width: 920, height: 700),
            layer: 0
        )
        // 3. 非 layer 0 窗口不算候选
        let nonLayerZeroOverlay = OverflowingPanelPlanner.WindowEntry(
            windowID: 602,
            ownerPID: 4200,
            ownerName: "PulledApp",
            bounds: CGRect(x: -526, y: 40, width: 900, height: 600),
            layer: 3
        )
        // 4. 宽或高 <= 40 pt 的小浮层不算候选
        let thinBanner = OverflowingPanelPlanner.WindowEntry(
            windowID: 603,
            ownerPID: 4200,
            ownerName: "PulledApp",
            bounds: CGRect(x: -526, y: 40, width: 820, height: 40),
            layer: 0
        )
        // 5. 同一个应用在 Mac 主屏上、与手机屏不相交的窗口不算候选
        let mainScreenWindow = OverflowingPanelPlanner.WindowEntry(
            windowID: 604,
            ownerPID: 4200,
            ownerName: "PulledApp",
            bounds: CGRect(x: 120, y: 80, width: 1100, height: 760),
            layer: 0
        )

        let snapshot = OverflowingPanelPlanner.Snapshot(
            virtualDisplayBounds: portraitVirtualBounds,
            currentDisplayLogicalWidth: 526,
            requiredMinimumLogicalWidth: 0,
            pulledApplicationPIDs: [4200],
            pulledWindowIdentifiers: [100],
            windows: [
                oversizedPrimaryItself,
                unrelatedAppWindow,
                nonLayerZeroOverlay,
                thinBanner,
                mainScreenWindow
            ]
        )

        for _ in 0..<4 {
            XCTAssertEqual(planner.evaluate(snapshot), .none)
        }
        XCTAssertFalse(planner.isTemporarilyWidened)

        // 同时验证 CGWindowList 字典解析能安全跳过 >= 2^32 的窗口号与非 layer 0 项
        let validBounds = CGRect(x: -526, y: 50, width: 837, height: 520).dictionaryRepresentation
        let rawEntries: [[String: Any]] = [
            [
                kCGWindowLayer as String: 0,
                kCGWindowNumber as String: NSNumber(value: Int64(1) << 33),
                kCGWindowOwnerPID as String: 4200,
                kCGWindowBounds as String: validBounds
            ],
            [
                kCGWindowLayer as String: 25,
                kCGWindowNumber as String: 700,
                kCGWindowOwnerPID as String: 4200,
                kCGWindowBounds as String: validBounds
            ],
            [
                kCGWindowLayer as String: 0,
                kCGWindowNumber as String: 701,
                kCGWindowOwnerPID as String: 4200,
                kCGWindowOwnerName as String: "PulledApp",
                kCGWindowBounds as String: validBounds
            ]
        ]
        let parsed = OverflowingPanelPlanner.parseLayerZeroWindows(from: rawEntries)
        XCTAssertEqual(parsed.map(\.windowID), [701])
    }

    // MARK: - MacStreamServer & WindowAndApplicationManager Wiring Tests

    func testTemporaryWideningDoesNotPolluteMinimumWidthAndRestoreRefitsPushedPrimaryWindow() throws {
        let fixture = ServerFixture()
        let channel = try fixture.authenticateVirtualSession()

        // 还没有拉取窗口时，监控定时器不应启动
        XCTAssertFalse(fixture.server.isOverflowingPanelMonitorRunningForTesting())

        let secretWindowTitle = "绝密客户合同目录_不得写入日志"
        var simulatedFrame = CGRect(x: 0, y: 0, width: 526, height: 1068)
        var enforcesSheetMinWidth = false
        let operations = WindowFrameOperations(
            readFrame: { simulatedFrame },
            setSize: { newSize in
                // 模拟挂载着 837 pt 面板期间，应用主窗口被面板连带撑到 860 pt（大于临时放宽目标 854 pt + 1 pt），
                // 若未抑制 measuredMinimumWidth 更新，就会把 minimumWidth 污染成 860 并导致面板关闭后永远缩不回 526。
                if enforcesSheetMinWidth {
                    simulatedFrame.size = CGSize(width: max(860, newSize.width), height: newSize.height)
                } else {
                    simulatedFrame.size = newSize
                }
                return true
            },
            setPosition: { newOrigin in
                simulatedFrame.origin = newOrigin
                return true
            },
            sleep: { _ in }
        )

        fixture.server.windowManagerForTesting.seedPulledWindowForTesting(
            windowIdentifier: 9001,
            ownerProcessIdentifier: 6200,
            applicationName: "SampleApp",
            windowTitle: secretWindowTitle,
            originalQuartzFrame: CGRect(x: 200, y: 100, width: 1200, height: 800),
            minimumWidth: 0,
            simulatedOperations: operations
        )
        fixture.server.reconcileOverflowingPanelMonitorForTesting()
        XCTAssertTrue(fixture.server.isOverflowingPanelMonitorRunningForTesting())
        XCTAssertEqual(fixture.panelClock.scheduled.last?.delay, 0.5)

        // 面板弹出：主窗口被 macOS 往右推 155 pt，面板宽 837 pt 超出手机屏右边界
        enforcesSheetMinWidth = true
        simulatedFrame = CGRect(x: 155, y: 0, width: 526, height: 1068)
        var snapshotExecutedOnMonitorQueue = false
        fixture.windowSnapshots = { [weak fixture] in
            if fixture?.server.isOnOverflowingPanelMonitorQueueForTesting() == true {
                snapshotExecutedOnMonitorQueue = true
            }
            return [
                OverflowingPanelPlanner.WindowEntry(
                    windowID: 9001,
                    ownerPID: 6200,
                    ownerName: "SampleApp",
                    bounds: simulatedFrame
                ),
                OverflowingPanelPlanner.WindowEntry(
                    windowID: 9002,
                    ownerPID: 6200,
                    ownerName: "SampleApp",
                    bounds: CGRect(x: 0, y: 50, width: 837, height: 520)
                )
            ]
        }

        // 第 1 次 0.5s 采样：防抖不动作
        fixture.firePanelTick()
        XCTAssertEqual(fixture.server.displaySourceSnapshotForTesting()?.logicalWidth, 526)
        XCTAssertTrue(channel.activateResponses.isEmpty)
        XCTAssertTrue(snapshotExecutedOnMonitorQueue, "快照轮询必须在独立于编码器的监控串行队列上执行")

        // 第 2 次 0.5s 采样：临时放宽到 854 pt，主窗口重新铺满 854，手机收到临时放宽提示
        fixture.firePanelTick()
        XCTAssertEqual(fixture.server.displaySourceSnapshotForTesting()?.logicalWidth, 854)
        XCTAssertEqual(channel.displayConfigurations.last?.logicalWidth, 854)
        XCTAssertEqual(simulatedFrame.origin.x, 0, accuracy: 0.5)
        XCTAssertEqual(simulatedFrame.width, 860, accuracy: 0.5)
        XCTAssertEqual(
            fixture.server.windowManagerForTesting.requiredMinimumLogicalWidth(),
            0,
            "临时放宽期间重新铺满窗口绝不能污染拉取记录里的 minimumWidth"
        )
        XCTAssertEqual(channel.activateResponses.count, 1)
        XCTAssertEqual(channel.activateResponses.last?.succeeded, true)
        XCTAssertEqual(
            channel.activateResponses.last?.message,
            "弹出的面板宽 837 pt，手机屏已临时放宽到 854 pt，面板关闭后恢复"
        )

        // 面板关闭，同时模拟主窗口仍停在被推偏的位置 (x=155)：连续 2 次快照后恢复到 526 并把主窗口重新铺满
        enforcesSheetMinWidth = false
        simulatedFrame = CGRect(x: 155, y: 0, width: 526, height: 1068)
        fixture.windowSnapshots = {
            [
                OverflowingPanelPlanner.WindowEntry(
                    windowID: 9001,
                    ownerPID: 6200,
                    ownerName: "SampleApp",
                    bounds: simulatedFrame
                )
            ]
        }

        let responseCountBeforeRestore = channel.activateResponses.count
        fixture.firePanelTick()
        XCTAssertEqual(fixture.server.displaySourceSnapshotForTesting()?.logicalWidth, 854, "关闭后第 1 次快照不应立即恢复")

        fixture.firePanelTick()
        XCTAssertEqual(fixture.server.displaySourceSnapshotForTesting()?.logicalWidth, 526, "关闭后第 2 次快照应恢复到 526 pt")
        XCTAssertEqual(channel.displayConfigurations.last?.logicalWidth, 526)
        XCTAssertEqual(simulatedFrame.origin.x, 0, accuracy: 0.5, "恢复后主窗口必须回到手机屏原点重新铺满，不能停在被推右的位置")
        XCTAssertEqual(simulatedFrame.width, 526, accuracy: 0.5)
        XCTAssertEqual(fixture.server.windowManagerForTesting.requiredMinimumLogicalWidth(), 0)
        XCTAssertEqual(channel.activateResponses.count, responseCountBeforeRestore, "恢复宽度时不应给手机发提示")

        // 核对 [Display] 日志：放宽与恢复各一行，包含面板宽度、windowID 与前后宽度，且绝不包含窗口标题
        guard fixture.panelLogs.count == 2 else {
            return XCTFail("应记录放宽与恢复两行 [Display] 日志，实际收到 \(fixture.panelLogs.count) 行")
        }
        XCTAssertTrue(fixture.panelLogs[0].hasPrefix("[Display]"))
        XCTAssertTrue(fixture.panelLogs[0].contains("837"))
        XCTAssertTrue(fixture.panelLogs[0].contains("windowID=9002"))
        XCTAssertTrue(fixture.panelLogs[0].contains("526 -> 854"))
        XCTAssertTrue(fixture.panelLogs[1].hasPrefix("[Display]"))
        XCTAssertTrue(fixture.panelLogs[1].contains("windowID=9002"))
        XCTAssertTrue(fixture.panelLogs[1].contains("854 -> 526"))
        for line in fixture.panelLogs {
            XCTAssertFalse(line.contains(secretWindowTitle), "日志绝不能打印窗口标题")
        }
    }

    func testServerRestoresToBaseRequiredMinimumWidth740AndCeiling1420WarnsOnlyOnce() throws {
        let fixture = ServerFixture(initialLogicalWidth: 740, initialLogicalHeight: 1420)
        let channel = try fixture.authenticateVirtualSession()

        var primaryFrame = CGRect(x: 0, y: 0, width: 740, height: 1420)
        let operations = WindowFrameOperations(
            readFrame: { primaryFrame },
            setSize: { size in
                primaryFrame.size = CGSize(width: max(740, size.width), height: size.height)
                return true
            },
            setPosition: { origin in
                primaryFrame.origin = origin
                return true
            },
            sleep: { _ in }
        )
        fixture.server.windowManagerForTesting.seedPulledWindowForTesting(
            windowIdentifier: 9101,
            ownerProcessIdentifier: 6300,
            windowTitle: "不应进入日志的设置窗口",
            originalQuartzFrame: CGRect(x: 100, y: 100, width: 740, height: 900),
            minimumWidth: 740,
            simulatedOperations: operations
        )
        fixture.server.reconcileOverflowingPanelMonitorForTesting()

        // 1. 弹出 900 pt 面板 -> 放宽 740 -> 916 pt，关闭后恢复回 740 pt（而不是 526 pt）
        fixture.windowSnapshots = {
            [
                OverflowingPanelPlanner.WindowEntry(windowID: 9101, ownerPID: 6300, bounds: primaryFrame),
                OverflowingPanelPlanner.WindowEntry(
                    windowID: 9102,
                    ownerPID: 6300,
                    bounds: CGRect(x: 0, y: 40, width: 900, height: 560)
                )
            ]
        }
        fixture.firePanelTick()
        fixture.firePanelTick()
        XCTAssertEqual(fixture.server.displaySourceSnapshotForTesting()?.logicalWidth, 916)
        XCTAssertEqual(fixture.server.windowManagerForTesting.requiredMinimumLogicalWidth(), 740)
        XCTAssertEqual(channel.activateResponses.count, 1)
        XCTAssertEqual(
            channel.activateResponses.last?.message,
            "弹出的面板宽 900 pt，手机屏已临时放宽到 916 pt，面板关闭后恢复"
        )

        primaryFrame.origin.x = 110
        fixture.windowSnapshots = {
            [OverflowingPanelPlanner.WindowEntry(windowID: 9101, ownerPID: 6300, bounds: primaryFrame)]
        }
        fixture.firePanelTick()
        fixture.firePanelTick()
        XCTAssertEqual(fixture.server.displaySourceSnapshotForTesting()?.logicalWidth, 740)
        XCTAssertEqual(primaryFrame.origin.x, 0, accuracy: 0.5)
        XCTAssertEqual(primaryFrame.width, 740, accuracy: 0.5)
        XCTAssertEqual(channel.activateResponses.count, 1)

        // 2. 已经在 1420 上限、无法继续放宽时，只发一次上限提示（succeeded=false 以确保手机端展示提示）
        let ceilingFixture = ServerFixture(initialLogicalWidth: 1420, initialLogicalHeight: 1420)
        let ceilingChannel = try ceilingFixture.authenticateVirtualSession()
        ceilingFixture.server.windowManagerForTesting.seedPulledWindowForTesting(
            windowIdentifier: 9201,
            ownerProcessIdentifier: 6400,
            windowTitle: "宽窗口",
            originalQuartzFrame: CGRect(x: 100, y: 100, width: 1420, height: 900),
            minimumWidth: 1420,
            simulatedOperations: operations
        )
        ceilingFixture.server.reconcileOverflowingPanelMonitorForTesting()
        ceilingFixture.windowSnapshots = {
            [
                OverflowingPanelPlanner.WindowEntry(
                    windowID: 9201,
                    ownerPID: 6400,
                    bounds: CGRect(x: 0, y: 0, width: 1420, height: 1420)
                ),
                OverflowingPanelPlanner.WindowEntry(
                    windowID: 9202,
                    ownerPID: 6400,
                    bounds: CGRect(x: 0, y: 50, width: 1580, height: 680)
                )
            ]
        }

        for _ in 0..<6 {
            ceilingFixture.firePanelTick()
        }
        XCTAssertEqual(ceilingChannel.activateResponses.count, 1, "达 1420 上限时只能提示一次，不能每 0.5s 刷屏")
        XCTAssertEqual(ceilingChannel.activateResponses.first?.succeeded, false)
        XCTAssertEqual(
            ceilingChannel.activateResponses.first?.message,
            "弹出的面板宽 1580 pt，超过手机屏上限，右侧仍有部分超出"
        )
    }

    func testTimerStopsOnPhysicalDisplaySwitchAndOnSessionEnd() throws {
        let fixture = ServerFixture()
        fixture.catalog.displays = [Self.makePhysicalDisplay()]
        let channel = try fixture.authenticateVirtualSession()

        var frame = CGRect(x: 0, y: 0, width: 526, height: 1068)
        let operations = WindowFrameOperations(
            readFrame: { frame },
            setSize: { frame.size = $0; return true },
            setPosition: { frame.origin = $0; return true },
            sleep: { _ in }
        )
        fixture.server.windowManagerForTesting.seedPulledWindowForTesting(
            windowIdentifier: 9301,
            ownerProcessIdentifier: 6500,
            windowTitle: "测试窗口",
            originalQuartzFrame: CGRect(x: 100, y: 100, width: 800, height: 600),
            simulatedOperations: operations
        )
        fixture.server.reconcileOverflowingPanelMonitorForTesting()
        XCTAssertTrue(fixture.server.isOverflowingPanelMonitorRunningForTesting())
        let firstTimer = try XCTUnwrap(fixture.panelClock.scheduled.last)
        XCTAssertFalse(firstTimer.isCancelled())

        fixture.windowSnapshots = {
            [
                OverflowingPanelPlanner.WindowEntry(windowID: 9301, ownerPID: 6500, bounds: frame),
                OverflowingPanelPlanner.WindowEntry(
                    windowID: 9302,
                    ownerPID: 6500,
                    bounds: CGRect(x: 0, y: 40, width: 837, height: 520)
                )
            ]
        }

        // 先采样 1 次进入半防抖状态，随即切到实体屏：定时器必须立即取消并清空状态
        fixture.firePanelTick()
        channel.onMessage?(.displaySourceSelectionRequest(.init(
            requestID: 1,
            requestedTarget: .physicalDisplay(displayIdentifier: 5)
        )))
        fixture.server.flushSessionSetupQueueForTesting()
        XCTAssertFalse(fixture.server.isOverflowingPanelMonitorRunningForTesting())
        XCTAssertTrue(firstTimer.isCancelled())

        // 即使旧定时器闭包在切换后残余触发，也不得触发虚拟屏重建或发提示
        let rebuildCountDuringPhysical = fixture.virtualRebuildCount
        firstTimer.handler()
        fixture.server.flushOverflowingPanelMonitorForTesting()
        XCTAssertEqual(fixture.virtualRebuildCount, rebuildCountDuringPhysical)
        XCTAssertTrue(channel.activateResponses.isEmpty)

        // 切回虚拟屏并完成 ready 后，因仍有拉取窗口记录（test hook 模式未清空内存模拟记录），定时器重新挂载；
        // 随后断开会话：定时器必须在会话结束时停止。
        let physicalChangeID = try XCTUnwrap(channel.displaySourceResults.last?.changeID)
        channel.onMessage?(.displaySourceReady(.init(changeID: physicalChangeID)))
        fixture.server.flushSessionSetupQueueForTesting()
        channel.onMessage?(.displaySourceSelectionRequest(.init(
            requestID: 2,
            requestedTarget: .virtualDisplay
        )))
        fixture.server.flushSessionSetupQueueForTesting()
        let virtualChangeID = try XCTUnwrap(channel.displaySourceResults.last?.changeID)
        channel.onMessage?(.displaySourceReady(.init(changeID: virtualChangeID)))
        fixture.server.flushSessionSetupQueueForTesting()
        XCTAssertTrue(fixture.server.isOverflowingPanelMonitorRunningForTesting())
        let secondTimer = try XCTUnwrap(fixture.panelClock.scheduled.last)
        XCTAssertFalse(secondTimer.isCancelled())

        // 会话断开
        channel.onDisconnect?(nil)
        fixture.server.flushSessionSetupQueueForTesting()
        XCTAssertFalse(fixture.server.isOverflowingPanelMonitorRunningForTesting(), "会话结束时必须停掉面板监控定时器")
        XCTAssertTrue(secondTimer.isCancelled())

        let rebuildCountAfterDisconnect = fixture.virtualRebuildCount
        secondTimer.handler()
        fixture.server.flushOverflowingPanelMonitorForTesting()
        XCTAssertEqual(fixture.virtualRebuildCount, rebuildCountAfterDisconnect)
    }

    func testMonitorStopsAndRestoresDisplayWhenAllPulledWindowsLeaveVirtualDisplay() throws {
        let fixture = ServerFixture()
        _ = try fixture.authenticateVirtualSession()

        var frame: CGRect? = CGRect(x: 0, y: 0, width: 526, height: 1068)
        let operations = WindowFrameOperations(
            readFrame: { frame },
            setSize: { newSize in
                guard var current = frame else { return false }
                current.size = newSize
                frame = current
                return true
            },
            setPosition: { newOrigin in
                guard var current = frame else { return false }
                current.origin = newOrigin
                frame = current
                return true
            },
            sleep: { _ in }
        )
        fixture.server.windowManagerForTesting.seedPulledWindowForTesting(
            windowIdentifier: 9401,
            ownerProcessIdentifier: 6600,
            windowTitle: "临时拉取窗口",
            originalQuartzFrame: CGRect(x: 100, y: 100, width: 800, height: 600),
            simulatedOperations: operations
        )
        fixture.server.reconcileOverflowingPanelMonitorForTesting()
        XCTAssertTrue(fixture.server.isOverflowingPanelMonitorRunningForTesting())

        fixture.windowSnapshots = {
            [
                OverflowingPanelPlanner.WindowEntry(
                    windowID: 9401,
                    ownerPID: 6600,
                    bounds: frame ?? .zero
                ),
                OverflowingPanelPlanner.WindowEntry(
                    windowID: 9402,
                    ownerPID: 6600,
                    bounds: CGRect(x: 0, y: 40, width: 837, height: 520)
                )
            ]
        }
        fixture.firePanelTick()
        fixture.firePanelTick()
        XCTAssertEqual(fixture.server.displaySourceSnapshotForTesting()?.logicalWidth, 854)

        // 拉取窗口全部送回 Mac 主屏（不再有 pulledWindows）后，下一次轮询停掉定时器并将手机屏恢复回 526 pt
        _ = fixture.server.windowManagerForTesting.restorePulledWindowsForTesting(
            virtualBounds: CGRect(x: 0, y: 0, width: 854, height: 1420),
            recordForReconnect: false,
            fallbackFrameProvider: { size in CGRect(x: 300, y: 100, width: size.width, height: size.height) }
        )
        XCTAssertFalse(fixture.server.windowManagerForTesting.pulledWindowsMonitoringSummary().hasPulledWindows)

        fixture.firePanelTick()
        XCTAssertFalse(fixture.server.isOverflowingPanelMonitorRunningForTesting())
        XCTAssertEqual(fixture.server.displaySourceSnapshotForTesting()?.logicalWidth, 526)
    }

    // MARK: - Round 2 Fixes: Adjacent-Display Center Filter, Standalone Panel AX Repositioning, Pre-Shrink Cursor Warp, Restore Re-Measurement

    func testAdjacentDisplayWindowOverlappingOnlyEdgeStripWithCenterOutsideVirtualDisplayIsExcluded() {
        var planner = OverflowingPanelPlanner()
        let rightmostVirtualBounds = CGRect(x: 2560, y: 0, width: 526, height: 1068)
        let primaryOnVirtual = OverflowingPanelPlanner.WindowEntry(
            windowID: 100,
            ownerPID: 4200,
            ownerName: "PulledApp",
            bounds: rightmostVirtualBounds
        )
        // 主屏 (0..2560) 上的同应用大窗口，右边仅压过来 60 pt 到 2620，水平中心 midX = 2070 < 2560（在手机屏外）
        let leftMainScreenEdgeOverlapWindow = OverflowingPanelPlanner.WindowEntry(
            windowID: 650,
            ownerPID: 4200,
            ownerName: "PulledApp",
            bounds: CGRect(x: 1520, y: 80, width: 1100, height: 760)
        )
        // 右侧仅压进手机屏 46 pt（3040..3086）、水平中心 midX = 3490 > 3086 的窗口，同样不算候选
        let rightEdgeOverlapWindow = OverflowingPanelPlanner.WindowEntry(
            windowID: 651,
            ownerPID: 4200,
            ownerName: "PulledApp",
            bounds: CGRect(x: 3040, y: 80, width: 900, height: 700)
        )

        let snapshot = OverflowingPanelPlanner.Snapshot(
            virtualDisplayBounds: rightmostVirtualBounds,
            currentDisplayLogicalWidth: 526,
            requiredMinimumLogicalWidth: 0,
            pulledApplicationPIDs: [4200],
            pulledWindowIdentifiers: [100],
            windows: [primaryOnVirtual, leftMainScreenEdgeOverlapWindow, rightEdgeOverlapWindow]
        )

        XCTAssertTrue(OverflowingPanelPlanner.horizontallyOverflowingCandidateWindows(in: snapshot).isEmpty)
        for _ in 0..<4 {
            XCTAssertEqual(planner.evaluate(snapshot), .none)
        }
        XCTAssertFalse(planner.isTemporarilyWidened)
    }

    func testStandalonePanelTargetOriginCentersLeftAlignsAndClampsVertically() {
        let displayBounds = CGRect(x: 2560, y: 0, width: 848, height: 1420)

        // 1. 面板比屏窄：水平居中 x = 2560 + (848 - 831) / 2 = 2568.5，y 在可用区内保持 76 不变
        let shiftedPanel = CGRect(x: 2882, y: 76, width: 831, height: 952)
        let centered = WindowAndApplicationManager.standalonePanelTargetOrigin(
            panelFrame: shiftedPanel,
            displayBounds: displayBounds,
            menuBarHeight: 30
        )
        XCTAssertEqual(centered.x, 2568.5, accuracy: 0.01)
        XCTAssertEqual(centered.y, 76, accuracy: 0.01)

        // 2. 面板比屏宽：水平贴左 x = display.minX (2560)
        let ceilingDisplay = CGRect(x: 2560, y: 0, width: 1420, height: 1420)
        let widerThanCeilingPanel = CGRect(x: 2920, y: 80, width: 1560, height: 700)
        let leftAligned = WindowAndApplicationManager.standalonePanelTargetOrigin(
            panelFrame: widerThanCeilingPanel,
            displayBounds: ceilingDisplay,
            menuBarHeight: 30
        )
        XCTAssertEqual(leftAligned.x, 2560, accuracy: 0.01)
        XCTAssertEqual(leftAligned.y, 80, accuracy: 0.01)

        // 3. 顶部夹住：y 小于 minY + menuBarHeight 时夹到菜单栏下方
        let tooHighPanel = CGRect(x: 2800, y: 12, width: 600, height: 400)
        let topClamped = WindowAndApplicationManager.standalonePanelTargetOrigin(
            panelFrame: tooHighPanel,
            displayBounds: displayBounds,
            menuBarHeight: 37
        )
        XCTAssertEqual(topClamped.x, 2684, accuracy: 0.01)
        XCTAssertEqual(topClamped.y, 37, accuracy: 0.01)

        // 4. 底部夹住：y 大于 maxY - panelHeight 时上移到 1420 - 952 = 468
        let tooLowPanel = CGRect(x: 2800, y: 700, width: 600, height: 952)
        let bottomClamped = WindowAndApplicationManager.standalonePanelTargetOrigin(
            panelFrame: tooLowPanel,
            displayBounds: displayBounds,
            menuBarHeight: 30
        )
        XCTAssertEqual(bottomClamped.x, 2684, accuracy: 0.01)
        XCTAssertEqual(bottomClamped.y, 468, accuracy: 0.01)

        // 5. 顶层窗口与 AXSheet 角色判定：只允许顶层 AXWindow，拒绝 AXSheet 及挂载在其他窗口下的子元素
        XCTAssertTrue(
            WindowAndApplicationManager.isStandaloneTopLevelPanelAXElement(
                role: kAXWindowRole as String,
                subrole: kAXStandardWindowSubrole as String,
                parentRole: kAXApplicationRole as String
            )
        )
        XCTAssertTrue(
            WindowAndApplicationManager.isStandaloneTopLevelPanelAXElement(
                role: kAXWindowRole as String,
                subrole: kAXDialogSubrole as String,
                parentRole: nil
            )
        )
        XCTAssertFalse(
            WindowAndApplicationManager.isStandaloneTopLevelPanelAXElement(
                role: kAXSheetRole as String,
                subrole: nil
            )
        )
        XCTAssertFalse(
            WindowAndApplicationManager.isStandaloneTopLevelPanelAXElement(
                role: kAXWindowRole as String,
                subrole: kAXSheetRole as String
            )
        )
        XCTAssertFalse(
            WindowAndApplicationManager.isStandaloneTopLevelPanelAXElement(
                role: kAXWindowRole as String,
                subrole: kAXDialogSubrole as String,
                parentRole: kAXWindowRole as String
            )
        )
    }

    func testStandalonePanelShiftedOffScreenAfterWideningIsRepositionedIntoDisplayAndAttachedSheetIsNotMoved() throws {
        let fixture = ServerFixture(virtualDisplayOrigin: CGPoint(x: 2560, y: 0))
        fixture.server.standalonePanelMenuBarHeightForTesting = 30
        _ = try fixture.authenticateVirtualSession()

        let secretTitle = "机密文件夹选择面板_严禁写入日志"
        var primaryFrame = CGRect(x: 2560, y: 0, width: 526, height: 1068)
        let primaryOps = WindowFrameOperations(
            readFrame: { primaryFrame },
            setSize: { primaryFrame.size = $0; return true },
            setPosition: { primaryFrame.origin = $0; return true },
            sleep: { _ in }
        )
        fixture.server.windowManagerForTesting.seedPulledWindowForTesting(
            windowIdentifier: 9501,
            ownerProcessIdentifier: 6700,
            applicationName: "DemoApp",
            windowTitle: secretTitle,
            originalQuartzFrame: CGRect(x: 200, y: 100, width: 900, height: 700),
            simulatedOperations: primaryOps
        )
        fixture.server.reconcileOverflowingPanelMonitorForTesting()

        // 复现真机：NSOpenPanel.begin 独立面板初始在 (2560, 37, 831, 952)，手机屏放宽到 848 时被 macOS 挪到 (2882, 76, 831, 952)
        var standalonePanelFrame = CGRect(x: 2560, y: 37, width: 831, height: 952)
        var attachedSheetFrame = CGRect(x: 2882, y: 90, width: 831, height: 520)
        var standaloneMoveCount = 0
        var attachedSheetMoveCount = 0

        fixture.onRebuild = { [weak fixture] in
            // 仅在放宽那次模拟 macOS 把独立面板推到 (2882, 76)（右边 3713 > 3408）
            if fixture?.virtualRebuildCount == 2 {
                standalonePanelFrame.origin = CGPoint(x: 2882, y: 76)
            }
        }

        fixture.server.windowManagerForTesting.standalonePanelAXLookupForTesting = { _, windowID in
            switch windowID {
            case 9502:
                return WindowAndApplicationManager.StandalonePanelAXHandle(
                    windowID: 9502,
                    role: kAXWindowRole as String,
                    subrole: kAXStandardWindowSubrole as String,
                    parentRole: kAXApplicationRole as String,
                    readPosition: { standalonePanelFrame.origin },
                    setPosition: { newOrigin in
                        standaloneMoveCount += 1
                        standalonePanelFrame.origin = newOrigin
                        return true
                    }
                )
            case 9503:
                return WindowAndApplicationManager.StandalonePanelAXHandle(
                    windowID: 9503,
                    role: kAXSheetRole as String,
                    subrole: nil,
                    parentRole: kAXWindowRole as String,
                    readPosition: { attachedSheetFrame.origin },
                    setPosition: { newOrigin in
                        attachedSheetMoveCount += 1
                        attachedSheetFrame.origin = newOrigin
                        return true
                    }
                )
            default:
                return nil
            }
        }

        var includeOverflowingAttachedSheet = false
        fixture.windowSnapshots = {
            var entries = [
                OverflowingPanelPlanner.WindowEntry(windowID: 9501, ownerPID: 6700, bounds: primaryFrame),
                OverflowingPanelPlanner.WindowEntry(windowID: 9502, ownerPID: 6700, bounds: standalonePanelFrame)
            ]
            if includeOverflowingAttachedSheet {
                entries.append(
                    OverflowingPanelPlanner.WindowEntry(windowID: 9503, ownerPID: 6700, bounds: attachedSheetFrame)
                )
            }
            return entries
        }

        // 第 1 次采样防抖，不放宽也不提前挪动更宽的面板
        fixture.firePanelTick()
        XCTAssertEqual(fixture.server.displaySourceSnapshotForTesting()?.logicalWidth, 526)
        XCTAssertEqual(standaloneMoveCount, 0)

        // 第 2 次采样完成放宽到 848 pt，并立即把被 macOS 推到 2882 的独立面板挪回 (2568.5, 76)
        fixture.firePanelTick()
        XCTAssertEqual(fixture.server.displaySourceSnapshotForTesting()?.logicalWidth, 848)
        XCTAssertEqual(standaloneMoveCount, 1)
        XCTAssertEqual(standalonePanelFrame.origin.x, 2568.5, accuracy: 0.5)
        XCTAssertEqual(standalonePanelFrame.origin.y, 76, accuracy: 0.5)
        XCTAssertLessThanOrEqual(standalonePanelFrame.maxX, 2560 + 848)

        // 临时放宽期间同时出现超出的 AXSheet (id=9503)：绝不能挪动挂在窗口上的 AXSheet
        includeOverflowingAttachedSheet = true
        for _ in 0..<4 {
            fixture.firePanelTick()
        }
        XCTAssertEqual(attachedSheetMoveCount, 0, "挂在窗口上的 AXSheet 跟着父窗口走，绝不能通过 AX 挪动")
        XCTAssertEqual(standaloneMoveCount, 1, "已移回可视范围内的独立面板不应重复挪动")

        let moveLogs = fixture.panelLogs.filter { $0.contains("windowID=9502") && $0.hasPrefix("[Window]") }
        XCTAssertEqual(moveLogs.count, 1)
        XCTAssertTrue(moveLogs[0].contains("2882"))
        XCTAssertFalse(moveLogs[0].contains("9503"))
        for line in fixture.panelLogs {
            XCTAssertFalse(line.contains(secretTitle), "日志绝不能打印窗口标题")
        }
    }

    func testNarrowerPartiallyOverflowingStandalonePanelMovesDirectlyWithoutWideningAndCapsIneffectiveMovesAtTwo() throws {
        let fixture = ServerFixture(virtualDisplayOrigin: CGPoint(x: 2560, y: 0))
        fixture.server.standalonePanelMenuBarHeightForTesting = 30
        _ = try fixture.authenticateVirtualSession()
        let initialRebuildCount = fixture.virtualRebuildCount

        var primaryFrame = CGRect(x: 2560, y: 0, width: 526, height: 1068)
        let primaryOps = WindowFrameOperations(
            readFrame: { primaryFrame },
            setSize: { primaryFrame.size = $0; return true },
            setPosition: { primaryFrame.origin = $0; return true },
            sleep: { _ in }
        )
        fixture.server.windowManagerForTesting.seedPulledWindowForTesting(
            windowIdentifier: 9601,
            ownerProcessIdentifier: 6750,
            windowTitle: "测试主窗口",
            originalQuartzFrame: CGRect(x: 100, y: 100, width: 800, height: 600),
            simulatedOperations: primaryOps
        )
        fixture.server.reconcileOverflowingPanelMonitorForTesting()

        // 1. 宽 460 <= 526 的独立面板仅部分超出右边 (2780..3240 > 3086，中心 3010 在屏内)：直接挪回居中 x=2593，不放宽显示器
        var narrowerPanelFrame = CGRect(x: 2780, y: 120, width: 460, height: 360)
        var narrowerMoveCount = 0

        // 2. 顽固独立面板 (id=9603) 挪动不生效（位置始终停在 2760）：最多只尝试 2 次，绝不每 0.5s 反复挪
        let stubbornPanelFrame = CGRect(x: 2760, y: 150, width: 480, height: 360)
        var stubbornMoveAttempts = 0

        fixture.server.windowManagerForTesting.standalonePanelAXLookupForTesting = { _, windowID in
            switch windowID {
            case 9602:
                return WindowAndApplicationManager.StandalonePanelAXHandle(
                    windowID: 9602,
                    role: kAXWindowRole as String,
                    subrole: kAXDialogSubrole as String,
                    readPosition: { narrowerPanelFrame.origin },
                    setPosition: { newOrigin in
                        narrowerMoveCount += 1
                        narrowerPanelFrame.origin = newOrigin
                        return true
                    }
                )
            case 9603:
                return WindowAndApplicationManager.StandalonePanelAXHandle(
                    windowID: 9603,
                    role: kAXWindowRole as String,
                    subrole: kAXStandardWindowSubrole as String,
                    readPosition: { stubbornPanelFrame.origin },
                    setPosition: { _ in
                        stubbornMoveAttempts += 1
                        // 模拟设位置后窗口位置未变化（未生效）
                        return true
                    }
                )
            default:
                return nil
            }
        }

        fixture.windowSnapshots = {
            [
                OverflowingPanelPlanner.WindowEntry(windowID: 9601, ownerPID: 6750, bounds: primaryFrame),
                OverflowingPanelPlanner.WindowEntry(windowID: 9602, ownerPID: 6750, bounds: narrowerPanelFrame)
            ]
        }

        for _ in 0..<4 {
            fixture.firePanelTick()
        }
        XCTAssertEqual(fixture.virtualRebuildCount, initialRebuildCount, "本来就比手机屏窄的独立面板不应触发显示器放宽")
        XCTAssertEqual(fixture.server.displaySourceSnapshotForTesting()?.logicalWidth, 526)
        XCTAssertEqual(narrowerMoveCount, 1)
        XCTAssertEqual(narrowerPanelFrame.origin.x, 2593, accuracy: 0.5)
        XCTAssertEqual(narrowerPanelFrame.origin.y, 120, accuracy: 0.5)

        // 切换为位置挪不动的顽固面板，连续触发 8 次 0.5s 轮询，最多只能尝试 2 次
        fixture.windowSnapshots = {
            [
                OverflowingPanelPlanner.WindowEntry(windowID: 9601, ownerPID: 6750, bounds: primaryFrame),
                OverflowingPanelPlanner.WindowEntry(windowID: 9603, ownerPID: 6750, bounds: stubbornPanelFrame)
            ]
        }
        for _ in 0..<8 {
            fixture.firePanelTick()
        }
        XCTAssertEqual(stubbornMoveAttempts, 2, "同一面板挪动未生效时最多尝试 2 次，不能每 0.5 秒反复挪")
        XCTAssertEqual(fixture.virtualRebuildCount, initialRebuildCount)
    }

    func testSafeCursorPositionBeforeVirtualDisplayShrinkClampsOnlyVirtualDisplayEdgeOrOutOfBoundsCursor() {
        let oldBounds = CGRect(x: 2560, y: 0, width: 848, height: 1420)
        let newBounds = CGRect(x: 2560, y: 0, width: 526, height: 1048)

        // 1. 真机复现：点底部 Cancel 时 y=1170，缩回 526x1048 前上移到 maxY - 120 = 928，远离底边程序坞触发带
        let fromCancelButton = MacStreamServer.safeCursorPositionBeforeVirtualDisplayShrink(
            cursorLocation: CGPoint(x: 2800, y: 1170),
            oldDisplayBounds: oldBounds,
            newDisplayBounds: newBounds
        )
        XCTAssertEqual(fromCancelButton, CGPoint(x: 2800, y: 928))

        // 2. 右下角双方向超出旧/新范围：x 夹到 2560 + 526 - 40 = 3046，y 夹到 1048 - 120 = 928
        let fromBottomRight = MacStreamServer.safeCursorPositionBeforeVirtualDisplayShrink(
            cursorLocation: CGPoint(x: 3350, y: 1380),
            oldDisplayBounds: oldBounds,
            newDisplayBounds: newBounds
        )
        XCTAssertEqual(fromBottomRight, CGPoint(x: 3046, y: 928))

        // 3. 虽在新范围内但贴着左上边或底边：同样移进 [minX+40, maxX-40] x [minY+60, maxY-120] 安全区
        let nearTopLeftEdge = MacStreamServer.safeCursorPositionBeforeVirtualDisplayShrink(
            cursorLocation: CGPoint(x: 2570, y: 20),
            oldDisplayBounds: oldBounds,
            newDisplayBounds: newBounds
        )
        XCTAssertEqual(nearTopLeftEdge, CGPoint(x: 2600, y: 60))

        let nearBottomDockEdge = MacStreamServer.safeCursorPositionBeforeVirtualDisplayShrink(
            cursorLocation: CGPoint(x: 2800, y: 1045),
            oldDisplayBounds: oldBounds,
            newDisplayBounds: newBounds
        )
        XCTAssertEqual(nearBottomDockEdge, CGPoint(x: 2800, y: 928))

        // 4. 已经在新范围安全区内部：不移动光标
        XCTAssertNil(
            MacStreamServer.safeCursorPositionBeforeVirtualDisplayShrink(
                cursorLocation: CGPoint(x: 2800, y: 500),
                oldDisplayBounds: oldBounds,
                newDisplayBounds: newBounds
            )
        )

        // 5. 光标在 Mac 主屏或其他屏上：绝不能动它
        XCTAssertNil(
            MacStreamServer.safeCursorPositionBeforeVirtualDisplayShrink(
                cursorLocation: CGPoint(x: 1200, y: 1170),
                oldDisplayBounds: oldBounds,
                newDisplayBounds: newBounds
            )
        )
        XCTAssertNil(
            MacStreamServer.safeCursorPositionBeforeVirtualDisplayShrink(
                cursorLocation: CGPoint(x: 2559, y: 1047),
                oldDisplayBounds: oldBounds,
                newDisplayBounds: newBounds
            )
        )
    }

    func testRestoreWarpsCursorBeforeRebuildingVirtualDisplayAndLeavesOtherDisplayCursorUntouched() throws {
        let fixture = ServerFixture(virtualDisplayOrigin: CGPoint(x: 2560, y: 0))
        _ = try fixture.authenticateVirtualSession()

        var primaryFrame = CGRect(x: 2560, y: 0, width: 526, height: 1068)
        let primaryOps = WindowFrameOperations(
            readFrame: { primaryFrame },
            setSize: { primaryFrame.size = $0; return true },
            setPosition: { primaryFrame.origin = $0; return true },
            sleep: { _ in }
        )
        fixture.server.windowManagerForTesting.seedPulledWindowForTesting(
            windowIdentifier: 9701,
            ownerProcessIdentifier: 6800,
            windowTitle: "光标测试窗口",
            originalQuartzFrame: CGRect(x: 100, y: 100, width: 800, height: 600),
            simulatedOperations: primaryOps
        )
        fixture.server.reconcileOverflowingPanelMonitorForTesting()

        // 先通过 831 pt 面板把手机屏放宽到 848x1420
        fixture.windowSnapshots = {
            [
                OverflowingPanelPlanner.WindowEntry(windowID: 9701, ownerPID: 6800, bounds: primaryFrame),
                OverflowingPanelPlanner.WindowEntry(
                    windowID: 9702,
                    ownerPID: 6800,
                    bounds: CGRect(x: 2560, y: 60, width: 831, height: 520)
                )
            ]
        }
        fixture.firePanelTick()
        fixture.firePanelTick()
        XCTAssertEqual(fixture.server.displaySourceSnapshotForTesting()?.logicalWidth, 848)

        // 记录恢复时的调用顺序：必须在重新配置显示器 (rebuild) 之前先把光标移到安全点
        var simulatedCursor = CGPoint(x: 3120, y: 1170)
        var timeline: [String] = []
        var warpedDestinations: [CGPoint] = []
        fixture.server.cursorLocationProviderForTesting = { simulatedCursor }
        fixture.server.cursorWarpHandlerForTesting = { destination in
            warpedDestinations.append(destination)
            timeline.append("warp")
        }
        fixture.onRebuild = {
            timeline.append("rebuild")
        }

        // 面板关闭，触发缩回 526x1068（新安全区 x ∈ [2600, 3046], y ∈ [60, 948]）
        fixture.windowSnapshots = {
            [OverflowingPanelPlanner.WindowEntry(windowID: 9701, ownerPID: 6800, bounds: primaryFrame)]
        }
        fixture.firePanelTick()
        fixture.firePanelTick()

        XCTAssertEqual(fixture.server.displaySourceSnapshotForTesting()?.logicalWidth, 526)
        XCTAssertEqual(timeline, ["warp", "rebuild"], "恢复缩回时必须在重新配置显示器之前先把光标移回新范围安全区")
        XCTAssertEqual(warpedDestinations, [CGPoint(x: 3046, y: 948)])
        XCTAssertTrue(
            fixture.panelLogs.contains { $0.hasPrefix("[Display]") && $0.contains("光标") && $0.contains("3046") },
            "移动光标后应记录一行 [Display] 日志"
        )

        // 第 2 轮：光标在 Mac 主屏 (1400, 1170) 上时，恢复缩回绝不能移动光标
        fixture.onRebuild = nil
        fixture.windowSnapshots = {
            [
                OverflowingPanelPlanner.WindowEntry(windowID: 9701, ownerPID: 6800, bounds: primaryFrame),
                OverflowingPanelPlanner.WindowEntry(
                    windowID: 9703,
                    ownerPID: 6800,
                    bounds: CGRect(x: 2560, y: 60, width: 831, height: 520)
                )
            ]
        }
        fixture.firePanelTick()
        fixture.firePanelTick()
        XCTAssertEqual(fixture.server.displaySourceSnapshotForTesting()?.logicalWidth, 848)

        simulatedCursor = CGPoint(x: 1400, y: 1170)
        warpedDestinations.removeAll()
        fixture.windowSnapshots = {
            [OverflowingPanelPlanner.WindowEntry(windowID: 9701, ownerPID: 6800, bounds: primaryFrame)]
        }
        fixture.firePanelTick()
        fixture.firePanelTick()
        XCTAssertEqual(fixture.server.displaySourceSnapshotForTesting()?.logicalWidth, 526)
        XCTAssertTrue(warpedDestinations.isEmpty, "光标在其他显示器上时绝不能移动光标")
    }

    func testRestoreReMeasuresMinimumWidthAndWidensFor700PtWindowPulledDuringTemporaryWidening() throws {
        let fixture = ServerFixture()
        let channel = try fixture.authenticateVirtualSession()

        var firstWindowFrame = CGRect(x: 0, y: 0, width: 526, height: 1068)
        let firstOps = WindowFrameOperations(
            readFrame: { firstWindowFrame },
            setSize: { firstWindowFrame.size = $0; return true },
            setPosition: { firstWindowFrame.origin = $0; return true },
            sleep: { _ in }
        )
        fixture.server.windowManagerForTesting.seedPulledWindowForTesting(
            windowIdentifier: 9801,
            ownerProcessIdentifier: 6900,
            windowTitle: "可缩窄窗口",
            originalQuartzFrame: CGRect(x: 100, y: 100, width: 800, height: 600),
            minimumWidth: 0,
            simulatedOperations: firstOps
        )
        fixture.server.reconcileOverflowingPanelMonitorForTesting()

        // 1. 弹出 837 pt 面板 -> 手机屏临时放宽到 854 pt
        fixture.windowSnapshots = {
            [
                OverflowingPanelPlanner.WindowEntry(windowID: 9801, ownerPID: 6900, bounds: firstWindowFrame),
                OverflowingPanelPlanner.WindowEntry(
                    windowID: 9802,
                    ownerPID: 6900,
                    bounds: CGRect(x: 0, y: 50, width: 837, height: 520)
                )
            ]
        }
        fixture.firePanelTick()
        fixture.firePanelTick()
        XCTAssertEqual(fixture.server.displaySourceSnapshotForTesting()?.logicalWidth, 854)

        // 2. 在 854 pt 临时放宽期间，用户又拉入一个最小宽度 700 pt 的窗口（拉入时 700 <= 854 未触底，初始 minimumWidth 为 0）
        var secondWindowFrame = CGRect(x: 0, y: 0, width: 854, height: 1420)
        let secondOps = WindowFrameOperations(
            readFrame: { secondWindowFrame },
            setSize: { requested in
                secondWindowFrame.size = CGSize(width: max(700, requested.width), height: requested.height)
                return true
            },
            setPosition: { secondWindowFrame.origin = $0; return true },
            sleep: { _ in }
        )
        fixture.server.windowManagerForTesting.seedPulledWindowForTesting(
            windowIdentifier: 9803,
            ownerProcessIdentifier: 6901,
            windowTitle: "最小宽700窗口",
            originalQuartzFrame: CGRect(x: 200, y: 120, width: 900, height: 700),
            minimumWidth: 0,
            simulatedOperations: secondOps
        )

        // 3. 弹出面板关闭：恢复那次必须用 updateMinimumWidth: true 重测出 700 pt，并通过 widenDisplayIfWindowsNeedIt 保持在 >= 700 pt
        fixture.windowSnapshots = {
            [
                OverflowingPanelPlanner.WindowEntry(windowID: 9801, ownerPID: 6900, bounds: firstWindowFrame),
                OverflowingPanelPlanner.WindowEntry(windowID: 9803, ownerPID: 6901, bounds: secondWindowFrame)
            ]
        }
        fixture.firePanelTick()
        fixture.firePanelTick()

        let finalLogicalWidth = try XCTUnwrap(fixture.server.displaySourceSnapshotForTesting()?.logicalWidth)
        XCTAssertGreaterThanOrEqual(finalLogicalWidth, 700, "临时放宽期间拉入最小宽度 700 的窗口后，面板关闭恢复应保持在 700 pt 以上而非 526 pt")
        XCTAssertEqual(finalLogicalWidth, 700, accuracy: 0.5)
        XCTAssertEqual(channel.displayConfigurations.last?.logicalWidth, finalLogicalWidth)
        XCTAssertEqual(fixture.server.windowManagerForTesting.requiredMinimumLogicalWidth(), 700, accuracy: 0.5)
        XCTAssertEqual(secondWindowFrame.width, 700, accuracy: 0.5)
    }

    // MARK: - Test Doubles

    private static func makePhysicalDisplay() -> DisplaySourceSnapshot {
        DisplaySourceSnapshot(
            target: .physicalDisplay(displayIdentifier: 5),
            displayIdentifier: 5,
            displayName: "Studio Display",
            isMain: true,
            globalBounds: CGRect(x: 0, y: 0, width: 1920, height: 1080),
            logicalWidth: 1920,
            logicalHeight: 1080,
            renderedPixelWidth: 3840,
            renderedPixelHeight: 2160,
            encodedPixelWidth: 2880,
            encodedPixelHeight: 1620,
            refreshRate: 60,
            orientation: .landscape
        )
    }

    private final class FakeCapture: DisplayCaptureControlling {
        var activeCodec: VideoCodecKind = .hevc
        var inFlightSendCountProvider: (() -> Int)?
        var onParameterSets: ((VideoParameterSetsPayload) -> Void)?
        var onEncodedFrame: ((VideoFramePayload) -> Void)?
        var onFrameStageTiming: ((UInt64, UInt64, UInt64, UInt64) -> Void)?
        var onRateAdaptation: ((AdaptiveStreamRateDecision) -> Void)?
        var onDiagnosticLog: ((String) -> Void)?
        func start(
            displayID: CGDirectDisplayID,
            pixelWidth: Int,
            pixelHeight: Int,
            preferredCodec: VideoCodecKind,
            qualityPreset: VideoQualityPreset,
            maxFPS: Int
        ) throws {
            activeCodec = preferredCodec
        }
        func stop() {}
        func requestImmediateKeyframe() {}
        func updateQualityPreset(_ preset: VideoQualityPreset) {}
        func handleClientReceiverStatistics(_ statistics: ReceiverStatisticsPayload) {}
    }

    private final class FakeCatalog: PhysicalDisplayCataloging {
        var onDisplaysChanged: (() -> Void)?
        var displays: [DisplaySourceSnapshot] = []
        func startMonitoring() {}
        func stopMonitoring() {}
        func physicalDisplays() throws -> [DisplaySourceSnapshot] { displays }
    }

    private final class FakeRepeatingClock {
        struct Scheduled {
            let delay: TimeInterval
            let handler: () -> Void
            let isCancelled: () -> Bool
        }
        private(set) var scheduled: [Scheduled] = []
        func schedule(delay: TimeInterval, handler: @escaping () -> Void) -> () -> Void {
            var cancelled = false
            scheduled.append(Scheduled(delay: delay, handler: handler, isCancelled: { cancelled }))
            return { cancelled = true }
        }
        func fireActive() {
            guard let latest = scheduled.last, !latest.isCancelled() else { return }
            latest.handler()
        }
    }

    private final class FakeLifecycle: MacSystemLifecycleMonitoring {
        var onWillSleep: (() -> Void)?
        var onWillPowerOff: (() -> Void)?
        var onDidWake: (() -> Void)?
        func start() {}
        func stop() {}
    }

    private final class FakeSignals: MacTerminationSignalSource {
        var onSignal: ((MacTerminationSignal) -> Void)?
        func start() {}
        func stop() {}
    }

    private final class Channel: MessageTransportChannel {
        let remoteDescription = "overflowing-panel-test"
        var onMessage: ((ProtocolMessage) -> Void)?
        var onDisconnect: ((Error?) -> Void)?
        private(set) var messages: [ProtocolMessage] = []
        private(set) var isClosed = false
        func start() {}
        func send(_ message: ProtocolMessage, completion: ((Error?) -> Void)?) {
            messages.append(message)
            completion?(nil)
        }
        func close() { isClosed = true }

        var displayConfigurations: [DisplayConfigurationPayload] {
            messages.compactMap {
                guard case .displayConfiguration(let config) = $0 else { return nil }
                return config
            }
        }

        var activateResponses: [ActivateApplicationResponsePayload] {
            messages.compactMap {
                guard case .activateApplicationResponse(let response) = $0 else { return nil }
                return response
            }
        }

        var displaySourceResults: [DisplaySourceSelectionResultPayload] {
            messages.compactMap {
                guard case .displaySourceSelectionResult(let result) = $0 else { return nil }
                return result
            }
        }
    }

    private final class ServerFixture {
        let capture = FakeCapture()
        let catalog = FakeCatalog()
        let panelClock = FakeRepeatingClock()
        let readyClock = FakeRepeatingClock()
        let server: MacStreamServer
        var virtualRebuildCount = 0
        var onRebuild: (() -> Void)?
        var windowSnapshots: () -> [OverflowingPanelPlanner.WindowEntry] = { [] }
        var panelLogs: [String] = []
        private let secret = Data(repeating: 0x5A, count: 32)
        private let initialLogicalWidth: Double
        private let initialLogicalHeight: Double
        private let virtualDisplayOrigin: CGPoint

        init(
            initialLogicalWidth: Double = 526,
            initialLogicalHeight: Double = 1068,
            virtualDisplayOrigin: CGPoint = .zero
        ) {
            self.initialLogicalWidth = initialLogicalWidth
            self.initialLogicalHeight = initialLogicalHeight
            self.virtualDisplayOrigin = virtualDisplayOrigin
            server = MacStreamServer(
                options: MacServerOptions(enableTestWindow: true, enableAudio: false, enableFiles: false),
                systemLifecycleMonitor: FakeLifecycle(),
                terminationSignalSource: FakeSignals(),
                screenCaptureAccessProvider: { true },
                processTerminationHandler: {},
                captureController: capture,
                physicalDisplayCatalog: catalog,
                inputInjector: InputInjector(eventPoster: { _ in })
            )
            server.displayStreamRebuildHookForTesting = { [weak self] _, _, _ in
                self?.virtualRebuildCount += 1
                self?.onRebuild?()
            }
            if virtualDisplayOrigin != .zero {
                server.liveVirtualDisplaySnapshotProviderForTesting = { [weak self] in
                    guard let self, let base = self.server.displaySourceSnapshotForTesting() else {
                        return nil
                    }
                    return DisplaySourceSnapshot(
                        target: base.target,
                        displayIdentifier: base.displayIdentifier,
                        displayName: base.displayName,
                        isMain: base.isMain,
                        globalBounds: CGRect(
                            origin: self.virtualDisplayOrigin,
                            size: CGSize(width: base.logicalWidth, height: base.logicalHeight)
                        ),
                        logicalWidth: base.logicalWidth,
                        logicalHeight: base.logicalHeight,
                        renderedPixelWidth: base.renderedPixelWidth,
                        renderedPixelHeight: base.renderedPixelHeight,
                        encodedPixelWidth: base.encodedPixelWidth,
                        encodedPixelHeight: base.encodedPixelHeight,
                        refreshRate: base.refreshRate,
                        orientation: base.orientation
                    )
                }
            }
            server.displayConfigurationForTesting = DisplayConfigurationPayload(
                displayIdentifier: 77,
                logicalWidth: initialLogicalWidth,
                logicalHeight: initialLogicalHeight,
                pixelWidth: UInt32(initialLogicalWidth * 2),
                pixelHeight: UInt32(initialLogicalHeight * 2),
                backingScaleFactor: 2,
                refreshRate: 60,
                orientation: .portrait,
                displaySizeTier: .largeText,
                activeCodec: .hevc
            )
            server.readyTimeoutSchedulerForTesting = { [weak self] delay, handler in
                self?.readyClock.schedule(delay: delay, handler: handler) ?? {}
            }
            server.overflowingPanelTimerSchedulerForTesting = { [weak self] interval, handler in
                self?.panelClock.schedule(delay: interval, handler: handler) ?? {}
            }
            server.overflowingPanelWindowSnapshotProviderForTesting = { [weak self] in
                self?.windowSnapshots() ?? []
            }
            server.overflowingPanelLogSinkForTesting = { [weak self] line in
                self?.panelLogs.append(line)
            }
            server.wireDisplaySourceCallbacksForTesting()
        }

        func authenticateVirtualSession() throws -> Channel {
            let channel = Channel()
            server.attachTestChannel(channel, masterSecret: secret)
            let hello = HelloPayload(
                protocolVersion: 7,
                deviceModel: "iPhone15,2",
                screenWidthPoints: 393,
                screenHeightPoints: 852,
                screenScale: 3,
                safeAreaInsets: SafeAreaInsetsPayload(top: 0, bottom: 0),
                viewport: ViewportConfigurationPayload(
                    availableWidthPoints: 393,
                    availableHeightPoints: 798,
                    screenScale: 3,
                    orientation: .portrait,
                    displaySizeTier: .largeText,
                    preferredRefreshRate: 60
                )
            )
            channel.onMessage?(.hello(hello))
            guard case .authenticationChallenge(let challenge) = channel.messages.first(where: {
                $0.messageType == .authenticationChallenge
            }) else {
                throw PairingSecurityError.authenticationFailed
            }
            let response = try PairingCrypto.makeClientAuthenticationResponse(
                masterSecret: secret,
                protocolVersion: hello.protocolVersion,
                serverNonce: challenge.serverNonce,
                clientNonce: Data(repeating: 0x31, count: 32),
                initialDisplaySource: .virtualDisplay
            )
            channel.onMessage?(response)
            server.flushSessionSetupQueueForTesting()
            return channel
        }

        func firePanelTick() {
            panelClock.fireActive()
            server.flushOverflowingPanelMonitorForTesting()
        }
    }
}
