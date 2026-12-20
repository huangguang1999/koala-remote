import Foundation
import AppKit
import IOKit.pwr_mgt
import KoalaShared

public final class PowerAssertionManager {
    private let lock = NSLock()
    private var assertionID: IOPMAssertionID = IOPMAssertionID(0)
    private var latencyCriticalActivity: NSObjectProtocol?
    private var isHeld = false

    public init() {}

    deinit {
        releaseAssertion()
    }

    public func acquireAssertion(reason: String = "Koala Active Remote Display Session") {
        lock.lock()
        defer { lock.unlock() }
        guard !isHeld else { return }

        // Prevent App Nap & 250ms background RunLoop/WindowServer timer coalescing while streaming virtual display
        latencyCriticalActivity = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiated, .latencyCritical],
            reason: reason
        )

        var createdID = IOPMAssertionID(0)
        let result = IOPMAssertionCreateWithName(
            kIOPMAssertionTypePreventUserIdleDisplaySleep as CFString,
            IOPMAssertionLevel(kIOPMAssertionLevelOn),
            reason as CFString,
            &createdID
        )
        if result == kIOReturnSuccess {
            assertionID = createdID
        }
        isHeld = true
    }

    public func releaseAssertion() {
        lock.lock()
        defer { lock.unlock() }
        guard isHeld else { return }
        if assertionID != IOPMAssertionID(0) {
            IOPMAssertionRelease(assertionID)
            assertionID = IOPMAssertionID(0)
        }
        if let activity = latencyCriticalActivity {
            ProcessInfo.processInfo.endActivity(activity)
            latencyCriticalActivity = nil
        }
        isHeld = false
    }

    public var hasActiveAssertion: Bool {
        lock.lock()
        defer { lock.unlock() }
        return isHeld
    }
}

public final class ClipboardSyncManager {
    private let pasteboard: NSPasteboard
    private let writeTextHandler: (NSPasteboard, String) -> Bool
    private let nowProvider: () -> UInt64
    private let pasteProcessingBudgetNanoseconds: UInt64
    private var pollTimer: DispatchSourceTimer?
    private let queue = DispatchQueue(label: KoalaIdentifiers.queueLabel("clipboard"))
    private var lastObservedSystemChangeCount: Int
    private var lastAppliedRemoteText: String?
    private var outboundSequence: UInt64 = 0

    public var onLocalClipboardChanged: ((ClipboardTextPayload) -> Void)?

    public init(
        pasteboard: NSPasteboard = .general,
        writeTextHandler: ((NSPasteboard, String) -> Bool)? = nil,
        nowProvider: @escaping () -> UInt64 = { DispatchTime.now().uptimeNanoseconds },
        pasteProcessingBudgetSeconds: TimeInterval = 1.0
    ) {
        self.pasteboard = pasteboard
        self.writeTextHandler = writeTextHandler ?? { pasteboard, text in
            pasteboard.clearContents()
            return pasteboard.setString(text, forType: .string)
        }
        self.nowProvider = nowProvider
        self.pasteProcessingBudgetNanoseconds = UInt64(max(0.01, pasteProcessingBudgetSeconds) * 1_000_000_000)
        self.lastObservedSystemChangeCount = pasteboard.changeCount
    }

    deinit {
        stopMonitoring()
    }

    public func startMonitoring() {
        stopMonitoring()
        lastObservedSystemChangeCount = pasteboard.changeCount
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + .milliseconds(400), repeating: .milliseconds(400))
        timer.setEventHandler { [weak self] in
            self?.checkLocalPasteboard()
        }
        pollTimer = timer
        timer.resume()
    }

    public func stopMonitoring() {
        pollTimer?.cancel()
        pollTimer = nil
    }

    private func checkLocalPasteboard() {
        let currentCount = pasteboard.changeCount
        guard currentCount != lastObservedSystemChangeCount else { return }
        lastObservedSystemChangeCount = currentCount

        guard let text = pasteboard.string(forType: .string), !text.isEmpty else { return }
        guard text.utf8.count <= ProtocolConstants.maximumClipboardTextByteCount else {
            print("[Clipboard] Mac 剪贴板文字超过 2 MB，未发送")
            return
        }
        if text == lastAppliedRemoteText {
            return
        }
        outboundSequence += 1
        onLocalClipboardChanged?(ClipboardTextPayload(text: text, changeCount: outboundSequence))
    }

    public func applyRemoteClipboard(_ payload: ClipboardTextPayload) {
        queue.async { [weak self] in
            guard let self = self,
                  payload.text.utf8.count <= ProtocolConstants.maximumClipboardTextByteCount else { return }
            self.lastAppliedRemoteText = payload.text
            _ = self.writeTextHandler(self.pasteboard, payload.text)
            self.lastObservedSystemChangeCount = self.pasteboard.changeCount
        }
    }

    /// 在同一个串行队列内完成写入、读回核对和 ⌘V，避免输入注入越过剪贴板写入。
    public func pasteRemoteClipboard(
        _ payload: ClipboardPasteRequestPayload,
        preflight: (() -> ProtocolReason?)? = nil,
        injectPasteCommand: @escaping () -> Bool,
        completion: @escaping (ClipboardPasteResultPayload) -> Void
    ) {
        let receivedAtUptimeNs = nowProvider()
        queue.async { [weak self] in
            guard let self = self else { return }
            func fail(_ reason: ProtocolReason) {
                completion(ClipboardPasteResultPayload(
                    sequenceNumber: payload.sequenceNumber,
                    succeeded: false,
                    reason: reason
                ))
            }
            func isWithinProcessingBudget() -> Bool {
                let now = self.nowProvider()
                let elapsed = now >= receivedAtUptimeNs ? now - receivedAtUptimeNs : 0
                return elapsed <= self.pasteProcessingBudgetNanoseconds
            }
            guard isWithinProcessingBudget() else {
                fail(ProtocolReason(.pasteTimedOut))
                return
            }
            guard payload.text.utf8.count <= ProtocolConstants.maximumClipboardTextByteCount else {
                fail(ProtocolReason(.pasteTextTooLarge))
                return
            }
            if let rejection = preflight?() {
                fail(rejection)
                return
            }
            guard self.writeTextHandler(self.pasteboard, payload.text) else {
                fail(ProtocolReason(.pasteClipboardWriteFailed))
                return
            }
            guard self.pasteboard.string(forType: .string) == payload.text else {
                fail(ProtocolReason(.pasteClipboardCheckFailed))
                return
            }
            self.lastAppliedRemoteText = payload.text
            self.lastObservedSystemChangeCount = self.pasteboard.changeCount
            guard isWithinProcessingBudget() else {
                fail(ProtocolReason(.pasteTimedOut))
                return
            }
            guard injectPasteCommand() else {
                fail(ProtocolReason(.pasteKeystrokeFailed))
                return
            }
            completion(ClipboardPasteResultPayload(
                sequenceNumber: payload.sequenceNumber,
                succeeded: true
            ))
        }
    }
}
