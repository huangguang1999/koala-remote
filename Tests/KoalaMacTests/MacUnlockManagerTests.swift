import XCTest
import CoreGraphics
import KoalaShared
@testable import KoalaMacKit

private final class StubMacStatusProvider: MacSystemStatusProviding {
    private let lock = NSLock()
    var isLocked: Bool
    var isAccessibilityTrusted: Bool
    var hasPostEventAccess: Bool
    var onQueryIsLocked: (() -> Void)?

    init(
        isLocked: Bool = true,
        isAccessibilityTrusted: Bool = true,
        hasPostEventAccess: Bool = true
    ) {
        self.isLocked = isLocked
        self.isAccessibilityTrusted = isAccessibilityTrusted
        self.hasPostEventAccess = hasPostEventAccess
    }

    func queryIsScreenLocked() -> Bool {
        onQueryIsLocked?()
        lock.lock()
        defer { lock.unlock() }
        return isLocked
    }

    func queryIsAccessibilityTrusted() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return isAccessibilityTrusted
    }

    func queryHasPostEventAccess() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return hasPostEventAccess
    }

    func setLocked(_ locked: Bool) {
        lock.lock()
        isLocked = locked
        lock.unlock()
    }
}

private final class StubDisplayWaker: DisplayWaking {
    var wakeCount = 0
    var onWake: (() -> Void)?

    func wakeDisplay() {
        wakeCount += 1
        onWake?()
    }
}

private final class StubKeystrokeTyper: LockScreenKeystrokeTyping {
    var invocations: [[KeyboardLayoutKeystroke]] = []
    var shouldSucceed = true
    var onType: (() -> Void)?

    func typeKeystrokesAndReturn(
        _ keystrokes: [KeyboardLayoutKeystroke],
        intervalSeconds: TimeInterval,
        beforeEachKeystroke: () -> KeystrokePreconditionStatus
    ) -> KeystrokeTypingOutcome {
        switch beforeEachKeystroke() {
        case .allowed:
            break
        case .notLocked:
            return .abortedNotLocked
        case .missingPermission:
            return .abortedMissingPermission
        }
        invocations.append(keystrokes)
        onType?()
        return shouldSucceed ? .completed : .eventCreationFailed
    }
}

private final class StubUnlockClock: UnlockClockProviding {
    private let lock = NSLock()
    private var currentTime: TimeInterval
    var sleptDurations: [TimeInterval] = []
    var onSleep: ((TimeInterval) -> Void)?

    init(startTime: TimeInterval = 100.0) {
        self.currentTime = startTime
    }

    func now() -> TimeInterval {
        lock.lock()
        defer { lock.unlock() }
        return currentTime
    }

    func sleep(seconds: TimeInterval) {
        lock.lock()
        currentTime += seconds
        sleptDurations.append(seconds)
        lock.unlock()
        onSleep?(seconds)
    }

    func advance(by seconds: TimeInterval) {
        lock.lock()
        currentTime += seconds
        lock.unlock()
    }
}

final class MacUnlockManagerTests: XCTestCase {
    private func makeSealedRequest(
        password: String,
        masterSecret: Data,
        serverNonce: Data,
        clientNonce: Data
    ) throws -> UnlockMacRequestPayload {
        let sealed = try PairingCrypto.encryptUnlockPassword(
            password,
            masterSecret: masterSecret,
            serverNonce: serverNonce,
            clientNonce: clientNonce
        )
        return UnlockMacRequestPayload(sealedBoxData: sealed)
    }

    func testASCIIKeyboardLayoutReverseMapperCoversUpperLowerDigitsAndCommonSymbols() {
        let mapper = ASCIIKeyboardLayoutReverseMapper()
        let table = mapper.buildCurrentReverseLookupTable()
        XCTAssertNotNil(table, "当前系统应存在 ASCII 键盘布局")
        guard let table else { return }

        let lowercase = "abcdefghijklmnopqrstuvwxyz"
        let uppercase = "ABCDEFGHIJKLMNOPQRSTUVWXYZ"
        let digits = "0123456789"
        let commonSymbols = "!@#$%^&*()-_=+[]{}|;:'\",.<>/?~`\\ "

        for ch in lowercase {
            let scalar = ch.unicodeScalars.first!
            let stroke = table[scalar]
            XCTAssertNotNil(stroke, "缺少小写字母反查：\(ch)")
            XCTAssertFalse(stroke?.flags.contains(.maskShift) ?? true, "小写字母不应携带 Shift：\(ch)")
        }

        for ch in uppercase {
            let scalar = ch.unicodeScalars.first!
            let stroke = table[scalar]
            XCTAssertNotNil(stroke, "缺少大写字母反查：\(ch)")
            XCTAssertTrue(stroke?.flags.contains(.maskShift) ?? false, "大写字母应携带 Shift：\(ch)")
        }

        for ch in digits {
            let scalar = ch.unicodeScalars.first!
            XCTAssertNotNil(table[scalar], "缺少数字反查：\(ch)")
        }

        for ch in commonSymbols {
            let scalar = ch.unicodeScalars.first!
            XCTAssertNotNil(table[scalar], "缺少常见符号反查：\(ch)")
        }

        let sample = "Az09!@#$_+-=/? "
        let mapped = mapper.keystrokes(forUTF8Bytes: Array(sample.utf8))
        XCTAssertEqual(mapped?.count, sample.count)

        // Untypable characters (Chinese, emoji, newline) must fail cleanly without partial mapping
        XCTAssertNil(mapper.keystrokes(forUTF8Bytes: Array("abc密码".utf8)))
        XCTAssertNil(mapper.keystrokes(forUTF8Bytes: Array("pass🔒".utf8)))
        XCTAssertNil(mapper.keystrokes(forUTF8Bytes: Array("line1\nline2".utf8)))
    }

    func testUnlockRejectedWhenNotLockedAndTyperNeverInvoked() throws {
        let secret = try PairingCrypto.generateRandomBytes(count: 32)
        let sNonce = try PairingCrypto.generateRandomBytes(count: 32)
        let cNonce = try PairingCrypto.generateRandomBytes(count: 32)
        let request = try makeSealedRequest(
            password: "MyPassword!23",
            masterSecret: secret,
            serverNonce: sNonce,
            clientNonce: cNonce
        )

        // Case 1: Already unlocked on entry -> reject immediately, never wake, never type
        let unlockedStatus = StubMacStatusProvider(isLocked: false, isAccessibilityTrusted: true, hasPostEventAccess: true)
        let waker1 = StubDisplayWaker()
        let typer1 = StubKeystrokeTyper()
        let clock1 = StubUnlockClock()
        let manager1 = MacUnlockManager(
            statusProvider: unlockedStatus,
            displayWaker: waker1,
            keyboardMapper: ASCIIKeyboardLayoutReverseMapper(),
            keystrokeTyper: typer1,
            clock: clock1
        )

        let resp1 = manager1.handleUnlockRequest(
            request,
            masterSecret: secret,
            serverNonce: sNonce,
            clientNonce: cNonce
        )
        XCTAssertEqual(resp1.status, .notLocked)
        XCTAssertEqual(resp1.message, "Mac 当前未锁屏")
        XCTAssertEqual(waker1.wakeCount, 0)
        XCTAssertTrue(typer1.invocations.isEmpty, "未锁屏时绝不能调用键入")

        // Case 2: Locked initially, but unlocked physically during the 1s display-wake wait -> second check must abort before typing
        let raceStatus = StubMacStatusProvider(isLocked: true, isAccessibilityTrusted: true, hasPostEventAccess: true)
        let waker2 = StubDisplayWaker()
        waker2.onWake = {
            raceStatus.setLocked(false)
        }
        let typer2 = StubKeystrokeTyper()
        let clock2 = StubUnlockClock()
        let manager2 = MacUnlockManager(
            statusProvider: raceStatus,
            displayWaker: waker2,
            keyboardMapper: ASCIIKeyboardLayoutReverseMapper(),
            keystrokeTyper: typer2,
            clock: clock2
        )

        let resp2 = manager2.handleUnlockRequest(
            request,
            masterSecret: secret,
            serverNonce: sNonce,
            clientNonce: cNonce
        )
        XCTAssertEqual(resp2.status, .notLocked)
        XCTAssertEqual(resp2.message, "Mac 当前未锁屏")
        XCTAssertEqual(waker2.wakeCount, 1)
        XCTAssertTrue(typer2.invocations.isEmpty, "唤醒后若已解锁，开始键入前复查必须拦截且绝不键入")
    }

    func testUnlockPermissionUntypableCooldownBusyAndPollOutcomes() throws {
        let secret = try PairingCrypto.generateRandomBytes(count: 32)
        let sNonce = try PairingCrypto.generateRandomBytes(count: 32)
        let cNonce = try PairingCrypto.generateRandomBytes(count: 32)
        let validReq = try makeSealedRequest(
            password: "Unlock#2026",
            masterSecret: secret,
            serverNonce: sNonce,
            clientNonce: cNonce
        )

        // 1. Missing AX or PostEvent permission -> rejected without typing
        let noAXStatus = StubMacStatusProvider(isLocked: true, isAccessibilityTrusted: false, hasPostEventAccess: true)
        let typerNoAX = StubKeystrokeTyper()
        let managerNoAX = MacUnlockManager(
            statusProvider: noAXStatus,
            displayWaker: StubDisplayWaker(),
            keyboardMapper: ASCIIKeyboardLayoutReverseMapper(),
            keystrokeTyper: typerNoAX,
            clock: StubUnlockClock()
        )
        XCTAssertEqual(
            managerNoAX.handleUnlockRequest(validReq, masterSecret: secret, serverNonce: sNonce, clientNonce: cNonce).status,
            .missingPermission
        )
        XCTAssertTrue(typerNoAX.invocations.isEmpty)

        let noPostStatus = StubMacStatusProvider(isLocked: true, isAccessibilityTrusted: true, hasPostEventAccess: false)
        let typerNoPost = StubKeystrokeTyper()
        let managerNoPost = MacUnlockManager(
            statusProvider: noPostStatus,
            displayWaker: StubDisplayWaker(),
            keyboardMapper: ASCIIKeyboardLayoutReverseMapper(),
            keystrokeTyper: typerNoPost,
            clock: StubUnlockClock()
        )
        XCTAssertEqual(
            managerNoPost.handleUnlockRequest(validReq, masterSecret: secret, serverNonce: sNonce, clientNonce: cNonce).status,
            .missingPermission
        )
        XCTAssertTrue(typerNoPost.invocations.isEmpty)

        // 2. Untypable character -> sends zero keystrokes and returns exact Chinese error
        let untypableReq = try makeSealedRequest(
            password: "abc密码123",
            masterSecret: secret,
            serverNonce: sNonce,
            clientNonce: cNonce
        )
        let lockedStatus = StubMacStatusProvider(isLocked: true)
        let typerUntypable = StubKeystrokeTyper()
        let clock = StubUnlockClock(startTime: 200.0)
        let manager = MacUnlockManager(
            statusProvider: lockedStatus,
            displayWaker: StubDisplayWaker(),
            keyboardMapper: ASCIIKeyboardLayoutReverseMapper(),
            keystrokeTyper: typerUntypable,
            clock: clock
        )
        let untypableResp = manager.handleUnlockRequest(
            untypableReq,
            masterSecret: secret,
            serverNonce: sNonce,
            clientNonce: cNonce
        )
        XCTAssertEqual(untypableResp.status, .untypableCharacter)
        XCTAssertEqual(untypableResp.message, "密码包含无法键入的字符")
        XCTAssertTrue(typerUntypable.invocations.isEmpty)

        // 3. Cooldown (< 3s) rejects immediately; advancing >= 3s allows next request
        clock.advance(by: 1.5)
        let rateLimitedResp = manager.handleUnlockRequest(
            validReq,
            masterSecret: secret,
            serverNonce: sNonce,
            clientNonce: cNonce
        )
        XCTAssertEqual(rateLimitedResp.status, .rateLimited)
        XCTAssertTrue(typerUntypable.invocations.isEmpty)

        // 4. Stays locked after 6s polling -> .stillLocked
        clock.advance(by: 2.0) // total 3.5s since previous accepted request
        let stillLockedResp = manager.handleUnlockRequest(
            validReq,
            masterSecret: secret,
            serverNonce: sNonce,
            clientNonce: cNonce
        )
        XCTAssertEqual(stillLockedResp.status, .stillLocked)
        XCTAssertEqual(typerUntypable.invocations.count, 1)
        XCTAssertEqual(typerUntypable.invocations.first?.count, "Unlock#2026".count)

        // 5. Unlocks after typing -> .succeeded
        typerUntypable.onType = {
            lockedStatus.setLocked(false)
        }
        clock.advance(by: 3.1)
        let succeededResp = manager.handleUnlockRequest(
            validReq,
            masterSecret: secret,
            serverNonce: sNonce,
            clientNonce: cNonce
        )
        XCTAssertEqual(succeededResp.status, .succeeded)
        XCTAssertEqual(typerUntypable.invocations.count, 2)

        // 6. Single in-flight guard -> concurrent second request immediately returns .busy
        let enteredWake = XCTestExpectation(description: "first unlock entered display wake")
        let releaseWake = DispatchSemaphore(value: 0)
        let blockingWaker = StubDisplayWaker()
        blockingWaker.onWake = {
            enteredWake.fulfill()
            _ = releaseWake.wait(timeout: .now() + 5.0)
        }
        let concurrentStatus = StubMacStatusProvider(isLocked: true)
        let concurrentTyper = StubKeystrokeTyper()
        concurrentTyper.onType = { concurrentStatus.setLocked(false) }
        let concurrentManager = MacUnlockManager(
            statusProvider: concurrentStatus,
            displayWaker: blockingWaker,
            keyboardMapper: ASCIIKeyboardLayoutReverseMapper(),
            keystrokeTyper: concurrentTyper,
            clock: StubUnlockClock(startTime: 500.0)
        )

        var firstResponse: UnlockMacResponsePayload?
        let doneFirst = XCTestExpectation(description: "first unlock finishes")
        DispatchQueue.global().async {
            firstResponse = concurrentManager.handleUnlockRequest(
                validReq,
                masterSecret: secret,
                serverNonce: sNonce,
                clientNonce: cNonce
            )
            doneFirst.fulfill()
        }

        wait(for: [enteredWake], timeout: 2.0)
        let busyResp = concurrentManager.handleUnlockRequest(
            validReq,
            masterSecret: secret,
            serverNonce: sNonce,
            clientNonce: cNonce
        )
        XCTAssertEqual(busyResp.status, .busy)
        releaseWake.signal()
        wait(for: [doneFirst], timeout: 3.0)
        XCTAssertEqual(firstResponse?.status, .succeeded)
        XCTAssertEqual(concurrentTyper.invocations.count, 1)
    }

    func testMacStatusMonitorNotificationsAndPollingFallback() {
        let provider = StubMacStatusProvider(
            isLocked: false,
            isAccessibilityTrusted: false,
            hasPostEventAccess: false
        )
        let monitor = MacStatusMonitor(
            statusProvider: provider,
            lockPollIntervalSeconds: 60.0,
            permissionPollEveryTicks: 2
        )
        var emitted: [MacStatusPayload] = []
        monitor.onStatusChanged = { status in
            emitted.append(status)
        }

        let initial = monitor.refreshNow()
        XCTAssertEqual(
            initial,
            MacStatusPayload(isScreenLocked: false, isAccessibilityTrusted: false, hasPostEventAccess: false)
        )
        XCTAssertTrue(emitted.isEmpty)

        monitor.startMonitoring()
        defer { monitor.stopMonitoring() }

        // Distributed notification updates lock state immediately
        monitor.handleScreenLockNotification(isLocked: true)
        XCTAssertEqual(emitted.count, 1)
        XCTAssertEqual(emitted.last?.isScreenLocked, true)

        // Duplicate notification should not emit redundant event
        monitor.handleScreenLockNotification(isLocked: true)
        XCTAssertEqual(emitted.count, 1)

        // Tick 1 polls lock state only (fallback), not permissions yet
        provider.isLocked = false
        provider.isAccessibilityTrusted = true
        provider.hasPostEventAccess = true
        monitor.handlePollTick()
        XCTAssertEqual(emitted.count, 2)
        XCTAssertEqual(
            emitted.last,
            MacStatusPayload(isScreenLocked: false, isAccessibilityTrusted: false, hasPostEventAccess: false)
        )

        // Tick 2 (~2s) polls permissions too -> auto-notifies granted permissions so iOS banner auto-dismisses
        monitor.handlePollTick()
        XCTAssertEqual(emitted.count, 3)
        XCTAssertEqual(
            emitted.last,
            MacStatusPayload(isScreenLocked: false, isAccessibilityTrusted: true, hasPostEventAccess: true)
        )
    }

    func testUnlockAbortsImmediatelyMidTypingAndBeforeReturnWhenUnlockedPhysically() throws {
        let secret = try PairingCrypto.generateRandomBytes(count: 32)
        let sNonce = try PairingCrypto.generateRandomBytes(count: 32)
        let cNonce = try PairingCrypto.generateRandomBytes(count: 32)
        let samplePassword = "Ab12!@"
        let request = try makeSealedRequest(
            password: samplePassword,
            masterSecret: secret,
            serverNonce: sNonce,
            clientNonce: cNonce
        )

        // Case 1: Touch ID unlocks Mac right before keystroke #3 (index 2) -> only first 2 keys sent, NO remaining keys and NO Return
        let status1 = StubMacStatusProvider(isLocked: true, isAccessibilityTrusted: true, hasPostEventAccess: true)
        let clock1 = StubUnlockClock(startTime: 100.0)
        var posted1: [CGKeyCode] = []
        let typer1 = HIDLockScreenKeystrokeTyper(clock: clock1) { keyCode, _ in
            posted1.append(keyCode)
            if posted1.count == 2 {
                // Simulate physical Touch ID unlock immediately after the 2nd character is sent
                status1.setLocked(false)
            }
            return true
        }
        let manager1 = MacUnlockManager(
            statusProvider: status1,
            displayWaker: StubDisplayWaker(),
            keyboardMapper: ASCIIKeyboardLayoutReverseMapper(),
            keystrokeTyper: typer1,
            clock: clock1
        )
        let resp1 = manager1.handleUnlockRequest(
            request,
            masterSecret: secret,
            serverNonce: sNonce,
            clientNonce: cNonce
        )
        XCTAssertEqual(resp1.status, .notLocked)
        XCTAssertEqual(resp1.message, "Mac 当前未锁屏")
        XCTAssertEqual(posted1.count, 2, "第 3 个按键前已解锁时，后续字符和回车都不得再发送")
        XCTAssertFalse(posted1.contains(HIDLockScreenKeystrokeTyper.returnKeyCode), "中止后绝不能发送回车键")

        // Case 2: Unlocks right before the final Return key -> all 6 password keys sent, Return is NOT sent
        let status2 = StubMacStatusProvider(isLocked: true, isAccessibilityTrusted: true, hasPostEventAccess: true)
        let clock2 = StubUnlockClock(startTime: 200.0)
        var posted2: [CGKeyCode] = []
        let typer2 = HIDLockScreenKeystrokeTyper(clock: clock2) { keyCode, _ in
            posted2.append(keyCode)
            if posted2.count == samplePassword.count {
                status2.setLocked(false)
            }
            return true
        }
        let manager2 = MacUnlockManager(
            statusProvider: status2,
            displayWaker: StubDisplayWaker(),
            keyboardMapper: ASCIIKeyboardLayoutReverseMapper(),
            keystrokeTyper: typer2,
            clock: clock2
        )
        let resp2 = manager2.handleUnlockRequest(
            request,
            masterSecret: secret,
            serverNonce: sNonce,
            clientNonce: cNonce
        )
        XCTAssertEqual(resp2.status, .notLocked)
        XCTAssertEqual(resp2.message, "Mac 当前未锁屏")
        XCTAssertEqual(posted2.count, samplePassword.count)
        XCTAssertFalse(posted2.contains(HIDLockScreenKeystrokeTyper.returnKeyCode), "回车前已解锁时绝不能发送回车键")

        // Case 3: Permission revoked mid-typing after 1st character -> immediately aborts with .missingPermission
        let status3 = StubMacStatusProvider(isLocked: true, isAccessibilityTrusted: true, hasPostEventAccess: true)
        let clock3 = StubUnlockClock(startTime: 300.0)
        var posted3: [CGKeyCode] = []
        let typer3 = HIDLockScreenKeystrokeTyper(clock: clock3) { keyCode, _ in
            posted3.append(keyCode)
            if posted3.count == 1 {
                status3.isAccessibilityTrusted = false
            }
            return true
        }
        let manager3 = MacUnlockManager(
            statusProvider: status3,
            displayWaker: StubDisplayWaker(),
            keyboardMapper: ASCIIKeyboardLayoutReverseMapper(),
            keystrokeTyper: typer3,
            clock: clock3
        )
        let resp3 = manager3.handleUnlockRequest(
            request,
            masterSecret: secret,
            serverNonce: sNonce,
            clientNonce: cNonce
        )
        XCTAssertEqual(resp3.status, .missingPermission)
        XCTAssertEqual(posted3.count, 1)
        XCTAssertFalse(posted3.contains(HIDLockScreenKeystrokeTyper.returnKeyCode))
    }

    func testHIDLockScreenKeystrokeTyperUsesPrivateStateAndBalancesModifierFlags() {
        XCTAssertEqual(HIDLockScreenKeystrokeTyper.eventSourceStateID, .privateState)

        let modifierMask: CGEventFlags = [
            .maskCommand,
            .maskShift,
            .maskAlternate,
            .maskControl,
            .maskNumericPad,
            .maskSecondaryFn
        ]
        var captured: [CGEvent] = []
        let typer = HIDLockScreenKeystrokeTyper(
            clock: StubUnlockClock(startTime: 400.0),
            eventPoster: { event in
                captured.append(event)
            }
        )

        let outcome = typer.typeKeystrokesAndReturn(
            [
                KeyboardLayoutKeystroke(keyCode: 0, flags: .maskShift), // e.g. 'A'
                KeyboardLayoutKeystroke(keyCode: 1, flags: [])          // e.g. 's'
            ],
            intervalSeconds: 0.0,
            beforeEachKeystroke: { .allowed }
        )

        XCTAssertEqual(outcome, .completed)
        // 'A' (4 events: Shift down, keyDown, keyUp, Shift up) + 's' (2 events) + Return (2 events) = 8 events
        XCTAssertEqual(captured.count, 8)
        XCTAssertEqual(captured[0].type, .flagsChanged)
        XCTAssertEqual(captured[0].getIntegerValueField(.keyboardEventKeycode), 56)
        XCTAssertEqual(captured[0].flags.intersection(modifierMask), [.maskShift])
        XCTAssertEqual(captured[1].type, .keyDown)
        XCTAssertEqual(captured[1].getIntegerValueField(.keyboardEventKeycode), 0)
        XCTAssertEqual(captured[1].flags.intersection(modifierMask), [.maskShift])
        XCTAssertEqual(captured[2].type, .keyUp)
        XCTAssertEqual(captured[2].getIntegerValueField(.keyboardEventKeycode), 0)
        XCTAssertEqual(captured[2].flags.intersection(modifierMask), [.maskShift])
        XCTAssertEqual(captured[3].type, .flagsChanged)
        XCTAssertEqual(captured[3].getIntegerValueField(.keyboardEventKeycode), 56)
        XCTAssertTrue(captured[3].flags.intersection(modifierMask).isEmpty)

        // Following unshifted key and Return carry empty modifier flags
        for event in captured[4...] {
            XCTAssertTrue(event.flags.intersection(modifierMask).isEmpty)
        }
        XCTAssertEqual(captured[6].getIntegerValueField(.keyboardEventKeycode), Int64(HIDLockScreenKeystrokeTyper.returnKeyCode))
        XCTAssertEqual(captured[7].getIntegerValueField(.keyboardEventKeycode), Int64(HIDLockScreenKeystrokeTyper.returnKeyCode))
    }
}
