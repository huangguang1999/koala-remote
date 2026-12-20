import Foundation
import AppKit
import CoreGraphics
import ApplicationServices
import KoalaShared

/// Result of applying a target Quartz frame to an Accessibility window.
public enum AXFrameApplyOutcome: Equatable {
    /// Window's read-back frame landed inside the target area.
    case landed
    /// At least one AX set call succeeded, but the read-back frame did not land in the target area.
    case setButNotLanded
    /// Every AX set call failed (e.g. window closed, app quit, or attributes not settable).
    case failed
}

/// Low-level frame and full-screen read/write primitives for a single window (Quartz top-left coordinates),
/// injectable for unit tests.
public struct WindowFrameOperations {
    public let readFrame: () -> CGRect?
    public let setSize: (CGSize) -> Bool
    public let setPosition: (CGPoint) -> Bool
    public let sleep: (TimeInterval) -> Void
    public let isOrdinaryApplicationWindow: () -> Bool
    public let readFullScreen: () -> Bool
    public let isFullScreenSettable: () -> Bool
    public let setFullScreen: (Bool) -> Bool
    public let isPositionSettable: () -> Bool
    public let isFullScreenTransitionFinished: () -> Bool

    public init(
        readFrame: @escaping () -> CGRect?,
        setSize: @escaping (CGSize) -> Bool,
        setPosition: @escaping (CGPoint) -> Bool,
        sleep: @escaping (TimeInterval) -> Void = { Thread.sleep(forTimeInterval: $0) },
        isOrdinaryApplicationWindow: @escaping () -> Bool = { true },
        readFullScreen: @escaping () -> Bool = { false },
        isFullScreenSettable: @escaping () -> Bool = { true },
        setFullScreen: @escaping (Bool) -> Bool = { _ in false },
        isPositionSettable: @escaping () -> Bool = { true },
        isFullScreenTransitionFinished: @escaping () -> Bool = { true }
    ) {
        self.readFrame = readFrame
        self.setSize = setSize
        self.setPosition = setPosition
        self.sleep = sleep
        self.isOrdinaryApplicationWindow = isOrdinaryApplicationWindow
        self.readFullScreen = readFullScreen
        self.isFullScreenSettable = isFullScreenSettable
        self.setFullScreen = setFullScreen
        self.isPositionSettable = isPositionSettable
        self.isFullScreenTransitionFinished = isFullScreenTransitionFinished
    }
}

/// Outcome of restoring a window to a target frame (size-first, then position, with readback & one retry).
public struct WindowRestoreResult: Equatable {
    public let succeeded: Bool
    public let attempts: Int
    public let expectedFrame: CGRect
    public let actualFrame: CGRect?
    public let matchedExactly: Bool
    public let failureLogMessage: String?

    public init(
        succeeded: Bool,
        attempts: Int,
        expectedFrame: CGRect,
        actualFrame: CGRect?,
        matchedExactly: Bool,
        failureLogMessage: String?
    ) {
        self.succeeded = succeeded
        self.attempts = attempts
        self.expectedFrame = expectedFrame
        self.actualFrame = actualFrame
        self.matchedExactly = matchedExactly
        self.failureLogMessage = failureLogMessage
    }
}

/// Record emitted when Pass 2 of window restoration evacuates a lingering window from the virtual display.
public struct LingeringWindowEvacuationRecord: Equatable {
    public let windowIdentifier: CGWindowID
    public let windowTitle: String
    public let originalFrame: CGRect
    public let newFrame: CGRect
    public let logMessage: String

    public init(
        windowIdentifier: CGWindowID,
        windowTitle: String,
        originalFrame: CGRect,
        newFrame: CGRect,
        logMessage: String
    ) {
        self.windowIdentifier = windowIdentifier
        self.windowTitle = windowTitle
        self.originalFrame = originalFrame
        self.newFrame = newFrame
        self.logMessage = logMessage
    }
}

public final class WindowAndApplicationManager {
    private let iconCacheLock = NSLock()
    private var iconPNGCacheByPID: [Int32: Data] = [:]

    private enum PulledWindowTarget {
        case axWindow(AXUIElement)
        case ownWindow(CGWindowID)
        case simulatedAXWindow(WindowFrameOperations)

        var usesAccessibilityWindowFlow: Bool {
            switch self {
            case .axWindow, .simulatedAXWindow:
                return true
            case .ownWindow:
                return false
            }
        }
    }

    /// A window this server moved onto the virtual display. Remembering where it came from lets us send it
    /// back to exactly that place when the phone disconnects, instead of wherever macOS drops it (macOS
    /// tends to maximize it on another screen).
    private struct PulledWindowRecord {
        let windowIdentifier: CGWindowID
        let ownerProcessIdentifier: Int32
        let applicationName: String
        let windowTitle: String
        let target: PulledWindowTarget
        /// Nil when the window was already on the virtual display before we touched it.
        var originalQuartzFrame: CGRect?
        /// True when the window was in macOS native full-screen before being pulled onto the virtual display.
        var wasFullScreen: Bool
        /// Width the app refused to shrink below while filling the virtual display; 0 when it fit.
        var minimumWidth: Double
        var restoredQuartzFrame: CGRect?
        var restoredWindowedQuartzFrame: CGRect?
        var restoredAt: Date?
    }

    private let pulledWindowsLock = NSLock()
    /// Windows currently on the virtual display because we put them there.
    private var pulledWindows: [CGWindowID: PulledWindowRecord] = [:]
    /// Windows sent home on the last disconnect; candidates to bring back when the phone reconnects.
    private var recentlyRestoredWindows: [CGWindowID: PulledWindowRecord] = [:]
    /// Uptime of the last phone input event we injected; guarded by `pulledWindowsLock`.
    private var lastRemoteInputUptimeNanoseconds: UInt64?

    public struct PullResult: Equatable {
        public let moved: Bool
        /// Width the window refused to shrink below; 0 when it fits the virtual display.
        public let minimumWidth: Double
        /// User-facing failure reason when `moved == false`; nil when `moved == true` or for `.ownWindow`.
        public let failureReason: ProtocolReason?

        public init(moved: Bool, minimumWidth: Double, failureReason: ProtocolReason? = nil) {
            self.moved = moved
            self.minimumWidth = minimumWidth
            self.failureReason = failureReason
        }
    }

    /// Safety guard for automated testing (--test-window): when true, refuses to move or activate any window outside this process.
    public var restrictMutationsToCurrentProcess: Bool = false
    internal var standalonePanelAXLookupForTesting: ((Int32, CGWindowID) -> StandalonePanelAXHandle?)?

    typealias AXGetWindowIDFn = @convention(c) (AXUIElement, UnsafeMutablePointer<CGWindowID>) -> AXError
    lazy var axGetWindowID: AXGetWindowIDFn? = {
        guard let sym = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "_AXUIElementGetWindow") else {
            return nil
        }
        return unsafeBitCast(sym, to: AXGetWindowIDFn.self)
    }()

    public init() {}

    public func listNormalWindows(virtualDisplayID: CGDirectDisplayID) -> [WindowInformation] {
        let virtualBounds = (virtualDisplayID != kCGNullDirectDisplay)
            ? CGDisplayBounds(virtualDisplayID)
            : .null

        let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
        guard let rawList = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] else {
            return []
        }

        var results: [WindowInformation] = []
        for entry in rawList {
            let layer = (entry[kCGWindowLayer as String] as? Int) ?? -1
            guard layer == 0 else { continue }
            guard let windowID = entry[kCGWindowNumber as String] as? UInt32,
                  let ownerPID = entry[kCGWindowOwnerPID as String] as? Int32,
                  let boundsDict = entry[kCGWindowBounds as String] as? NSDictionary else {
                continue
            }
            var rect = CGRect.zero
            guard CGRectMakeWithDictionaryRepresentation(boundsDict, &rect),
                  rect.width >= 100,
                  rect.height >= 60 else {
                continue
            }
            let alpha = (entry[kCGWindowAlpha as String] as? Double) ?? 1.0
            guard alpha > 0.05 else { continue }

            let ownerName = (entry[kCGWindowOwnerName as String] as? String) ?? ""
            let windowTitle = (entry[kCGWindowName as String] as? String) ?? ""
            if ownerName == "Window Server" || ownerName == "Control Center" || ownerName == "控制中心" {
                continue
            }

            let isOnVirtual = Self.isFrame(rect, landedIn: virtualBounds)

            results.append(
                WindowInformation(
                    windowIdentifier: windowID,
                    ownerProcessIdentifier: ownerPID,
                    applicationName: ownerName,
                    windowTitle: windowTitle.isEmpty ? ownerName : windowTitle,
                    frameX: Double(rect.origin.x),
                    frameY: Double(rect.origin.y),
                    frameWidth: Double(rect.width),
                    frameHeight: Double(rect.height),
                    isOnVirtualDisplay: isOnVirtual
                )
            )
        }
        return results
    }

    public func listRunningGUIApplications(virtualDisplayID: CGDirectDisplayID) -> [RunningApplicationInfo] {
        let windows = listNormalWindows(virtualDisplayID: virtualDisplayID)
        let pidsOnVirtualDisplay = Set(windows.filter { $0.isOnVirtualDisplay }.map { $0.ownerProcessIdentifier })

        // 本进程（命令行 serve 或菜单栏 Koala）只在有普通窗口时才列出，例如测试窗口或 Koala 的设置窗口。
        // 否则手机列表里会多一行点了也拉不到任何东西的「Koala」。
        let ownPID = ProcessInfo.processInfo.processIdentifier
        let ownProcessHasNormalWindow = windows.contains { $0.ownerProcessIdentifier == ownPID }
        let apps = NSWorkspace.shared.runningApplications.filter { app in
            guard !app.isTerminated else { return false }
            if app.processIdentifier == ownPID {
                return ownProcessHasNormalWindow
            }
            return app.activationPolicy == .regular
        }

        return apps.map { app in
            let pid = app.processIdentifier
            let bundleID = app.bundleIdentifier ?? "pid.\(pid)"
            let name = app.localizedName ?? bundleID
            let iconData = cachedSmallPNGIcon(for: app)
            return RunningApplicationInfo(
                processIdentifier: pid,
                bundleIdentifier: bundleID,
                applicationName: name,
                iconPNGData: iconData,
                isActive: app.isActive,
                hasWindowOnVirtualDisplay: pidsOnVirtualDisplay.contains(pid)
            )
        }
        .sorted { lhs, rhs in
            if lhs.hasWindowOnVirtualDisplay != rhs.hasWindowOnVirtualDisplay {
                return lhs.hasWindowOnVirtualDisplay && !rhs.hasWindowOnVirtualDisplay
            }
            if lhs.isActive != rhs.isActive {
                return lhs.isActive && !rhs.isActive
            }
            return lhs.applicationName.localizedCaseInsensitiveCompare(rhs.applicationName) == .orderedAscending
        }
    }

    public func moveWindow(
        _ request: MoveWindowRequestPayload,
        virtualDisplayID: CGDirectDisplayID
    ) -> MoveWindowResponsePayload {
        moveWindowWithPullInfo(request, virtualDisplayID: virtualDisplayID).response
    }

    public func moveWindowWithPullInfo(
        _ request: MoveWindowRequestPayload,
        virtualDisplayID: CGDirectDisplayID
    ) -> (response: MoveWindowResponsePayload, pulledMinimumWidth: Double) {
        let ownPID = ProcessInfo.processInfo.processIdentifier
        if restrictMutationsToCurrentProcess && request.ownerProcessIdentifier != ownPID {
            return (
                MoveWindowResponsePayload(
                    windowIdentifier: request.windowIdentifier,
                    succeeded: false,
                    reason: ProtocolReason(.testModeWindowMoveBlocked)
                ),
                0
            )
        }

        let targetDisplayID: CGDirectDisplayID
        switch request.target {
        case .toVirtualDisplay:
            guard virtualDisplayID != kCGNullDirectDisplay else {
                return (
                    MoveWindowResponsePayload(
                        windowIdentifier: request.windowIdentifier,
                        succeeded: false,
                        reason: ProtocolReason(.virtualDisplayNotReady)
                    ),
                    0
                )
            }
            targetDisplayID = virtualDisplayID
        case .toMainDisplay:
            targetDisplayID = CGMainDisplayID()
        }

        let targetQuartzRect = Self.usableWindowRectInQuartzCoordinates(
            for: targetDisplayID,
            fillEntireArea: request.target == .toVirtualDisplay
        )

        // Own-process windows (e.g. `--test-window`) run on main-thread AppKit so they never require AX
        // permission or risk self-IPC deadlock, while sharing the exact same pulled-window bookkeeping,
        // minimum-width measurement, widening, and size-first restoration path as external windows.
        if request.ownerProcessIdentifier == ownPID,
           Self.ownWindowExists(windowIdentifier: request.windowIdentifier) {
            switch request.target {
            case .toVirtualDisplay:
                let pullResult = pullTargetOntoVirtualDisplay(
                    .ownWindow(request.windowIdentifier),
                    ownerPID: ownPID,
                    applicationName: Self.resolveApplicationDisplayName(ownerPID: ownPID),
                    windowIdentifier: request.windowIdentifier,
                    windowTitle: Self.readOwnWindowTitle(windowIdentifier: request.windowIdentifier),
                    virtualDisplayID: virtualDisplayID
                )
                return (
                    MoveWindowResponsePayload(
                        windowIdentifier: request.windowIdentifier,
                        succeeded: pullResult.moved,
                        reason: ProtocolReason(pullResult.moved ? .ownWindowMoved : .ownWindowMoveFailed)
                    ),
                    pullResult.minimumWidth
                )
            case .toMainDisplay:
                let existingRecord = takePulledWindowRecord(windowIdentifier: request.windowIdentifier)
                let title = existingRecord?.windowTitle ?? Self.readOwnWindowTitle(windowIdentifier: request.windowIdentifier)
                let restoreTarget = existingRecord?.originalQuartzFrame.map {
                    Self.frameOnAvailableDisplay($0, excluding: virtualDisplayID)
                } ?? targetQuartzRect
                let result = Self.restoreWindowFrame(
                    windowIdentifier: request.windowIdentifier,
                    windowTitle: title,
                    targetRect: restoreTarget,
                    operations: Self.frameOperations(for: .ownWindow(request.windowIdentifier))
                )
                Self.orderOwnWindowFront(windowIdentifier: request.windowIdentifier, makeKey: false)
                return (
                    MoveWindowResponsePayload(
                        windowIdentifier: request.windowIdentifier,
                        succeeded: result.succeeded,
                        reason: ProtocolReason(result.succeeded ? .ownWindowMoved : .ownWindowMoveFailed)
                    ),
                    0
                )
            }
        }

        guard let axWindow = findAXWindow(
            ownerPID: request.ownerProcessIdentifier,
            targetWindowID: request.windowIdentifier
        ) else {
            return (
                MoveWindowResponsePayload(
                    windowIdentifier: request.windowIdentifier,
                    succeeded: false,
                    reason: ProtocolReason(.windowNotFound)
                ),
                0
            )
        }

        let ok: Bool
        let responseReason: ProtocolReason
        var pulledMinimumWidth: Double = 0
        switch request.target {
        case .toVirtualDisplay:
            let appName = Self.resolveApplicationDisplayName(
                ownerPID: request.ownerProcessIdentifier,
                windowIdentifier: request.windowIdentifier
            )
            let pullResult = pullWindowOntoVirtualDisplay(
                axWindow,
                ownerPID: request.ownerProcessIdentifier,
                applicationName: appName,
                knownWindowID: request.windowIdentifier,
                virtualDisplayID: virtualDisplayID
            )
            ok = pullResult.moved
            pulledMinimumWidth = pullResult.minimumWidth
            responseReason = Self.moveWindowToVirtualDisplayResponseReason(
                pullResult: pullResult,
                applicationName: appName
            )
        case .toMainDisplay:
            // Prefer the exact spot the window came from; fall back to a centered frame on the main display.
            let existingRecord = takePulledWindowRecord(windowIdentifier: request.windowIdentifier)
            let title = existingRecord?.windowTitle ?? Self.readAXWindowTitle(axWindow, windowIdentifier: request.windowIdentifier)
            let restoreTarget = existingRecord?.originalQuartzFrame.map {
                Self.frameOnAvailableDisplay($0, excluding: virtualDisplayID)
            } ?? targetQuartzRect
            ok = Self.restoreWindowFrame(
                windowIdentifier: request.windowIdentifier,
                windowTitle: title,
                targetRect: restoreTarget,
                operations: Self.frameOperations(for: .axWindow(axWindow))
            ).succeeded
            responseReason = ProtocolReason(ok ? .windowMoved : .windowPositionFailed)
        }
        if ok {
            _ = AXUIElementPerformAction(axWindow, kAXRaiseAction as CFString)
        }
        return (
            MoveWindowResponsePayload(
                windowIdentifier: request.windowIdentifier,
                succeeded: ok,
                reason: responseReason
            ),
            pulledMinimumWidth
        )
    }

    // MARK: - Pulled-window bookkeeping

    /// Moves a window onto the virtual display and fills it, remembering its original frame the first time.
    private func pullWindowOntoVirtualDisplay(
        _ axWindow: AXUIElement,
        ownerPID: Int32,
        applicationName: String,
        knownWindowID: CGWindowID?,
        virtualDisplayID: CGDirectDisplayID,
        recordOriginalFrameIfOffVirtual: Bool = true
    ) -> PullResult {
        let resolvedID = knownWindowID ?? windowID(of: axWindow)
        let title = Self.readAXWindowTitle(axWindow, windowIdentifier: resolvedID)
        return pullTargetOntoVirtualDisplay(
            .axWindow(axWindow),
            ownerPID: ownerPID,
            applicationName: applicationName,
            windowIdentifier: resolvedID,
            windowTitle: title,
            virtualDisplayID: virtualDisplayID,
            recordOriginalFrameIfOffVirtual: recordOriginalFrameIfOffVirtual
        )
    }

    private func pullTargetOntoVirtualDisplay(
        _ target: PulledWindowTarget,
        ownerPID: Int32,
        applicationName: String,
        windowIdentifier: CGWindowID?,
        windowTitle: String,
        virtualDisplayID: CGDirectDisplayID,
        recordOriginalFrameIfOffVirtual: Bool = true
    ) -> PullResult {
        let virtualBounds = CGDisplayBounds(virtualDisplayID)
        let targetRect = Self.usableWindowRectInQuartzCoordinates(for: virtualDisplayID, fillEntireArea: true)
        return pullTargetOntoVirtualDisplay(
            target,
            ownerPID: ownerPID,
            applicationName: applicationName,
            windowIdentifier: windowIdentifier,
            windowTitle: windowTitle,
            virtualBounds: virtualBounds,
            targetRect: targetRect,
            recordOriginalFrameIfOffVirtual: recordOriginalFrameIfOffVirtual
        )
    }

    private func pullTargetOntoVirtualDisplay(
        _ target: PulledWindowTarget,
        ownerPID: Int32,
        applicationName: String,
        windowIdentifier: CGWindowID?,
        windowTitle: String,
        virtualBounds: CGRect,
        targetRect: CGRect,
        recordOriginalFrameIfOffVirtual: Bool = true,
        initialWasFullScreen: Bool = false,
        retryDelay: TimeInterval = 0.15,
        logSink: (String) -> Void = WindowAndApplicationManager.defaultLogSink
    ) -> PullResult {
        let operations = Self.frameOperations(for: target)
        var exitedFullScreen = false

        if target.usesAccessibilityWindowFlow {
            switch Self.exitFullScreenIfNeeded(
                applicationName: applicationName,
                operations: operations,
                logSink: logSink
            ) {
            case .notFullScreen:
                break
            case .exited:
                exitedFullScreen = true
            case .failed(let reason):
                return PullResult(moved: false, minimumWidth: 0, failureReason: reason)
            }
        }

        let prePullFrame = operations.readFrame()
        let outcome = Self.applyFrameForVirtualDisplay(
            target,
            targetRect: targetRect,
            retryDelay: retryDelay,
            logSink: logSink
        )
        let moved = (outcome == .landed)
        guard moved else {
            let failureReason: ProtocolReason? = target.usesAccessibilityWindowFlow
                ? ProtocolReason(.windowPullFailed, ProtocolReason.applicationNameArgument(applicationName))
                : nil
            return PullResult(moved: false, minimumWidth: 0, failureReason: failureReason)
        }

        var minimumWidth = Self.measuredMinimumWidth(appliedFrame: operations.readFrame(), requestedRect: targetRect)
        if case .ownWindow(let ownWindowID) = target {
            let declaredMinWidth = Self.readOwnWindowMinimumWidth(windowIdentifier: ownWindowID)
            if declaredMinWidth > Double(targetRect.width) + 1 {
                minimumWidth = max(minimumWidth, declaredMinWidth)
            }
        }
        if let windowIdentifier {
            let startedOnVirtual = prePullFrame.map { Self.isFrame($0, landedIn: virtualBounds) } ?? true
            pulledWindowsLock.lock()
            if var existing = pulledWindows[windowIdentifier] {
                existing.minimumWidth = max(existing.minimumWidth, minimumWidth)
                if exitedFullScreen {
                    existing.wasFullScreen = true
                    if recordOriginalFrameIfOffVirtual && !startedOnVirtual, let prePullFrame {
                        existing.originalQuartzFrame = prePullFrame
                    }
                } else if initialWasFullScreen {
                    existing.wasFullScreen = true
                }
                pulledWindows[windowIdentifier] = existing
            } else {
                pulledWindows[windowIdentifier] = PulledWindowRecord(
                    windowIdentifier: windowIdentifier,
                    ownerProcessIdentifier: ownerPID,
                    applicationName: applicationName,
                    windowTitle: windowTitle,
                    target: target,
                    originalQuartzFrame: (recordOriginalFrameIfOffVirtual && !startedOnVirtual) ? prePullFrame : nil,
                    wasFullScreen: exitedFullScreen || initialWasFullScreen,
                    minimumWidth: minimumWidth
                )
            }
            recentlyRestoredWindows.removeValue(forKey: windowIdentifier)
            pulledWindowsLock.unlock()
        }
        return PullResult(moved: true, minimumWidth: minimumWidth, failureReason: nil)
    }

    public struct PulledWindowsMonitoringSummary: Equatable, Sendable {
        public let requiredMinimumLogicalWidth: Double
        public let pulledApplicationPIDs: Set<Int32>
        public let pulledWindowIdentifiers: Set<CGWindowID>

        public var hasPulledWindows: Bool {
            !pulledWindowIdentifiers.isEmpty
        }

        public init(
            requiredMinimumLogicalWidth: Double,
            pulledApplicationPIDs: Set<Int32>,
            pulledWindowIdentifiers: Set<CGWindowID>
        ) {
            self.requiredMinimumLogicalWidth = requiredMinimumLogicalWidth
            self.pulledApplicationPIDs = pulledApplicationPIDs
            self.pulledWindowIdentifiers = pulledWindowIdentifiers
        }
    }

    /// Atomically snapshots the pulled windows' base minimum logical width, owning PIDs, and primary window IDs
    /// for periodic overflowing-panel inspection without performing any Accessibility IPC.
    public func pulledWindowsMonitoringSummary() -> PulledWindowsMonitoringSummary {
        pulledWindowsLock.lock()
        defer { pulledWindowsLock.unlock() }
        var requiredMinWidth: Double = 0
        var pids = Set<Int32>()
        var windowIDs = Set<CGWindowID>()
        pids.reserveCapacity(pulledWindows.count)
        windowIDs.reserveCapacity(pulledWindows.count)
        for (windowID, record) in pulledWindows {
            windowIDs.insert(windowID)
            pids.insert(record.ownerProcessIdentifier)
            if record.minimumWidth > requiredMinWidth {
                requiredMinWidth = record.minimumWidth
            }
        }
        return PulledWindowsMonitoringSummary(
            requiredMinimumLogicalWidth: requiredMinWidth,
            pulledApplicationPIDs: pids,
            pulledWindowIdentifiers: windowIDs
        )
    }

    /// The widest minimum width among windows we keep on the virtual display, so the display can be widened
    /// enough for all of them. 0 when every window fits.
    public func requiredMinimumLogicalWidth() -> Double {
        pulledWindowsLock.lock()
        defer { pulledWindowsLock.unlock() }
        return pulledWindows.values.map(\.minimumWidth).max() ?? 0
    }

    /// Re-fills every pulled window after the virtual display changed size (display tier switch or widening).
    /// Pass `updateMinimumWidth: false` during temporary overflowing-panel widening or restoration so a child
    /// sheet's temporary constraint never pollutes the primary window's base `minimumWidth`.
    public func refitPulledWindows(
        virtualDisplayID: CGDirectDisplayID,
        updateMinimumWidth: Bool = true
    ) {
        guard virtualDisplayID != kCGNullDirectDisplay else { return }
        let targetRect = Self.usableWindowRectInQuartzCoordinates(for: virtualDisplayID, fillEntireArea: true)
        refitPulledWindows(targetRect: targetRect, updateMinimumWidth: updateMinimumWidth)
    }

    private func refitPulledWindows(
        targetRect: CGRect,
        retryDelay: TimeInterval = 0.15,
        updateMinimumWidth: Bool = true,
        logSink: (String) -> Void = WindowAndApplicationManager.defaultLogSink
    ) {
        pulledWindowsLock.lock()
        let records = Array(pulledWindows.values)
        pulledWindowsLock.unlock()
        guard !records.isEmpty else { return }

        for record in records {
            let outcome = Self.applyFrameForVirtualDisplay(
                record.target,
                targetRect: targetRect,
                retryDelay: retryDelay,
                logSink: logSink
            )
            let operations = Self.frameOperations(for: record.target)
            pulledWindowsLock.lock()
            switch outcome {
            case .failed:
                // The window is gone (closed or its app quit).
                pulledWindows.removeValue(forKey: record.windowIdentifier)
            case .setButNotLanded:
                // Window still exists (e.g. moved off virtual display); keep its restore record.
                break
            case .landed:
                if updateMinimumWidth, var updated = pulledWindows[record.windowIdentifier] {
                    updated.minimumWidth = max(
                        updated.minimumWidth,
                        Self.measuredMinimumWidth(appliedFrame: operations.readFrame(), requestedRect: targetRect)
                    )
                    pulledWindows[record.windowIdentifier] = updated
                }
            }
            pulledWindowsLock.unlock()
        }
    }

    /// Sends every pulled window back to where it was before it was pulled. Must run before the virtual
    /// display is destroyed; afterwards macOS has already relocated (and usually maximized) the windows.
    /// Returns the deduplicated window IDs that were actually moved (Pass 1 restored + Pass 2 evacuated).
    @discardableResult
    public func restorePulledWindows(
        virtualDisplayID: CGDirectDisplayID,
        recordForReconnect: Bool = true
    ) -> [CGWindowID] {
        let virtualBounds = virtualDisplayID != kCGNullDirectDisplay ? CGDisplayBounds(virtualDisplayID) : .null
        return restorePulledWindows(
            virtualDisplayID: virtualDisplayID,
            virtualBounds: virtualBounds,
            recordForReconnect: recordForReconnect,
            pass1OperationsProvider: { Self.frameOperations(for: $0.target) },
            pass1TargetFrameProvider: { Self.frameOnAvailableDisplay($0, excluding: virtualDisplayID) },
            fallbackFrameProvider: { Self.centeredOnMainDisplay(size: $0) },
            candidateWindowsProvider: { self.listNormalWindows(virtualDisplayID: virtualDisplayID) },
            pass2OperationsProvider: { window in
                guard let axWindow = self.findAXWindow(
                    ownerPID: window.ownerProcessIdentifier,
                    targetWindowID: window.windowIdentifier
                ), self.windowID(of: axWindow) == window.windowIdentifier else {
                    return nil
                }
                return Self.frameOperations(for: .axWindow(axWindow))
            }
        )
    }

    internal struct PulledWindowSnapshotForTesting: Equatable {
        let windowIdentifier: CGWindowID
        let ownerProcessIdentifier: Int32
        let applicationName: String
        let windowTitle: String
        let originalQuartzFrame: CGRect?
        let wasFullScreen: Bool
        let minimumWidth: Double
        let restoredQuartzFrame: CGRect?
    }

    internal func pulledWindowIdentifiersForTesting() -> [CGWindowID] {
        pulledWindowsLock.lock()
        defer { pulledWindowsLock.unlock() }
        return pulledWindows.keys.sorted()
    }

    internal func pulledWindowSnapshotForTesting(windowIdentifier: CGWindowID) -> PulledWindowSnapshotForTesting? {
        pulledWindowsLock.lock()
        defer { pulledWindowsLock.unlock() }
        guard let record = pulledWindows[windowIdentifier] else { return nil }
        return PulledWindowSnapshotForTesting(
            windowIdentifier: record.windowIdentifier,
            ownerProcessIdentifier: record.ownerProcessIdentifier,
            applicationName: record.applicationName,
            windowTitle: record.windowTitle,
            originalQuartzFrame: record.originalQuartzFrame,
            wasFullScreen: record.wasFullScreen,
            minimumWidth: record.minimumWidth,
            restoredQuartzFrame: record.restoredQuartzFrame
        )
    }

    internal func recentlyRestoredWindowSnapshotForTesting(windowIdentifier: CGWindowID) -> PulledWindowSnapshotForTesting? {
        pulledWindowsLock.lock()
        defer { pulledWindowsLock.unlock() }
        guard let record = recentlyRestoredWindows[windowIdentifier] else { return nil }
        return PulledWindowSnapshotForTesting(
            windowIdentifier: record.windowIdentifier,
            ownerProcessIdentifier: record.ownerProcessIdentifier,
            applicationName: record.applicationName,
            windowTitle: record.windowTitle,
            originalQuartzFrame: record.originalQuartzFrame,
            wasFullScreen: record.wasFullScreen,
            minimumWidth: record.minimumWidth,
            restoredQuartzFrame: record.restoredQuartzFrame
        )
    }

    internal func pullSimulatedAXWindowForTesting(
        windowIdentifier: CGWindowID,
        ownerProcessIdentifier: Int32,
        applicationName: String,
        windowTitle: String,
        virtualBounds: CGRect,
        targetRect: CGRect,
        operations: WindowFrameOperations,
        recordOriginalFrameIfOffVirtual: Bool = true,
        retryDelay: TimeInterval = 0,
        logSink: (String) -> Void = { _ in }
    ) -> (pullResult: PullResult, activateMessage: String, moveMessage: String) {
        let pullResult = pullTargetOntoVirtualDisplay(
            .simulatedAXWindow(operations),
            ownerPID: ownerProcessIdentifier,
            applicationName: applicationName,
            windowIdentifier: windowIdentifier,
            windowTitle: windowTitle,
            virtualBounds: virtualBounds,
            targetRect: targetRect,
            recordOriginalFrameIfOffVirtual: recordOriginalFrameIfOffVirtual,
            retryDelay: retryDelay,
            logSink: logSink
        )
        return (
            pullResult: pullResult,
            activateMessage: Self.activateApplicationPullResponseReason(
                pullResult: pullResult,
                applicationName: applicationName
            ).chineseText,
            moveMessage: Self.moveWindowToVirtualDisplayResponseReason(
                pullResult: pullResult,
                applicationName: applicationName
            ).chineseText
        )
    }

    internal struct SimulatedAXApplicationWindowForTesting {
        let windowIdentifier: CGWindowID
        let windowTitle: String
        let operations: WindowFrameOperations
    }

    internal func activateAndPullSimulatedApplicationForTesting(
        processIdentifier: Int32,
        bundleIdentifier: String,
        applicationName: String,
        virtualBounds: CGRect,
        targetRect: CGRect,
        timeout: TimeInterval = 1.5,
        pollInterval: TimeInterval = 0.1,
        retryDelay: TimeInterval = 0,
        readCandidates: () -> [AXWindowCandidate<SimulatedAXApplicationWindowForTesting>],
        sleep: (TimeInterval) -> Void = { _ in },
        logSink: (String) -> Void = { _ in }
    ) -> (response: ActivateApplicationResponsePayload, pulledMinimumWidth: Double) {
        let diagnosticIdentifier = Self.resolveDiagnosticApplicationIdentifier(
            requestBundleIdentifier: bundleIdentifier,
            runningAppBundleIdentifier: nil,
            fallbackName: applicationName
        )
        return pullActivatedApplicationPrimaryWindow(
            processIdentifier: processIdentifier,
            applicationName: applicationName,
            diagnosticIdentifier: diagnosticIdentifier,
            timeout: timeout,
            pollInterval: pollInterval,
            readCandidates: readCandidates,
            sleep: sleep,
            logSink: logSink,
            pullMatchedWindow: { matched in
                self.pullTargetOntoVirtualDisplay(
                    .simulatedAXWindow(matched.operations),
                    ownerPID: processIdentifier,
                    applicationName: applicationName,
                    windowIdentifier: matched.windowIdentifier,
                    windowTitle: matched.windowTitle,
                    virtualBounds: virtualBounds,
                    targetRect: targetRect,
                    retryDelay: retryDelay,
                    logSink: logSink
                )
            }
        )
    }

    internal func refitPulledWindowsForTesting(
        targetRect: CGRect,
        retryDelay: TimeInterval = 0,
        updateMinimumWidth: Bool = true,
        logSink: (String) -> Void = { _ in }
    ) {
        refitPulledWindows(
            targetRect: targetRect,
            retryDelay: retryDelay,
            updateMinimumWidth: updateMinimumWidth,
            logSink: logSink
        )
    }

    internal func seedPulledWindowForTesting(
        windowIdentifier: CGWindowID,
        ownerProcessIdentifier: Int32,
        applicationName: String = "测试应用",
        windowTitle: String,
        originalQuartzFrame: CGRect?,
        wasFullScreen: Bool = false,
        minimumWidth: Double = 0,
        simulatedOperations: WindowFrameOperations? = nil
    ) {
        pulledWindowsLock.lock()
        let target: PulledWindowTarget = simulatedOperations.map { .simulatedAXWindow($0) } ?? .ownWindow(windowIdentifier)
        pulledWindows[windowIdentifier] = PulledWindowRecord(
            windowIdentifier: windowIdentifier,
            ownerProcessIdentifier: ownerProcessIdentifier,
            applicationName: applicationName,
            windowTitle: windowTitle,
            target: target,
            originalQuartzFrame: originalQuartzFrame,
            wasFullScreen: wasFullScreen,
            minimumWidth: minimumWidth
        )
        pulledWindowsLock.unlock()
    }

    private func restorePulledWindows(
        virtualDisplayID: CGDirectDisplayID,
        virtualBounds: CGRect,
        recordForReconnect: Bool = true,
        pass1OperationsProvider: (PulledWindowRecord) -> WindowFrameOperations,
        pass1TargetFrameProvider: (CGRect) -> CGRect,
        fallbackFrameProvider: @escaping (CGSize) -> CGRect,
        candidateWindowsProvider: () -> [WindowInformation],
        pass2OperationsProvider: (WindowInformation) -> WindowFrameOperations?,
        excludedOwnerPID: Int32 = ProcessInfo.processInfo.processIdentifier,
        retryDelay: TimeInterval = 0.15,
        logSink: (String) -> Void = WindowAndApplicationManager.defaultLogSink
    ) -> [CGWindowID] {
        pulledWindowsLock.lock()
        let records = pulledWindows.values.sorted { $0.windowIdentifier < $1.windowIdentifier }
        pulledWindows.removeAll()
        pulledWindowsLock.unlock()

        let restoredAt = Date()
        var handledWindowIDs = Set<CGWindowID>()
        var movedWindowIDs: [CGWindowID] = []
        var movedWindowIDSet = Set<CGWindowID>()

        for var record in records {
            guard let original = record.originalQuartzFrame else { continue }
            handledWindowIDs.insert(record.windowIdentifier)
            let target = pass1TargetFrameProvider(original)
            let operations = pass1OperationsProvider(record)
            var restoreResult = Self.restoreWindowFrame(
                windowIdentifier: record.windowIdentifier,
                windowTitle: record.windowTitle,
                targetRect: target,
                operations: operations,
                retryDelay: retryDelay,
                logSink: logSink
            )
            // Never leave a window touching the virtual display when it is about to disappear: observed on
            // macOS 26, such a window drops out of every Space and the app shows no window at all until a
            // display is added again. Fall back to the middle of the main display.
            if let landed = restoreResult.actualFrame ?? operations.readFrame(),
               !virtualBounds.isNull,
               landed.intersects(virtualBounds) {
                restoreResult = Self.restoreWindowFrame(
                    windowIdentifier: record.windowIdentifier,
                    windowTitle: record.windowTitle,
                    targetRect: fallbackFrameProvider(original.size),
                    operations: operations,
                    retryDelay: retryDelay,
                    logSink: logSink
                )
                logSink("[Window] 窗口未能回到原位，已改放到主屏中央")
            }
            guard restoreResult.succeeded else { continue }
            if movedWindowIDSet.insert(record.windowIdentifier).inserted {
                movedWindowIDs.append(record.windowIdentifier)
            }
            let windowedRestoredFrame = restoreResult.actualFrame ?? operations.readFrame()
            var confirmedFullScreen = false
            if record.wasFullScreen {
                confirmedFullScreen = Self.restoreFullScreenAfterFrameRestore(
                    windowIdentifier: record.windowIdentifier,
                    windowTitle: record.windowTitle,
                    restoredWindowedFrame: windowedRestoredFrame,
                    virtualBounds: virtualBounds,
                    operations: operations,
                    logSink: logSink
                )
            }
            record.restoredWindowedQuartzFrame = windowedRestoredFrame ?? target
            if confirmedFullScreen {
                record.restoredQuartzFrame = operations.readFrame() ?? windowedRestoredFrame ?? target
            } else {
                record.restoredQuartzFrame = windowedRestoredFrame ?? target
            }
            record.restoredAt = restoredAt
            pulledWindowsLock.lock()
            if recordForReconnect {
                recentlyRestoredWindows[record.windowIdentifier] = record
            } else {
                recentlyRestoredWindows.removeValue(forKey: record.windowIdentifier)
            }
            pulledWindowsLock.unlock()
        }

        // Pass 2: Windows we did not pull (dragged over by hand, or opened there) get the same protection.
        // Skip IDs already processed in Pass 1 and verify overlap via Accessibility (authoritative) because
        // CGWindowListCopyWindowInfo lags ~100–150 ms behind AX frame updates.
        guard !virtualBounds.isNull else { return movedWindowIDs }
        let evacuated = Self.evacuateLingeringWindows(
            candidateWindows: candidateWindowsProvider(),
            virtualBounds: virtualBounds,
            handledWindowIDs: handledWindowIDs,
            excludedOwnerPID: excludedOwnerPID,
            restrictMutations: restrictMutationsToCurrentProcess,
            operationsProvider: pass2OperationsProvider,
            targetFrameForSize: fallbackFrameProvider,
            retryDelay: retryDelay,
            logSink: logSink
        )
        for record in evacuated where movedWindowIDSet.insert(record.windowIdentifier).inserted {
            movedWindowIDs.append(record.windowIdentifier)
        }
        return movedWindowIDs
    }

    internal func recentlyRestoredWindowIdentifiersForTesting() -> [CGWindowID] {
        pulledWindowsLock.lock()
        defer { pulledWindowsLock.unlock() }
        return recentlyRestoredWindows.keys.sorted()
    }

    internal func restorePulledWindowsForTesting(
        virtualBounds: CGRect,
        recordForReconnect: Bool = true,
        pass1OperationsProvider: ((CGWindowID) -> WindowFrameOperations)? = nil,
        pass1TargetFrameProvider: (CGRect) -> CGRect = { $0 },
        fallbackFrameProvider: @escaping (CGSize) -> CGRect,
        candidateWindows: [WindowInformation] = [],
        pass2OperationsProvider: (WindowInformation) -> WindowFrameOperations? = { _ in nil },
        excludedOwnerPID: Int32 = ProcessInfo.processInfo.processIdentifier,
        retryDelay: TimeInterval = 0,
        logSink: (String) -> Void = { _ in }
    ) -> [CGWindowID] {
        restorePulledWindows(
            virtualDisplayID: kCGNullDirectDisplay,
            virtualBounds: virtualBounds,
            recordForReconnect: recordForReconnect,
            pass1OperationsProvider: { record in
                if let pass1OperationsProvider {
                    return pass1OperationsProvider(record.windowIdentifier)
                }
                return Self.frameOperations(for: record.target)
            },
            pass1TargetFrameProvider: pass1TargetFrameProvider,
            fallbackFrameProvider: fallbackFrameProvider,
            candidateWindowsProvider: { candidateWindows },
            pass2OperationsProvider: pass2OperationsProvider,
            excludedOwnerPID: excludedOwnerPID,
            retryDelay: retryDelay,
            logSink: logSink
        )
    }

    /// Scans `candidateWindows` (from `CGWindowListCopyWindowInfo`, whose coordinates can lag ~100–150 ms
    /// behind Accessibility updates) and evacuates only windows that were not already handled in Pass 1
    /// and whose authoritative Accessibility frame still intersects `virtualBounds`.
    @discardableResult
    public static func evacuateLingeringWindows(
        candidateWindows: [WindowInformation],
        virtualBounds: CGRect,
        handledWindowIDs: Set<CGWindowID>,
        excludedOwnerPID: Int32,
        restrictMutations: Bool,
        operationsProvider: (WindowInformation) -> WindowFrameOperations?,
        targetFrameForSize: ((CGSize) -> CGRect)? = nil,
        retryDelay: TimeInterval = 0.15,
        logSink: (String) -> Void = { message in
            print(message)
            fflush(stdout)
        }
    ) -> [LingeringWindowEvacuationRecord] {
        guard !virtualBounds.isNull, !restrictMutations else { return [] }
        var evacuated: [LingeringWindowEvacuationRecord] = []
        for window in candidateWindows {
            guard !handledWindowIDs.contains(window.windowIdentifier),
                  window.ownerProcessIdentifier != excludedOwnerPID else {
                continue
            }
            let cgFrame = CGRect(
                x: window.frameX,
                y: window.frameY,
                width: window.frameWidth,
                height: window.frameHeight
            )
            guard cgFrame.intersects(virtualBounds) else {
                continue
            }
            guard let operations = operationsProvider(window),
                  operations.isOrdinaryApplicationWindow(),
                  let authoritativeFrame = operations.readFrame(),
                  authoritativeFrame.intersects(virtualBounds) else {
                continue
            }
            let targetRect = targetFrameForSize?(authoritativeFrame.size) ?? centeredOnMainDisplay(size: authoritativeFrame.size)
            let restoreResult = restoreWindowFrame(
                windowIdentifier: window.windowIdentifier,
                windowTitle: window.windowTitle,
                targetRect: targetRect,
                operations: operations,
                retryDelay: retryDelay,
                logSink: logSink
            )
            guard restoreResult.succeeded else { continue }
            let finalFrame = restoreResult.actualFrame ?? operations.readFrame() ?? targetRect
            let trimmedTitle = window.windowTitle.trimmingCharacters(in: .whitespacesAndNewlines)
            let windowLabel = trimmedTitle.isEmpty
                ? "id=\(window.windowIdentifier)"
                : "\(trimmedTitle) (id=\(window.windowIdentifier))"
            let logMessage = "[Window] 已将残留于手机屏的窗口移回主屏中央：窗口=\(windowLabel) 原位置=\(formatQuartzRect(authoritativeFrame)) 新位置=\(formatQuartzRect(finalFrame))"
            logSink(logMessage)
            evacuated.append(
                LingeringWindowEvacuationRecord(
                    windowIdentifier: window.windowIdentifier,
                    windowTitle: window.windowTitle,
                    originalFrame: authoritativeFrame,
                    newFrame: finalFrame,
                    logMessage: logMessage
                )
            )
        }
        return evacuated
    }

    private static func centeredOnMainDisplay(size: CGSize) -> CGRect {
        let mainBounds = CGDisplayBounds(CGMainDisplayID())
        let width = min(size.width, mainBounds.width)
        let height = min(size.height, mainBounds.height - 40)
        return CGRect(x: mainBounds.midX - width / 2, y: mainBounds.midY - height / 2, width: width, height: height)
    }

    /// When the phone reconnects shortly after a disconnect (screen locked, app backgrounded, cable
    /// replugged), brings back the windows that were sent home. A window stays on the Mac when the user
    /// has since moved or resized it there, or is currently typing or pointing at the Mac.
    /// Returns how many windows were brought back.
    @discardableResult
    public func repullRecentlyRestoredWindows(
        virtualDisplayID: CGDirectDisplayID,
        maximumAge: TimeInterval = 30 * 60,
        minimumLocalIdleSeconds: Double = 20
    ) -> Int {
        guard virtualDisplayID != kCGNullDirectDisplay else { return 0 }
        let virtualBounds = CGDisplayBounds(virtualDisplayID)
        let targetRect = Self.usableWindowRectInQuartzCoordinates(for: virtualDisplayID, fillEntireArea: true)
        return repullRecentlyRestoredWindows(
            virtualBounds: virtualBounds,
            targetRect: targetRect,
            maximumAge: maximumAge,
            isPersonAway: { self.isPersonAwayFromMac(minimumLocalIdleSeconds: minimumLocalIdleSeconds) }
        )
    }

    @discardableResult
    internal func repullRecentlyRestoredWindowsForTesting(
        virtualBounds: CGRect,
        targetRect: CGRect,
        maximumAge: TimeInterval = 30 * 60,
        isPersonAway: Bool = true,
        now: Date = Date(),
        retryDelay: TimeInterval = 0,
        logSink: (String) -> Void = { _ in }
    ) -> Int {
        repullRecentlyRestoredWindows(
            virtualBounds: virtualBounds,
            targetRect: targetRect,
            maximumAge: maximumAge,
            isPersonAway: { isPersonAway },
            now: now,
            retryDelay: retryDelay,
            logSink: logSink
        )
    }

    private func repullRecentlyRestoredWindows(
        virtualBounds: CGRect,
        targetRect: CGRect,
        maximumAge: TimeInterval = 30 * 60,
        isPersonAway: () -> Bool,
        now: Date = Date(),
        retryDelay: TimeInterval = 0.15,
        logSink: (String) -> Void = WindowAndApplicationManager.defaultLogSink
    ) -> Int {
        pulledWindowsLock.lock()
        let candidates = Array(recentlyRestoredWindows.values)
        recentlyRestoredWindows.removeAll()
        pulledWindowsLock.unlock()
        guard !candidates.isEmpty else { return 0 }

        guard isPersonAway() else { return 0 }

        var count = 0
        for record in candidates {
            let operations = Self.frameOperations(for: record.target)
            guard let restoredAt = record.restoredAt,
                  now.timeIntervalSince(restoredAt) <= maximumAge,
                  Self.isRestoredWindowUnchangedOnMac(record: record, operations: operations) else {
                continue
            }
            if pullTargetOntoVirtualDisplay(
                record.target,
                ownerPID: record.ownerProcessIdentifier,
                applicationName: record.applicationName,
                windowIdentifier: record.windowIdentifier,
                windowTitle: record.windowTitle,
                virtualBounds: virtualBounds,
                targetRect: targetRect,
                initialWasFullScreen: record.wasFullScreen,
                retryDelay: retryDelay,
                logSink: logSink
            ).moved {
                count += 1
            }
        }
        return count
    }

    private static func isRestoredWindowUnchangedOnMac(
        record: PulledWindowRecord,
        operations: WindowFrameOperations
    ) -> Bool {
        guard let restoredFrame = record.restoredQuartzFrame,
              let currentFrame = operations.readFrame() else {
            return false
        }
        if framesMatch(currentFrame, restoredFrame) {
            return true
        }
        // A window restored back to macOS native full-screen may finish expanding to its display's full bounds
        // shortly after our 1.5s confirmation budget. As long as it is currently in full-screen on the display
        // containing the restored windowed frame's center, treat it as untouched on that display.
        if record.wasFullScreen,
           operations.readFullScreen(),
           let windowedFrame = record.restoredWindowedQuartzFrame {
            let windowedCenter = CGPoint(x: windowedFrame.midX, y: windowedFrame.midY)
            if currentFrame.contains(windowedCenter) {
                return true
            }
        }
        return false
    }

    private func takePulledWindowRecord(windowIdentifier: CGWindowID) -> PulledWindowRecord? {
        pulledWindowsLock.lock()
        defer { pulledWindowsLock.unlock() }
        return pulledWindows.removeValue(forKey: windowIdentifier)
    }

    private static let axFullScreenAttribute = "AXFullScreen" as CFString
    private static let fullScreenExitTimeout: TimeInterval = 2.5
    private static let fullScreenExitPollInterval: TimeInterval = 0.1
    private static let fullScreenExitAnimationSettleDelay: TimeInterval = 0.3
    private static let fullScreenRestoreTimeout: TimeInterval = 1.5
    private static let fullScreenRestorePollInterval: TimeInterval = 0.1

    public static func defaultLogSink(_ message: String) {
        print(message)
        fflush(stdout)
    }

    private static func formatWindowLabel(windowTitle: String, windowIdentifier: CGWindowID) -> String {
        let trimmedTitle = windowTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmedTitle.isEmpty ? "id=\(windowIdentifier)" : "\(trimmedTitle) (id=\(windowIdentifier))"
    }

    private static func readAXFullScreen(_ axWindow: AXUIElement) -> Bool {
        var valueRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(axWindow, axFullScreenAttribute, &valueRef) == .success,
              let value = valueRef else {
            return false
        }
        if CFGetTypeID(value) == CFBooleanGetTypeID() {
            return CFBooleanGetValue((value as! CFBoolean))
        }
        return (value as? NSNumber)?.boolValue ?? false
    }

    private static func isAXAttributeSettable(_ axWindow: AXUIElement, attribute: CFString) -> Bool {
        var settable = DarwinBoolean(false)
        guard AXUIElementIsAttributeSettable(axWindow, attribute, &settable) == .success else {
            return false
        }
        return settable.boolValue
    }

    private static func setAXFullScreen(_ axWindow: AXUIElement, fullScreen: Bool) -> Bool {
        guard isAXAttributeSettable(axWindow, attribute: axFullScreenAttribute) else {
            return false
        }
        let value: CFBoolean = fullScreen ? kCFBooleanTrue : kCFBooleanFalse
        return AXUIElementSetAttributeValue(axWindow, axFullScreenAttribute, value) == .success
    }

    private static func isAXFullScreenTransitionFinished(_ axWindow: AXUIElement) -> Bool {
        var pid: pid_t = 0
        guard AXUIElementGetPid(axWindow, &pid) == .success, pid > 0 else {
            return false
        }
        let appElement = AXUIElementCreateApplication(pid)
        var windowsRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(appElement, kAXWindowsAttribute as CFString, &windowsRef) == .success,
              let axWindows = windowsRef as? [AXUIElement] else {
            return false
        }
        let entries = axWindows.map { element in
            FullScreenTransitionWindowEntry(
                isTargetWindow: CFEqual(element, axWindow),
                subrole: readAXStringAttribute(element, attribute: kAXSubroleAttribute as CFString)
            )
        }
        return isFullScreenTransitionFinished(in: entries)
    }

    private enum FullScreenExitOutcome: Equatable {
        case notFullScreen
        case exited
        case failed(reason: ProtocolReason)
    }

    private static func exitFullScreenIfNeeded(
        applicationName: String,
        operations: WindowFrameOperations,
        timeout: TimeInterval = fullScreenExitTimeout,
        pollInterval: TimeInterval = fullScreenExitPollInterval,
        settleDelay: TimeInterval = fullScreenExitAnimationSettleDelay,
        logSink: (String) -> Void = defaultLogSink
    ) -> FullScreenExitOutcome {
        guard operations.readFullScreen() else {
            return .notFullScreen
        }
        logSink("[Window] \(applicationName) 的窗口处于全屏，先退出全屏")
        let failReason = ProtocolReason(.fullScreenExitFailed, ProtocolReason.applicationNameArgument(applicationName))
        guard operations.isFullScreenSettable(), operations.setFullScreen(false) else {
            return .failed(reason: failReason)
        }

        let effectiveTimeout = max(0, timeout)
        let effectivePollInterval = max(0.001, pollInterval)
        let startUptime = ProcessInfo.processInfo.systemUptime
        var sleptDuration: TimeInterval = 0

        func currentElapsed() -> TimeInterval {
            let wallElapsed = max(0, ProcessInfo.processInfo.systemUptime - startUptime)
            return max(wallElapsed, sleptDuration)
        }

        while true {
            let exitedFullScreen = !operations.readFullScreen()
            let positionSettable = exitedFullScreen && operations.isPositionSettable()
            if positionSettable && operations.isFullScreenTransitionFinished() {
                if settleDelay > 0 {
                    operations.sleep(settleDelay)
                }
                return .exited
            }
            let elapsed = currentElapsed()
            let remainingBudget = effectiveTimeout - elapsed
            if remainingBudget <= 1e-6 {
                if positionSettable {
                    let timeoutText = String(format: "%.1f", effectiveTimeout)
                    logSink("[Window] \(applicationName) 的窗口退出全屏后 \(timeoutText) 秒内过渡没有结束，仍尝试移动")
                    return .exited
                }
                return .failed(reason: failReason)
            }
            let step = min(effectivePollInterval, remainingBudget)
            operations.sleep(step)
            sleptDuration += step
        }
    }

    @discardableResult
    private static func restoreFullScreenAfterFrameRestore(
        windowIdentifier: CGWindowID,
        windowTitle: String,
        restoredWindowedFrame: CGRect?,
        virtualBounds: CGRect,
        operations: WindowFrameOperations,
        timeout: TimeInterval = fullScreenRestoreTimeout,
        pollInterval: TimeInterval = fullScreenRestorePollInterval,
        logSink: (String) -> Void = defaultLogSink
    ) -> Bool {
        let windowLabel = formatWindowLabel(windowTitle: windowTitle, windowIdentifier: windowIdentifier)
        guard let landed = restoredWindowedFrame,
              virtualBounds.isNull || !landed.intersects(virtualBounds) else {
            logSink("[Window] \(windowLabel) 尚未确认离开手机屏，跳过恢复全屏")
            return false
        }
        guard operations.isFullScreenSettable(), operations.setFullScreen(true) else {
            logSink("[Window] 已把 \(windowLabel) 放回原处，但恢复全屏失败")
            return false
        }

        let effectiveTimeout = max(0, timeout)
        let effectivePollInterval = max(0.001, pollInterval)
        let startUptime = ProcessInfo.processInfo.systemUptime
        var sleptDuration: TimeInterval = 0

        func currentElapsed() -> TimeInterval {
            let wallElapsed = max(0, ProcessInfo.processInfo.systemUptime - startUptime)
            return max(wallElapsed, sleptDuration)
        }

        while true {
            if operations.readFullScreen() {
                logSink("[Window] 已把 \(windowLabel) 放回原处并恢复全屏")
                return true
            }
            let elapsed = currentElapsed()
            let remainingBudget = effectiveTimeout - elapsed
            if remainingBudget <= 1e-6 {
                let timeoutText = String(format: "%.1f", effectiveTimeout)
                logSink("[Window] 已把 \(windowLabel) 放回原处，等待 \(timeoutText) 秒未确认恢复全屏，继续清理")
                return false
            }
            let step = min(effectivePollInterval, remainingBudget)
            operations.sleep(step)
            sleptDuration += step
        }
    }

    private static func resolveApplicationDisplayName(
        ownerPID: Int32,
        preferredName: String? = nil,
        fallbackBundleID: String? = nil,
        windowIdentifier: CGWindowID? = nil
    ) -> String {
        if let preferred = preferredName?.trimmingCharacters(in: .whitespacesAndNewlines),
           !preferred.isEmpty {
            return preferred
        }
        if let runningApp = NSRunningApplication(processIdentifier: ownerPID),
           let localized = runningApp.localizedName?.trimmingCharacters(in: .whitespacesAndNewlines),
           !localized.isEmpty {
            return localized
        }
        if let windowIdentifier,
           let list = CGWindowListCopyWindowInfo([.optionIncludingWindow], windowIdentifier) as? [[String: Any]],
           let entry = list.first,
           let owner = (entry[kCGWindowOwnerName as String] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
           !owner.isEmpty {
            return owner
        }
        if let bundleID = fallbackBundleID?.trimmingCharacters(in: .whitespacesAndNewlines),
           !bundleID.isEmpty {
            return bundleID
        }
        if let runningApp = NSRunningApplication(processIdentifier: ownerPID),
           let bundleID = runningApp.bundleIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines),
           !bundleID.isEmpty {
            return bundleID
        }
        return ProtocolReason.unnamedApplicationChineseName
    }

    private static func readAXFrame(_ axWindow: AXUIElement) -> CGRect? {
        var positionRef: CFTypeRef?
        var sizeRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(axWindow, kAXPositionAttribute as CFString, &positionRef) == .success,
              AXUIElementCopyAttributeValue(axWindow, kAXSizeAttribute as CFString, &sizeRef) == .success,
              let positionValue = positionRef,
              let sizeValue = sizeRef,
              CFGetTypeID(positionValue) == AXValueGetTypeID(),
              CFGetTypeID(sizeValue) == AXValueGetTypeID() else {
            return nil
        }
        var origin = CGPoint.zero
        var size = CGSize.zero
        guard AXValueGetValue(positionValue as! AXValue, .cgPoint, &origin),
              AXValueGetValue(sizeValue as! AXValue, .cgSize, &size) else {
            return nil
        }
        return CGRect(origin: origin, size: size)
    }

    private static func isOrdinaryApplicationWindow(_ axWindow: AXUIElement) -> Bool {
        let role = readAXStringAttribute(axWindow, attribute: kAXRoleAttribute as CFString)
        let subrole = readAXStringAttribute(axWindow, attribute: kAXSubroleAttribute as CFString)
        return isOrdinaryApplicationWindowRole(role: role, subrole: subrole)
    }

    /// Checks the size the app actually accepted. Apps with a hard minimum width (Electron windows such
    /// as Electron chat apps stop at 550pt, System Settings stops at 740pt) stay wider than requested.
    /// Only meaningful when the window really landed at the requested origin; a move that failed would
    /// otherwise report the window's old, larger size as its minimum.
    private static func measuredMinimumWidth(appliedFrame: CGRect?, requestedRect: CGRect) -> Double {
        guard let applied = appliedFrame,
              abs(applied.minX - requestedRect.minX) < 2,
              abs(applied.minY - requestedRect.minY) < 2,
              applied.width > requestedRect.width + 1 else {
            return 0
        }
        return Double(applied.width)
    }

    /// Keeps the original frame when its display still exists; otherwise centers it on the main display.
    private static func frameOnAvailableDisplay(_ frame: CGRect, excluding virtualDisplayID: CGDirectDisplayID) -> CGRect {
        var displayCount: UInt32 = 0
        var displays = [CGDirectDisplayID](repeating: 0, count: 16)
        if CGGetActiveDisplayList(UInt32(displays.count), &displays, &displayCount) == .success {
            let center = CGPoint(x: frame.midX, y: frame.midY)
            for displayID in displays.prefix(Int(displayCount)) where displayID != virtualDisplayID {
                if CGDisplayBounds(displayID).contains(center) {
                    return frame
                }
            }
        }
        let mainBounds = CGDisplayBounds(CGMainDisplayID())
        let width = min(frame.width, mainBounds.width)
        let height = min(frame.height, mainBounds.height - 30)
        return CGRect(x: mainBounds.midX - width / 2, y: mainBounds.midY - height / 2, width: width, height: height)
    }

    /// Records that an input event from the phone was just injected. Those events go through the HID system,
    /// so they reset the same idle clock as the Mac's own keyboard and mouse and have to be told apart.
    public func noteRemoteInputInjected() {
        pulledWindowsLock.lock()
        lastRemoteInputUptimeNanoseconds = DispatchTime.now().uptimeNanoseconds
        pulledWindowsLock.unlock()
    }

    /// The person counts as away from the Mac when its keyboard and mouse have been idle long enough, or when
    /// nothing has come from them since the phone was last used, i.e. the newest activity was on the phone.
    private func isPersonAwayFromMac(minimumLocalIdleSeconds: Double) -> Bool {
        let hidIdle = Self.secondsSinceLastLocalInput()
        if hidIdle >= minimumLocalIdleSeconds { return true }
        pulledWindowsLock.lock()
        let lastRemote = lastRemoteInputUptimeNanoseconds
        pulledWindowsLock.unlock()
        guard let lastRemote else { return false }
        let secondsSinceRemote = Double(DispatchTime.now().uptimeNanoseconds &- lastRemote) / 1_000_000_000
        // The HID idle clock includes our own injections; if it is not shorter than the time since the last
        // one (1s tolerance), no event came from the Mac's own devices after the phone was last used.
        return hidIdle + 1.0 >= secondsSinceRemote
    }

    /// Seconds since the last HID-level keyboard, mouse or trackpad event, including events injected for the phone.
    private static func secondsSinceLastLocalInput() -> Double {
        let kinds: [CGEventType] = [.keyDown, .mouseMoved, .leftMouseDown, .rightMouseDown, .scrollWheel]
        return kinds
            .map { CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: $0) }
            .min() ?? .infinity
    }

    public func activateApplicationOnly(
        _ request: ActivateApplicationRequestPayload
    ) -> ActivateApplicationResponsePayload {
        let ownPID = ProcessInfo.processInfo.processIdentifier
        if restrictMutationsToCurrentProcess && request.processIdentifier != ownPID {
            return ActivateApplicationResponsePayload(
                processIdentifier: request.processIdentifier,
                succeeded: false,
                reason: ProtocolReason(.testModeActivationBlocked)
            )
        }
        let runningApp = NSRunningApplication(processIdentifier: request.processIdentifier)
            ?? NSWorkspace.shared.runningApplications.first(where: { $0.bundleIdentifier == request.bundleIdentifier })
        guard let app = runningApp else {
            return ActivateApplicationResponsePayload(
                processIdentifier: request.processIdentifier,
                succeeded: false,
                reason: ProtocolReason(.applicationNotRunning)
            )
        }
        _ = app.activate()
        return ActivateApplicationResponsePayload(
            processIdentifier: app.processIdentifier,
            succeeded: true,
            reason: ProtocolReason(.applicationActivated)
        )
    }

    public func activateAndPullApplication(
        _ request: ActivateApplicationRequestPayload,
        virtualDisplayID: CGDirectDisplayID
    ) -> ActivateApplicationResponsePayload {
        activateAndPullApplicationWithPullInfo(request, virtualDisplayID: virtualDisplayID).response
    }

    public func activateAndPullApplicationWithPullInfo(
        _ request: ActivateApplicationRequestPayload,
        virtualDisplayID: CGDirectDisplayID,
        recordOriginalFrameIfOffVirtual: Bool = true
    ) -> (response: ActivateApplicationResponsePayload, pulledMinimumWidth: Double) {
        let ownPID = ProcessInfo.processInfo.processIdentifier
        if restrictMutationsToCurrentProcess && request.processIdentifier != ownPID {
            return (
                ActivateApplicationResponsePayload(
                    processIdentifier: request.processIdentifier,
                    succeeded: false,
                    reason: ProtocolReason(.testModeActivationAndMoveBlocked)
                ),
                0
            )
        }
        guard virtualDisplayID != kCGNullDirectDisplay else {
            return (
                ActivateApplicationResponsePayload(
                    processIdentifier: request.processIdentifier,
                    succeeded: false,
                    reason: ProtocolReason(.virtualDisplayNotReady)
                ),
                0
            )
        }

        let runningApp = NSRunningApplication(processIdentifier: request.processIdentifier)
            ?? NSWorkspace.shared.runningApplications.first(where: { $0.bundleIdentifier == request.bundleIdentifier })

        guard let app = runningApp else {
            return (
                ActivateApplicationResponsePayload(
                    processIdentifier: request.processIdentifier,
                    succeeded: false,
                    reason: ProtocolReason(.applicationNotRunning)
                ),
                0
            )
        }

        _ = app.activate()

        if app.processIdentifier == ownPID {
            let visibleOwnWindows = Self.listVisibleOwnWindowIdentifiersAndTitles()
            guard !visibleOwnWindows.isEmpty else {
                return (
                    ActivateApplicationResponsePayload(
                        processIdentifier: app.processIdentifier,
                        succeeded: false,
                        reason: ProtocolReason(.applicationHasNoMovableWindow)
                    ),
                    0
                )
            }
            var anyMoved = false
            var widestMinimumWidth: Double = 0
            let ownAppName = Self.resolveApplicationDisplayName(
                ownerPID: ownPID,
                preferredName: app.localizedName,
                fallbackBundleID: request.bundleIdentifier
            )
            for item in visibleOwnWindows {
                let pullResult = pullTargetOntoVirtualDisplay(
                    .ownWindow(item.windowIdentifier),
                    ownerPID: ownPID,
                    applicationName: ownAppName,
                    windowIdentifier: item.windowIdentifier,
                    windowTitle: item.title,
                    virtualDisplayID: virtualDisplayID,
                    recordOriginalFrameIfOffVirtual: recordOriginalFrameIfOffVirtual
                )
                if pullResult.moved {
                    anyMoved = true
                }
                widestMinimumWidth = max(widestMinimumWidth, pullResult.minimumWidth)
                Self.orderOwnWindowFront(windowIdentifier: item.windowIdentifier, makeKey: true)
            }
            return (
                ActivateApplicationResponsePayload(
                    processIdentifier: app.processIdentifier,
                    succeeded: anyMoved,
                    reason: ProtocolReason(anyMoved ? .applicationActivatedAndFilled : .applicationWindowPositionFailed)
                ),
                widestMinimumWidth
            )
        }

        let appName = Self.resolveApplicationDisplayName(
            ownerPID: app.processIdentifier,
            preferredName: app.localizedName,
            fallbackBundleID: request.bundleIdentifier
        )
        let diagnosticIdentifier = Self.resolveDiagnosticApplicationIdentifier(
            requestBundleIdentifier: request.bundleIdentifier,
            runningAppBundleIdentifier: app.bundleIdentifier,
            fallbackName: appName
        )
        let appElement = AXUIElementCreateApplication(app.processIdentifier)

        return pullActivatedApplicationPrimaryWindow(
            processIdentifier: app.processIdentifier,
            applicationName: appName,
            diagnosticIdentifier: diagnosticIdentifier,
            readCandidates: { Self.readAXWindowCandidates(forApplication: appElement) },
            pullMatchedWindow: { primaryWindow in
                AXUIElementSetAttributeValue(primaryWindow, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
                let pullResult = self.pullWindowOntoVirtualDisplay(
                    primaryWindow,
                    ownerPID: app.processIdentifier,
                    applicationName: appName,
                    knownWindowID: nil,
                    virtualDisplayID: virtualDisplayID,
                    recordOriginalFrameIfOffVirtual: recordOriginalFrameIfOffVirtual
                )
                if pullResult.moved {
                    _ = AXUIElementPerformAction(primaryWindow, kAXRaiseAction as CFString)
                }
                return pullResult
            }
        )
    }

    private func pullActivatedApplicationPrimaryWindow<Element>(
        processIdentifier: Int32,
        applicationName: String,
        diagnosticIdentifier: String,
        timeout: TimeInterval = 1.5,
        pollInterval: TimeInterval = 0.1,
        readCandidates: () -> [AXWindowCandidate<Element>],
        sleep: (TimeInterval) -> Void = { Thread.sleep(forTimeInterval: $0) },
        logSink: (String) -> Void = WindowAndApplicationManager.defaultLogSink,
        pullMatchedWindow: (Element) -> PullResult
    ) -> (response: ActivateApplicationResponsePayload, pulledMinimumWidth: Double) {
        switch Self.resolvePrimaryOrdinaryWindowWithPolling(
            applicationName: applicationName,
            diagnosticIdentifier: diagnosticIdentifier,
            timeout: timeout,
            pollInterval: pollInterval,
            readCandidates: readCandidates,
            sleep: sleep,
            logSink: logSink
        ) {
        case .found(let primaryWindow):
            let pullResult = pullMatchedWindow(primaryWindow)
            return (
                ActivateApplicationResponsePayload(
                    processIdentifier: processIdentifier,
                    succeeded: pullResult.moved,
                    reason: Self.activateApplicationPullResponseReason(
                        pullResult: pullResult,
                        applicationName: applicationName
                    )
                ),
                pullResult.minimumWidth
            )
        case .notFound(let reason, _):
            return (
                ActivateApplicationResponsePayload(
                    processIdentifier: processIdentifier,
                    succeeded: false,
                    reason: reason
                ),
                0
            )
        }
    }

    /// Restores a window back to `targetRect` by setting size first and position second, reading back
    /// and comparing the actual frame, retrying once on mismatch, and logging window + expected/actual
    /// frames if the second attempt still disagrees.
    @discardableResult
    public static func restoreWindowFrame(
        windowIdentifier: CGWindowID,
        windowTitle: String,
        targetRect: CGRect,
        operations: WindowFrameOperations,
        retryDelay: TimeInterval = 0.15,
        logSink: (String) -> Void = { message in
            print(message)
            fflush(stdout)
        }
    ) -> WindowRestoreResult {
        let maxAttempts = 2
        var anySetSucceeded = false
        var lastActualFrame: CGRect?

        for attempt in 1...maxAttempts {
            if attempt > 1 && retryDelay > 0 {
                operations.sleep(retryDelay)
            }
            // Size FIRST, then Position: when returning a tall window from a portrait virtual display
            // (e.g. 740x1390) to a shorter main display (e.g. 740x625 at y=618), moving first causes
            // WindowServer to clamp y near the top and keep the tall height. Shrinking first prevents that.
            let sizeOK = operations.setSize(targetRect.size)
            let positionOK = operations.setPosition(targetRect.origin)
            if sizeOK || positionOK {
                anySetSucceeded = true
            }
            let actual = operations.readFrame()
            lastActualFrame = actual
            if let actual, framesMatch(actual, targetRect) {
                return WindowRestoreResult(
                    succeeded: true,
                    attempts: attempt,
                    expectedFrame: targetRect,
                    actualFrame: actual,
                    matchedExactly: true,
                    failureLogMessage: nil
                )
            }
        }

        let trimmedTitle = windowTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        let windowLabel = trimmedTitle.isEmpty ? "id=\(windowIdentifier)" : "\(trimmedTitle) (id=\(windowIdentifier))"
        let expectedText = formatQuartzRect(targetRect)
        let actualText = lastActualFrame.map(formatQuartzRect) ?? "无法读取"
        let logMessage = "[Window] 窗口归还位置尺寸不一致：窗口=\(windowLabel) 预期=\(expectedText) 实际=\(actualText)"
        logSink(logMessage)
        return WindowRestoreResult(
            succeeded: anySetSucceeded,
            attempts: maxAttempts,
            expectedFrame: targetRect,
            actualFrame: lastActualFrame,
            matchedExactly: false,
            failureLogMessage: logMessage
        )
    }

    private static func formatQuartzRect(_ rect: CGRect) -> String {
        "(x=\(Int(rect.minX.rounded())), y=\(Int(rect.minY.rounded())), w=\(Int(rect.width.rounded())), h=\(Int(rect.height.rounded())))"
    }

    private static func frameOperations(for target: PulledWindowTarget) -> WindowFrameOperations {
        switch target {
        case .axWindow(let axWindow):
            return WindowFrameOperations(
                readFrame: { readAXFrame(axWindow) },
                setSize: { size in
                    var mutableSize = size
                    guard let sizeVal = AXValueCreate(.cgSize, &mutableSize) else { return false }
                    return AXUIElementSetAttributeValue(axWindow, kAXSizeAttribute as CFString, sizeVal) == .success
                },
                setPosition: { origin in
                    var mutableOrigin = origin
                    guard let posVal = AXValueCreate(.cgPoint, &mutableOrigin) else { return false }
                    return AXUIElementSetAttributeValue(axWindow, kAXPositionAttribute as CFString, posVal) == .success
                },
                isOrdinaryApplicationWindow: { isOrdinaryApplicationWindow(axWindow) },
                readFullScreen: { readAXFullScreen(axWindow) },
                isFullScreenSettable: { isAXAttributeSettable(axWindow, attribute: axFullScreenAttribute) },
                setFullScreen: { fullScreen in setAXFullScreen(axWindow, fullScreen: fullScreen) },
                isPositionSettable: { isAXAttributeSettable(axWindow, attribute: kAXPositionAttribute as CFString) },
                isFullScreenTransitionFinished: { isAXFullScreenTransitionFinished(axWindow) }
            )
        case .ownWindow(let windowIdentifier):
            return WindowFrameOperations(
                readFrame: { readOwnWindowQuartzFrame(windowIdentifier: windowIdentifier) },
                setSize: { size in
                    setOwnWindowQuartzSize(windowIdentifier: windowIdentifier, size: size)
                },
                setPosition: { origin in
                    setOwnWindowQuartzPosition(windowIdentifier: windowIdentifier, origin: origin)
                }
            )
        case .simulatedAXWindow(let operations):
            return operations
        }
    }

    private static func applyFrameForVirtualDisplay(
        _ target: PulledWindowTarget,
        targetRect: CGRect,
        retryDelay: TimeInterval = 0.15,
        logSink: (String) -> Void = defaultLogSink
    ) -> AXFrameApplyOutcome {
        switch target {
        case .axWindow(let axWindow):
            return applyQuartzFrameToAXWindow(
                axWindow,
                targetRect: targetRect,
                retryDelay: retryDelay,
                logSink: logSink
            )
        case .simulatedAXWindow(let operations):
            return applyQuartzFrameToAXWindow(
                targetRect: targetRect,
                operations: operations,
                retryDelay: retryDelay,
                logSink: logSink
            )
        case .ownWindow(let windowIdentifier):
            let ok = applyQuartzFrameToOwnWindowOnVirtualDisplay(
                windowIdentifier: windowIdentifier,
                targetRect: targetRect
            )
            return ok ? .landed : .failed
        }
    }

    private static func runOnMain<T>(_ work: () -> T) -> T {
        if Thread.isMainThread {
            return work()
        }
        return DispatchQueue.main.sync(execute: work)
    }

    /// `NSWindow.windowNumber` 转成 `CGWindowID`，转不了时返回 nil。
    /// 菜单栏图标所在的 `NSStatusBarWindow` 编号是 2^32、2^33 这类超出 UInt32 的值（macOS 26、27 实测），
    /// 直接写 `UInt32(windowNumber)` 会触发运行时错误让进程闪退（菜单栏版 Koala 在 MacBook 上出现过）。
    static func cgWindowIdentifier(fromWindowNumber windowNumber: Int) -> CGWindowID? {
        guard windowNumber > 0 else { return nil }
        return CGWindowID(exactly: windowNumber)
    }

    struct OwnWindowSnapshot: Equatable {
        let windowNumber: Int
        let isVisible: Bool
        let level: NSWindow.Level
        let title: String
    }

    /// 本进程里能拉到手机上的窗口：可见、普通层级、编号能表示成 `CGWindowID`。
    /// 菜单栏图标和菜单所在的窗口层级更高，排除在外。
    static func movableOwnWindows(
        from snapshots: [OwnWindowSnapshot]
    ) -> [(windowIdentifier: CGWindowID, title: String)] {
        snapshots.compactMap { snapshot in
            guard snapshot.isVisible,
                  snapshot.level == .normal,
                  let identifier = cgWindowIdentifier(fromWindowNumber: snapshot.windowNumber) else {
                return nil
            }
            return (identifier, snapshot.title)
        }
    }

    private static func findOwnNSWindow(windowIdentifier: CGWindowID) -> NSWindow? {
        NSApp?.windows.first { cgWindowIdentifier(fromWindowNumber: $0.windowNumber) == windowIdentifier }
    }

    private static func ownWindowExists(windowIdentifier: CGWindowID) -> Bool {
        runOnMain { findOwnNSWindow(windowIdentifier: windowIdentifier) != nil }
    }

    static func listVisibleOwnWindowIdentifiersAndTitles() -> [(windowIdentifier: CGWindowID, title: String)] {
        runOnMain {
            movableOwnWindows(from: (NSApp?.windows ?? []).map { window in
                OwnWindowSnapshot(
                    windowNumber: window.windowNumber,
                    isVisible: window.isVisible,
                    level: window.level,
                    title: window.title
                )
            })
        }
    }

    private static func readOwnWindowTitle(windowIdentifier: CGWindowID) -> String {
        runOnMain { findOwnNSWindow(windowIdentifier: windowIdentifier)?.title ?? "" }
    }

    private static func readOwnWindowMinimumWidth(windowIdentifier: CGWindowID) -> Double {
        runOnMain {
            guard let window = findOwnNSWindow(windowIdentifier: windowIdentifier) else { return 0 }
            return Double(max(window.minSize.width, window.contentMinSize.width))
        }
    }

    private static func orderOwnWindowFront(windowIdentifier: CGWindowID, makeKey: Bool) {
        runOnMain {
            guard let window = findOwnNSWindow(windowIdentifier: windowIdentifier) else { return }
            if makeKey {
                window.makeKeyAndOrderFront(nil)
            } else {
                window.orderFrontRegardless()
            }
        }
    }

    private static func quartzRect(fromAppKitFrame frame: NSRect) -> CGRect {
        let mainHeight = CGDisplayBounds(CGMainDisplayID()).height
        return CGRect(x: frame.minX, y: mainHeight - frame.maxY, width: frame.width, height: frame.height)
    }

    private static func appKitRect(fromQuartzRect rect: CGRect) -> NSRect {
        let mainHeight = CGDisplayBounds(CGMainDisplayID()).height
        return NSRect(x: rect.minX, y: mainHeight - rect.maxY, width: rect.width, height: rect.height)
    }

    private static func readOwnWindowQuartzFrame(windowIdentifier: CGWindowID) -> CGRect? {
        runOnMain {
            guard let window = findOwnNSWindow(windowIdentifier: windowIdentifier) else { return nil }
            return quartzRect(fromAppKitFrame: window.frame)
        }
    }

    private static func setOwnWindowQuartzSize(windowIdentifier: CGWindowID, size: CGSize) -> Bool {
        runOnMain {
            guard let window = findOwnNSWindow(windowIdentifier: windowIdentifier) else { return false }
            let current = window.frame
            // Keep Quartz top-left (AppKit minX, maxY) fixed while resizing.
            let resized = NSRect(
                x: current.minX,
                y: current.maxY - size.height,
                width: size.width,
                height: size.height
            )
            window.setFrame(resized, display: true)
            return true
        }
    }

    private static func setOwnWindowQuartzPosition(windowIdentifier: CGWindowID, origin: CGPoint) -> Bool {
        runOnMain {
            guard let window = findOwnNSWindow(windowIdentifier: windowIdentifier) else { return false }
            let currentSize = window.frame.size
            let targetQuartz = CGRect(origin: origin, size: currentSize)
            window.setFrame(appKitRect(fromQuartzRect: targetQuartz), display: true)
            return true
        }
    }

    private static func applyQuartzFrameToOwnWindowOnVirtualDisplay(
        windowIdentifier: CGWindowID,
        targetRect: CGRect
    ) -> Bool {
        runOnMain {
            guard let window = findOwnNSWindow(windowIdentifier: windowIdentifier) else { return false }
            var desiredAppKit = appKitRect(fromQuartzRect: targetRect)
            let minAllowedWidth = max(window.minSize.width, window.contentMinSize.width)
            if minAllowedWidth > desiredAppKit.width {
                // Keep the window anchored at the virtual display's top-left corner without shifting left.
                desiredAppKit.size.width = minAllowedWidth
            }
            window.setFrame(desiredAppKit, display: true)
            window.orderFrontRegardless()
            return true
        }
    }

    public static func applyQuartzFrameToAXWindow(
        targetRect: CGRect,
        operations: WindowFrameOperations,
        retryDelay: TimeInterval = 0.15,
        logSink: (String) -> Void = defaultLogSink
    ) -> AXFrameApplyOutcome {
        // Position -> Size -> Position, then read back. When pulling a window from a shorter display onto a
        // taller portrait virtual display, moving first lets macOS use the virtual display's size limits.
        // Windows wider than the display stay anchored at the virtual display's top-left corner (`targetRect.origin`).
        var anySetSucceeded = false
        var lastReadFrame: CGRect?
        for attempt in 0..<3 {
            if attempt > 0 && retryDelay > 0 {
                operations.sleep(retryDelay)
            }
            let firstPosOK = operations.setPosition(targetRect.origin)
            let sizeOK = operations.setSize(targetRect.size)
            let secondPosOK = operations.setPosition(targetRect.origin)
            if firstPosOK || sizeOK || secondPosOK {
                anySetSucceeded = true
            }
            lastReadFrame = operations.readFrame()
            if anySetSucceeded,
               let applied = lastReadFrame,
               framesMatch(applied, targetRect),
               isFrame(applied, landedIn: targetRect) {
                return .landed
            }
        }
        guard anySetSucceeded else {
            logSink("[Window] AX 设置窗口位置失败：目标=\(formatQuartzRect(targetRect))")
            return .failed
        }
        if let applied = lastReadFrame, isFrame(applied, landedIn: targetRect) {
            return .landed
        }
        let frameText = lastReadFrame.map(formatQuartzRect) ?? "无法读取"
        logSink("[Window] 窗口没有移动：设置接口返回成功，但读回位置仍是 \(frameText)")
        return .setButNotLanded
    }

    private static func applyQuartzFrameToAXWindow(
        _ axWindow: AXUIElement,
        targetRect: CGRect,
        retryDelay: TimeInterval = 0.15,
        logSink: (String) -> Void = defaultLogSink
    ) -> AXFrameApplyOutcome {
        applyQuartzFrameToAXWindow(
            targetRect: targetRect,
            operations: frameOperations(for: .axWindow(axWindow)),
            retryDelay: retryDelay,
            logSink: logSink
        )
    }

    private func cachedSmallPNGIcon(for app: NSRunningApplication) -> Data {
        let pid = app.processIdentifier
        iconCacheLock.lock()
        if let cached = iconPNGCacheByPID[pid] {
            iconCacheLock.unlock()
            return cached
        }
        iconCacheLock.unlock()

        var generated = Data()
        let renderWork = {
            guard let sourceIcon = app.icon else { return }
            let targetSize = NSSize(width: 48, height: 48)
            guard let bitmap = NSBitmapImageRep(
                bitmapDataPlanes: nil,
                pixelsWide: 48,
                pixelsHigh: 48,
                bitsPerSample: 8,
                samplesPerPixel: 4,
                hasAlpha: true,
                isPlanar: false,
                colorSpaceName: .deviceRGB,
                bytesPerRow: 0,
                bitsPerPixel: 0
            ) else { return }
            NSGraphicsContext.saveGraphicsState()
            if let ctx = NSGraphicsContext(bitmapImageRep: bitmap) {
                NSGraphicsContext.current = ctx
                sourceIcon.draw(
                    in: NSRect(origin: .zero, size: targetSize),
                    from: .zero,
                    operation: .copy,
                    fraction: 1.0
                )
            }
            NSGraphicsContext.restoreGraphicsState()
            if let png = bitmap.representation(using: .png, properties: [:]) {
                generated = png
            }
        }
        if Thread.isMainThread {
            renderWork()
        } else {
            DispatchQueue.main.sync(execute: renderWork)
        }

        iconCacheLock.lock()
        iconPNGCacheByPID[pid] = generated
        iconCacheLock.unlock()
        return generated
    }
}
