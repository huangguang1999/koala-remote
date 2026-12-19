import Foundation
import CoreGraphics

/// Pure state machine that inspects periodic `CGWindowList` layer-0 snapshots while pulled windows are
/// present on the virtual display, deciding when an overflowing child sheet or standalone panel requires
/// temporary display widening and when closing that panel should restore the normal display width.
public struct OverflowingPanelPlanner: Sendable {
    public static let minimumLogicalWidth: UInt32 = 526
    public static let maximumLogicalWidth: UInt32 = 1420
    public static let widthPaddingPoints: Double = 16
    public static let edgeOverflowThresholdPoints: Double = 2
    public static let minimumCandidateDimensionPoints: Double = 40
    public static let requiredConsecutiveSnapshots: Int = 2
    public static let openAndSavePanelServiceOwnerName = "Open and Save Panel Service"

    /// Privacy-safe summary of a single on-screen window from `CGWindowListCopyWindowInfo` (never carries window title).
    public struct WindowEntry: Equatable, Sendable {
        public var windowID: CGWindowID
        public var ownerPID: Int32
        public var ownerName: String
        public var bounds: CGRect
        public var layer: Int

        public init(
            windowID: CGWindowID,
            ownerPID: Int32,
            ownerName: String = "",
            bounds: CGRect,
            layer: Int = 0
        ) {
            self.windowID = windowID
            self.ownerPID = ownerPID
            self.ownerName = ownerName
            self.bounds = bounds
            self.layer = layer
        }
    }

    public struct Snapshot: Equatable, Sendable {
        public var virtualDisplayBounds: CGRect
        public var currentDisplayLogicalWidth: Double
        public var requiredMinimumLogicalWidth: Double
        /// Natural logical width of the virtual display for the active viewport before any window minimum-width
        /// widening (e.g. 526 pt in portrait large-text, 604 pt in standard, 684 pt in more-space).
        public var viewportBaseLogicalWidth: Double
        public var pulledApplicationPIDs: Set<Int32>
        public var pulledWindowIdentifiers: Set<CGWindowID>
        public var windows: [WindowEntry]

        public init(
            virtualDisplayBounds: CGRect,
            currentDisplayLogicalWidth: Double,
            requiredMinimumLogicalWidth: Double,
            viewportBaseLogicalWidth: Double = Double(OverflowingPanelPlanner.minimumLogicalWidth),
            pulledApplicationPIDs: Set<Int32>,
            pulledWindowIdentifiers: Set<CGWindowID>,
            windows: [WindowEntry]
        ) {
            self.virtualDisplayBounds = virtualDisplayBounds
            self.currentDisplayLogicalWidth = currentDisplayLogicalWidth
            self.requiredMinimumLogicalWidth = requiredMinimumLogicalWidth
            self.viewportBaseLogicalWidth = viewportBaseLogicalWidth
            self.pulledApplicationPIDs = pulledApplicationPIDs
            self.pulledWindowIdentifiers = pulledWindowIdentifiers
            self.windows = windows
        }
    }

    public struct WidenRequest: Equatable, Sendable {
        public let targetLogicalWidth: UInt32
        public let panelWidth: Double
        public let panelWindowID: CGWindowID
        public let panelOwnerPID: Int32

        public init(
            targetLogicalWidth: UInt32,
            panelWidth: Double,
            panelWindowID: CGWindowID,
            panelOwnerPID: Int32
        ) {
            self.targetLogicalWidth = targetLogicalWidth
            self.panelWidth = panelWidth
            self.panelWindowID = panelWindowID
            self.panelOwnerPID = panelOwnerPID
        }
    }

    public struct RestoreRequest: Equatable, Sendable {
        public let targetLogicalWidth: UInt32
        public let previousTemporaryLogicalWidth: UInt32
        public let triggeringPanelWidth: Double
        public let triggeringPanelWindowID: CGWindowID

        public init(
            targetLogicalWidth: UInt32,
            previousTemporaryLogicalWidth: UInt32,
            triggeringPanelWidth: Double,
            triggeringPanelWindowID: CGWindowID
        ) {
            self.targetLogicalWidth = targetLogicalWidth
            self.previousTemporaryLogicalWidth = previousTemporaryLogicalWidth
            self.triggeringPanelWidth = triggeringPanelWidth
            self.triggeringPanelWindowID = triggeringPanelWindowID
        }
    }

    public struct CeilingNotice: Equatable, Sendable {
        public let panelWidth: Double
        public let panelWindowID: CGWindowID
        public let panelOwnerPID: Int32
        public let ceilingLogicalWidth: UInt32

        public init(
            panelWidth: Double,
            panelWindowID: CGWindowID,
            panelOwnerPID: Int32,
            ceilingLogicalWidth: UInt32 = OverflowingPanelPlanner.maximumLogicalWidth
        ) {
            self.panelWidth = panelWidth
            self.panelWindowID = panelWindowID
            self.panelOwnerPID = panelOwnerPID
            self.ceilingLogicalWidth = ceilingLogicalWidth
        }
    }

    public enum Decision: Equatable, Sendable {
        case none
        case widen(WidenRequest)
        case restore(RestoreRequest)
        case notifyCeilingExceeded(CeilingNotice)
    }

    private var consecutiveWidenNeededCount: Int = 0
    private var consecutiveCeilingOverflowCount: Int = 0
    private var consecutiveClearCount: Int = 0

    public private(set) var isTemporarilyWidened: Bool = false
    public private(set) var activeTemporaryLogicalWidth: UInt32 = 0
    private var lastTriggeringPanelWidth: Double = 0
    private var lastTriggeringPanelWindowID: CGWindowID = 0
    private var hasNotifiedCeilingInCurrentEpisode: Bool = false

    public init() {}

    public mutating func reset() {
        consecutiveWidenNeededCount = 0
        consecutiveCeilingOverflowCount = 0
        consecutiveClearCount = 0
        isTemporarilyWidened = false
        activeTemporaryLogicalWidth = 0
        lastTriggeringPanelWidth = 0
        lastTriggeringPanelWindowID = 0
        hasNotifiedCeilingInCurrentEpisode = false
    }

    /// Computes the normal (non-temporarily-widened) logical display width corresponding to the base
    /// `requiredMinimumLogicalWidth` of pulled windows and the current viewport's natural base width.
    public static func normalTargetLogicalWidth(
        viewportBaseLogicalWidth: Double = Double(minimumLogicalWidth),
        requiredMinimumLogicalWidth: Double
    ) -> UInt32 {
        let clampedViewportBase = roundUpToEvenClamped(viewportBaseLogicalWidth)
        guard requiredMinimumLogicalWidth.isFinite,
              requiredMinimumLogicalWidth > Double(clampedViewportBase) else {
            return clampedViewportBase
        }
        return roundUpToEvenClamped(requiredMinimumLogicalWidth)
    }

    /// Computes `panelWidth + 16 pt`, rounded up to an even integer and clamped to `[526, 1420]`.
    public static func requiredDisplayLogicalWidth(forPanelWidth panelWidth: Double) -> UInt32 {
        roundUpToEvenClamped(panelWidth + widthPaddingPoints)
    }

    public static func roundUpToEvenClamped(_ value: Double) -> UInt32 {
        guard value.isFinite else { return minimumLogicalWidth }
        let clamped = min(Double(maximumLogicalWidth), max(Double(minimumLogicalWidth), value))
        let even = UInt32(ceil(clamped / 2.0) * 2.0)
        return min(maximumLogicalWidth, max(minimumLogicalWidth, even))
    }

    public mutating func evaluate(_ snapshot: Snapshot) -> Decision {
        guard !snapshot.virtualDisplayBounds.isNull,
              snapshot.virtualDisplayBounds.width > 0,
              snapshot.virtualDisplayBounds.height > 0,
              snapshot.currentDisplayLogicalWidth.isFinite,
              snapshot.currentDisplayLogicalWidth > 0 else {
            return .none
        }

        let normalWidth = Self.normalTargetLogicalWidth(
            viewportBaseLogicalWidth: snapshot.viewportBaseLogicalWidth,
            requiredMinimumLogicalWidth: snapshot.requiredMinimumLogicalWidth
        )

        // If the normal base width itself grew to meet or exceed our temporary width (e.g. phone rotated to
        // landscape or a wider primary window was pulled), temporary widening is superseded by the base spec.
        if isTemporarilyWidened && normalWidth >= activeTemporaryLogicalWidth {
            isTemporarilyWidened = false
            activeTemporaryLogicalWidth = 0
            lastTriggeringPanelWidth = 0
            lastTriggeringPanelWindowID = 0
            consecutiveClearCount = 0
        }

        let candidates = candidateWindows(in: snapshot, normalLogicalWidth: normalWidth)

        if candidates.isEmpty {
            return handleClearSnapshot(snapshot: snapshot, normalWidth: normalWidth)
        }

        var widest = candidates[0]
        for candidate in candidates.dropFirst() where candidate.bounds.width > widest.bounds.width {
            widest = candidate
        }
        let maxPanelWidth = Double(widest.bounds.width)
        // Panels already narrower than (or equal to) the normal display width do not need display widening;
        // if such a standalone panel partially overflows horizontally, the server moves it back inside via AX.
        if maxPanelWidth <= Double(normalWidth) {
            return handleClearSnapshot(snapshot: snapshot, normalWidth: normalWidth)
        }
        let neededWidth = max(normalWidth, Self.requiredDisplayLogicalWidth(forPanelWidth: maxPanelWidth))
        if isTemporarilyWidened && neededWidth <= normalWidth {
            return handleClearSnapshot(snapshot: snapshot, normalWidth: normalWidth)
        }

        // At least one overflowing candidate window wider than `normalWidth` is still present.
        consecutiveClearCount = 0
        let effectiveCurrentWidth = isTemporarilyWidened
            ? max(snapshot.currentDisplayLogicalWidth, Double(activeTemporaryLogicalWidth))
            : snapshot.currentDisplayLogicalWidth

        // Case 1: Panel is wider than the current display and the display can widen further to accommodate it.
        if maxPanelWidth > effectiveCurrentWidth + 0.5,
           Double(neededWidth) > effectiveCurrentWidth + 0.5 {
            consecutiveCeilingOverflowCount = 0
            consecutiveWidenNeededCount += 1
            guard consecutiveWidenNeededCount >= Self.requiredConsecutiveSnapshots else {
                return .none
            }
            consecutiveWidenNeededCount = 0
            isTemporarilyWidened = true
            activeTemporaryLogicalWidth = neededWidth
            lastTriggeringPanelWidth = maxPanelWidth
            lastTriggeringPanelWindowID = widest.windowID
            if maxPanelWidth > Double(Self.maximumLogicalWidth) {
                // Already notifying the user via the temporary-widening toast for this panel width;
                // do not follow up with a duplicate ceiling toast unless an even wider panel appears.
                hasNotifiedCeilingInCurrentEpisode = true
            }
            return .widen(
                WidenRequest(
                    targetLogicalWidth: neededWidth,
                    panelWidth: maxPanelWidth,
                    panelWindowID: widest.windowID,
                    panelOwnerPID: widest.ownerPID
                )
            )
        }

        consecutiveWidenNeededCount = 0

        // Case 2: Display is already at the 1420 pt ceiling and cannot widen further, while the panel itself exceeds 1420 pt.
        let isAtCeiling = effectiveCurrentWidth >= Double(Self.maximumLogicalWidth) - 0.5
        let stillOverflowsAtCeiling = maxPanelWidth > Double(Self.maximumLogicalWidth)

        if isAtCeiling,
           stillOverflowsAtCeiling,
           !hasNotifiedCeilingInCurrentEpisode,
           maxPanelWidth > lastTriggeringPanelWidth + 0.5 {
            consecutiveCeilingOverflowCount += 1
            guard consecutiveCeilingOverflowCount >= Self.requiredConsecutiveSnapshots else {
                return .none
            }
            consecutiveCeilingOverflowCount = 0
            hasNotifiedCeilingInCurrentEpisode = true
            return .notifyCeilingExceeded(
                CeilingNotice(
                    panelWidth: maxPanelWidth,
                    panelWindowID: widest.windowID,
                    panelOwnerPID: widest.ownerPID,
                    ceilingLogicalWidth: Self.maximumLogicalWidth
                )
            )
        }

        consecutiveCeilingOverflowCount = 0
        return .none
    }

    private mutating func handleClearSnapshot(snapshot: Snapshot, normalWidth: UInt32) -> Decision {
        consecutiveWidenNeededCount = 0
        consecutiveCeilingOverflowCount = 0

        if isTemporarilyWidened {
            consecutiveClearCount += 1
            guard consecutiveClearCount >= Self.requiredConsecutiveSnapshots else {
                return .none
            }
            let previousWidth = activeTemporaryLogicalWidth
            let panelWidth = lastTriggeringPanelWidth
            let panelWindowID = lastTriggeringPanelWindowID
            isTemporarilyWidened = false
            activeTemporaryLogicalWidth = 0
            lastTriggeringPanelWidth = 0
            lastTriggeringPanelWindowID = 0
            consecutiveClearCount = 0
            hasNotifiedCeilingInCurrentEpisode = false

            guard snapshot.currentDisplayLogicalWidth > Double(normalWidth) + 0.5 || previousWidth > normalWidth else {
                return .none
            }
            return .restore(
                RestoreRequest(
                    targetLogicalWidth: normalWidth,
                    previousTemporaryLogicalWidth: previousWidth,
                    triggeringPanelWidth: panelWidth,
                    triggeringPanelWindowID: panelWindowID
                )
            )
        }

        if hasNotifiedCeilingInCurrentEpisode {
            consecutiveClearCount += 1
            if consecutiveClearCount >= Self.requiredConsecutiveSnapshots {
                hasNotifiedCeilingInCurrentEpisode = false
                consecutiveClearCount = 0
            }
        } else {
            consecutiveClearCount = 0
        }
        return .none
    }

    /// Returns candidate child/standalone panel windows on the virtual display whose left or right edge
    /// currently overflows `snapshot.virtualDisplayBounds` by more than `edgeOverflowThresholdPoints` (2 pt).
    public static func horizontallyOverflowingCandidateWindows(in snapshot: Snapshot) -> [WindowEntry] {
        guard !snapshot.virtualDisplayBounds.isNull,
              snapshot.virtualDisplayBounds.width > 0,
              snapshot.virtualDisplayBounds.height > 0,
              !snapshot.pulledApplicationPIDs.isEmpty else {
            return []
        }

        var results: [WindowEntry] = []
        for window in snapshot.windows {
            guard isEligibleCandidateGeometryAndOwner(window, in: snapshot) else {
                continue
            }
            if exceedsHorizontalEdges(of: snapshot.virtualDisplayBounds, windowBounds: window.bounds) {
                results.append(window)
            }
        }
        return results
    }

    private func candidateWindows(in snapshot: Snapshot, normalLogicalWidth: UInt32) -> [WindowEntry] {
        guard !snapshot.pulledApplicationPIDs.isEmpty else { return [] }
        let referenceWidth = isTemporarilyWidened
            ? min(snapshot.currentDisplayLogicalWidth, Double(normalLogicalWidth))
            : snapshot.currentDisplayLogicalWidth

        var results: [WindowEntry] = []
        for window in snapshot.windows {
            guard Self.isEligibleCandidateGeometryAndOwner(window, in: snapshot) else {
                continue
            }

            let overflowsEdges = Self.exceedsHorizontalEdges(
                of: snapshot.virtualDisplayBounds,
                windowBounds: window.bounds
            )
            let widerThanDisplay = Double(window.bounds.width) > referenceWidth
            let keepsActiveTemporaryWidening = isTemporarilyWidened
                && window.windowID == lastTriggeringPanelWindowID
                && Double(window.bounds.width) > Double(normalLogicalWidth)

            if overflowsEdges || widerThanDisplay || keepsActiveTemporaryWidening {
                results.append(window)
            }
        }
        return results
    }

    private static func isEligibleCandidateGeometryAndOwner(
        _ window: WindowEntry,
        in snapshot: Snapshot
    ) -> Bool {
        guard window.layer == 0 else { return false }
        guard !snapshot.pulledWindowIdentifiers.contains(window.windowID) else { return false }
        guard belongsToPulledApplicationOrPanelService(
            window,
            pulledApplicationPIDs: snapshot.pulledApplicationPIDs
        ) else {
            return false
        }
        guard Double(window.bounds.width) > minimumCandidateDimensionPoints,
              Double(window.bounds.height) > minimumCandidateDimensionPoints else {
            return false
        }
        let intersection = window.bounds.intersection(snapshot.virtualDisplayBounds)
        guard !intersection.isNull, intersection.width > 0, intersection.height > 0 else {
            return false
        }
        guard window.bounds.midX >= snapshot.virtualDisplayBounds.minX,
              window.bounds.midX <= snapshot.virtualDisplayBounds.maxX else {
            return false
        }
        return true
    }

    private static func belongsToPulledApplicationOrPanelService(
        _ window: WindowEntry,
        pulledApplicationPIDs: Set<Int32>
    ) -> Bool {
        if pulledApplicationPIDs.contains(window.ownerPID) {
            return true
        }
        return window.ownerName.trimmingCharacters(in: .whitespacesAndNewlines) == openAndSavePanelServiceOwnerName
    }

    public static func exceedsHorizontalEdges(of displayBounds: CGRect, windowBounds: CGRect) -> Bool {
        let leftOverflow = Double(displayBounds.minX - windowBounds.minX)
        let rightOverflow = Double(windowBounds.maxX - displayBounds.maxX)
        return leftOverflow > edgeOverflowThresholdPoints || rightOverflow > edgeOverflowThresholdPoints
    }

    // MARK: - CGWindowList On-Screen Snapshot Reader

    public static func captureOnScreenLayerZeroWindows() -> [WindowEntry] {
        let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
        guard let rawList = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] else {
            return []
        }
        return parseLayerZeroWindows(from: rawList)
    }

    internal static func parseLayerZeroWindows(from rawList: [[String: Any]]) -> [WindowEntry] {
        var entries: [WindowEntry] = []
        entries.reserveCapacity(rawList.count)
        for item in rawList {
            let layer = (item[kCGWindowLayer as String] as? NSNumber)?.intValue ?? -1
            guard layer == 0 else { continue }

            let alpha = (item[kCGWindowAlpha as String] as? NSNumber)?.doubleValue ?? 1.0
            guard alpha > 0.05 else { continue }

            guard let windowNumber = (item[kCGWindowNumber as String] as? NSNumber)?.intValue,
                  let windowID = WindowAndApplicationManager.cgWindowIdentifier(fromWindowNumber: windowNumber),
                  let ownerPID = (item[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value,
                  let boundsDict = item[kCGWindowBounds as String] as? NSDictionary else {
                continue
            }
            var bounds = CGRect.zero
            guard CGRectMakeWithDictionaryRepresentation(boundsDict, &bounds),
                  !bounds.isNull,
                  bounds.width > 0,
                  bounds.height > 0 else {
                continue
            }
            let ownerName = (item[kCGWindowOwnerName as String] as? String) ?? ""
            entries.append(
                WindowEntry(
                    windowID: windowID,
                    ownerPID: ownerPID,
                    ownerName: ownerName,
                    bounds: bounds,
                    layer: layer
                )
            )
        }
        return entries
    }
}
