import Foundation
import CoreGraphics

/// Result of waiting for WindowServer (`CGWindowListCopyWindowInfo`) to reflect that restored/evacuated
/// windows have left the virtual display before destroying it.
public struct VirtualDisplayDepartureWaitResult: Equatable {
    public let timedOut: Bool
    public let elapsed: TimeInterval
    public let remainingWindowIDs: [CGWindowID]
    public let pollCount: Int

    public init(
        timedOut: Bool,
        elapsed: TimeInterval,
        remainingWindowIDs: [CGWindowID],
        pollCount: Int
    ) {
        self.timedOut = timedOut
        self.elapsed = elapsed
        self.remainingWindowIDs = remainingWindowIDs
        self.pollCount = pollCount
    }
}

extension WindowAndApplicationManager {
    /// Polls `CGWindowListCopyWindowInfo` until every window in `windowIDs` either no longer intersects
    /// `virtualBounds` or is no longer present in the on-screen window list, then waits an extra
    /// `settleMargin` so WindowServer commits the new display membership before the virtual display is
    /// destroyed. Caps total wait time at `timeout` (logging remaining IDs on timeout) and returns
    /// immediately without sleeping when `windowIDs` is empty.
    @discardableResult
    public static func waitForWindowsToLeaveVirtualDisplay(
        windowIDs: [CGWindowID],
        virtualBounds: CGRect,
        frameProvider: ((Set<CGWindowID>) -> [CGWindowID: CGRect])? = nil,
        timeout: TimeInterval = 1.0,
        pollInterval: TimeInterval = 0.05,
        settleMargin: TimeInterval = 0.2,
        sleep: ((TimeInterval) -> Void)? = nil,
        logSink: (String) -> Void = { message in
            print(message)
            fflush(stdout)
        }
    ) -> VirtualDisplayDepartureWaitResult {
        var uniqueWindowIDs: [CGWindowID] = []
        var seenIDs = Set<CGWindowID>()
        for windowID in windowIDs where seenIDs.insert(windowID).inserted {
            uniqueWindowIDs.append(windowID)
        }
        guard !uniqueWindowIDs.isEmpty, !virtualBounds.isNull, !virtualBounds.isEmpty else {
            return VirtualDisplayDepartureWaitResult(
                timedOut: false,
                elapsed: 0,
                remainingWindowIDs: [],
                pollCount: 0
            )
        }

        let effectiveTimeout = max(0, timeout)
        let effectivePollInterval = max(0.001, pollInterval)
        let effectiveSettleMargin = max(0, settleMargin)
        let resolveFrames = frameProvider ?? { Self.readCGWindowFrames(for: $0) }
        let sleepFn: (TimeInterval) -> Void = sleep ?? { duration in
            VirtualDisplayManager.pumpMainThreadBriefly(duration)
        }

        let startUptime = ProcessInfo.processInfo.systemUptime
        var sleptDuration: TimeInterval = 0
        var pollCount = 0
        var remaining = uniqueWindowIDs

        func currentElapsed() -> TimeInterval {
            let wallElapsed = max(0, ProcessInfo.processInfo.systemUptime - startUptime)
            return max(wallElapsed, sleptDuration)
        }

        while true {
            pollCount += 1
            let frames = resolveFrames(seenIDs)
            remaining = uniqueWindowIDs.filter { windowID in
                guard let frame = frames[windowID] else {
                    return false
                }
                return frame.intersects(virtualBounds)
            }
            if remaining.isEmpty {
                break
            }

            let elapsed = currentElapsed()
            let remainingBudget = effectiveTimeout - elapsed
            if remainingBudget <= 1e-9 {
                let idsText = remaining.map { String($0) }.joined(separator: ", ")
                let timeoutText = String(format: "%.2f", effectiveTimeout)
                logSink("[Window] 等待窗口离开手机屏超时（\(timeoutText) 秒），仍有窗口与手机屏重叠：id=\(idsText)；继续销毁虚拟显示器")
                return VirtualDisplayDepartureWaitResult(
                    timedOut: true,
                    elapsed: elapsed,
                    remainingWindowIDs: remaining,
                    pollCount: pollCount
                )
            }

            let step = min(effectivePollInterval, remainingBudget)
            sleepFn(step)
            sleptDuration += step
        }

        let elapsedAfterLeave = currentElapsed()
        let settleWait = min(effectiveSettleMargin, max(0, effectiveTimeout - elapsedAfterLeave))
        if settleWait > 1e-9 {
            sleepFn(settleWait)
            sleptDuration += settleWait
        }

        return VirtualDisplayDepartureWaitResult(
            timedOut: false,
            elapsed: currentElapsed(),
            remainingWindowIDs: [],
            pollCount: pollCount
        )
    }

    private static func readCGWindowFrames(for windowIDs: Set<CGWindowID>) -> [CGWindowID: CGRect] {
        guard !windowIDs.isEmpty else { return [:] }
        let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
        guard let rawList = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] else {
            return [:]
        }
        var frames: [CGWindowID: CGRect] = [:]
        frames.reserveCapacity(windowIDs.count)
        for entry in rawList {
            guard let windowID = entry[kCGWindowNumber as String] as? UInt32,
                  windowIDs.contains(windowID),
                  let boundsDict = entry[kCGWindowBounds as String] as? NSDictionary else {
                continue
            }
            var rect = CGRect.zero
            if CGRectMakeWithDictionaryRepresentation(boundsDict, &rect) {
                frames[windowID] = rect
            }
        }
        return frames
    }

}
