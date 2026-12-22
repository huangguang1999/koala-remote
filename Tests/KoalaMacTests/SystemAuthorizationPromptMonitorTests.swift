import CoreGraphics
import Foundation
import XCTest
import KoalaShared
@testable import KoalaMacKit

/// The Mac finds a macOS authorization prompt in the window list, reports it to a phone on protocol 10 or
/// later only when it appears, moves to another display or closes, and never sends the message to an older
/// phone.
final class SystemAuthorizationPromptMonitorTests: XCTestCase {
    // MARK: - Samples

    /// Displays and the prompt window as sampled on macOS 27.0: the prompt's owner is `SecurityAgent`, its
    /// layer 1000 and its size about 260×375 pt on a 2560×1440 pt main display. Its position, the second
    /// display and the other windows are made up.
    private static let mainDisplay = ActiveDisplaySample(
        displayIdentifier: 1,
        bounds: CGRect(x: 0, y: 0, width: 2560, height: 1440),
        isMain: true,
        isKoalaVirtualDisplay: false
    )
    private static let leftDisplay = ActiveDisplaySample(
        displayIdentifier: 3,
        bounds: CGRect(x: -1920, y: 180, width: 1920, height: 1080),
        isMain: false,
        isKoalaVirtualDisplay: false
    )
    private static let koalaVirtualDisplay = ActiveDisplaySample(
        displayIdentifier: 9,
        bounds: CGRect(x: 2560, y: 0, width: 526, height: 1068),
        isMain: false,
        isKoalaVirtualDisplay: true
    )
    private static let displays = [mainDisplay, leftDisplay, koalaVirtualDisplay]

    private static func prompt(at origin: CGPoint, owner: String = "SecurityAgent") -> OnScreenWindowSample {
        OnScreenWindowSample(
            ownerName: owner,
            layer: 1000,
            alpha: 1,
            bounds: CGRect(origin: origin, size: CGSize(width: 260, height: 375))
        )
    }

    private static let ordinaryWindows = [
        OnScreenWindowSample(ownerName: "SampleMenuBar", layer: 25, alpha: 1, bounds: CGRect(x: 0, y: 0, width: 2560, height: 30)),
        OnScreenWindowSample(ownerName: "SampleEditor", layer: 0, alpha: 1, bounds: CGRect(x: 200, y: 120, width: 1400, height: 900)),
        OnScreenWindowSample(ownerName: "SampleNotes", layer: 0, alpha: 1, bounds: CGRect(x: -1700, y: 400, width: 800, height: 600)),
    ]

    // MARK: - Detection

    func testSampledSecurityAgentPromptIsFoundOnTheMainDisplay() {
        let windows = [Self.prompt(at: CGPoint(x: 1150, y: 532))] + Self.ordinaryWindows
        XCTAssertEqual(
            SystemAuthorizationPromptDetector.detect(windows: windows, displays: Self.displays),
            .present(
                on: .physicalDisplay(displayIdentifier: 1),
                isOnMainDisplay: true,
                frameInDisplay: CGRect(x: 1150, y: 532, width: 260, height: 375)
            )
        )
    }

    func testPromptFrameIsInTheCoordinatesOfTheDisplayThatShowsIt() {
        let onLeft = SystemAuthorizationPromptDetector.detect(
            windows: Self.ordinaryWindows + [Self.prompt(at: CGPoint(x: -1100, y: 500))],
            displays: Self.displays
        )
        XCTAssertEqual(onLeft, .present(
            on: .physicalDisplay(displayIdentifier: 3),
            isOnMainDisplay: false,
            frameInDisplay: CGRect(x: 820, y: 320, width: 260, height: 375)
        ))

        let onVirtual = SystemAuthorizationPromptDetector.detect(
            windows: [Self.prompt(at: CGPoint(x: 2700, y: 300))],
            displays: Self.displays
        )
        XCTAssertEqual(onVirtual, .present(
            on: .virtualDisplay,
            isOnMainDisplay: false,
            frameInDisplay: CGRect(x: 140, y: 300, width: 260, height: 375)
        ), "Koala's own virtual display is the source the phone selects as the virtual display")

        // Straddling two displays: the display that holds the center wins, and the frame is clipped to it.
        let straddling = SystemAuthorizationPromptDetector.detect(
            windows: [Self.prompt(at: CGPoint(x: -100, y: 600))],
            displays: Self.displays
        )
        XCTAssertEqual(straddling, .present(
            on: .physicalDisplay(displayIdentifier: 1),
            isOnMainDisplay: true,
            frameInDisplay: CGRect(x: 0, y: 600, width: 160, height: 375)
        ))
    }

    func testOtherWindowsAreNotPrompts() {
        let notPrompts = Self.ordinaryWindows + [
            Self.prompt(at: CGPoint(x: 1150, y: 532), owner: "SampleSecurityTool"),
            OnScreenWindowSample(ownerName: "SecurityAgent", layer: 1000, alpha: 1, bounds: CGRect(x: 10, y: 10, width: 20, height: 400)),
            OnScreenWindowSample(ownerName: "SecurityAgent", layer: 1000, alpha: 0, bounds: CGRect(x: 1150, y: 532, width: 260, height: 375)),
            Self.prompt(at: CGPoint(x: 9000, y: 9000)),
        ]
        XCTAssertEqual(SystemAuthorizationPromptDetector.detect(windows: notPrompts, displays: Self.displays), .closed)
        XCTAssertEqual(
            SystemAuthorizationPromptDetector.detect(windows: [Self.prompt(at: CGPoint(x: 1150, y: 532))], displays: []),
            .closed,
            "without a display to show it on there is nothing the phone can switch to"
        )
    }

    // MARK: - Monitor

    private final class ManualScheduler {
        private let lock = NSLock()
        private var handlers: [() -> Void] = []
        private var cancelled = 0

        var scheduler: SystemAuthorizationPromptMonitor.RepeatingScheduler {
            { [self] _, _, handler in
                lock.lock()
                handlers.append(handler)
                lock.unlock()
                return { [self] in
                    lock.lock()
                    cancelled += 1
                    lock.unlock()
                }
            }
        }

        var scheduledCount: Int {
            lock.lock()
            defer { lock.unlock() }
            return handlers.count
        }

        var cancelledCount: Int {
            lock.lock()
            defer { lock.unlock() }
            return cancelled
        }
    }

    private final class Recorder {
        private let lock = NSLock()
        private var storedWindows: [OnScreenWindowSample] = []
        private var storedReports: [SystemAuthorizationPromptPayload] = []
        private var storedLines: [String] = []
        private var storedSampleCount = 0

        var windows: [OnScreenWindowSample] {
            get { lock.lock(); defer { lock.unlock() }; return storedWindows }
            set { lock.lock(); storedWindows = newValue; lock.unlock() }
        }
        var reports: [SystemAuthorizationPromptPayload] { lock.lock(); defer { lock.unlock() }; return storedReports }
        var lines: [String] { lock.lock(); defer { lock.unlock() }; return storedLines }
        var sampleCount: Int { lock.lock(); defer { lock.unlock() }; return storedSampleCount }

        func sample() -> [OnScreenWindowSample] {
            lock.lock()
            defer { lock.unlock() }
            storedSampleCount += 1
            return storedWindows
        }
        func report(_ payload: SystemAuthorizationPromptPayload) { lock.lock(); storedReports.append(payload); lock.unlock() }
        func log(_ line: String) { lock.lock(); storedLines.append(line); lock.unlock() }
    }

    private func makeMonitor(_ recorder: Recorder, _ scheduler: ManualScheduler) -> SystemAuthorizationPromptMonitor {
        let monitor = SystemAuthorizationPromptMonitor(
            windowSampler: { recorder.sample() },
            displaySampler: { Self.displays },
            logSink: { recorder.log($0) },
            scheduler: scheduler.scheduler
        )
        monitor.onChange = { recorder.report($0) }
        return monitor
    }

    func testMonitorReportsAppearingMovingAndClosingOnceEach() {
        let recorder = Recorder()
        let scheduler = ManualScheduler()
        let monitor = makeMonitor(recorder, scheduler)
        defer { monitor.stop() }

        monitor.start(for: UUID())
        monitor.drainQueueForTesting()
        XCTAssertEqual(scheduler.scheduledCount, 1)
        monitor.pollNowForTesting()
        XCTAssertTrue(recorder.reports.isEmpty, "no prompt, nothing to report")

        recorder.windows = [Self.prompt(at: CGPoint(x: 1150, y: 532))]
        monitor.pollNowForTesting()
        monitor.pollNowForTesting()
        recorder.windows = [Self.prompt(at: CGPoint(x: 1000, y: 400))]
        monitor.pollNowForTesting()
        XCTAssertEqual(recorder.reports.count, 1, "a prompt that stays on its display is reported once")

        recorder.windows = [Self.prompt(at: CGPoint(x: -1100, y: 500))]
        monitor.pollNowForTesting()
        monitor.pollNowForTesting()
        recorder.windows = []
        monitor.pollNowForTesting()
        monitor.pollNowForTesting()

        XCTAssertEqual(recorder.reports, [
            .present(on: .physicalDisplay(displayIdentifier: 1), isOnMainDisplay: true,
                     frameInDisplay: CGRect(x: 1150, y: 532, width: 260, height: 375)),
            .present(on: .physicalDisplay(displayIdentifier: 3), isOnMainDisplay: false,
                     frameInDisplay: CGRect(x: 820, y: 320, width: 260, height: 375)),
            .closed,
        ])
        XCTAssertEqual(recorder.sampleCount, 9, "the poll at start and eight more")
        XCTAssertEqual(recorder.lines, [
            "[Security] 检测到系统授权框，在显示器 1（主屏）",
            "[Security] 检测到系统授权框，在显示器 3",
            "[Security] 系统授权框已关闭",
        ], "the log says where the prompt is and nothing it shows")
    }

    func testRestartingForAnotherSessionReportsAPromptAlreadyOnScreenAndStopIsPerSession() {
        let recorder = Recorder()
        let scheduler = ManualScheduler()
        let monitor = makeMonitor(recorder, scheduler)
        defer { monitor.stop() }
        recorder.windows = [Self.prompt(at: CGPoint(x: 2700, y: 300))]

        let first = UUID()
        monitor.start(for: first)
        monitor.drainQueueForTesting()
        XCTAssertEqual(recorder.reports.map(\.displaySource), [.virtualDisplay], "the first poll runs at once")

        let second = UUID()
        monitor.start(for: second)
        monitor.drainQueueForTesting()
        XCTAssertEqual(recorder.reports.count, 2, "the phone of the new session learns about the open prompt")
        XCTAssertEqual(scheduler.cancelledCount, 1, "the first session's polling stopped")

        monitor.stop(for: first)
        XCTAssertTrue(monitor.isRunning, "the late teardown of the replaced session leaves the new one running")
        monitor.stop(for: second)
        XCTAssertFalse(monitor.isRunning)
        XCTAssertEqual(scheduler.cancelledCount, 2)

        let samplesWhenStopped = recorder.sampleCount
        monitor.pollNowForTesting()
        XCTAssertEqual(recorder.sampleCount, samplesWhenStopped, "a stopped monitor reads no window list")
    }

    // MARK: - Version gate

    private final class RecordingChannel: MessageTransportChannel {
        let remoteDescription = "system-prompt-test"
        var onMessage: ((ProtocolMessage) -> Void)?
        var onDisconnect: ((Error?) -> Void)?
        private let lock = NSLock()
        private var storedMessages: [ProtocolMessage] = []
        func start() {}
        func send(_ message: ProtocolMessage, completion: ((Error?) -> Void)?) {
            lock.lock()
            storedMessages.append(message)
            lock.unlock()
            completion?(nil)
        }
        func close() {}
        var messages: [ProtocolMessage] {
            lock.lock()
            defer { lock.unlock() }
            return storedMessages
        }
        var prompts: [SystemAuthorizationPromptPayload] {
            messages.compactMap {
                guard case .systemAuthorizationPrompt(let payload) = $0 else { return nil }
                return payload
            }
        }
    }

    func testGatedChannelSendsEachTypeOnlyToPhonesThatCanDecodeIt() {
        let samples: [(ProtocolMessage, UInt16?)] = [
            (.ping(PingPongPayload(sequenceNumber: 1, clientTimestampNanoseconds: 2)), nil),
            (.relayConfiguration(RelayConfigurationPayload(url: "wss://relay.example.com", token: nil)), 2),
            (.sessionEnding(SessionEndingPayload(reason: .serviceStopping)), 3),
            (.audioFrame(AudioFramePayload(
                sequenceNumber: 1, captureTimestampNanoseconds: 2, durationNanoseconds: 3, encodedData: Data([1])
            )), 5),
            (.displaySourceReady(DisplaySourceReadyPayload(changeID: 1)), 7),
            (.systemAuthorizationPrompt(.closed), 10),
        ]
        var peerVersion: UInt16?
        let underlying = RecordingChannel()
        let gated = PeerVersionGatedChannel(underlying) { peerVersion }
        for version: UInt16? in [nil, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10] {
            peerVersion = version
            for (message, minimum) in samples {
                let before = underlying.messages.count
                var completionError: Error?
                var completed = false
                gated.send(message) { error in
                    completed = true
                    completionError = error
                }
                let shouldSend: Bool
                if let minimum {
                    shouldSend = (version ?? 0) >= minimum && version != nil
                } else {
                    shouldSend = true
                }
                XCTAssertTrue(completed, "\(message.messageType) to v\(String(describing: version)) completes")
                if shouldSend {
                    XCTAssertEqual(underlying.messages.count, before + 1, "\(message.messageType) to v\(String(describing: version))")
                    XCTAssertNil(completionError)
                } else {
                    XCTAssertEqual(underlying.messages.count, before, "\(message.messageType) must not reach v\(String(describing: version))")
                    XCTAssertEqual(
                        completionError as? PeerVersionGatedChannel.MessageNotSentToOlderPeer,
                        PeerVersionGatedChannel.MessageNotSentToOlderPeer(messageType: message.messageType, peerProtocolVersion: version)
                    )
                }
            }
        }
    }

    // MARK: - Server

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
        ) throws {}
        func stop() {}
        func requestImmediateKeyframe() {}
        func updateQualityPreset(_ preset: VideoQualityPreset) {}
        func handleClientReceiverStatistics(_ statistics: ReceiverStatisticsPayload) {}
    }

    private final class FakeCatalog: PhysicalDisplayCataloging {
        var onDisplaysChanged: (() -> Void)?
        func startMonitoring() {}
        func stopMonitoring() {}
        func physicalDisplays() throws -> [DisplaySourceSnapshot] { [] }
    }

    private struct ServerFixture {
        let server: MacStreamServer
        let monitor: SystemAuthorizationPromptMonitor
        let recorder: Recorder
        let scheduler: ManualScheduler
    }

    private func makeServer() -> ServerFixture {
        let recorder = Recorder()
        let scheduler = ManualScheduler()
        let monitor = SystemAuthorizationPromptMonitor(
            windowSampler: { recorder.sample() },
            displaySampler: { Self.displays },
            logSink: { recorder.log($0) },
            scheduler: scheduler.scheduler
        )
        let server = MacStreamServer(
            options: MacServerOptions(enableTestWindow: true, enableAudio: false, enableFiles: false),
            systemLifecycleMonitor: FakeLifecycle(),
            terminationSignalSource: FakeSignals(),
            screenCaptureAccessProvider: { true },
            processTerminationHandler: {},
            captureController: FakeCapture(),
            physicalDisplayCatalog: FakeCatalog(),
            systemAuthorizationPromptMonitor: monitor
        )
        server.displayStreamRebuildHookForTesting = { _, _, _ in }
        server.displayConfigurationForTesting = DisplayConfigurationPayload(
            displayIdentifier: 77,
            logicalWidth: 526,
            logicalHeight: 1068,
            pixelWidth: 1052,
            pixelHeight: 2136,
            backingScaleFactor: 2,
            refreshRate: 60,
            orientation: .portrait,
            displaySizeTier: .standard,
            activeCodec: .hevc
        )
        return ServerFixture(server: server, monitor: monitor, recorder: recorder, scheduler: scheduler)
    }

    private func authenticate(_ server: MacStreamServer, version: UInt16) throws -> RecordingChannel {
        let secret = Data(repeating: 0x5A, count: 32)
        let channel = RecordingChannel()
        server.attachTestChannel(channel, masterSecret: secret)
        let hello = HelloPayload(
            protocolVersion: version,
            deviceModel: "FakePhone",
            screenWidthPoints: 440,
            screenHeightPoints: 956,
            screenScale: 3,
            safeAreaInsets: SafeAreaInsetsPayload(top: 0, bottom: 0),
            viewport: ViewportConfigurationPayload(
                availableWidthPoints: 526,
                availableHeightPoints: 1068,
                screenScale: 2,
                orientation: .portrait,
                displaySizeTier: .standard,
                preferredRefreshRate: 60
            )
        )
        channel.onMessage?(.hello(hello))
        guard case .authenticationChallenge(let challenge) = try XCTUnwrap(channel.messages.first) else {
            XCTFail("v\(version) should get a challenge")
            throw PairingSecurityError.authenticationFailed
        }
        channel.onMessage?(try PairingCrypto.makeClientAuthenticationResponse(
            masterSecret: secret,
            protocolVersion: version,
            serverNonce: challenge.serverNonce,
            clientNonce: Data(repeating: 0x24, count: 32)
        ))
        server.flushSessionSetupQueueForTesting()
        XCTAssertEqual(
            channel.messages.compactMap { message -> Bool? in
                guard case .authenticationResult(let result) = message else { return nil }
                return result.isAuthenticated
            },
            [true]
        )
        return channel
    }

    func testPhoneOnProtocol10GetsThePromptAndTheMonitorStopsWithItsSession() throws {
        let fixture = makeServer()
        fixture.recorder.windows = [Self.prompt(at: CGPoint(x: 1150, y: 532))]
        let channel = try authenticate(fixture.server, version: ProtocolConstants.systemAuthorizationPromptMinimumProtocolVersion)
        XCTAssertTrue(fixture.monitor.isRunning)
        fixture.monitor.drainQueueForTesting()
        fixture.monitor.pollNowForTesting()
        fixture.recorder.windows = []
        fixture.monitor.pollNowForTesting()

        XCTAssertEqual(channel.prompts, [
            .present(on: .physicalDisplay(displayIdentifier: 1), isOnMainDisplay: true,
                     frameInDisplay: CGRect(x: 1150, y: 532, width: 260, height: 375)),
            .closed,
        ])

        channel.onDisconnect?(nil)
        fixture.server.flushSessionSetupQueueForTesting()
        XCTAssertFalse(fixture.monitor.isRunning, "no window list is read once the session has ended")
        XCTAssertEqual(fixture.scheduler.cancelledCount, 1)
    }

    func testPhoneBeforeProtocol10NeverGetsThePrompt() throws {
        for version: UInt16 in [6, 8, 9] {
            let fixture = makeServer()
            fixture.recorder.windows = [Self.prompt(at: CGPoint(x: 1150, y: 532))]
            let channel = try authenticate(fixture.server, version: version)
            XCTAssertFalse(fixture.monitor.isRunning, "v\(version): no polling for a phone that cannot use it")
            XCTAssertEqual(fixture.recorder.sampleCount, 0, "v\(version)")

            // Even a report that reaches the server is stopped by the session channel.
            fixture.monitor.onChange?(.present(
                on: .physicalDisplay(displayIdentifier: 1),
                isOnMainDisplay: true,
                frameInDisplay: CGRect(x: 1150, y: 532, width: 260, height: 375)
            ))
            XCTAssertTrue(channel.prompts.isEmpty, "v\(version) must not receive systemAuthorizationPrompt")
            XCTAssertFalse(
                channel.messages.contains { $0.messageType == .systemAuthorizationPrompt },
                "v\(version)"
            )
            channel.onDisconnect?(nil)
            fixture.server.flushSessionSetupQueueForTesting()
        }
    }
}
