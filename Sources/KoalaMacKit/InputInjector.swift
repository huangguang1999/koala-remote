import Foundation
import AppKit
import CoreGraphics
import KoalaShared

public enum SynthesizedKeyboardEventKind: Equatable, Sendable {
    case flagsChanged
    case keyDown
    case keyUp
}

public struct SynthesizedKeyboardEvent: Equatable, Sendable {
    public let kind: SynthesizedKeyboardEventKind
    public let keyCode: CGKeyCode
    public let flags: CGEventFlags

    public init(kind: SynthesizedKeyboardEventKind, keyCode: CGKeyCode, flags: CGEventFlags) {
        self.kind = kind
        self.keyCode = keyCode
        self.flags = flags
    }
}

public enum ModifierVirtualKeyCode {
    public static let command: CGKeyCode = 55
    public static let shift: CGKeyCode = 56
    public static let option: CGKeyCode = 58
    public static let control: CGKeyCode = 59
}

public struct DesktopSwipeShortcut: Equatable, Sendable {
    public let specialKey: SpecialKey
    public let keyCode: CGKeyCode
    public let modifiers: InputModifierFlags
    public let eventFlags: CGEventFlags

    public init(
        specialKey: SpecialKey,
        keyCode: CGKeyCode,
        modifiers: InputModifierFlags,
        eventFlags: CGEventFlags
    ) {
        self.specialKey = specialKey
        self.keyCode = keyCode
        self.modifiers = modifiers
        self.eventFlags = eventFlags
    }
}

/// 单次滚动事件经小数余量累积后应注入的整数滚动增量（单位：pt）。
public struct AccumulatedScrollDelta: Equatable, Sendable {
    public let deltaX: Int32
    public let deltaY: Int32

    public init(deltaX: Int32, deltaY: Int32) {
        self.deltaX = deltaX
        self.deltaY = deltaY
    }
}

/// 滚动小数余量累积器（纯值类型）。
///
/// macOS `CGEvent` 的 `.scrollWheelEventPointDeltaAxis1/2` 与 `wheel1/wheel2` 均为整数字段；
/// 若直接逐事件截断或四舍五入，慢速拖动与 120 Hz 惯性末段中大量 `|delta| < 1 pt` 的事件会被归零丢距离。
/// 本累积器分别在 X、Y 两轴保留「计划滚动量 - 已发出整数滚动量」的余量：
/// - 每次把本次 `delta` 加进余量，向零截断得到本次发出的整数，再从余量中减去该整数；
/// - 任意事件序列的累计发出整数总和与累计计划总和之差恒严格小于 `1 pt`（正负方向均成立）；
/// - 仅在手指按下的新手势开始（`phase == .began`）时清零上一手势的残留余量，惯性阶段（`phase == .none`）保持延续。
public struct ScrollDeltaAccumulator: Equatable, Sendable {
    public private(set) var remainderX: Double = 0.0
    public private(set) var remainderY: Double = 0.0

    public init() {}

    /// 清零 X、Y 两轴残留小数余量。
    public mutating func reset() {
        remainderX = 0.0
        remainderY = 0.0
    }

    /// 累积本次滚动增量并返回本次应发出的整数增量；仅当 `phase == .began` 时先清零上一手势余量。
    public mutating func accumulate(
        deltaX: Double,
        deltaY: Double,
        phase: ScrollPhase
    ) -> AccumulatedScrollDelta {
        if phase == .began {
            reset()
        }
        let integerDeltaX = Self.extractTruncatedIntegerDelta(
            incomingDelta: deltaX,
            remainder: &remainderX
        )
        let integerDeltaY = Self.extractTruncatedIntegerDelta(
            incomingDelta: deltaY,
            remainder: &remainderY
        )
        return AccumulatedScrollDelta(deltaX: integerDeltaX, deltaY: integerDeltaY)
    }

    private static func extractTruncatedIntegerDelta(
        incomingDelta: Double,
        remainder: inout Double
    ) -> Int32 {
        let safeDelta = incomingDelta.isFinite ? incomingDelta : 0.0
        let total = remainder + safeDelta
        let truncated = total.rounded(.towardZero)
        let clampedDouble = min(Double(Int32.max), max(Double(Int32.min), truncated))
        let emittedInteger = Int32(clampedDouble)
        remainder = total - Double(emittedInteger)
        if !remainder.isFinite {
            remainder = 0.0
        }
        return emittedInteger
    }
}

public final class InputInjector {
    /// Isolated private event state so synthetic phone events neither inherit stale hardware/session
    /// modifier flags nor pollute other sources through shared state initialization.
    public static let eventSourceStateID: CGEventSourceStateID = .privateState

    public static let arrowKeyCodes: Set<CGKeyCode> = [123, 124, 125, 126]

    private static let orderedModifierSpecs: [(modifier: InputModifierFlags, keyCode: CGKeyCode, flag: CGEventFlags)] = [
        (.control, ModifierVirtualKeyCode.control, .maskControl),
        (.option, ModifierVirtualKeyCode.option, .maskAlternate),
        (.shift, ModifierVirtualKeyCode.shift, .maskShift),
        (.command, ModifierVirtualKeyCode.command, .maskCommand)
    ]

    private let lock = NSLock()
    private let eventSource: CGEventSource?
    private let eventPoster: (CGEvent) -> Void

    /// Strictly restricts keyboard injection to this process's own focused window when enabled (e.g. --test-window).
    public var restrictKeyboardToCurrentProcess: Bool = false

    /// Supplies the selected display's bounds in global Quartz coordinates.
    /// If nil or empty, mouse injection is refused so events can never leak to another display.
    public var displayBoundsProvider: (() -> CGRect?)?
    /// Compatibility name for existing callers; the supplied bounds still describe the selected display only.
    public var virtualDisplayBoundsProvider: (() -> CGRect?)? {
        get { displayBoundsProvider }
        set { displayBoundsProvider = newValue }
    }
    /// The server sets this to false while a display-source change is in progress.
    public var inputAllowedProvider: (() -> Bool)?

    /// Optional callback invoked when remote pointer activity occurs (to suppress cursor echo).
    public var onRemotePointerInjected: (() -> Void)?
    /// Optional callback invoked with (eventKind, recvUptimeNs, postedUptimeNs) for stage latency profiling.
    public var onStageTiming: ((String, UInt64, UInt64) -> Void)?

    private var lastScrollCursorGlobal: CGPoint = CGPoint(x: -99999, y: -99999)
    private var scrollDeltaAccumulator = ScrollDeltaAccumulator()

    // State for zero-wait double/triple click detection
    private var lastTapTimestamp: TimeInterval = 0
    private var lastTapLocalPoint: CGPoint = CGPoint(x: -1000, y: -1000)
    private var lastTapButton: MouseButton = .left
    private var currentClickState: Int64 = 0

    // State for tracking active mouse button drag & computing deltaX/deltaY (needed for native bottom-edge Dock)
    private var activeDownButton: MouseButton?
    private var lastClampedGlobalPoint: CGPoint?

    // Tracks whether any modifier or special arrow flag was posted during the current session so
    // disconnect / shutdown can emit a safety-net modifier release if needed.
    private var hasPostedModifiersInSession: Bool = false

    public let doubleClickMaxInterval: TimeInterval = 0.45
    public let doubleClickMaxDistance: CGFloat = 12.0

    public init(
        virtualDisplayBoundsProvider: (() -> CGRect?)? = nil,
        eventPoster: ((CGEvent) -> Void)? = nil
    ) {
        self.eventSource = CGEventSource(stateID: Self.eventSourceStateID)
        self.displayBoundsProvider = virtualDisplayBoundsProvider
        self.eventPoster = eventPoster ?? { event in
            event.post(tap: .cghidEventTap)
        }
    }

    /// Pure planner for a single virtual key press:
    /// 1. Presses active modifiers in canonical order (`⌃59`, `⌥58`, `⇧56`, `⌘55`) via `flagsChanged` with accumulating flags.
    /// 2. Emits primary `keyDown` and `keyUp` with the combined modifier flags (plus `NumericPad` + `SecondaryFn` for arrow keys).
    /// 3. Releases active modifiers in exact reverse order via `flagsChanged` with decrementing flags, ending in empty flags (`[]`).
    ///    For bare arrow keys without modifiers, appends an empty `flagsChanged` so arrow-only flags cannot linger.
    public static func buildKeyPressEventSequence(
        keyCode: CGKeyCode,
        modifiers: InputModifierFlags
    ) -> [SynthesizedKeyboardEvent] {
        let activeModifiers = orderedModifierSpecs.filter { modifiers.contains($0.modifier) }
        let isArrow = arrowKeyCodes.contains(keyCode)

        var events: [SynthesizedKeyboardEvent] = []
        events.reserveCapacity(activeModifiers.count * 2 + 3)

        var accumulatedFlags: CGEventFlags = []
        for spec in activeModifiers {
            accumulatedFlags.insert(spec.flag)
            events.append(SynthesizedKeyboardEvent(
                kind: .flagsChanged,
                keyCode: spec.keyCode,
                flags: accumulatedFlags
            ))
        }

        var keyFlags = accumulatedFlags
        if isArrow {
            keyFlags.insert([.maskNumericPad, .maskSecondaryFn])
        }
        events.append(SynthesizedKeyboardEvent(kind: .keyDown, keyCode: keyCode, flags: keyFlags))
        events.append(SynthesizedKeyboardEvent(kind: .keyUp, keyCode: keyCode, flags: keyFlags))

        if !activeModifiers.isEmpty {
            var remainingFlags = accumulatedFlags
            for spec in activeModifiers.reversed() {
                remainingFlags.remove(spec.flag)
                events.append(SynthesizedKeyboardEvent(
                    kind: .flagsChanged,
                    keyCode: spec.keyCode,
                    flags: remainingFlags
                ))
            }
        } else if isArrow {
            events.append(SynthesizedKeyboardEvent(kind: .flagsChanged, keyCode: 0, flags: []))
        }

        return events
    }

    /// Builds the safety-net release sequence lifting all four modifier keys in reverse order with empty flags.
    public static func buildReleaseAllModifiersEventSequence() -> [SynthesizedKeyboardEvent] {
        orderedModifierSpecs.reversed().map { spec in
            SynthesizedKeyboardEvent(kind: .flagsChanged, keyCode: spec.keyCode, flags: [])
        }
    }

    /// Builds modifier press and release `flagsChanged` sequences (used by modified mouse taps).
    internal static func buildModifierPressAndReleaseSequences(
        for modifiers: InputModifierFlags
    ) -> (press: [SynthesizedKeyboardEvent], release: [SynthesizedKeyboardEvent]) {
        let activeModifiers = orderedModifierSpecs.filter { modifiers.contains($0.modifier) }
        guard !activeModifiers.isEmpty else {
            return ([], [])
        }

        var pressEvents: [SynthesizedKeyboardEvent] = []
        var accumulatedFlags: CGEventFlags = []
        for spec in activeModifiers {
            accumulatedFlags.insert(spec.flag)
            pressEvents.append(SynthesizedKeyboardEvent(
                kind: .flagsChanged,
                keyCode: spec.keyCode,
                flags: accumulatedFlags
            ))
        }

        var releaseEvents: [SynthesizedKeyboardEvent] = []
        var remainingFlags = accumulatedFlags
        for spec in activeModifiers.reversed() {
            remainingFlags.remove(spec.flag)
            releaseEvents.append(SynthesizedKeyboardEvent(
                kind: .flagsChanged,
                keyCode: spec.keyCode,
                flags: remainingFlags
            ))
        }
        return (pressEvents, releaseEvents)
    }

    /// Extracts `InputModifierFlags` from a `CGEventFlags` mask.
    public static func inputModifiers(from cgFlags: CGEventFlags) -> InputModifierFlags {
        var modifiers: InputModifierFlags = []
        if cgFlags.contains(.maskCommand) { modifiers.insert(.command) }
        if cgFlags.contains(.maskAlternate) { modifiers.insert(.option) }
        if cgFlags.contains(.maskControl) { modifiers.insert(.control) }
        if cgFlags.contains(.maskShift) { modifiers.insert(.shift) }
        return modifiers
    }

    /// Safety net invoked on session disconnect or server stop: if any modifier or special flag was
    /// posted during the session, emits a full modifier release sequence so macOS never keeps modifiers latched.
    @discardableResult
    public func releaseModifiersIfNeeded() -> Bool {
        lock.lock()
        let shouldRelease = hasPostedModifiersInSession
        hasPostedModifiersInSession = false
        lock.unlock()

        guard shouldRelease else {
            return false
        }
        return postKeyboardSequence(Self.buildReleaseAllModifiersEventSequence())
    }

    /// Releases a held mouse button at its last legal point on the old display, then clears pointer state.
    public func resetForDisplaySourceChange() {
        lock.lock()
        let heldButton = activeDownButton
        let releasePoint = lastClampedGlobalPoint
        activeDownButton = nil
        lastClampedGlobalPoint = nil
        lastScrollCursorGlobal = CGPoint(x: -99999, y: -99999)
        scrollDeltaAccumulator.reset()
        lastTapTimestamp = 0
        lastTapLocalPoint = CGPoint(x: -1000, y: -1000)
        lastTapButton = .left
        currentClickState = 0
        lock.unlock()

        if let heldButton, let releasePoint {
            let eventType: CGEventType
            let cgButton: CGMouseButton
            switch heldButton {
            case .left:
                eventType = .leftMouseUp
                cgButton = .left
            case .right:
                eventType = .rightMouseUp
                cgButton = .right
            case .middle:
                eventType = .otherMouseUp
                cgButton = .center
            }
            if let event = CGEvent(
                mouseEventSource: eventSource,
                mouseType: eventType,
                mouseCursorPosition: releasePoint,
                mouseButton: cgButton
            ) {
                eventPoster(event)
            }
        }
        _ = releaseModifiersIfNeeded()
    }

    internal static func makeCGEvent(
        from synthesized: SynthesizedKeyboardEvent,
        source: CGEventSource?
    ) -> CGEvent? {
        let keyDown = synthesized.kind != .keyUp
        guard let event = CGEvent(
            keyboardEventSource: source,
            virtualKey: synthesized.keyCode,
            keyDown: keyDown
        ) else {
            return nil
        }
        if synthesized.kind == .flagsChanged {
            event.type = .flagsChanged
            event.setIntegerValueField(.keyboardEventKeycode, value: Int64(synthesized.keyCode))
        }
        event.flags = synthesized.flags
        return event
    }

    /// Clamps a point local to the selected display strictly inside `displayBounds`.
    /// Also computes effective delta against `previousGlobalPoint` (preserving edge pressure delta so native Dock works without leaving the selected display).
    public static func clampToDisplayBounds(
        localX: Double,
        localY: Double,
        displayBounds: CGRect
    ) -> CGPoint? {
        guard displayBounds.width >= 2, displayBounds.height >= 2 else { return nil }
        return DisplaySourceCoordinateMapper.globalPoint(
            localPoint: CGPoint(x: localX, y: localY),
            bounds: displayBounds
        )
    }

    public func computeNextClickState(
        button: MouseButton,
        localPoint: CGPoint,
        timestamp: TimeInterval
    ) -> Int64 {
        lock.lock()
        defer { lock.unlock() }
        let dt = timestamp - lastTapTimestamp
        let distance = hypot(localPoint.x - lastTapLocalPoint.x, localPoint.y - lastTapLocalPoint.y)
        if button == lastTapButton && dt >= 0 && dt <= doubleClickMaxInterval && distance <= doubleClickMaxDistance {
            currentClickState = min(3, currentClickState + 1)
        } else {
            currentClickState = 1
        }
        lastTapTimestamp = timestamp
        lastTapLocalPoint = localPoint
        lastTapButton = button
        return currentClickState
    }

    @discardableResult
    public func inject(_ payload: InputEventPayload) -> Bool {
        guard inputAllowedProvider?() ?? true else { return false }
        switch payload {
        case .pointerMove(let x, let y, let modifiers):
            return injectPointerMove(localX: x, localY: y, modifiers: modifiers)

        case .tap(let button, let x, let y, let modifiers):
            return injectTap(button: button, localX: x, localY: y, modifiers: modifiers)

        case .mouseDown(let button, let x, let y, let modifiers):
            return injectMouseButton(phase: .down, button: button, localX: x, localY: y, modifiers: modifiers)

        case .mouseDragged(let button, let x, let y, let modifiers):
            return injectMouseButton(phase: .dragged, button: button, localX: x, localY: y, modifiers: modifiers)

        case .mouseUp(let button, let x, let y, let modifiers):
            return injectMouseButton(phase: .up, button: button, localX: x, localY: y, modifiers: modifiers)

        case .scroll(let x, let y, let deltaX, let deltaY, let phase, let momentumPhase):
            return injectScroll(
                localX: x,
                localY: y,
                deltaX: deltaX,
                deltaY: deltaY,
                phase: phase,
                momentumPhase: momentumPhase
            )

        case .unicodeText(let text):
            return injectUnicodeText(text)

        case .specialKey(let key, let modifiers):
            return injectSpecialKey(key, modifiers: modifiers)

        case .modifiedCharacter(let character, let modifiers):
            return injectModifiedCharacter(character, modifiers: modifiers)

        case .desktopSwipeGesture(let direction):
            return injectDesktopSwipe(direction)

        case .magnifyGesture:
            // Phase 2 reserved protocol hook
            return false
        }
    }

    private func validatedGlobalPoint(localX: Double, localY: Double) -> (global: CGPoint, bounds: CGRect, rawDelta: CGVector)? {
        guard let bounds = displayBoundsProvider?(),
              let clampedGlobal = Self.clampToDisplayBounds(localX: localX, localY: localY, displayBounds: bounds) else {
            return nil
        }
        // Double-check containment invariant
        guard bounds.contains(clampedGlobal) else {
            return nil
        }
        let desiredUnclampedGlobal = CGPoint(x: bounds.minX + CGFloat(localX), y: bounds.minY + CGFloat(localY))
        lock.lock()
        let prev = lastClampedGlobalPoint ?? clampedGlobal
        lastClampedGlobalPoint = clampedGlobal
        lock.unlock()
        let dx = desiredUnclampedGlobal.x - prev.x
        let dy = desiredUnclampedGlobal.y - prev.y
        return (clampedGlobal, bounds, CGVector(dx: dx, dy: dy))
    }

    private func injectPointerMove(localX: Double, localY: Double, modifiers: InputModifierFlags) -> Bool {
        guard let resolved = validatedGlobalPoint(localX: localX, localY: localY) else {
            return false
        }
        onRemotePointerInjected?()

        lock.lock()
        let heldButton = activeDownButton
        lock.unlock()

        let eventType: CGEventType
        let cgButton: CGMouseButton
        if let held = heldButton {
            switch held {
            case .left:
                eventType = .leftMouseDragged
                cgButton = .left
            case .right:
                eventType = .rightMouseDragged
                cgButton = .right
            case .middle:
                eventType = .otherMouseDragged
                cgButton = .center
            }
        } else {
            eventType = .mouseMoved
            cgButton = .left
        }

        guard let event = CGEvent(
            mouseEventSource: eventSource,
            mouseType: eventType,
            mouseCursorPosition: resolved.global,
            mouseButton: cgButton
        ) else {
            return false
        }
        event.flags = Self.cgEventFlags(from: modifiers)
        event.setIntegerValueField(.mouseEventDeltaX, value: Int64(resolved.rawDelta.dx.rounded()))
        event.setIntegerValueField(.mouseEventDeltaY, value: Int64(resolved.rawDelta.dy.rounded()))
        if !modifiers.isEmpty {
            markModifiersPostedInSession()
        }
        eventPoster(event)
        return true
    }

    private func injectTap(
        button: MouseButton,
        localX: Double,
        localY: Double,
        modifiers: InputModifierFlags
    ) -> Bool {
        guard let resolved = validatedGlobalPoint(localX: localX, localY: localY) else {
            return false
        }
        onRemotePointerInjected?()

        let clickState = computeNextClickState(
            button: button,
            localPoint: CGPoint(x: localX, y: localY),
            timestamp: ProcessInfo.processInfo.systemUptime
        )
        let (downType, upType, cgButton) = Self.mouseEventTypes(for: button)
        let cgFlags = Self.cgEventFlags(from: modifiers)
        let (modifierPressSteps, modifierReleaseSteps) = Self.buildModifierPressAndReleaseSequences(for: modifiers)

        var modifierPressEvents: [CGEvent] = []
        var modifierReleaseEvents: [CGEvent] = []
        for step in modifierPressSteps {
            guard let cgEvent = Self.makeCGEvent(from: step, source: eventSource) else {
                return false
            }
            modifierPressEvents.append(cgEvent)
        }
        for step in modifierReleaseSteps {
            guard let cgEvent = Self.makeCGEvent(from: step, source: eventSource) else {
                return false
            }
            modifierReleaseEvents.append(cgEvent)
        }

        let moveEvent = CGEvent(
            mouseEventSource: eventSource,
            mouseType: .mouseMoved,
            mouseCursorPosition: resolved.global,
            mouseButton: .left
        )
        moveEvent?.flags = cgFlags

        guard let downEvent = CGEvent(
            mouseEventSource: eventSource,
            mouseType: downType,
            mouseCursorPosition: resolved.global,
            mouseButton: cgButton
        ),
        let upEvent = CGEvent(
            mouseEventSource: eventSource,
            mouseType: upType,
            mouseCursorPosition: resolved.global,
            mouseButton: cgButton
        ) else {
            return false
        }

        downEvent.flags = cgFlags
        downEvent.setIntegerValueField(.mouseEventClickState, value: clickState)
        if button == .middle {
            downEvent.setIntegerValueField(.mouseEventButtonNumber, value: 2)
        }

        upEvent.flags = cgFlags
        upEvent.setIntegerValueField(.mouseEventClickState, value: clickState)
        if button == .middle {
            upEvent.setIntegerValueField(.mouseEventButtonNumber, value: 2)
        }

        if !modifiers.isEmpty {
            markModifiersPostedInSession()
        }
        for event in modifierPressEvents {
            eventPoster(event)
        }
        if let moveEvent {
            eventPoster(moveEvent)
        }
        eventPoster(downEvent)
        eventPoster(upEvent)
        for event in modifierReleaseEvents {
            eventPoster(event)
        }
        return true
    }

    private enum ButtonPhase {
        case down
        case dragged
        case up
    }

    private func injectMouseButton(
        phase: ButtonPhase,
        button: MouseButton,
        localX: Double,
        localY: Double,
        modifiers: InputModifierFlags
    ) -> Bool {
        guard let resolved = validatedGlobalPoint(localX: localX, localY: localY) else {
            return false
        }
        onRemotePointerInjected?()

        let (downType, upType, cgButton) = Self.mouseEventTypes(for: button)
        let dragType: CGEventType
        switch button {
        case .left: dragType = .leftMouseDragged
        case .right: dragType = .rightMouseDragged
        case .middle: dragType = .otherMouseDragged
        }

        let eventType: CGEventType
        let clickState: Int64
        switch phase {
        case .down:
            lock.lock()
            activeDownButton = button
            lock.unlock()
            clickState = computeNextClickState(
                button: button,
                localPoint: CGPoint(x: localX, y: localY),
                timestamp: ProcessInfo.processInfo.systemUptime
            )
            eventType = downType
        case .dragged:
            clickState = 1
            eventType = dragType
        case .up:
            lock.lock()
            activeDownButton = nil
            let lastClick = max(1, currentClickState)
            lock.unlock()
            clickState = lastClick
            eventType = upType
        }

        guard let event = CGEvent(
            mouseEventSource: eventSource,
            mouseType: eventType,
            mouseCursorPosition: resolved.global,
            mouseButton: cgButton
        ) else {
            return false
        }
        event.flags = Self.cgEventFlags(from: modifiers)
        event.setIntegerValueField(.mouseEventClickState, value: clickState)
        event.setIntegerValueField(.mouseEventDeltaX, value: Int64(resolved.rawDelta.dx.rounded()))
        event.setIntegerValueField(.mouseEventDeltaY, value: Int64(resolved.rawDelta.dy.rounded()))
        if button == .middle {
            event.setIntegerValueField(.mouseEventButtonNumber, value: 2)
        }
        if !modifiers.isEmpty {
            markModifiersPostedInSession()
        }
        eventPoster(event)
        return true
    }

    private func injectScroll(
        localX: Double,
        localY: Double,
        deltaX: Double,
        deltaY: Double,
        phase: ScrollPhase,
        momentumPhase: ScrollPhase
    ) -> Bool {
        let tRecvNs = DispatchTime.now().uptimeNanoseconds
        guard let resolved = validatedGlobalPoint(localX: localX, localY: localY) else {
            return false
        }
        onRemotePointerInjected?()

        // Ensure cursor is positioned at the target scroll point inside virtual display
        if hypot(resolved.global.x - lastScrollCursorGlobal.x, resolved.global.y - lastScrollCursorGlobal.y) > 1.0 {
            if let moveEvent = CGEvent(
                mouseEventSource: eventSource,
                mouseType: .mouseMoved,
                mouseCursorPosition: resolved.global,
                mouseButton: .left
            ) {
                moveEvent.flags = []
                eventPoster(moveEvent)
                lastScrollCursorGlobal = resolved.global
            }
        }

        if phase == .began && (abs(deltaX) > 0.01 || abs(deltaY) > 0.01) {
            if let beganEvent = CGEvent(
                scrollWheelEvent2Source: eventSource,
                units: .pixel,
                wheelCount: 2,
                wheel1: 0,
                wheel2: 0,
                wheel3: 0
            ) {
                beganEvent.flags = []
                beganEvent.location = resolved.global
                beganEvent.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
                beganEvent.setIntegerValueField(.scrollWheelEventScrollPhase, value: Self.cgScrollPhaseValue(.began))
                beganEvent.setIntegerValueField(.scrollWheelEventMomentumPhase, value: 0)
                eventPoster(beganEvent)
            }
        }

        let effectivePhase: ScrollPhase = (phase == .began && (abs(deltaX) > 0.01 || abs(deltaY) > 0.01)) ? .changed : phase

        lock.lock()
        let accumulatedDelta = scrollDeltaAccumulator.accumulate(
            deltaX: deltaX,
            deltaY: deltaY,
            phase: phase
        )
        lock.unlock()

        guard let scrollEvent = CGEvent(
            scrollWheelEvent2Source: eventSource,
            units: .pixel,
            wheelCount: 2,
            wheel1: accumulatedDelta.deltaY,
            wheel2: accumulatedDelta.deltaX,
            wheel3: 0
        ) else {
            return false
        }

        scrollEvent.flags = []
        scrollEvent.location = resolved.global
        scrollEvent.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
        scrollEvent.setIntegerValueField(.scrollWheelEventPointDeltaAxis1, value: Int64(accumulatedDelta.deltaY))
        scrollEvent.setIntegerValueField(.scrollWheelEventPointDeltaAxis2, value: Int64(accumulatedDelta.deltaX))
        scrollEvent.setIntegerValueField(.scrollWheelEventScrollPhase, value: Self.cgScrollPhaseValue(effectivePhase))
        scrollEvent.setIntegerValueField(.scrollWheelEventMomentumPhase, value: Self.cgMomentumPhaseValue(momentumPhase))
        eventPoster(scrollEvent)
        let tPostNs = DispatchTime.now().uptimeNanoseconds
        onStageTiming?("SCROLL_INJECT", tRecvNs, tPostNs)
        return true
    }

    private func canInjectKeyboardSafely() -> Bool {
        guard restrictKeyboardToCurrentProcess else {
            return true
        }
        let ownPID = ProcessInfo.processInfo.processIdentifier
        let frontPID = NSWorkspace.shared.frontmostApplication?.processIdentifier
        return frontPID == ownPID
    }

    private func injectUnicodeText(_ text: String) -> Bool {
        guard !text.isEmpty, canInjectKeyboardSafely() else {
            return false
        }
        // Chunk into <= 16 UTF-16 code units per CGEvent so AppKit, Chromium, and Electron all accept it reliably.
        let utf16Units = Array(text.utf16)
        let chunkSize = 16
        var offset = 0
        while offset < utf16Units.count {
            let end = min(offset + chunkSize, utf16Units.count)
            var slice = Array(utf16Units[offset..<end])
            guard let down = CGEvent(keyboardEventSource: eventSource, virtualKey: 0, keyDown: true),
                  let up = CGEvent(keyboardEventSource: eventSource, virtualKey: 0, keyDown: false) else {
                return false
            }
            down.flags = []
            up.flags = []
            down.keyboardSetUnicodeString(stringLength: slice.count, unicodeString: &slice)
            up.keyboardSetUnicodeString(stringLength: slice.count, unicodeString: &slice)
            eventPoster(down)
            eventPoster(up)
            offset = end
        }
        return true
    }

    /// Pure mapping from a three-finger desktop swipe direction to its macOS Mission Control shortcut.
    /// Relies on the four default macOS Mission Control keyboard shortcuts remaining enabled in System Settings:
    /// - `previousSpace`: `⌃←` (`keyCode` 123)
    /// - `nextSpace`: `⌃→` (`keyCode` 124)
    /// - `missionControl`: `⌃↑` (`keyCode` 126)
    /// - `applicationExpose`: `⌃↓` (`keyCode` 125)
    public static func shortcut(for direction: DesktopSwipeDirection) -> DesktopSwipeShortcut {
        let specialKey: SpecialKey
        switch direction {
        case .previousSpace:
            specialKey = .leftArrow
        case .nextSpace:
            specialKey = .rightArrow
        case .missionControl:
            specialKey = .upArrow
        case .applicationExpose:
            specialKey = .downArrow
        }
        let keyCode = macVirtualKeyCode(for: specialKey)
        let modifiers: InputModifierFlags = [.control]
        var eventFlags = cgEventFlags(from: modifiers)
        if arrowKeyCodes.contains(keyCode) {
            eventFlags.insert([.maskNumericPad, .maskSecondaryFn])
        }
        return DesktopSwipeShortcut(
            specialKey: specialKey,
            keyCode: keyCode,
            modifiers: modifiers,
            eventFlags: eventFlags
        )
    }

    private func injectDesktopSwipe(_ direction: DesktopSwipeDirection) -> Bool {
        let mapping = Self.shortcut(for: direction)
        return injectSpecialKey(mapping.specialKey, modifiers: mapping.modifiers)
    }

    private func injectSpecialKey(_ key: SpecialKey, modifiers: InputModifierFlags) -> Bool {
        guard canInjectKeyboardSafely() else {
            return false
        }
        let virtualKeyCode = Self.macVirtualKeyCode(for: key)
        return postKeyPress(keyCode: virtualKeyCode, modifiers: modifiers)
    }

    private func injectModifiedCharacter(_ character: String, modifiers: InputModifierFlags) -> Bool {
        guard !character.isEmpty, canInjectKeyboardSafely() else {
            return false
        }
        // If no Command/Control/Option modifier is held, inject as Unicode text directly (respecting Shift)
        if modifiers.intersection([.command, .control, .option]).isEmpty {
            let output = modifiers.contains(.shift) ? character.uppercased() : character
            return injectUnicodeText(output)
        }
        let lower = character.lowercased()
        guard let firstScalar = lower.first,
              let keyInfo = Self.ansiUSKeyMap[firstScalar] else {
            return false
        }
        var effectiveModifiers = modifiers
        if keyInfo.requiresShift {
            effectiveModifiers.insert(.shift)
        }
        return postKeyPress(keyCode: keyInfo.keyCode, modifiers: effectiveModifiers)
    }

    private func postKeyPress(keyCode: CGKeyCode, modifiers: InputModifierFlags) -> Bool {
        let sequence = Self.buildKeyPressEventSequence(keyCode: keyCode, modifiers: modifiers)
        if !modifiers.isEmpty || Self.arrowKeyCodes.contains(keyCode) {
            markModifiersPostedInSession()
        }
        return postKeyboardSequence(sequence)
    }

    private func postKeyboardSequence(_ sequence: [SynthesizedKeyboardEvent]) -> Bool {
        var events: [CGEvent] = []
        events.reserveCapacity(sequence.count)
        for step in sequence {
            guard let cgEvent = Self.makeCGEvent(from: step, source: eventSource) else {
                return false
            }
            events.append(cgEvent)
        }
        for event in events {
            eventPoster(event)
        }
        return true
    }

    private func markModifiersPostedInSession() {
        lock.lock()
        hasPostedModifiersInSession = true
        lock.unlock()
    }

    private static func mouseEventTypes(for button: MouseButton) -> (CGEventType, CGEventType, CGMouseButton) {
        switch button {
        case .left:
            return (.leftMouseDown, .leftMouseUp, .left)
        case .right:
            return (.rightMouseDown, .rightMouseUp, .right)
        case .middle:
            return (.otherMouseDown, .otherMouseUp, .center)
        }
    }

    private static func cgEventFlags(from modifiers: InputModifierFlags) -> CGEventFlags {
        var flags: CGEventFlags = []
        if modifiers.contains(.command) { flags.insert(.maskCommand) }
        if modifiers.contains(.option) { flags.insert(.maskAlternate) }
        if modifiers.contains(.control) { flags.insert(.maskControl) }
        if modifiers.contains(.shift) { flags.insert(.maskShift) }
        return flags
    }

    private static func cgScrollPhaseValue(_ phase: ScrollPhase) -> Int64 {
        switch phase {
        case .none: return 0
        case .began: return 1      // kCGScrollPhaseBegan
        case .changed: return 2    // kCGScrollPhaseChanged
        case .ended: return 4      // kCGScrollPhaseEnded
        case .cancelled: return 8  // kCGScrollPhaseCancelled
        }
    }

    private static func cgMomentumPhaseValue(_ phase: ScrollPhase) -> Int64 {
        switch phase {
        case .none: return 0       // kCGMomentumScrollPhaseNone
        case .began: return 1      // kCGMomentumScrollPhaseBegin
        case .changed: return 2    // kCGMomentumScrollPhaseContinue
        case .ended, .cancelled: return 3 // kCGMomentumScrollPhaseEnd
        }
    }

    private static func macVirtualKeyCode(for key: SpecialKey) -> CGKeyCode {
        switch key {
        case .escape: return 53
        case .tab: return 48
        case .returnKey: return 36
        case .deleteBackspace: return 51
        case .forwardDelete: return 117
        case .leftArrow: return 123
        case .rightArrow: return 124
        case .downArrow: return 125
        case .upArrow: return 126
        case .space: return 49
        }
    }

    private struct ANSIKeyEntry {
        let keyCode: CGKeyCode
        let requiresShift: Bool
    }

    private static let ansiUSKeyMap: [Character: ANSIKeyEntry] = [
        "a": .init(keyCode: 0, requiresShift: false),
        "s": .init(keyCode: 1, requiresShift: false),
        "d": .init(keyCode: 2, requiresShift: false),
        "f": .init(keyCode: 3, requiresShift: false),
        "h": .init(keyCode: 4, requiresShift: false),
        "g": .init(keyCode: 5, requiresShift: false),
        "z": .init(keyCode: 6, requiresShift: false),
        "x": .init(keyCode: 7, requiresShift: false),
        "c": .init(keyCode: 8, requiresShift: false),
        "v": .init(keyCode: 9, requiresShift: false),
        "b": .init(keyCode: 11, requiresShift: false),
        "q": .init(keyCode: 12, requiresShift: false),
        "w": .init(keyCode: 13, requiresShift: false),
        "e": .init(keyCode: 14, requiresShift: false),
        "r": .init(keyCode: 15, requiresShift: false),
        "y": .init(keyCode: 16, requiresShift: false),
        "t": .init(keyCode: 17, requiresShift: false),
        "1": .init(keyCode: 18, requiresShift: false),
        "2": .init(keyCode: 19, requiresShift: false),
        "3": .init(keyCode: 20, requiresShift: false),
        "4": .init(keyCode: 21, requiresShift: false),
        "6": .init(keyCode: 22, requiresShift: false),
        "5": .init(keyCode: 23, requiresShift: false),
        "=": .init(keyCode: 24, requiresShift: false),
        "+": .init(keyCode: 24, requiresShift: true),
        "9": .init(keyCode: 25, requiresShift: false),
        "7": .init(keyCode: 26, requiresShift: false),
        "-": .init(keyCode: 27, requiresShift: false),
        "_": .init(keyCode: 27, requiresShift: true),
        "8": .init(keyCode: 28, requiresShift: false),
        "0": .init(keyCode: 29, requiresShift: false),
        "]": .init(keyCode: 30, requiresShift: false),
        "o": .init(keyCode: 31, requiresShift: false),
        "u": .init(keyCode: 32, requiresShift: false),
        "[": .init(keyCode: 33, requiresShift: false),
        "i": .init(keyCode: 34, requiresShift: false),
        "p": .init(keyCode: 35, requiresShift: false),
        "l": .init(keyCode: 37, requiresShift: false),
        "j": .init(keyCode: 38, requiresShift: false),
        "'": .init(keyCode: 39, requiresShift: false),
        "k": .init(keyCode: 40, requiresShift: false),
        ";": .init(keyCode: 41, requiresShift: false),
        "\\": .init(keyCode: 42, requiresShift: false),
        ",": .init(keyCode: 43, requiresShift: false),
        "/": .init(keyCode: 44, requiresShift: false),
        "n": .init(keyCode: 45, requiresShift: false),
        "m": .init(keyCode: 46, requiresShift: false),
        ".": .init(keyCode: 47, requiresShift: false),
        " ": .init(keyCode: 49, requiresShift: false),
        "`": .init(keyCode: 50, requiresShift: false)
    ]
}
