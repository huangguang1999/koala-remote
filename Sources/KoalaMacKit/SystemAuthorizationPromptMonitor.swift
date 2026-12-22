import CoreGraphics
import Foundation
import KoalaShared

/// What detection reads about one on-screen window: its owner, layer, opacity and bounds. Never the window
/// title (`kCGWindowName`): reading it needs Screen Recording, and for a prompt it could name what is being
/// authorized. Owner, layer and bounds are readable without any permission.
struct OnScreenWindowSample: Equatable, Sendable {
    var ownerName: String
    var layer: Int
    var alpha: Double
    /// Quartz global points, origin at the top-left corner of the main display.
    var bounds: CGRect
}

/// One active display as detection sees it.
struct ActiveDisplaySample: Equatable, Sendable {
    var displayIdentifier: CGDirectDisplayID
    /// Quartz global points, origin at the top-left corner of the main display.
    var bounds: CGRect
    var isMain: Bool
    /// A virtual display Koala created (`VirtualDisplayManager.koalaVirtualDisplayVendorID`). The phone selects
    /// it as `DisplaySourceTarget.virtualDisplay`, not by its display identifier.
    var isKoalaVirtualDisplay: Bool
}

/// Finds a macOS authorization prompt in a window list and the display it is on.
enum SystemAuthorizationPromptDetector {
    /// Owners whose windows are macOS authorization prompts. `SecurityAgent` draws the password dialog
    /// "… wants to make changes. Enter your password to allow this."; on macOS 27.0 its window was sampled as
    /// owner `SecurityAgent`, layer 1000, about 260×375 pt, on the main display. Add another owner only after
    /// seeing its window in a real window list. Do not open system prompts to find out.
    static let promptOwnerNames: Set<String> = ["SecurityAgent"]

    /// Windows of a prompt owner smaller than this on either side are helper or transitional windows, not
    /// the dialog the user types into.
    static let minimumPromptSidePoints: CGFloat = 40

    static func isPromptWindow(_ window: OnScreenWindowSample) -> Bool {
        promptOwnerNames.contains(window.ownerName) &&
            window.alpha > 0 &&
            window.bounds.width >= minimumPromptSidePoints &&
            window.bounds.height >= minimumPromptSidePoints
    }

    /// The first prompt window in `windows` (the window list is ordered front to back) on a display in
    /// `displays`, or `.closed`.
    static func detect(
        windows: [OnScreenWindowSample],
        displays: [ActiveDisplaySample]
    ) -> SystemAuthorizationPromptPayload {
        for window in windows where isPromptWindow(window) {
            guard let display = display(showing: window.bounds, in: displays) else { continue }
            let displayRect = CGRect(origin: .zero, size: display.bounds.size)
            let frame = window.bounds
                .offsetBy(dx: -display.bounds.minX, dy: -display.bounds.minY)
                .intersection(displayRect)
            guard !frame.isNull, frame.width > 0, frame.height > 0 else { continue }
            return .present(
                on: display.isKoalaVirtualDisplay
                    ? .virtualDisplay
                    : .physicalDisplay(displayIdentifier: display.displayIdentifier),
                isOnMainDisplay: display.isMain,
                frameInDisplay: frame
            )
        }
        return .closed
    }

    /// The display that contains the window's center; otherwise the one with the largest overlap. Ties go to
    /// the main display, then to the order of `displays`.
    static func display(showing bounds: CGRect, in displays: [ActiveDisplaySample]) -> ActiveDisplaySample? {
        let ordered = displays.filter(\.isMain) + displays.filter { !$0.isMain }
        let center = CGPoint(x: bounds.midX, y: bounds.midY)
        if let containing = ordered.first(where: { $0.bounds.contains(center) }) {
            return containing
        }
        var best: (display: ActiveDisplaySample, area: CGFloat)?
        for display in ordered {
            let overlap = display.bounds.intersection(bounds)
            guard !overlap.isNull else { continue }
            let area = overlap.width * overlap.height
            if area > 0, area > (best?.area ?? 0) {
                best = (display, area)
            }
        }
        return best?.display
    }

    /// Whether two results differ in what the phone acts on: present or not, and which display. A prompt
    /// that only moves within its display is not reported again.
    static func isReportableChange(
        from previous: SystemAuthorizationPromptPayload,
        to current: SystemAuthorizationPromptPayload
    ) -> Bool {
        guard previous.isPresent == current.isPresent else { return true }
        guard current.isPresent else { return false }
        return previous.displaySource != current.displaySource ||
            previous.isOnMainDisplay != current.isOnMainDisplay
    }
}

/// Polls the window list while a session with a phone on protocol 10 or later runs, and reports an
/// authorization prompt that appears, moves to another display or closes. It reports a change once: a prompt
/// that stays where it is is not sent again on the next poll.
///
/// The work per poll is one `CGWindowListCopyWindowInfo` and one `CGGetActiveDisplayList`, about once a
/// second; nothing runs while no session is active. State is guarded by `lock`; polls run on `queue`.
final class SystemAuthorizationPromptMonitor {
    static let defaultPollIntervalSeconds: TimeInterval = 1.0

    /// Schedules `handler` to run every `interval` on `queue`; returns a function that cancels it.
    typealias RepeatingScheduler = (TimeInterval, DispatchQueue, @escaping () -> Void) -> () -> Void

    var onChange: ((SystemAuthorizationPromptPayload) -> Void)?

    private let pollIntervalSeconds: TimeInterval
    private let windowSampler: () -> [OnScreenWindowSample]
    private let displaySampler: () -> [ActiveDisplaySample]
    private let logSink: (String) -> Void
    private let scheduler: RepeatingScheduler
    private let queue = DispatchQueue(label: KoalaIdentifiers.queueLabel("system-authorization-prompt"), qos: .utility)
    private let lock = NSLock()
    private var cancelPolling: (() -> Void)?
    private var ownerSessionIdentifier: UUID?
    private var generation: UInt64 = 0
    private var lastReported = SystemAuthorizationPromptPayload.closed

    init(
        pollIntervalSeconds: TimeInterval = SystemAuthorizationPromptMonitor.defaultPollIntervalSeconds,
        windowSampler: @escaping () -> [OnScreenWindowSample] = SystemAuthorizationPromptMonitor.sampleOnScreenWindows,
        displaySampler: @escaping () -> [ActiveDisplaySample] = SystemAuthorizationPromptMonitor.sampleActiveDisplays,
        logSink: @escaping (String) -> Void = SystemAuthorizationPromptMonitor.defaultLogSink,
        scheduler: RepeatingScheduler? = nil
    ) {
        self.pollIntervalSeconds = max(0.1, pollIntervalSeconds)
        self.windowSampler = windowSampler
        self.displaySampler = displaySampler
        self.logSink = logSink
        self.scheduler = scheduler ?? SystemAuthorizationPromptMonitor.dispatchTimerScheduler
    }

    deinit {
        cancelPolling?()
    }

    static let defaultLogSink: (String) -> Void = { line in
        print(line)
        fflush(stdout)
    }

    var isRunning: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelPolling != nil
    }

    /// Starts polling for the session `sessionIdentifier`, replacing any earlier session. The first poll runs
    /// at once, so a prompt that is already on screen reaches the new phone.
    func start(for sessionIdentifier: UUID) {
        lock.lock()
        let previousCancel = cancelPolling
        generation &+= 1
        let startedGeneration = generation
        ownerSessionIdentifier = sessionIdentifier
        lastReported = .closed
        cancelPolling = scheduler(pollIntervalSeconds, queue) { [weak self] in
            self?.poll(generation: startedGeneration)
        }
        lock.unlock()
        previousCancel?()
        queue.async { [weak self] in
            self?.poll(generation: startedGeneration)
        }
    }

    /// Stops polling. With a session identifier it stops only when that session started it, so the late
    /// teardown of a replaced session does not stop the monitor of the session that replaced it.
    func stop(for sessionIdentifier: UUID? = nil) {
        lock.lock()
        if let sessionIdentifier, sessionIdentifier != ownerSessionIdentifier {
            lock.unlock()
            return
        }
        let cancel = cancelPolling
        cancelPolling = nil
        ownerSessionIdentifier = nil
        generation &+= 1
        lastReported = .closed
        lock.unlock()
        cancel?()
    }

    /// Runs one poll now on the caller's thread, as the timer would. For tests.
    internal func pollNowForTesting() {
        lock.lock()
        let current = generation
        let isActive = cancelPolling != nil
        lock.unlock()
        guard isActive else { return }
        poll(generation: current)
    }

    /// Waits until polls already queued have run. For tests.
    internal func drainQueueForTesting() {
        queue.sync {}
    }

    private func poll(generation pollGeneration: UInt64) {
        let detected = SystemAuthorizationPromptDetector.detect(
            windows: windowSampler(),
            displays: displaySampler()
        )
        lock.lock()
        guard pollGeneration == generation, cancelPolling != nil else {
            lock.unlock()
            return
        }
        let isChange = SystemAuthorizationPromptDetector.isReportableChange(from: lastReported, to: detected)
        if isChange {
            lastReported = detected
        }
        let handler = onChange
        lock.unlock()
        guard isChange else { return }
        logSink(Self.logLine(for: detected))
        handler?(detected)
    }

    /// The log line for a reported change: where the prompt is, never what it says.
    static func logLine(for payload: SystemAuthorizationPromptPayload) -> String {
        guard payload.isPresent else {
            return "[Security] 系统授权框已关闭"
        }
        let place: String
        switch payload.displaySource {
        case .virtualDisplay:
            place = "手机比例虚拟屏"
        case .physicalDisplay(let displayIdentifier):
            place = "显示器 \(String(displayIdentifier))" + (payload.isOnMainDisplay ? "（主屏）" : "")
        }
        return "[Security] 检测到系统授权框，在\(place)"
    }

    static func sampleOnScreenWindows() -> [OnScreenWindowSample] {
        guard let windows = CGWindowListCopyWindowInfo(
            [.optionOnScreenOnly, .excludeDesktopElements],
            kCGNullWindowID
        ) as? [[String: Any]] else {
            return []
        }
        return windows.compactMap { info in
            guard let ownerName = info[kCGWindowOwnerName as String] as? String,
                  let boundsDictionary = info[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: boundsDictionary) else {
                return nil
            }
            return OnScreenWindowSample(
                ownerName: ownerName,
                layer: info[kCGWindowLayer as String] as? Int ?? 0,
                alpha: info[kCGWindowAlpha as String] as? Double ?? 1,
                bounds: bounds
            )
        }
    }

    static func sampleActiveDisplays() -> [ActiveDisplaySample] {
        var displayCount: UInt32 = 0
        guard CGGetActiveDisplayList(0, nil, &displayCount) == .success, displayCount > 0 else { return [] }
        var identifiers = [CGDirectDisplayID](repeating: kCGNullDirectDisplay, count: Int(displayCount))
        guard CGGetActiveDisplayList(displayCount, &identifiers, &displayCount) == .success else { return [] }
        let mainDisplayIdentifier = CGMainDisplayID()
        return identifiers.prefix(Int(displayCount)).map { identifier in
            ActiveDisplaySample(
                displayIdentifier: identifier,
                bounds: CGDisplayBounds(identifier),
                isMain: identifier == mainDisplayIdentifier,
                isKoalaVirtualDisplay: CGDisplayVendorNumber(identifier) == VirtualDisplayManager.koalaVirtualDisplayVendorID
            )
        }
    }

    private static let dispatchTimerScheduler: RepeatingScheduler = { interval, queue, handler in
        let timer = DispatchSource.makeTimerSource(queue: queue)
        let milliseconds = max(100, Int((interval * 1000).rounded()))
        timer.schedule(
            deadline: .now() + .milliseconds(milliseconds),
            repeating: .milliseconds(milliseconds),
            leeway: .milliseconds(milliseconds / 4)
        )
        timer.setEventHandler(handler: handler)
        timer.resume()
        return { timer.cancel() }
    }
}
