import Foundation
import AppKit
import CoreGraphics
import Carbon
import IOKit.pwr_mgt
import KoalaShared

public struct KeyboardLayoutKeystroke: Equatable {
    public var keyCode: CGKeyCode
    public var flags: CGEventFlags

    public init(keyCode: CGKeyCode, flags: CGEventFlags = []) {
        self.keyCode = keyCode
        self.flags = flags
    }

    public static func wipe(_ keystrokes: inout [KeyboardLayoutKeystroke]) {
        guard !keystrokes.isEmpty else { return }
        for index in keystrokes.indices {
            keystrokes[index] = KeyboardLayoutKeystroke(keyCode: 0, flags: [])
        }
        keystrokes.removeAll(keepingCapacity: false)
    }
}

public protocol MacSystemStatusProviding: AnyObject {
    func queryIsScreenLocked() -> Bool
    func queryIsAccessibilityTrusted() -> Bool
    func queryHasPostEventAccess() -> Bool
}

public protocol DisplayWaking: AnyObject {
    func wakeDisplay()
}

public protocol KeyboardLayoutReverseMapping: AnyObject {
    func keystrokes(forUTF8Bytes bytes: [UInt8]) -> [KeyboardLayoutKeystroke]?
}

public enum KeystrokePreconditionStatus: Equatable {
    case allowed
    case notLocked
    case missingPermission
}

public enum KeystrokeTypingOutcome: Equatable {
    case completed
    case abortedNotLocked
    case abortedMissingPermission
    case eventCreationFailed
}

public protocol LockScreenKeystrokeTyping: AnyObject {
    func typeKeystrokesAndReturn(
        _ keystrokes: [KeyboardLayoutKeystroke],
        intervalSeconds: TimeInterval,
        beforeEachKeystroke: () -> KeystrokePreconditionStatus
    ) -> KeystrokeTypingOutcome
}

public protocol UnlockClockProviding: AnyObject {
    func now() -> TimeInterval
    func sleep(seconds: TimeInterval)
}

/// Non-prompting macOS system status provider using only preflight / session-dictionary APIs.
public final class SystemMacStatusProvider: MacSystemStatusProviding {
    public init() {}

    public func queryIsScreenLocked() -> Bool {
        guard let sessionInfo = CGSessionCopyCurrentDictionary() as? [String: Any] else {
            return false
        }
        if let locked = sessionInfo["CGSSessionScreenIsLocked"] as? Bool {
            return locked
        }
        if let number = sessionInfo["CGSSessionScreenIsLocked"] as? NSNumber {
            return number.boolValue
        }
        return false
    }

    public func queryIsAccessibilityTrusted() -> Bool {
        AXIsProcessTrusted()
    }

    public func queryHasPostEventAccess() -> Bool {
        CGPreflightPostEventAccess()
    }
}

public final class SystemDisplayWaker: DisplayWaking {
    private let lock = NSLock()
    private var assertionID: IOPMAssertionID = IOPMAssertionID(0)

    public init() {}

    deinit {
        lock.lock()
        let id = assertionID
        assertionID = IOPMAssertionID(0)
        lock.unlock()
        if id != IOPMAssertionID(0) {
            IOPMAssertionRelease(id)
        }
    }

    public func wakeDisplay() {
        lock.lock()
        defer { lock.unlock() }
        var id = assertionID
        let status = IOPMAssertionDeclareUserActivity(
            "Koala Remote Unlock Wake" as CFString,
            kIOPMUserActiveLocal,
            &id
        )
        if status == kIOReturnSuccess {
            assertionID = id
        }
    }
}

public final class SystemUnlockClock: UnlockClockProviding {
    public init() {}

    public func now() -> TimeInterval {
        ProcessInfo.processInfo.systemUptime
    }

    public func sleep(seconds: TimeInterval) {
        guard seconds > 0 else { return }
        Thread.sleep(forTimeInterval: seconds)
    }
}

/// Monitors macOS screen-lock state (distributed notifications + 1s fallback poll) and non-prompting
/// Accessibility / PostEvent permissions (~2s poll), emitting `MacStatusPayload` whenever any field changes.
public final class MacStatusMonitor {
    public let statusProvider: MacSystemStatusProviding
    private let lockPollIntervalSeconds: TimeInterval
    private let permissionPollEveryTicks: Int

    private let lock = NSLock()
    private let monitorQueue = DispatchQueue(label: KoalaIdentifiers.queueLabel("macstatus"), qos: .utility)
    private var pollTimer: DispatchSourceTimer?
    private var lockObserver: NSObjectProtocol?
    private var unlockObserver: NSObjectProtocol?
    private var isMonitoring = false
    private var pollTickCount: Int = 0
    private var cachedStatus: MacStatusPayload

    public var onStatusChanged: ((MacStatusPayload) -> Void)?

    public init(
        statusProvider: MacSystemStatusProviding = SystemMacStatusProvider(),
        lockPollIntervalSeconds: TimeInterval = 1.0,
        permissionPollEveryTicks: Int = 2
    ) {
        self.statusProvider = statusProvider
        self.lockPollIntervalSeconds = max(0.1, lockPollIntervalSeconds)
        self.permissionPollEveryTicks = max(1, permissionPollEveryTicks)
        self.cachedStatus = MacStatusPayload(
            isScreenLocked: statusProvider.queryIsScreenLocked(),
            isAccessibilityTrusted: statusProvider.queryIsAccessibilityTrusted(),
            hasPostEventAccess: statusProvider.queryHasPostEventAccess()
        )
    }

    deinit {
        stopMonitoring()
    }

    public var currentStatus: MacStatusPayload {
        lock.lock()
        defer { lock.unlock() }
        return cachedStatus
    }

    /// Queries all status fields immediately and emits `onStatusChanged` if monitoring is active and any field changed.
    @discardableResult
    public func refreshNow() -> MacStatusPayload {
        let fresh = MacStatusPayload(
            isScreenLocked: statusProvider.queryIsScreenLocked(),
            isAccessibilityTrusted: statusProvider.queryIsAccessibilityTrusted(),
            hasPostEventAccess: statusProvider.queryHasPostEventAccess()
        )
        let shouldNotify: Bool
        lock.lock()
        shouldNotify = isMonitoring && (fresh != cachedStatus)
        cachedStatus = fresh
        lock.unlock()
        if shouldNotify {
            onStatusChanged?(fresh)
        }
        return fresh
    }

    public func startMonitoring() {
        stopMonitoring()

        let initial = MacStatusPayload(
            isScreenLocked: statusProvider.queryIsScreenLocked(),
            isAccessibilityTrusted: statusProvider.queryIsAccessibilityTrusted(),
            hasPostEventAccess: statusProvider.queryHasPostEventAccess()
        )
        lock.lock()
        cachedStatus = initial
        pollTickCount = 0
        isMonitoring = true
        lock.unlock()

        let center = DistributedNotificationCenter.default()
        let lockedObs = center.addObserver(
            forName: NSNotification.Name("com.apple.screenIsLocked"),
            object: nil,
            queue: nil
        ) { [weak self] _ in
            self?.handleScreenLockNotification(isLocked: true)
        }
        let unlockedObs = center.addObserver(
            forName: NSNotification.Name("com.apple.screenIsUnlocked"),
            object: nil,
            queue: nil
        ) { [weak self] _ in
            self?.handleScreenLockNotification(isLocked: false)
        }

        let intervalMs = max(100, Int((lockPollIntervalSeconds * 1000.0).rounded()))
        let timer = DispatchSource.makeTimerSource(queue: monitorQueue)
        timer.schedule(
            deadline: .now() + .milliseconds(intervalMs),
            repeating: .milliseconds(intervalMs)
        )
        timer.setEventHandler { [weak self] in
            self?.handlePollTick()
        }

        lock.lock()
        lockObserver = lockedObs
        unlockObserver = unlockedObs
        pollTimer = timer
        lock.unlock()

        timer.resume()
    }

    public func stopMonitoring() {
        lock.lock()
        let timer = pollTimer
        let lObs = lockObserver
        let uObs = unlockObserver
        pollTimer = nil
        lockObserver = nil
        unlockObserver = nil
        isMonitoring = false
        lock.unlock()

        timer?.cancel()
        let center = DistributedNotificationCenter.default()
        if let lObs {
            center.removeObserver(lObs)
        }
        if let uObs {
            center.removeObserver(uObs)
        }
    }

    internal func handleScreenLockNotification(isLocked: Bool) {
        let updated: MacStatusPayload?
        lock.lock()
        if isMonitoring && cachedStatus.isScreenLocked != isLocked {
            cachedStatus.isScreenLocked = isLocked
            updated = cachedStatus
        } else {
            updated = nil
        }
        lock.unlock()

        if let updated {
            onStatusChanged?(updated)
        }
    }

    internal func handlePollTick() {
        lock.lock()
        guard isMonitoring else {
            lock.unlock()
            return
        }
        pollTickCount += 1
        let shouldPollPermissions = (pollTickCount % permissionPollEveryTicks == 0)
        let previous = cachedStatus
        lock.unlock()

        let locked = statusProvider.queryIsScreenLocked()
        let axTrusted = shouldPollPermissions ? statusProvider.queryIsAccessibilityTrusted() : previous.isAccessibilityTrusted
        let postAccess = shouldPollPermissions ? statusProvider.queryHasPostEventAccess() : previous.hasPostEventAccess

        let candidate = MacStatusPayload(
            isScreenLocked: locked,
            isAccessibilityTrusted: axTrusted,
            hasPostEventAccess: postAccess
        )

        let changed: Bool
        lock.lock()
        if isMonitoring && candidate != cachedStatus {
            cachedStatus = candidate
            changed = true
        } else {
            changed = false
        }
        lock.unlock()

        if changed {
            onStatusChanged?(candidate)
        }
    }
}

/// Reverse-maps Unicode scalars to macOS virtual keycodes + modifier flags using the active ASCII-capable
/// keyboard layout (`TISCopyCurrentASCIICapableKeyboardLayoutInputSource` + `UCKeyTranslate`).
public final class ASCIIKeyboardLayoutReverseMapper: KeyboardLayoutReverseMapping {
    private static let excludedKeyCodes: Set<UInt16> = [
        36,  // Return
        48,  // Tab
        51,  // Delete / Backspace
        53,  // Escape
        54, 55, 56, 57, 58, 59, 60, 61, 62, 63, // Modifiers & Fn
        64, 71, 76, 79, 80, 90,                 // F17, Clear, KeypadEnter, F18-F20
        96, 97, 98, 99, 100, 101, 102, 103, 104, 105, 106, 107, 108, 109, 110, 111,
        112, 113, 114, 115, 116, 117, 118, 119, 120, 121, 122, 123, 124, 125, 126, 127
    ]

    /// Primary main-bank keycodes (ANSI + ISO section key 10 + JIS extra keys 93/94), intentionally excluding numpad.
    private static let candidateKeyCodes: [UInt16] = {
        var codes: [UInt16] = []
        for code in UInt16(0)...UInt16(50) where !excludedKeyCodes.contains(code) {
            codes.append(code)
        }
        codes.append(contentsOf: [93, 94])
        return codes
    }()

    private static let modifierTiers: [(carbonModifierState: UInt32, cgFlags: CGEventFlags)] = [
        (0, []),
        (UInt32(shiftKey >> 8), .maskShift),
        (UInt32(optionKey >> 8), .maskAlternate),
        (UInt32((shiftKey | optionKey) >> 8), [.maskShift, .maskAlternate])
    ]

    public init() {}

    public func buildCurrentReverseLookupTable() -> [UnicodeScalar: KeyboardLayoutKeystroke]? {
        guard let (layoutData, keyboardType) = Self.fetchCurrentASCIILayoutDataAndType() else {
            return nil
        }
        return Self.buildReverseLookupTable(fromLayoutData: layoutData, keyboardType: keyboardType)
    }

    public static func buildReverseLookupTable(
        fromLayoutData layoutData: Data,
        keyboardType: UInt32
    ) -> [UnicodeScalar: KeyboardLayoutKeystroke] {
        var table: [UnicodeScalar: KeyboardLayoutKeystroke] = [:]
        guard !layoutData.isEmpty else { return table }

        layoutData.withUnsafeBytes { rawBuffer in
            guard let basePtr = rawBuffer.baseAddress else { return }
            let layoutPtr = basePtr.assumingMemoryBound(to: UCKeyboardLayout.self)

            for tier in modifierTiers {
                for keyCode in candidateKeyCodes {
                    var deadKeyState: UInt32 = 0
                    var chars = [UniChar](repeating: 0, count: 4)
                    var actualLength: Int = 0
                    let status = UCKeyTranslate(
                        layoutPtr,
                        keyCode,
                        UInt16(kUCKeyActionDown),
                        tier.carbonModifierState,
                        keyboardType,
                        OptionBits(0),
                        &deadKeyState,
                        chars.count,
                        &actualLength,
                        &chars
                    )
                    guard status == noErr, deadKeyState == 0, actualLength == 1 else {
                        continue
                    }
                    guard let scalar = UnicodeScalar(chars[0]),
                          scalar.value >= 0x20,
                          scalar.value != 0x7F else {
                        continue
                    }
                    if table[scalar] == nil {
                        table[scalar] = KeyboardLayoutKeystroke(
                            keyCode: CGKeyCode(keyCode),
                            flags: tier.cgFlags
                        )
                    }
                }
            }
        }
        return table
    }

    /// Maps raw UTF-8 password bytes directly into keystrokes without constructing a Swift `String`.
    /// Returns `nil` if any byte sequence is invalid UTF-8 or any character cannot be reverse-mapped.
    public func keystrokes(forUTF8Bytes bytes: [UInt8]) -> [KeyboardLayoutKeystroke]? {
        guard !bytes.isEmpty,
              let table = buildCurrentReverseLookupTable(),
              !table.isEmpty else {
            return nil
        }
        return Self.mapUTF8Bytes(bytes, using: table)
    }

    public static func mapUTF8Bytes(
        _ bytes: [UInt8],
        using table: [UnicodeScalar: KeyboardLayoutKeystroke]
    ) -> [KeyboardLayoutKeystroke]? {
        guard !bytes.isEmpty else { return nil }
        var result: [KeyboardLayoutKeystroke] = []
        result.reserveCapacity(bytes.count)

        var utf8Decoder = UTF8()
        var iterator = bytes.makeIterator()
        while true {
            switch utf8Decoder.decode(&iterator) {
            case .scalarValue(let scalar):
                guard let stroke = table[scalar] else {
                    KeyboardLayoutKeystroke.wipe(&result)
                    return nil
                }
                result.append(stroke)
            case .emptyInput:
                return result.isEmpty ? nil : result
            case .error:
                KeyboardLayoutKeystroke.wipe(&result)
                return nil
            }
        }
    }

    private static func fetchCurrentASCIILayoutDataAndType() -> (Data, UInt32)? {
        let fetch: () -> (Data, UInt32)? = {
            guard let inputSource = TISCopyCurrentASCIICapableKeyboardLayoutInputSource()?.takeRetainedValue(),
                  let rawProperty = TISGetInputSourceProperty(inputSource, kTISPropertyUnicodeKeyLayoutData) else {
                return nil
            }
            let cfData = Unmanaged<CFData>.fromOpaque(rawProperty).takeUnretainedValue()
            return (cfData as Data, UInt32(LMGetKbdType()))
        }
        if Thread.isMainThread {
            return fetch()
        } else {
            return DispatchQueue.main.sync(execute: fetch)
        }
    }
}

/// Posts physical modifier + keyDown + keyUp events via an isolated `.privateState` event source
/// for lock-screen password entry so shifted/option characters never leave modifiers stuck.
public final class HIDLockScreenKeystrokeTyper: LockScreenKeystrokeTyping {
    public static let eventSourceStateID: CGEventSourceStateID = .privateState
    internal static let returnKeyCode: CGKeyCode = 36
    private let clock: UnlockClockProviding
    private let postKeyHandler: ((CGKeyCode, CGEventFlags) -> Bool)?
    private let eventPoster: (CGEvent) -> Void

    public init(
        clock: UnlockClockProviding = SystemUnlockClock(),
        postKeyHandler: ((CGKeyCode, CGEventFlags) -> Bool)? = nil,
        eventPoster: ((CGEvent) -> Void)? = nil
    ) {
        self.clock = clock
        self.postKeyHandler = postKeyHandler
        self.eventPoster = eventPoster ?? { event in
            event.post(tap: .cghidEventTap)
        }
    }

    public func typeKeystrokesAndReturn(
        _ keystrokes: [KeyboardLayoutKeystroke],
        intervalSeconds: TimeInterval,
        beforeEachKeystroke: () -> KeystrokePreconditionStatus
    ) -> KeystrokeTypingOutcome {
        let source: CGEventSource?
        if postKeyHandler == nil {
            guard let privateSource = CGEventSource(stateID: Self.eventSourceStateID) else {
                return .eventCreationFailed
            }
            source = privateSource
        } else {
            source = nil
        }

        let keyHoldSeconds = min(0.002, max(0, intervalSeconds * 0.2))
        let postKeyGapSeconds = max(0, intervalSeconds - keyHoldSeconds)

        func sendKey(code: CGKeyCode, flags: CGEventFlags) -> KeystrokeTypingOutcome? {
            switch beforeEachKeystroke() {
            case .allowed:
                break
            case .notLocked:
                return .abortedNotLocked
            case .missingPermission:
                return .abortedMissingPermission
            }

            let posted: Bool
            if let customPoster = postKeyHandler {
                posted = customPoster(code, flags)
            } else if let privateSource = source {
                posted = postKey(code: code, flags: flags, source: privateSource, holdSeconds: keyHoldSeconds)
            } else {
                posted = false
            }
            return posted ? nil : .eventCreationFailed
        }

        for stroke in keystrokes {
            if let abortOutcome = sendKey(code: stroke.keyCode, flags: stroke.flags) {
                return abortOutcome
            }
            if postKeyGapSeconds > 0 {
                clock.sleep(seconds: postKeyGapSeconds)
            }
        }

        if let abortOutcome = sendKey(code: Self.returnKeyCode, flags: []) {
            return abortOutcome
        }
        return .completed
    }

    private func postKey(
        code: CGKeyCode,
        flags: CGEventFlags,
        source: CGEventSource,
        holdSeconds: TimeInterval
    ) -> Bool {
        let modifiers = InputInjector.inputModifiers(from: flags)
        let sequence = InputInjector.buildKeyPressEventSequence(keyCode: code, modifiers: modifiers)
        var events: [(step: SynthesizedKeyboardEvent, cgEvent: CGEvent)] = []
        events.reserveCapacity(sequence.count)
        for step in sequence {
            guard let cgEvent = InputInjector.makeCGEvent(from: step, source: source) else {
                return false
            }
            events.append((step, cgEvent))
        }

        for item in events {
            eventPoster(item.cgEvent)
            if item.step.kind == .keyDown && holdSeconds > 0 {
                clock.sleep(seconds: holdSeconds)
            }
        }
        return true
    }
}

/// Handles encrypted remote unlock requests with strict safety invariants:
/// - Rejects when not locked (and re-checks lock state immediately before typing so passwords never go to a foreground app)
/// - Rejects when missing Accessibility or PostEvent permission
/// - Enforces single in-flight request + minimum 3-second cooldown
/// - Zero password persistence, zero logging, immediate `memset_s` memory wiping
public final class MacUnlockManager {
    public static let defaultCooldownSeconds: TimeInterval = 3.0
    public static let defaultWakeWaitSeconds: TimeInterval = 1.0
    public static let defaultKeystrokeIntervalSeconds: TimeInterval = 0.015
    public static let defaultUnlockPollTimeoutSeconds: TimeInterval = 6.0
    public static let defaultUnlockPollIntervalSeconds: TimeInterval = 0.25

    private let statusProvider: MacSystemStatusProviding
    private let displayWaker: DisplayWaking
    private let keyboardMapper: KeyboardLayoutReverseMapping
    private let keystrokeTyper: LockScreenKeystrokeTyping
    private let clock: UnlockClockProviding

    private let cooldownSeconds: TimeInterval
    private let wakeWaitSeconds: TimeInterval
    private let keystrokeIntervalSeconds: TimeInterval
    private let unlockPollTimeoutSeconds: TimeInterval
    private let unlockPollIntervalSeconds: TimeInterval

    private let stateLock = NSLock()
    private var isUnlockInProgress = false
    private var lastRequestStartTime: TimeInterval?

    public init(
        statusProvider: MacSystemStatusProviding = SystemMacStatusProvider(),
        displayWaker: DisplayWaking = SystemDisplayWaker(),
        keyboardMapper: KeyboardLayoutReverseMapping = ASCIIKeyboardLayoutReverseMapper(),
        keystrokeTyper: LockScreenKeystrokeTyping? = nil,
        clock: UnlockClockProviding = SystemUnlockClock(),
        cooldownSeconds: TimeInterval = MacUnlockManager.defaultCooldownSeconds,
        wakeWaitSeconds: TimeInterval = MacUnlockManager.defaultWakeWaitSeconds,
        keystrokeIntervalSeconds: TimeInterval = MacUnlockManager.defaultKeystrokeIntervalSeconds,
        unlockPollTimeoutSeconds: TimeInterval = MacUnlockManager.defaultUnlockPollTimeoutSeconds,
        unlockPollIntervalSeconds: TimeInterval = MacUnlockManager.defaultUnlockPollIntervalSeconds
    ) {
        self.statusProvider = statusProvider
        self.displayWaker = displayWaker
        self.keyboardMapper = keyboardMapper
        self.keystrokeTyper = keystrokeTyper ?? HIDLockScreenKeystrokeTyper(clock: clock)
        self.clock = clock
        self.cooldownSeconds = max(0, cooldownSeconds)
        self.wakeWaitSeconds = max(0, wakeWaitSeconds)
        self.keystrokeIntervalSeconds = max(0, keystrokeIntervalSeconds)
        self.unlockPollTimeoutSeconds = max(0, unlockPollTimeoutSeconds)
        self.unlockPollIntervalSeconds = max(0.01, unlockPollIntervalSeconds)
    }

    public func handleUnlockRequest(
        _ request: UnlockMacRequestPayload,
        masterSecret: Data,
        serverNonce: Data,
        clientNonce: Data
    ) -> UnlockMacResponsePayload {
        // 1. Single in-flight guard + 3-second minimum cooldown between requests
        stateLock.lock()
        if isUnlockInProgress {
            stateLock.unlock()
            return UnlockMacResponsePayload(
                status: .busy,
                reason: ProtocolReason(.unlockInProgress)
            )
        }
        let now = clock.now()
        if let lastStart = lastRequestStartTime, (now - lastStart) < cooldownSeconds {
            stateLock.unlock()
            return UnlockMacResponsePayload(
                status: .rateLimited,
                reason: ProtocolReason(.unlockRateLimited)
            )
        }
        isUnlockInProgress = true
        lastRequestStartTime = now
        stateLock.unlock()

        defer {
            stateLock.lock()
            isUnlockInProgress = false
            stateLock.unlock()
        }

        // 2. Permission check (non-prompting)
        guard statusProvider.queryIsAccessibilityTrusted() && statusProvider.queryHasPostEventAccess() else {
            return UnlockMacResponsePayload(
                status: .missingPermission,
                reason: ProtocolReason(.unlockMissingPermission)
            )
        }

        // 3. Initial lock-state check: reject before decrypting or waking display if Mac is already unlocked
        guard statusProvider.queryIsScreenLocked() else {
            return UnlockMacResponsePayload(
                status: .notLocked,
                reason: ProtocolReason(.unlockNotLocked)
            )
        }

        // 4. Decrypt password with session key (HKDF-SHA256 + AES-GCM + message-type AAD) and guarantee zeroing
        var passwordBytes: [UInt8]
        do {
            passwordBytes = try PairingCrypto.decryptUnlockPasswordBytes(
                request.sealedBoxData,
                masterSecret: masterSecret,
                serverNonce: serverNonce,
                clientNonce: clientNonce,
                messageType: .unlockMacRequest
            )
        } catch {
            return UnlockMacResponsePayload(
                status: .decryptionFailed,
                reason: ProtocolReason(.unlockRequestInvalid)
            )
        }
        defer { SecureZeroing.wipe(&passwordBytes) }

        guard !passwordBytes.isEmpty else {
            return UnlockMacResponsePayload(
                status: .decryptionFailed,
                reason: ProtocolReason(.unlockPasswordEmpty)
            )
        }

        // 5. Reverse-map every character via current ASCII keyboard layout before sending ANY keystroke
        guard var keystrokes = keyboardMapper.keystrokes(forUTF8Bytes: passwordBytes), !keystrokes.isEmpty else {
            return UnlockMacResponsePayload(
                status: .untypableCharacter,
                reason: ProtocolReason(.unlockUntypableCharacter)
            )
        }
        defer { KeyboardLayoutKeystroke.wipe(&keystrokes) }

        // Wipe raw UTF-8 password bytes immediately before display wake sleep
        SecureZeroing.wipe(&passwordBytes)

        // 6. Wake display and wait ~1s so lock screen password field is ready
        displayWaker.wakeDisplay()
        if wakeWaitSeconds > 0 {
            clock.sleep(seconds: wakeWaitSeconds)
        }

        // 7. Mandatory second check immediately before typing: never type password into a foreground app
        guard statusProvider.queryIsAccessibilityTrusted() && statusProvider.queryHasPostEventAccess() else {
            return UnlockMacResponsePayload(
                status: .missingPermission,
                reason: ProtocolReason(.unlockMissingPermission)
            )
        }
        guard statusProvider.queryIsScreenLocked() else {
            return UnlockMacResponsePayload(
                status: .notLocked,
                reason: ProtocolReason(.unlockNotLocked)
            )
        }

        // 8. Type keystrokes + Return, verifying lock & permissions before EVERY keystroke (including Return),
        //    and immediately wipe the keystroke buffer afterwards.
        let typingOutcome = keystrokeTyper.typeKeystrokesAndReturn(
            keystrokes,
            intervalSeconds: keystrokeIntervalSeconds,
            beforeEachKeystroke: { [statusProvider] in
                guard statusProvider.queryIsAccessibilityTrusted() && statusProvider.queryHasPostEventAccess() else {
                    return .missingPermission
                }
                guard statusProvider.queryIsScreenLocked() else {
                    return .notLocked
                }
                return .allowed
            }
        )
        KeyboardLayoutKeystroke.wipe(&keystrokes)

        switch typingOutcome {
        case .completed:
            break
        case .abortedNotLocked:
            return UnlockMacResponsePayload(
                status: .notLocked,
                reason: ProtocolReason(.unlockNotLocked)
            )
        case .abortedMissingPermission:
            return UnlockMacResponsePayload(
                status: .missingPermission,
                reason: ProtocolReason(.unlockMissingPermission)
            )
        case .eventCreationFailed:
            return UnlockMacResponsePayload(
                status: .missingPermission,
                reason: ProtocolReason(.unlockKeyEventsFailed)
            )
        }

        // 9. Poll lock state for up to ~6 seconds to confirm whether unlock succeeded
        if !statusProvider.queryIsScreenLocked() {
            return UnlockMacResponsePayload(
                status: .succeeded,
                reason: ProtocolReason(.unlockSucceeded)
            )
        }

        let deadline = clock.now() + unlockPollTimeoutSeconds
        while clock.now() < deadline {
            let remaining = deadline - clock.now()
            let step = min(unlockPollIntervalSeconds, remaining)
            if step > 0 {
                clock.sleep(seconds: step)
            }
            if !statusProvider.queryIsScreenLocked() {
                return UnlockMacResponsePayload(
                    status: .succeeded,
                    reason: ProtocolReason(.unlockSucceeded)
                )
            }
        }

        return UnlockMacResponsePayload(
            status: .stillLocked,
            reason: ProtocolReason(.unlockStillLocked)
        )
    }
}
