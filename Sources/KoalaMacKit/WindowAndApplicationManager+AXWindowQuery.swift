import Foundation
import AppKit
import CoreGraphics
import ApplicationServices
import KoalaShared

/// Describes an Accessibility element returned by an application's `kAXWindowsAttribute` list,
/// carrying only its `role` and `subrole` so primary-window selection and diagnostics stay pure and testable.
public struct AXWindowCandidate<Element> {
    public let element: Element
    public let role: String?
    public let subrole: String?

    public init(element: Element, role: String?, subrole: String?) {
        self.element = element
        self.role = role
        self.subrole = subrole
    }
}

extension AXWindowCandidate: Equatable where Element: Equatable {}

/// Outcome of polling an application's Accessibility window list for a standard or dialog window.
public enum PrimaryWindowLookupOutcome<Element> {
    case found(Element)
    case notFound(reason: ProtocolReason, diagnosticLog: String)
}

extension PrimaryWindowLookupOutcome: Equatable where Element: Equatable {}

/// Snapshot of a single entry in an application's `kAXWindowsAttribute` list while exiting native full-screen,
/// used to decide purely whether the full-screen transition has finished.
public struct FullScreenTransitionWindowEntry: Equatable {
    public let isTargetWindow: Bool
    public let subrole: String?

    public init(isTargetWindow: Bool, subrole: String?) {
        self.isTargetWindow = isTargetWindow
        self.subrole = subrole
    }
}

extension WindowAndApplicationManager {
    public struct StandalonePanelAXHandle {
        public let windowID: CGWindowID
        public let role: String?
        public let subrole: String?
        public let parentRole: String?
        public let readPosition: () -> CGPoint?
        public let setPosition: (CGPoint) -> Bool

        public init(
            windowID: CGWindowID,
            role: String?,
            subrole: String?,
            parentRole: String? = nil,
            readPosition: @escaping () -> CGPoint?,
            setPosition: @escaping (CGPoint) -> Bool
        ) {
            self.windowID = windowID
            self.role = role
            self.subrole = subrole
            self.parentRole = parentRole
            self.readPosition = readPosition
            self.setPosition = setPosition
        }

        public var isStandaloneTopLevelWindow: Bool {
            WindowAndApplicationManager.isStandaloneTopLevelPanelAXElement(
                role: role,
                subrole: subrole,
                parentRole: parentRole
            )
        }
    }

    func windowID(of axWindow: AXUIElement) -> CGWindowID? {
        guard let getter = axGetWindowID else { return nil }
        var identifier: CGWindowID = 0
        return (getter(axWindow, &identifier) == .success && identifier != 0) ? identifier : nil
    }

    /// Native full-screen exit transition counts as finished once the original target window is present in the
    /// application's `kAXWindowsAttribute` list AND no `AXUnknown` transition placeholder remains in the list.
    public static func isFullScreenTransitionFinished(
        in entries: [FullScreenTransitionWindowEntry]
    ) -> Bool {
        var containsTargetWindow = false
        for entry in entries {
            if entry.subrole == (kAXUnknownSubrole as String) {
                return false
            }
            if entry.isTargetWindow {
                containsTargetWindow = true
            }
        }
        return containsTargetWindow
    }

    /// Checks whether `frame` landed inside `targetRect` using the virtual-display membership rule:
    /// either `targetRect` contains `frame`'s center, or `frame` is wider than `targetRect`
    /// (app enforces a minimum width and stays anchored near top-left) and `targetRect` contains `(minX + 10, midY)`.
    public static func isFrame(_ frame: CGRect, landedIn targetRect: CGRect) -> Bool {
        guard !targetRect.isNull, !targetRect.isEmpty, !frame.isNull else { return false }
        let center = CGPoint(x: frame.midX, y: frame.midY)
        return targetRect.contains(center)
            || (frame.width > targetRect.width
                && targetRect.contains(CGPoint(x: frame.minX + 10, y: frame.midY)))
    }

    static func activateApplicationPullResponseReason(
        pullResult: PullResult,
        applicationName: String
    ) -> ProtocolReason {
        if pullResult.moved {
            return ProtocolReason(.applicationActivatedAndFilled)
        }
        return pullResult.failureReason
            ?? ProtocolReason(.windowPullFailed, ProtocolReason.applicationNameArgument(applicationName))
    }

    static func moveWindowToVirtualDisplayResponseReason(
        pullResult: PullResult,
        applicationName: String
    ) -> ProtocolReason {
        if pullResult.moved {
            return ProtocolReason(.windowMoved)
        }
        return pullResult.failureReason
            ?? ProtocolReason(.windowPullFailed, ProtocolReason.applicationNameArgument(applicationName))
    }

    static func resolveDiagnosticApplicationIdentifier(
        requestBundleIdentifier: String,
        runningAppBundleIdentifier: String? = nil,
        fallbackName: String
    ) -> String {
        let trimmedRequest = requestBundleIdentifier.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedRequest.isEmpty {
            return trimmedRequest
        }
        if let trimmedRunning = runningAppBundleIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines),
           !trimmedRunning.isEmpty {
            return trimmedRunning
        }
        let trimmedFallback = fallbackName.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmedFallback.isEmpty ? "未知应用" : trimmedFallback
    }

    static func missingOrdinaryWindowResponseReason(applicationName: String) -> ProtocolReason {
        ProtocolReason(.applicationWindowNotInAccessibility, ProtocolReason.applicationNameArgument(applicationName))
    }

    static func formatMissingOrdinaryWindowDiagnosticLog<Element>(
        diagnosticIdentifier: String,
        candidates: [AXWindowCandidate<Element>]
    ) -> String {
        guard !candidates.isEmpty else {
            return "[Window] \(diagnosticIdentifier) 的辅助功能窗口列表里没有标准窗口（共 0 个元素）"
        }
        let descriptions = candidates.map { candidate -> String in
            let trimmedRole = candidate.role?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let roleText = trimmedRole.isEmpty ? "未知角色" : trimmedRole
            let trimmedSubrole = candidate.subrole?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if trimmedSubrole.isEmpty {
                return roleText
            }
            return "\(roleText)/\(trimmedSubrole)"
        }
        let summary = descriptions.joined(separator: ", ")
        return "[Window] \(diagnosticIdentifier) 的辅助功能窗口列表里没有标准窗口（共 \(candidates.count) 个元素：\(summary)）"
    }

    public static func isOrdinaryApplicationWindowRole(role: String?, subrole: String?) -> Bool {
        guard role == (kAXWindowRole as String), let subrole else {
            return false
        }
        return subrole == (kAXStandardWindowSubrole as String)
            || subrole == (kAXDialogSubrole as String)
    }

    /// Picks the first candidate in original order that represents a real ordinary application window
    /// (`AXWindow` with standard-window or dialog subrole), ignoring bogus entries such as `AXApplication`
    /// or floating panels.
    public static func selectPrimaryOrdinaryWindow<Element>(
        from candidates: [AXWindowCandidate<Element>]
    ) -> Element? {
        candidates.first { candidate in
            isOrdinaryApplicationWindowRole(role: candidate.role, subrole: candidate.subrole)
        }?.element
    }

    /// Polls `readCandidates` for up to `timeout` (every `pollInterval`) until an ordinary application window
    /// appears, or logs a privacy-safe diagnostic (count + role/subrole only, never window titles) and returns
    /// `.notFound` with a clear user-facing failure message.
    public static func resolvePrimaryOrdinaryWindowWithPolling<Element>(
        applicationName: String,
        diagnosticIdentifier: String,
        timeout: TimeInterval = 1.5,
        pollInterval: TimeInterval = 0.1,
        readCandidates: () -> [AXWindowCandidate<Element>],
        sleep: (TimeInterval) -> Void = { Thread.sleep(forTimeInterval: $0) },
        logSink: (String) -> Void = defaultLogSink
    ) -> PrimaryWindowLookupOutcome<Element> {
        let effectiveTimeout = max(0, timeout)
        let effectivePollInterval = max(0.001, pollInterval)
        let startUptime = ProcessInfo.processInfo.systemUptime
        var sleptDuration: TimeInterval = 0

        func currentElapsed() -> TimeInterval {
            let wallElapsed = max(0, ProcessInfo.processInfo.systemUptime - startUptime)
            return max(wallElapsed, sleptDuration)
        }

        while true {
            let candidates = readCandidates()
            if let matched = selectPrimaryOrdinaryWindow(from: candidates) {
                return .found(matched)
            }
            let elapsed = currentElapsed()
            let remainingBudget = effectiveTimeout - elapsed
            if remainingBudget <= 1e-6 {
                let diagnosticLog = formatMissingOrdinaryWindowDiagnosticLog(
                    diagnosticIdentifier: diagnosticIdentifier,
                    candidates: candidates
                )
                logSink(diagnosticLog)
                let reason = missingOrdinaryWindowResponseReason(applicationName: applicationName)
                return .notFound(reason: reason, diagnosticLog: diagnosticLog)
            }
            let step = min(effectivePollInterval, remainingBudget)
            sleep(step)
            sleptDuration += step
        }
    }

    static func readAXStringAttribute(_ element: AXUIElement, attribute: CFString) -> String? {
        var valueReference: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute, &valueReference) == .success,
              let text = valueReference as? String else {
            return nil
        }
        return text
    }

    static func readAXWindowCandidates(
        forApplication appElement: AXUIElement
    ) -> [AXWindowCandidate<AXUIElement>] {
        var windowsRef: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(appElement, kAXWindowsAttribute as CFString, &windowsRef)
        guard err == .success, let axWindows = windowsRef as? [AXUIElement] else {
            return []
        }
        return axWindows.map { element in
            AXWindowCandidate(
                element: element,
                role: readAXStringAttribute(element, attribute: kAXRoleAttribute as CFString),
                subrole: readAXStringAttribute(element, attribute: kAXSubroleAttribute as CFString)
            )
        }
    }


    public static func framesMatch(_ lhs: CGRect, _ rhs: CGRect) -> Bool {
        abs(lhs.minX - rhs.minX) < 3 && abs(lhs.minY - rhs.minY) < 3
            && abs(lhs.width - rhs.width) < 3 && abs(lhs.height - rhs.height) < 3
    }

    public static func usableWindowRectInQuartzCoordinates(
        for displayID: CGDirectDisplayID,
        fillEntireArea: Bool
    ) -> CGRect {
        let cgBounds = CGDisplayBounds(displayID)
        let mainBounds = CGDisplayBounds(CGMainDisplayID())

        // Convert NSScreen.visibleFrame (bottom-left origin relative to main screen) to Quartz top-left coordinates
        var resolvedRect: CGRect?
        let resolveOnMain = {
            if let screen = nsScreen(for: displayID) {
                let vf = screen.visibleFrame
                let quartzY = mainBounds.height - vf.maxY
                resolvedRect = CGRect(x: vf.minX, y: quartzY, width: vf.width, height: vf.height)
            }
        }
        if Thread.isMainThread {
            resolveOnMain()
        } else {
            DispatchQueue.main.sync(execute: resolveOnMain)
        }

        let usable = resolvedRect ?? CGRect(
            x: cgBounds.minX,
            y: cgBounds.minY + 30,
            width: cgBounds.width,
            height: max(100, cgBounds.height - 30)
        )

        if fillEntireArea {
            return usable
        } else {
            let w = min(usable.width * 0.72, 1100)
            let h = min(usable.height * 0.78, 820)
            return CGRect(
                x: usable.midX - w / 2.0,
                y: usable.midY - h / 2.0,
                width: w,
                height: h
            )
        }
    }

    public static func menuBarHeightInQuartzCoordinates(for displayID: CGDirectDisplayID) -> CGFloat {
        guard displayID != kCGNullDirectDisplay else { return 30 }
        let cgBounds = CGDisplayBounds(displayID)
        guard !cgBounds.isNull, cgBounds.width > 0, cgBounds.height > 0 else { return 30 }
        let usable = usableWindowRectInQuartzCoordinates(for: displayID, fillEntireArea: true)
        let topInset = usable.minY - cgBounds.minY
        if topInset.isFinite, topInset >= 0, topInset <= 120 {
            return topInset
        }
        return 30
    }

    /// Computes the target Quartz origin to bring a horizontally overflowing standalone top-level panel
    /// back onto the virtual display:
    /// - `x` is horizontally centered (`displayBounds.minX + (displayBounds.width - panelFrame.width) / 2`),
    ///   or left-aligned (`displayBounds.minX`) when `panelFrame.width > displayBounds.width`.
    /// - `y` preserves `panelFrame.minY`, clamped to `[displayBounds.minY + menuBarHeight, displayBounds.maxY - panelFrame.height]`
    ///   (preferring the top boundary below the menu bar if the panel is taller than the usable height).
    public static func standalonePanelTargetOrigin(
        panelFrame: CGRect,
        displayBounds: CGRect,
        menuBarHeight: CGFloat
    ) -> CGPoint {
        let targetX: CGFloat
        if panelFrame.width > displayBounds.width {
            targetX = displayBounds.minX
        } else {
            targetX = displayBounds.minX + (displayBounds.width - panelFrame.width) / 2.0
        }

        let effectiveMenuBarHeight = max(0, menuBarHeight)
        let minYAllowed = displayBounds.minY + effectiveMenuBarHeight
        let maxYAllowed = displayBounds.maxY - panelFrame.height
        let targetY = max(minYAllowed, min(panelFrame.minY, maxYAllowed))
        return CGPoint(x: targetX, y: targetY)
    }

    /// Returns `true` only when an Accessibility element represents a standalone top-level window
    /// (such as `NSOpenPanel.begin`), and `false` for attached sheets (`AXSheet`) or child elements
    /// parented under another window.
    public static func isStandaloneTopLevelPanelAXElement(
        role: String?,
        subrole: String?,
        parentRole: String? = nil
    ) -> Bool {
        guard role == (kAXWindowRole as String) else {
            return false
        }
        if let subrole {
            if subrole == (kAXSheetRole as String) || subrole == (kAXUnknownSubrole as String) {
                return false
            }
        }
        if let parentRole {
            if parentRole == (kAXWindowRole as String) || parentRole == (kAXSheetRole as String) {
                return false
            }
        }
        return true
    }

    /// Strictly matches a CG `windowID` to an Accessibility window element by iterating `kAXWindowsAttribute`
    /// and calling `_AXUIElementGetWindow` (`axGetWindowID`), without ever falling back to `axWindows.first`.
    public func lookupStandalonePanelAXHandle(
        ownerPID: Int32,
        targetWindowID: CGWindowID,
        fallbackApplicationPIDs: Set<Int32> = []
    ) -> StandalonePanelAXHandle? {
        if let hook = standalonePanelAXLookupForTesting {
            return hook(ownerPID, targetWindowID)
        }

        let ownPID = ProcessInfo.processInfo.processIdentifier
        if restrictMutationsToCurrentProcess {
            let involvesOwnProcess = (ownerPID == ownPID) || fallbackApplicationPIDs.contains(ownPID)
            guard involvesOwnProcess else { return nil }
        }

        guard let getter = axGetWindowID else {
            return nil
        }

        var candidatePIDs: [Int32] = [ownerPID]
        for pid in fallbackApplicationPIDs.sorted() where pid != ownerPID {
            candidatePIDs.append(pid)
        }

        for pid in candidatePIDs {
            let appElement = AXUIElementCreateApplication(pid)
            var windowsValue: CFTypeRef?
            guard AXUIElementCopyAttributeValue(appElement, kAXWindowsAttribute as CFString, &windowsValue) == .success,
                  let axWindows = windowsValue as? [AXUIElement],
                  !axWindows.isEmpty else {
                continue
            }

            for element in axWindows {
                var winID: CGWindowID = 0
                guard getter(element, &winID) == .success, winID == targetWindowID else {
                    continue
                }
                let role = Self.readAXStringAttribute(element, attribute: kAXRoleAttribute as CFString)
                let subrole = Self.readAXStringAttribute(element, attribute: kAXSubroleAttribute as CFString)
                var parentRef: CFTypeRef?
                let parentRole: String?
                if AXUIElementCopyAttributeValue(element, kAXParentAttribute as CFString, &parentRef) == .success,
                   let parentObj = parentRef,
                   CFGetTypeID(parentObj) == AXUIElementGetTypeID() {
                    let parentElement = unsafeBitCast(parentObj, to: AXUIElement.self)
                    parentRole = Self.readAXStringAttribute(parentElement, attribute: kAXRoleAttribute as CFString)
                } else {
                    parentRole = nil
                }

                return StandalonePanelAXHandle(
                    windowID: targetWindowID,
                    role: role,
                    subrole: subrole,
                    parentRole: parentRole,
                    readPosition: {
                        var posRef: CFTypeRef?
                        guard AXUIElementCopyAttributeValue(element, kAXPositionAttribute as CFString, &posRef) == .success,
                              let posVal = posRef,
                              CFGetTypeID(posVal) == AXValueGetTypeID() else {
                            return nil
                        }
                        var point = CGPoint.zero
                        guard AXValueGetValue(unsafeBitCast(posVal, to: AXValue.self), .cgPoint, &point) else {
                            return nil
                        }
                        return point
                    },
                    setPosition: { newOrigin in
                        var mutablePoint = newOrigin
                        guard let axVal = AXValueCreate(.cgPoint, &mutablePoint) else {
                            return false
                        }
                        return AXUIElementSetAttributeValue(element, kAXPositionAttribute as CFString, axVal) == .success
                    }
                )
            }
        }
        return nil
    }

    private static func nsScreen(for displayID: CGDirectDisplayID) -> NSScreen? {
        NSScreen.screens.first { screen in
            (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? UInt32) == displayID
        }
    }

    func findAXWindow(ownerPID: Int32, targetWindowID: UInt32) -> AXUIElement? {
        let appElement = AXUIElementCreateApplication(ownerPID)
        var windowsValue: CFTypeRef?
        guard AXUIElementCopyAttributeValue(appElement, kAXWindowsAttribute as CFString, &windowsValue) == .success,
              let axWindows = windowsValue as? [AXUIElement],
              !axWindows.isEmpty else {
            return nil
        }

        if let getter = axGetWindowID {
            for element in axWindows {
                var winID: CGWindowID = 0
                if getter(element, &winID) == .success && winID == targetWindowID {
                    return element
                }
            }
        }

        // Fallback: match against CGWindowList bounds
        let allCGWindows = (CGWindowListCopyWindowInfo([.optionIncludingWindow], targetWindowID) as? [[String: Any]]) ?? []
        if let cgEntry = allCGWindows.first,
           let boundsDict = cgEntry[kCGWindowBounds as String] as? NSDictionary {
            var targetRect = CGRect.zero
            if CGRectMakeWithDictionaryRepresentation(boundsDict, &targetRect) {
                for element in axWindows {
                    var posRef: CFTypeRef?
                    if AXUIElementCopyAttributeValue(element, kAXPositionAttribute as CFString, &posRef) == .success,
                       let posVal = posRef {
                        var pt = CGPoint.zero
                        if AXValueGetValue(posVal as! AXValue, .cgPoint, &pt),
                           hypot(pt.x - targetRect.origin.x, pt.y - targetRect.origin.y) < 8.0 {
                            return element
                        }
                    }
                }
            }
        }
        return axWindows.first
    }

    static func readAXWindowTitle(_ axWindow: AXUIElement, windowIdentifier: CGWindowID?) -> String {
        var titleRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(axWindow, kAXTitleAttribute as CFString, &titleRef) == .success,
           let title = titleRef as? String,
           !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return title
        }
        if let windowIdentifier,
           let list = CGWindowListCopyWindowInfo([.optionIncludingWindow], windowIdentifier) as? [[String: Any]],
           let entry = list.first {
            if let name = entry[kCGWindowName as String] as? String,
               !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return name
            }
            if let owner = entry[kCGWindowOwnerName as String] as? String,
               !owner.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return owner
            }
        }
        return ""
    }
}
