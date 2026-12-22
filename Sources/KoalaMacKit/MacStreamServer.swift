import Foundation
import AppKit
import Network
import CoreGraphics
import Darwin
import KoalaShared

public final class MacStreamServer {
    final class ClientSessionContext {
        let identifier = UUID()
        let channel: MessageTransportChannel
        let securityGate: ServerSessionSecurityGate
        /// The usbmuxd tunnel this session runs on; nil on the LAN and relay paths.
        let usbTunnel: UsbmuxdTunnelTicket?
        let connectionPath: SessionConnectionPath
        var isAudioRequested = false
        var inFlightVideoFrames: Int = 0
        var displaySourceCatalogSnapshotsByIdentifier: [CGDirectDisplayID: DisplaySourceSnapshot] = [:]
        let inFlightLock = NSLock()
        private let uptimeNanoseconds: () -> UInt64
        private let registeredUptimeNanoseconds: UInt64

        init(
            channel: MessageTransportChannel,
            masterSecret: Data,
            usbTunnel: UsbmuxdTunnelTicket? = nil,
            connectionPath: SessionConnectionPath = .lan,
            uptimeNanoseconds: @escaping () -> UInt64
        ) {
            let securityGate = ServerSessionSecurityGate(masterSecret: masterSecret)
            self.securityGate = securityGate
            self.channel = PeerVersionGatedChannel(channel) { securityGate.peerProtocolVersion }
            self.usbTunnel = usbTunnel
            self.connectionPath = connectionPath
            self.uptimeNanoseconds = uptimeNanoseconds
            let now = uptimeNanoseconds()
            self.registeredUptimeNanoseconds = now
            self.lastInboundUptimeNanoseconds = now
        }

        func incrementInFlight() {
            inFlightLock.lock()
            inFlightVideoFrames += 1
            inFlightLock.unlock()
        }

        func decrementInFlight() {
            inFlightLock.lock()
            inFlightVideoFrames = max(0, inFlightVideoFrames - 1)
            inFlightLock.unlock()
        }

        func currentInFlight() -> Int {
            inFlightLock.lock()
            defer { inFlightLock.unlock() }
            return inFlightVideoFrames
        }

        private let activityLock = NSLock()
        private var lastInboundUptimeNanoseconds: UInt64
        private var recordedAuthenticationState = false

        func recordInboundActivity() {
            let now = uptimeNanoseconds()
            activityLock.lock()
            lastInboundUptimeNanoseconds = now
            activityLock.unlock()
        }

        func secondsSinceLastInbound() -> Double {
            activityLock.lock()
            let last = lastInboundUptimeNanoseconds
            activityLock.unlock()
            return Double(uptimeNanoseconds() &- last) / 1_000_000_000
        }

        func secondsSinceRegistration() -> Double {
            Double(uptimeNanoseconds() &- registeredUptimeNanoseconds) / 1_000_000_000
        }

        /// Called on the channel's queue after each message, where the security gate is read safely, so the
        /// watchdog and the disconnect handler can read it from other queues. A session that broke the protocol
        /// after authenticating reads as not authenticated again, as the gate does.
        func recordAuthenticationState(_ isAuthenticated: Bool) {
            activityLock.lock()
            recordedAuthenticationState = isAuthenticated
            activityLock.unlock()
        }

        var isAuthenticated: Bool {
            activityLock.lock()
            defer { activityLock.unlock() }
            return recordedAuthenticationState
        }

        private let qualityPresetLock = NSLock()
        private var _currentQualityPreset: VideoQualityPreset = .automatic

        var currentQualityPreset: VideoQualityPreset {
            get {
                qualityPresetLock.lock()
                defer { qualityPresetLock.unlock() }
                return _currentQualityPreset
            }
            set {
                qualityPresetLock.lock()
                _currentQualityPreset = newValue
                qualityPresetLock.unlock()
            }
        }

        private var hasClosedForWatchdog = false

        /// True only the first time, so the watchdog closes and logs a session once.
        func claimWatchdogClose() -> Bool {
            activityLock.lock()
            defer { activityLock.unlock() }
            if hasClosedForWatchdog { return false }
            hasClosedForWatchdog = true
            return true
        }
    }

    /// The phone pings every second while it is in the foreground. When nothing arrives for this long the phone
    /// is locked, in the background or gone, and a closed USB tunnel does not always reach us as an EOF, so the
    /// session is ended here; otherwise the virtual display and the windows on it stay stranded.
    static let clientSilenceTimeoutSeconds: Double = 10

    /// A connection on any path that has not authenticated this long after it arrived is closed. Nothing else
    /// would end it when the phone never speaks and no EOF arrives, and on USB the open tunnel keeps
    /// `UsbmuxdDeviceConnector` from opening another one to that phone. The phone stops waiting sooner: a LAN
    /// leg 8 seconds and a relay leg 16 seconds after it starts, which is before the Mac sees the connection
    /// (`KoalaSessionClient.directConnectAuthenticationTimeoutSeconds`,
    /// `relayConnectMinimumAuthenticationTimeoutSeconds`), and its USB probe 4 seconds after it takes the
    /// connection. A USB tunnel the phone has not taken by then belongs to a phone that is busy, in the
    /// background or gone, and the connector's next tunnel reaches it once it listens again.
    static let unauthenticatedSessionTimeoutSeconds: Double = 16

    public let options: MacServerOptions
    public private(set) var pairingURI: String?
    public var onActiveSessionChange: ((MacActiveSessionSummary?) -> Void)?
    public var onListenerFailure: ((String) -> Void)?
    internal var onListenerReadyForTesting: (() -> Void)?

    private let keyStore: PairingKeyStore
    var masterSecret = Data()

    internal static let overflowingPanelMonitorQueueLabel = KoalaIdentifiers.queueLabel("server.overflowing-panel-monitor")
    internal static let overflowingPanelPollIntervalSeconds: TimeInterval = 0.5

    private let listenerQueue = DispatchQueue(label: KoalaIdentifiers.queueLabel("server.listener"), qos: .userInteractive)
    let sessionSetupQueue = DispatchQueue(label: KoalaIdentifiers.queueLabel("server.setup"), qos: .userInitiated)
    let overflowingPanelMonitorQueue = DispatchQueue(
        label: MacStreamServer.overflowingPanelMonitorQueueLabel,
        qos: .utility
    )
    let unlockQueue = DispatchQueue(label: KoalaIdentifiers.queueLabel("server.unlock"), qos: .userInitiated, attributes: .concurrent)
    let sessionLock = NSLock()
    private var networkListener: NWListener?
    private var relayLoopbackListener: NWListener?
    private var relayLoopbackPort: UInt16?
    private var macRelayBridge: MacRelayBridge?
    private var usbConnector: UsbmuxdDeviceConnector?
    private var allSessions: [UUID: ClientSessionContext] = [:]
    var activeSession: ClientSessionContext?
    /// Monotonic time for the session watchdog. Tests set a manual clock before they attach a channel.
    internal var uptimeNanoseconds: () -> UInt64 = { DispatchTime.now().uptimeNanoseconds }

    let virtualDisplayManager = VirtualDisplayManager()
    let captureAndEncoder: DisplayCaptureControlling
    let cursorMonitor = CursorMonitor()
    let inputInjector: InputInjector
    let windowManager = WindowAndApplicationManager()
    private let powerManager = PowerAssertionManager()
    let macStatusMonitor = MacStatusMonitor()
    let unlockManager: MacUnlockManager
    let clipboardManager: ClipboardSyncManager
    let audioSessionController: MacAudioSessionController
    let fileTransferController: MacFileTransferController
    let physicalDisplayCatalog: PhysicalDisplayCataloging
    /// Reports macOS authorization prompts to a phone on protocol 10 or later while its session runs.
    let systemAuthorizationPromptMonitor: SystemAuthorizationPromptMonitor
    /// Unit tests that install `displayStreamRebuildHookForTesting` run the monitor only when they supplied
    /// one, so no test reads the real window list.
    private let runsSystemAuthorizationPromptMonitorUnderTestHooks: Bool
    var testWindowController: TestPatternWindowController?
    private var rateAdaptationLogger: TestPatternEventLogger?
    var inputEventLogger: TestPatternEventLogger?
    /// Last viewport the phone asked for; kept so the display can be re-derived when a window needs more width.
    var activeViewport: ViewportConfigurationPayload?

    private let systemLifecycleMonitor: MacSystemLifecycleMonitoring
    private let terminationSignalSource: MacTerminationSignalSource
    private let screenCaptureAccessProvider: () -> Bool
    private let processTerminationHandler: () -> Void
    private let stopCleanupTimeoutSeconds: TimeInterval
    private var livenessTimer: DispatchSourceTimer?
    private var isStopCleanupInProgress = false
    private var stopCleanupCompletion: (() -> Void)?
    private var stopCleanupTimeoutWorkItem: DispatchWorkItem?

    let displaySourceStateLock = NSLock()
    var displaySourceState: DisplaySourceState = .idle(current: .virtualDisplay)
    var currentDisplaySourceSnapshot: DisplaySourceSnapshot?
    var displaySourceSessionIdentifier: UUID?
    private var displaySourceChangeCounter: UInt64 = 0
    var lastReadyPhysicalDisplay: (deviceModel: String, snapshot: DisplaySourceSnapshot)?
    var readyTimeoutCancellation: (() -> Void)?
    private var displayReconfigurationPending = false
    private var displayCatalogRefreshCancellation: (() -> Void)?
    let sessionSetupQueueKey = DispatchSpecificKey<UInt8>()
    let overflowingPanelMonitorQueueKey = DispatchSpecificKey<UInt8>()

    public static let maxStandalonePanelRepositionAttempts: Int = 2
    public static let shrinkCursorSafeHorizontalInsetPoints: CGFloat = 40
    public static let shrinkCursorSafeTopInsetPoints: CGFloat = 60
    public static let shrinkCursorSafeBottomInsetPoints: CGFloat = 120

    enum OverflowingPanelPassKind: Equatable {
        case none
        case temporaryWiden
        case restore
    }

    let overflowingPanelLock = NSLock()
    var overflowingPanelPlanner = OverflowingPanelPlanner()
    var overflowingPanelMonitorTimer: DispatchSourceTimer?
    var overflowingPanelMonitorTestingCancellation: (() -> Void)?
    var overflowingPanelMonitorGeneration: UInt64 = 0
    var overflowingPanelMonitorSessionID: UUID?
    var overflowingPanelActionInFlight = false
    var temporaryPanelMinimumLogicalWidth: Double = 0
    var standalonePanelRepositionAttemptsByWindowID: [CGWindowID: Int] = [:]
    var cachedVirtualDisplayMenuBarHeight: CGFloat = 30
    var lastTestHookDisplayConfiguration: DisplayConfigurationPayload?

    /// 供单元测试拦截显示器与编码器重建入参，避免测试期间创建真实虚拟显示器或启动采集。
    internal var displayStreamRebuildHookForTesting: ((ViewportConfigurationPayload, VideoQualityPreset, VideoCodecKind) throws -> Void)?
    internal var displayConfigurationForTesting: DisplayConfigurationPayload?
    internal var displaySourceOperationRecorderForTesting: ((String) -> Void)?
    internal var readyTimeoutSchedulerForTesting: ((TimeInterval, @escaping () -> Void) -> () -> Void)?
    internal var displayCatalogRefreshSchedulerForTesting: ((TimeInterval, @escaping () -> Void) -> () -> Void)?
    internal var activateApplicationOnlyForTesting: ((ActivateApplicationRequestPayload) -> ActivateApplicationResponsePayload)?
    internal var liveVirtualDisplaySnapshotProviderForTesting: (() -> DisplaySourceSnapshot?)?
    internal var sessionTeardownHookForTesting: (() -> Void)?
    internal var overflowingPanelTimerSchedulerForTesting: ((TimeInterval, @escaping () -> Void) -> () -> Void)?
    internal var overflowingPanelWindowSnapshotProviderForTesting: (() -> [OverflowingPanelPlanner.WindowEntry])?
    internal var overflowingPanelLogSinkForTesting: ((String) -> Void)?
    internal var standalonePanelMenuBarHeightForTesting: CGFloat?
    internal var cursorLocationProviderForTesting: (() -> CGPoint?)?
    internal var cursorWarpHandlerForTesting: ((CGPoint) -> Void)?
    internal var windowManagerForTesting: WindowAndApplicationManager { windowManager }

    internal func displaySourceStateForTesting() -> DisplaySourceState {
        displaySourceStateLock.lock()
        defer { displaySourceStateLock.unlock() }
        return displaySourceState
    }

    internal func displaySourceSnapshotForTesting() -> DisplaySourceSnapshot? {
        displaySourceStateLock.lock()
        defer { displaySourceStateLock.unlock() }
        return currentDisplaySourceSnapshot
    }

    public convenience init(options: MacServerOptions) {
        self.init(
            options: options,
            systemLifecycleMonitor: WorkspaceMacSystemLifecycleMonitor(),
            terminationSignalSource: DispatchMacTerminationSignalSource(),
            screenCaptureAccessProvider: { CGPreflightScreenCaptureAccess() },
            processTerminationHandler: { exit(0) }
        )
    }

    internal init(
        options: MacServerOptions,
        systemLifecycleMonitor: MacSystemLifecycleMonitoring,
        terminationSignalSource: MacTerminationSignalSource,
        screenCaptureAccessProvider: @escaping () -> Bool,
        processTerminationHandler: @escaping () -> Void,
        audioSessionController: MacAudioSessionController? = nil,
        fileTransferController: MacFileTransferController? = nil,
        captureController: DisplayCaptureControlling? = nil,
        physicalDisplayCatalog: PhysicalDisplayCataloging? = nil,
        inputInjector: InputInjector? = nil,
        systemAuthorizationPromptMonitor: SystemAuthorizationPromptMonitor? = nil,
        stopCleanupTimeoutSeconds: TimeInterval = 3
    ) {
        self.options = options
        self.systemAuthorizationPromptMonitor = systemAuthorizationPromptMonitor ?? SystemAuthorizationPromptMonitor()
        self.runsSystemAuthorizationPromptMonitorUnderTestHooks = systemAuthorizationPromptMonitor != nil
        self.captureAndEncoder = captureController ?? ScreenCaptureAndEncoder()
        self.physicalDisplayCatalog = physicalDisplayCatalog ?? PhysicalDisplayCatalog()
        self.inputInjector = inputInjector ?? InputInjector()
        self.systemLifecycleMonitor = systemLifecycleMonitor
        self.terminationSignalSource = terminationSignalSource
        self.screenCaptureAccessProvider = screenCaptureAccessProvider
        self.processTerminationHandler = processTerminationHandler
        self.stopCleanupTimeoutSeconds = stopCleanupTimeoutSeconds
        sessionSetupQueue.setSpecific(key: sessionSetupQueueKey, value: 1)
        overflowingPanelMonitorQueue.setSpecific(key: overflowingPanelMonitorQueueKey, value: 1)
        let customDir = options.dataDirectoryPath.map { URL(fileURLWithPath: $0, isDirectory: true) }
        self.keyStore = PairingKeyStore(directoryURL: customDir)
        self.unlockManager = MacUnlockManager(statusProvider: self.macStatusMonitor.statusProvider)
        self.audioSessionController = audioSessionController ?? MacAudioSessionController(
            isAudioEnabled: options.enableAudio
        )
        let filesRoot = options.filesDirectoryPath.map { NSString(string: $0).expandingTildeInPath }
            ?? NSString(string: "~/Koala").expandingTildeInPath
        self.fileTransferController = fileTransferController ?? MacFileTransferController(
            rootDirectory: URL(fileURLWithPath: filesRoot, isDirectory: true),
            isEnabled: options.enableFiles
        )

        if options.enableTestWindow {
            let privatePB = NSPasteboard(name: NSPasteboard.Name(KoalaIdentifiers.queueLabel("testpasteboard")))
            self.clipboardManager = ClipboardSyncManager(pasteboard: privatePB)
        } else {
            self.clipboardManager = ClipboardSyncManager(pasteboard: .general)
        }

        self.captureAndEncoder.onDiagnosticLog = { message in
            print(message)
            fflush(stdout)
        }
        self.audioSessionController.onLog = { message in
            print(message)
            fflush(stdout)
        }
        self.audioSessionController.onConfiguration = { [weak self] identifiers, configuration in
            self?.sendAudioConfiguration(configuration, to: identifiers)
        }
        self.audioSessionController.onAudioFrame = { [weak self] identifiers, frame in
            self?.sendAudioFrame(frame, to: identifiers)
        }
        self.fileTransferController.onLog = { message in
            print(message)
            fflush(stdout)
        }
        self.fileTransferController.onMessage = { [weak self] identifier, message, completion in
            self?.sendFileTransferMessage(message, to: identifier, completion: completion)
        }
        // The session channel drops the message for a phone below protocol 10 as well.
        self.systemAuthorizationPromptMonitor.onChange = { [weak self] payload in
            self?.sendToAuthenticatedSession(.systemAuthorizationPrompt(payload))
        }

        // Enforce test-mode resource boundary guards
        self.inputInjector.restrictKeyboardToCurrentProcess = options.enableTestWindow
        self.windowManager.restrictMutationsToCurrentProcess = options.enableTestWindow

        self.inputInjector.displayBoundsProvider = { [weak self] in
            self?.selectedDisplayBoundsForInput()
        }
        self.inputInjector.inputAllowedProvider = { [weak self] in
            self?.isDisplaySourceInputAllowed() ?? false
        }
        self.inputInjector.onRemotePointerInjected = { [weak self] in
            self?.cursorMonitor.noteRemotePointerActivity()
        }
        self.inputInjector.onStageTiming = { [weak self] kind, tRecvNs, tPostNs in
            self?.testWindowController?.logger.log(
                String(format: "[STAGE_INJECT] kind=%@ t1RecvNs=%llu t1bPostNs=%llu", kind, tRecvNs, tPostNs)
            )
        }
        self.cursorMonitor.boundsProvider = { [weak self] in
            self?.selectedDisplayBoundsForInput()
        }
        self.physicalDisplayCatalog.onDisplaysChanged = { [weak self] in
            self?.enqueueDisplayReconfigurationCheck()
        }
    }

    deinit {
        stopAndResetOverflowingPanelMonitor()
    }

    public func start() throws {
        // Verify permissions up front
        let screenAccess = screenCaptureAccessProvider()
        let axTrusted = AXIsProcessTrusted()
        print("[权限核对] ScreenCapture=\(screenAccess) Accessibility=\(axTrusted)")
        if !axTrusted {
            let applicationDescription = AccessibilityApplicationLocator.applicationName()
                ?? "终端（从终端启动时）"
            print("[权限核对] 需要在辅助功能里打开的应用：\(applicationDescription)")
        }
        if !screenAccess {
            fputs("警告：当前进程缺少屏幕录制权限（CGPreflightScreenCaptureAccess=false）\n", stderr)
        }
        if !axTrusted {
            fputs("警告：当前进程缺少辅助功能权限（AXIsProcessTrusted=false）\n", stderr)
        }

        masterSecret = try keyStore.loadOrCreateSecretKey()
        let hostForPairing = options.allowLAN ? Self.primaryLANIPv4Address() : "127.0.0.1"
        let serverHostName = Host.current().localizedName ?? "Mac"
        let credentials = try PairingCredentials(
            secretKey: masterSecret,
            host: hostForPairing,
            port: options.port,
            useTLS: options.allowLAN,
            serverName: serverHostName,
            usbAvailable: options.enableUSB,
            usbPort: options.usbDevicePort,
            relayConfiguration: options.relayConfiguration
        )
        let pairingURI = credentials.toPairingURIString()
        if let pairingOut = options.pairingOutputPath {
            // 先写 0600 临时文件再原子替换；失败时抛出错误（只含路径与原因，不含配对串），由调用方报错并以非零状态退出。
            try PairingOutputFileWriter.write(pairingURI: pairingURI, toPath: pairingOut)
        }
        if Thread.isMainThread {
            self.pairingURI = pairingURI
        } else {
            DispatchQueue.main.async { [weak self] in
                self?.pairingURI = pairingURI
            }
        }

        print("============================================================")
        print("Koala Mac 服务端已启动")
        print("监听模式：\(options.allowLAN ? "局域网 TLS-PSK 加密 (0.0.0.0:\(options.port)) + Bonjour" : "仅本机回环 (127.0.0.1:\(options.port))")")
        if options.enableUSB {
            print("USB 通道：已启用（监听 /var/run/usbmuxd -> iPhone 127.0.0.1:\(options.usbDevicePort)）")
        }
        if let relayConfig = options.relayConfiguration {
            print("中继通道：已启用（\(relayConfig.hostName)）")
        }
        print("首选编码：\(options.preferredCodec.displayName)")
        print("密钥位置：\(keyStore.keyFileURL.path) (权限 0600)")
        if options.printsPairingToConsole {
            print("------------------------------------------------------------")
            print("配对串（粘贴到 iPhone App 或 probe）：")
            print(pairingURI)
            print("------------------------------------------------------------")
            print("配对二维码：")
            print(TerminalQRCodeRenderer.renderUTF8QRCode(for: pairingURI))
        }
        print("============================================================")
        fflush(stdout)

        if options.enableTestWindow {
            testWindowController = TestPatternWindowController(
                logFilePath: options.testLogPath,
                minimumContentWidth: options.testWindowMinimumWidth
            )
            let minWidthSuffix = options.testWindowMinimumWidth.map { String(format: " minWidth=%.0f", $0) } ?? ""
            testWindowController?.logger.log("[SERVER_STARTING] port=\(options.port) lan=\(options.allowLAN) usb=\(options.enableUSB)\(minWidthSuffix)")
        }
        configureRateAdaptationLoggerIfNeeded()
        if let inputLogPath = options.inputLogPath {
            let sharedTestLogger: TestPatternEventLogger? = (inputLogPath == options.testLogPath)
                ? (testWindowController?.logger ?? rateAdaptationLogger)
                : nil
            inputEventLogger = sharedTestLogger
                ?? TestPatternEventLogger(logFilePath: inputLogPath)
        }

        wireComponentCallbacks()
        physicalDisplayCatalog.startMonitoring()
        installSystemLifecycleMonitor()
        try startNetworkListener(serverHostName: serverHostName, pairingURI: pairingURI)
        if let relayConfig = options.relayConfiguration {
            try startRelayLoopbackListenerAndBridge(relayConfig: relayConfig)
        }
        if options.enableUSB {
            startUSBConnector()
        }
        startLivenessWatchdog()
        installSignalHandlers()
    }

    private func startLivenessWatchdog() {
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
        timer.schedule(deadline: .now() + 1, repeating: 1)
        timer.setEventHandler { [weak self] in
            self?.closeSilentAndUnauthenticatedSessions()
        }
        livenessTimer = timer
        timer.resume()
    }

    /// One pass of the watchdog, run every second: ends the active session after `clientSilenceTimeoutSeconds`
    /// without a message, and closes any connection that has not authenticated within
    /// `unauthenticatedSessionTimeoutSeconds`. Closing reports the disconnect through `onDisconnect`, which
    /// tears the session down once and, for a USB tunnel, lets the connector open a new one. Returns how many
    /// sessions this pass closed.
    @discardableResult
    internal func closeSilentAndUnauthenticatedSessions() -> Int {
        var closedCount = 0
        sessionLock.lock()
        let active = activeSession
        let sessions = Array(allSessions.values)
        sessionLock.unlock()

        if let session = active {
            let silentSeconds = session.secondsSinceLastInbound()
            if silentSeconds >= Self.clientSilenceTimeoutSeconds, session.claimWatchdogClose() {
                print(String(
                    format: "[Session][%@] 已 %.0f 秒没有收到手机消息（锁屏、切到后台或连接已断），结束本次会话",
                    session.connectionPath.displayTitle,
                    silentSeconds
                ))
                fflush(stdout)
                session.channel.close()
                closedCount += 1
            }
        }

        for session in sessions where session !== active && !session.isAuthenticated {
            let waitedSeconds = session.secondsSinceRegistration()
            guard waitedSeconds >= Self.unauthenticatedSessionTimeoutSeconds, session.claimWatchdogClose() else {
                continue
            }
            print(String(
                format: "[Session][%@] 连接后 %.0f 秒仍未完成认证，关闭：%@",
                session.connectionPath.displayTitle,
                waitedSeconds,
                session.channel.remoteDescription
            ))
            fflush(stdout)
            session.channel.close()
            closedCount += 1
        }
        return closedCount
    }

    /// 先尽力通知已认证手机服务即将停止，再停止监听与清理资源，完成后回调而不调用 exit。
    public func shutdown(completion: @escaping () -> Void) {
        guard Thread.isMainThread else {
            DispatchQueue.main.async { [weak self] in
                guard let self else {
                    completion()
                    return
                }
                self.shutdown(completion: completion)
            }
            return
        }
        if isStopCleanupInProgress {
            if let existing = stopCleanupCompletion {
                stopCleanupCompletion = {
                    existing()
                    completion()
                }
            } else {
                completion()
            }
            return
        }
        sendSessionEndingAndWait(reason: .serviceStopping)
        stopAndCleanup(completion: completion)
    }

    public func stopAndCleanup(completion: (() -> Void)? = nil) {
        guard Thread.isMainThread else {
            DispatchQueue.main.async { [weak self] in
                self?.stopAndCleanup(completion: completion)
            }
            return
        }
        guard !isStopCleanupInProgress else { return }
        isStopCleanupInProgress = true
        stopCleanupCompletion = completion ?? {}

        print("\n[Koala] 正在停止服务并销毁虚拟显示器...")
        systemAuthorizationPromptMonitor.stop()
        systemLifecycleMonitor.stop()
        terminationSignalSource.stop()
        livenessTimer?.cancel()
        livenessTimer = nil
        macRelayBridge?.stop()
        macRelayBridge = nil
        relayLoopbackListener?.cancel()
        relayLoopbackListener = nil
        setRelayLoopbackPort(nil)
        usbConnector?.stop()
        usbConnector = nil

        networkListener?.cancel()
        networkListener = nil
        physicalDisplayCatalog.stopMonitoring()
        audioSessionController.stopAll()
        fileTransferController.stopAll()

        // 主线程立即返回 run loop；setup 队列里的 destroy() 等 main.sync 才能正常完成。
        let timeoutWorkItem = DispatchWorkItem { [weak self] in
            guard let self, self.stopCleanupCompletion != nil else { return }
            print("[Koala] 清理超时，强制退出")
            fflush(stdout)
            self.finishStopCleanup()
        }
        stopCleanupTimeoutWorkItem = timeoutWorkItem
        DispatchQueue.main.asyncAfter(
            deadline: .now() + stopCleanupTimeoutSeconds,
            execute: timeoutWorkItem
        )
        sessionSetupQueue.async {
            self.teardownActiveSession()
            DispatchQueue.main.async {
                self.performMainThreadStopCleanup()
                self.finishStopCleanup()
            }
        }
    }

    private func performMainThreadStopCleanup() {
        stopAndResetOverflowingPanelMonitor()
        inputInjector.releaseModifiersIfNeeded()
        rateAdaptationLogger?.flushSync()
        rateAdaptationLogger = nil
        testWindowController?.logger.flushSync()
        testWindowController?.close()
        testWindowController = nil
        virtualDisplayManager.destroy()
        powerManager.releaseAssertion()
        VirtualDisplayManager.pumpMainThreadBriefly(0.1)
        print("[Koala] 虚拟显示器已销毁，服务已干净退出。")
        fflush(stdout)
    }

    /// 正常完成和超时都在主队列竞争同一个一次性回调；停止后的重复信号由 isStopCleanupInProgress 拒绝。
    private func finishStopCleanup() {
        guard let completion = stopCleanupCompletion else { return }
        stopCleanupCompletion = nil
        stopCleanupTimeoutWorkItem?.cancel()
        stopCleanupTimeoutWorkItem = nil
        completion()
    }

    private func wireComponentCallbacks() {
        captureAndEncoder.inFlightSendCountProvider = { [weak self] in
            guard let self = self else { return 0 }
            self.sessionLock.lock()
            let ctx = self.activeSession
            self.sessionLock.unlock()
            return ctx?.currentInFlight() ?? 0
        }

        captureAndEncoder.onParameterSets = { [weak self] parameterSets in
            guard let self, let context = self.displayFrameContext() else { return }
            context.channel.send(.videoParameterSets(parameterSets))
        }

        captureAndEncoder.onFrameStageTiming = { [weak self] seq, t3CaptureNs, t4EncStartNs, t4bEncDoneNs in
            self?.testWindowController?.logger.log(
                String(
                    format: "[STAGE_FRAME] seq=%llu t3CaptureNs=%llu t4EncStartNs=%llu t4bEncDoneNs=%llu",
                    seq,
                    t3CaptureNs,
                    t4EncStartNs,
                    t4bEncDoneNs
                )
            )
        }

        captureAndEncoder.onRateAdaptation = { [weak self] decision in
            self?.recordRateAdaptation(decision)
        }

        captureAndEncoder.onDiagnosticLog = { message in
            print(message)
            fflush(stdout)
        }

        captureAndEncoder.onEncodedFrame = { [weak self] framePayload in
            guard let self = self, let ctx = self.displayFrameContext() else { return }

            let t5SendEnqueueNs = DispatchTime.now().uptimeNanoseconds
            ctx.incrementInFlight()
            ctx.channel.send(.videoFrame(framePayload)) { [weak self] _ in
                ctx.decrementInFlight()
                let t5bSendDoneNs = DispatchTime.now().uptimeNanoseconds
                self?.testWindowController?.logger.log(
                    String(
                        format: "[STAGE_SEND] seq=%llu t5EnqueueNs=%llu t5bSendDoneNs=%llu",
                        framePayload.frameSequenceNumber,
                        t5SendEnqueueNs,
                        t5bSendDoneNs
                    )
                )
            }
        }

        cursorMonitor.onCursorShapeChanged = { [weak self] shape in
            self?.sendToAuthenticatedSession(.cursorShape(shape))
        }

        cursorMonitor.onCursorPositionChanged = { [weak self] position in
            self?.sendToAuthenticatedSession(.cursorPosition(position))
        }

        clipboardManager.onLocalClipboardChanged = { [weak self] payload in
            self?.sendToAuthenticatedSession(.clipboardText(payload))
        }

        macStatusMonitor.onStatusChanged = { [weak self] status in
            self?.sendToAuthenticatedSession(.macStatus(status))
        }
    }

    internal func configureRateAdaptationLoggerIfNeeded() {
        guard options.enableTestLog else {
            rateAdaptationLogger = nil
            return
        }
        rateAdaptationLogger = testWindowController?.logger
            ?? TestPatternEventLogger(logFilePath: options.testLogPath)
    }

    internal func recordRateAdaptation(_ decision: AdaptiveStreamRateDecision) {
        guard decision.didChangeRate, let logger = rateAdaptationLogger else { return }
        logger.log(decision.formatRateAdaptationLogLine())
    }

    internal func flushRateAdaptationLoggerForTesting() {
        rateAdaptationLogger?.flushSync()
    }

    private func startNetworkListener(serverHostName: String, pairingURI: String) throws {
        guard let nwPort = NWEndpoint.Port(rawValue: options.port) else {
            throw TransportError.invalidPort(options.port)
        }
        let parameters = try NetworkParametersBuilder.makeParameters(
            enableTLS: options.allowLAN,
            masterSecret: masterSecret,
            loopbackOnlyPort: options.allowLAN ? nil : options.port
        )

        let listener: NWListener
        if options.allowLAN {
            listener = try NWListener(using: parameters, on: nwPort)
            listener.service = NWListener.Service(
                name: serverHostName,
                type: ProtocolConstants.bonjourServiceType
            )
        } else {
            listener = try NWListener(using: parameters)
        }

        listener.newConnectionHandler = { [weak self] connection in
            guard let self = self else { return }
            let channel = FairMessageTransportChannel(
                wrapping: NWConnectionTransportChannel(connection: connection)
            )
            self.registerIncomingChannel(channel, usbTunnel: nil, connectionPath: .lan)
        }

        listener.stateUpdateHandler = { [weak self] state in
            guard let self = self else { return }
            switch state {
            case .ready:
                self.testWindowController?.logger.log("[SERVER_READY] port=\(self.options.port)")
                DispatchQueue.main.async { [weak self] in
                    self?.onListenerReadyForTesting?()
                }
            case .failed(let error):
                fputs("[Server] 监听器失败：\(error)\n", stderr)
                self.testWindowController?.logger.log("[LISTENER_ERROR] \(error)")
                let message = Self.describeListenerFailure(error: error, port: self.options.port)
                DispatchQueue.main.async { [weak self] in
                    self?.onListenerFailure?(message)
                }
            default:
                break
            }
        }

        self.networkListener = listener
        listener.start(queue: listenerQueue)
    }

    internal static func describeListenerFailure(error: NWError, port: UInt16) -> String {
        if case .posix(let code) = error {
            switch code {
            case .EADDRINUSE:
                return String(localized: "端口 \(String(port)) 已被占用，可能已有另一个服务正在运行。")
            case .EACCES, .EPERM:
                return String(localized: "没有权限监听端口 \(String(port))。")
            default:
                break
            }
        }
        return String(localized: "监听端口 \(String(port)) 失败（\(error.localizedDescription)）。")
    }

    private func setRelayLoopbackPort(_ port: UInt16?) {
        sessionLock.lock()
        relayLoopbackPort = port
        sessionLock.unlock()
    }

    private func currentRelayLoopbackPort() -> UInt16? {
        sessionLock.lock()
        defer { sessionLock.unlock() }
        return relayLoopbackPort
    }

    private func startRelayLoopbackListenerAndBridge(relayConfig: RelayConfiguration) throws {
        let roomID = try PairingCrypto.deriveRelayRoomIdentifier(from: masterSecret)
        let parameters = try NetworkParametersBuilder.makeParameters(
            enableTLS: true,
            masterSecret: masterSecret,
            loopbackOnlyPort: 0
        )
        let listener = try NWListener(using: parameters)

        let bridge = MacRelayBridge(
            relayConfiguration: relayConfig,
            roomIdentifier: roomID,
            localTLSListenerPortProvider: { [weak self] in
                self?.currentRelayLoopbackPort()
            }
        )

        listener.newConnectionHandler = { [weak self] connection in
            guard let self = self else { return }
            let channel = FairMessageTransportChannel(
                wrapping: NWConnectionTransportChannel(connection: connection)
            )
            self.registerIncomingChannel(channel, usbTunnel: nil, connectionPath: .relay)
        }

        listener.stateUpdateHandler = { [weak self, weak listener] state in
            guard let self = self else { return }
            switch state {
            case .ready:
                let assignedPort = listener?.port?.rawValue
                self.setRelayLoopbackPort(assignedPort)
                self.macRelayBridge?.start()
            case .failed:
                fputs("[Relay] 本机回环 TLS-PSK 监听器启动失败\n", stderr)
            default:
                break
            }
        }

        self.relayLoopbackListener = listener
        self.macRelayBridge = bridge
        listener.start(queue: listenerQueue)
    }

    private func startUSBConnector() {
        let connector = UsbmuxdDeviceConnector(devicePort: options.usbDevicePort)
        connector.onLog = { message in
            print(message)
            fflush(stdout)
        }
        installUSBConnector(connector)
    }

    private func installUSBConnector(_ connector: UsbmuxdDeviceConnector) {
        connector.onTunnelEstablished = { [weak self, weak connector] channel, _, ticket in
            guard let self else {
                channel.close()
                connector?.notifyDeviceSessionEnded(ticket, wasAuthenticated: false)
                return
            }
            self.registerIncomingChannel(
                FairMessageTransportChannel(wrapping: channel),
                usbTunnel: ticket,
                connectionPath: .usb
            )
        }
        self.usbConnector = connector
        connector.start()
    }

    /// Runs the USB path with a connector that talks to a fake usbmuxd, so a test drives real tunnels.
    internal func attachUSBConnectorForTesting(_ connector: UsbmuxdDeviceConnector, masterSecret: Data) {
        self.masterSecret = masterSecret
        installUSBConnector(connector)
    }

    internal func attachTestChannel(
        _ channel: MessageTransportChannel,
        masterSecret: Data,
        connectionPath: SessionConnectionPath = .lan
    ) {
        self.masterSecret = masterSecret
        registerIncomingChannel(channel, usbTunnel: nil, connectionPath: connectionPath)
    }

    internal func registeredSessionCountForTesting() -> Int {
        sessionLock.lock()
        defer { sessionLock.unlock() }
        return allSessions.count
    }

    internal func startLifecycleSourcesForTesting() {
        installSystemLifecycleMonitor()
        installSignalHandlers()
    }

    internal func wireDisplaySourceCallbacksForTesting() {
        wireComponentCallbacks()
    }

    internal func flushSessionSetupQueueForTesting() {
        sessionSetupQueue.sync {}
    }

    internal func flushOverflowingPanelMonitorForTesting() {
        overflowingPanelMonitorQueue.sync {}
        sessionSetupQueue.sync {}
    }

    internal func isOverflowingPanelMonitorRunningForTesting() -> Bool {
        overflowingPanelLock.lock()
        defer { overflowingPanelLock.unlock() }
        return overflowingPanelMonitorTimer != nil || overflowingPanelMonitorTestingCancellation != nil
    }

    internal func reconcileOverflowingPanelMonitorForTesting() {
        reconcileOverflowingPanelMonitor()
    }

    internal func isOnOverflowingPanelMonitorQueueForTesting() -> Bool {
        DispatchQueue.getSpecific(key: overflowingPanelMonitorQueueKey) != nil
    }

    internal func activeSessionQualityPresetForTesting() -> VideoQualityPreset? {
        sessionLock.lock()
        defer { sessionLock.unlock() }
        return activeSession?.currentQualityPreset
    }

    internal func activeSessionConnectionPathForTesting() -> SessionConnectionPath? {
        sessionLock.lock()
        defer { sessionLock.unlock() }
        return activeSession?.connectionPath
    }

    private func registerIncomingChannel(
        _ channel: MessageTransportChannel,
        usbTunnel: UsbmuxdTunnelTicket?,
        connectionPath: SessionConnectionPath
    ) {
        let context = ClientSessionContext(
            channel: channel,
            masterSecret: masterSecret,
            usbTunnel: usbTunnel,
            connectionPath: connectionPath,
            uptimeNanoseconds: uptimeNanoseconds
        )
        sessionLock.lock()
        allSessions[context.identifier] = context
        sessionLock.unlock()

        channel.onMessage = { [weak self, weak context] message in
            guard let self = self, let context = context else { return }
            context.recordInboundActivity()
            self.handleIncomingMessage(message, from: context)
            context.recordAuthenticationState(context.securityGate.isAuthenticated)
        }

        channel.onDisconnect = { [weak self, weak context] _ in
            guard let self = self, let context = context else { return }
            context.isAudioRequested = false
            self.audioSessionController.removeSession(context.identifier)
            self.fileTransferController.removeSession(context.identifier)
            if let usbTunnel = context.usbTunnel {
                self.usbConnector?.notifyDeviceSessionEnded(
                    usbTunnel,
                    wasAuthenticated: context.isAuthenticated
                )
            }
            self.sessionLock.lock()
            self.allSessions.removeValue(forKey: context.identifier)
            let wasActive = (self.activeSession?.identifier == context.identifier)
            self.sessionLock.unlock()
            if wasActive {
                print("[Session][\(context.connectionPath.displayTitle)] 客户端已断开：\(context.channel.remoteDescription)")
                fflush(stdout)
                self.teardownActiveSession(expected: context)
            }
        }

        channel.start()
    }

    private func handleIncomingMessage(_ message: ProtocolMessage, from context: ClientSessionContext) {
        do {
            let decision = try context.securityGate.processIncomingMessage(message)
            switch decision {
            case .sendChallenge(let challenge):
                context.channel.send(.authenticationChallenge(challenge))

            case .authenticationRejected(let failureResult):
                print("[Security] 拒绝认证失败的连接：\(context.channel.remoteDescription)")
                testWindowController?.logger.log("[SECURITY_REJECTED] reason=bad_hmac remote=\(context.channel.remoteDescription)")
                context.channel.send(.authenticationResult(failureResult)) { _ in
                    context.channel.close()
                }

            case .authenticationSucceeded(let okResult, let hello):
                context.channel.send(.authenticationResult(okResult))
                if let relayConfig = options.relayConfiguration,
                   hello.protocolVersion >= 2 {
                    context.channel.send(
                        .relayConfiguration(
                            RelayConfigurationPayload(url: relayConfig.url, token: relayConfig.token)
                        )
                    )
                }
                activateAuthenticatedSession(context, hello: hello)

            case .allowAuthenticatedMessage(let verifiedMessage):
                handleAuthenticatedMessage(verifiedMessage, from: context)
            }
        } catch {
            print("[Security] 拦截未认证或违规消息：\(error.localizedDescription) (\(context.channel.remoteDescription))")
            fflush(stdout)
            testWindowController?.logger.log("[SECURITY_REJECTED] error=\(error.localizedDescription)")
            let rejectResult: AuthenticationResultPayload
            if let reason = (error as? PairingSecurityError)?.protocolReason {
                rejectResult = AuthenticationResultPayload(isAuthenticated: false, reason: reason)
            } else {
                rejectResult = AuthenticationResultPayload(
                    isAuthenticated: false,
                    serverHMAC: Data(),
                    message: error.localizedDescription
                )
            }
            context.channel.send(.authenticationResult(rejectResult)) { _ in
                context.channel.close()
            }
        }
    }

    private func activateAuthenticatedSession(_ context: ClientSessionContext, hello: HelloPayload) {
        context.currentQualityPreset = hello.qualityPreset

        let summary = MacActiveSessionSummary(
            connectionPath: context.connectionPath,
            deviceModel: hello.deviceModel
        )

        // Replace any previous active session cleanly
        sessionLock.lock()
        let previous = activeSession
        activeSession = context
        DispatchQueue.main.async { [weak self] in
            self?.onActiveSessionChange?(summary)
        }
        sessionLock.unlock()
        if let prev = previous, prev.identifier != context.identifier {
            endReplacedSession(prev, replacement: context)
        }

        print("[Session][\(context.connectionPath.displayTitle)] 客户端已通过 HMAC 双向认证：\(hello.deviceModel) (\(Int(hello.screenWidthPoints))x\(Int(hello.screenHeightPoints)) pt @\(Int(hello.screenScale))x)")
        fflush(stdout)

        let isTestingRebuildHook = (displayStreamRebuildHookForTesting != nil)
        if !isTestingRebuildHook {
            powerManager.acquireAssertion()
            let initialMacStatus = macStatusMonitor.refreshNow()
            context.channel.send(.macStatus(initialMacStatus))
            macStatusMonitor.startMonitoring()
        }
        if hello.protocolVersion >= ProtocolConstants.systemAuthorizationPromptMinimumProtocolVersion,
           !isTestingRebuildHook || runsSystemAuthorizationPromptMonitorUnderTestHooks {
            systemAuthorizationPromptMonitor.start(for: context.identifier)
        } else {
            systemAuthorizationPromptMonitor.stop()
        }
        let desiredCodec: VideoCodecKind = (hello.supportsHEVC && options.preferredCodec == .hevc) ? .hevc : .h264
        sessionLock.lock()
        activeViewport = hello.viewport
        sessionLock.unlock()

        let initialTarget = context.securityGate.authenticatedInitialDisplaySource ?? .virtualDisplay
        sessionSetupQueue.async { [weak self] in
            guard let self = self else { return }
            if case .physicalDisplay(let displayIdentifier) = initialTarget {
                self.setupInitialPhysicalDisplayAndStream(
                    displayIdentifier: displayIdentifier,
                    viewport: hello.viewport,
                    preferredCodec: desiredCodec,
                    for: context
                )
                if !isTestingRebuildHook {
                    self.clipboardManager.startMonitoring()
                }
                return
            }
            self.prepareInitialVirtualDisplayState(for: context)
            do {
                try self.setupOrUpdateDisplayAndStream(
                    viewport: hello.viewport,
                    qualityPreset: context.currentQualityPreset,
                    preferredCodec: desiredCodec,
                    for: context,
                    bringBackRecentlyRestoredWindows: true
                )
                if !isTestingRebuildHook {
                    self.cursorMonitor.start()
                    self.clipboardManager.startMonitoring()
                }
            } catch {
                fputs("[Session] 初始化虚拟显示器或屏幕采集失败：\(error.localizedDescription)\n", stderr)
                if !self.screenCaptureAccessProvider() {
                    self.sendSessionEndingAndWait(reason: .screenCapturePermissionMissing)
                }
                context.channel.close()
                self.teardownActiveSession(expected: context)
            }
        }
    }

    internal struct DisplayWideningResult: Equatable {
        let didWiden: Bool
        let finalDisplayWidth: Double
        let feedbackReason: ProtocolReason?

        var feedbackMessage: String? { feedbackReason?.chineseText }
    }

    internal static func shouldAutoWidenForTestWindowOnSetup(
        configuredMinimumWidth: Double?,
        currentDisplayWidth: Double,
        alreadyTrackedMinimumWidth: Double
    ) -> Bool {
        guard let minWidth = configuredMinimumWidth,
              minWidth.isFinite,
              minWidth > currentDisplayWidth + 1,
              alreadyTrackedMinimumWidth < minWidth - 1 else {
            return false
        }
        return true
    }

    internal static func evaluateAndPerformDisplayWidening(
        viewport: ViewportConfigurationPayload,
        currentDisplayWidth: Double,
        requiredMinimumWidth: Double,
        pulledWindowMinimumWidth: Double?,
        performRebuild: (ComputedVirtualDisplaySpec) throws -> Double?
    ) -> DisplayWideningResult? {
        let effectiveRequired = max(requiredMinimumWidth, pulledWindowMinimumWidth ?? 0)
        guard effectiveRequired > 0,
              currentDisplayWidth > 0,
              effectiveRequired > currentDisplayWidth + 1 else {
            return nil
        }

        let widenedSpec = VirtualDisplayManager.computeDisplaySpec(
            for: viewport,
            minimumLogicalWidth: effectiveRequired
        )
        let feedbackRequired: Double = {
            if let pulledMin = pulledWindowMinimumWidth, pulledMin > 0 {
                return pulledMin
            }
            return effectiveRequired
        }()

        if Double(widenedSpec.logicalWidth) > currentDisplayWidth + 1 {
            do {
                let finalWidth = try performRebuild(widenedSpec) ?? Double(widenedSpec.logicalWidth)
                return DisplayWideningResult(
                    didWiden: true,
                    finalDisplayWidth: finalWidth,
                    feedbackReason: wideningFeedbackReason(
                        requiredMinimumWidth: feedbackRequired,
                        finalDisplayWidth: finalWidth,
                        didWiden: true
                    )
                )
            } catch {
                fputs("[Display] 放宽显示器失败：\(error.localizedDescription)\n", stderr)
                return nil
            }
        }

        // Display is already at its ceiling (1420 pt): warn only when the window just pulled exceeds it.
        if let pulledMin = pulledWindowMinimumWidth, pulledMin > currentDisplayWidth + 1 {
            return DisplayWideningResult(
                didWiden: false,
                finalDisplayWidth: currentDisplayWidth,
                feedbackReason: wideningFeedbackReason(
                    requiredMinimumWidth: pulledMin,
                    finalDisplayWidth: currentDisplayWidth,
                    didWiden: false
                )
            )
        }
        return nil
    }

    /// Widens the virtual display when a pulled window refuses to shrink to the current width, and
    /// returns the reason for an accurate toast matching the actual outcome (full fit vs right-side clipping).
    @discardableResult
    func widenDisplayIfWindowsNeedIt(
        for context: ClientSessionContext,
        pulledWindowMinimumWidth: Double? = nil,
        preferredCodec: VideoCodecKind? = nil
    ) -> ProtocolReason? {
        widenDisplayIfWindowsNeedItDetailed(
            for: context,
            pulledWindowMinimumWidth: pulledWindowMinimumWidth,
            preferredCodec: preferredCodec
        )?.feedbackReason
    }

    func widenDisplayIfWindowsNeedItDetailed(
        for context: ClientSessionContext,
        pulledWindowMinimumWidth: Double? = nil,
        preferredCodec: VideoCodecKind? = nil,
        bringBackRecentlyRestoredWindows: Bool = false
    ) -> DisplayWideningResult? {
        let required = windowManager.requiredMinimumLogicalWidth()
        let resolvedCurrentWidth: Double?
        if displayStreamRebuildHookForTesting != nil {
            resolvedCurrentWidth = currentVirtualDisplayLogicalWidthOnSetupQueue()
        } else {
            resolvedCurrentWidth = virtualDisplayManager.activeSpec.map { Double($0.logicalWidth) }
        }
        guard let currentWidth = resolvedCurrentWidth else {
            return nil
        }
        sessionLock.lock()
        let viewport = activeViewport
        sessionLock.unlock()
        guard let viewport else { return nil }

        let effectiveRequired = max(required, pulledWindowMinimumWidth ?? 0)
        return Self.evaluateAndPerformDisplayWidening(
            viewport: viewport,
            currentDisplayWidth: currentWidth,
            requiredMinimumWidth: required,
            pulledWindowMinimumWidth: pulledWindowMinimumWidth,
            performRebuild: { widenedSpec in
                print(
                    "[Display] 窗口最小宽度 \(Int(effectiveRequired.rounded())) pt 超过手机屏宽度 \(Int(currentWidth.rounded())) pt，放宽显示器到 \(widenedSpec.logicalWidth)x\(widenedSpec.logicalHeight) pt"
                )
                fflush(stdout)
                let preset = context.currentQualityPreset
                let rebuiltConfig = try self.setupOrUpdateDisplayAndStream(
                    viewport: viewport,
                    qualityPreset: preset,
                    preferredCodec: preferredCodec ?? self.captureAndEncoder.activeCodec,
                    for: context,
                    bringBackRecentlyRestoredWindows: bringBackRecentlyRestoredWindows,
                    isWideningPass: true
                )
                if self.displayStreamRebuildHookForTesting != nil {
                    return rebuiltConfig.logicalWidth
                }
                return self.virtualDisplayManager.activeSpec.map { Double($0.logicalWidth) }
            }
        )
    }

    private func prepareInitialVirtualDisplayState(for context: ClientSessionContext) {
        cancelReadyTimeout()
        displaySourceStateLock.lock()
        displaySourceSessionIdentifier = context.identifier
        displaySourceState = .idle(current: .virtualDisplay)
        currentDisplaySourceSnapshot = nil
        displaySourceStateLock.unlock()
    }

    private func setupInitialPhysicalDisplayAndStream(
        displayIdentifier: CGDirectDisplayID,
        viewport: ViewportConfigurationPayload,
        preferredCodec: VideoCodecKind,
        for context: ClientSessionContext
    ) {
        let changeID = nextDisplaySourceChangeID()
        displaySourceStateLock.lock()
        let previousSnapshot = currentDisplaySourceSnapshot
        displaySourceStateLock.unlock()
        setDisplaySourceState(
            .switching(
                changeID: changeID,
                requestID: nil,
                from: previousSnapshot?.target ?? .virtualDisplay,
                to: .physicalDisplay(displayIdentifier: displayIdentifier),
                reason: .initialRestore
            ),
            snapshot: previousSnapshot,
            sessionIdentifier: context.identifier
        )
        recordDisplaySourceOperation("disableInput")
        stopAndResetOverflowingPanelMonitor()
        inputInjector.resetForDisplaySourceChange()
        cursorMonitor.stop()
        captureAndEncoder.stop()
        restoreAndDestroyVirtualDisplayForSwitch(snapshot: previousSnapshot)
        startPhysicalDisplayAndStream(
            displayIdentifier: displayIdentifier,
            changeID: changeID,
            requestID: nil,
            reason: .initialRestore,
            viewport: viewport,
            preferredCodec: preferredCodec,
            for: context
        )
    }

    func nextDisplaySourceChangeID() -> UInt64 {
        displaySourceChangeCounter &+= 1
        if displaySourceChangeCounter == 0 { displaySourceChangeCounter = 1 }
        return displaySourceChangeCounter
    }

    func setDisplaySourceState(
        _ state: DisplaySourceState,
        snapshot: DisplaySourceSnapshot?,
        sessionIdentifier: UUID?
    ) {
        displaySourceStateLock.lock()
        displaySourceState = state
        currentDisplaySourceSnapshot = snapshot
        displaySourceSessionIdentifier = sessionIdentifier
        displaySourceStateLock.unlock()
    }

    func isActiveSession(_ context: ClientSessionContext) -> Bool {
        sessionLock.lock()
        let isActive = activeSession?.identifier == context.identifier
        sessionLock.unlock()
        return isActive
    }

    func selectedDisplayBoundsForInput() -> CGRect? {
        sessionLock.lock()
        let activeIdentifier = activeSession?.identifier
        sessionLock.unlock()
        displaySourceStateLock.lock()
        let state = displaySourceState
        let snapshot = currentDisplaySourceSnapshot
        let sessionIdentifier = displaySourceSessionIdentifier
        displaySourceStateLock.unlock()
        guard activeIdentifier == sessionIdentifier,
              case .idle = state,
              let snapshot else {
            return nil
        }
        return snapshot.globalBounds
    }

    private func displayFrameContext() -> ClientSessionContext? {
        sessionLock.lock()
        let context = activeSession
        sessionLock.unlock()
        guard let context, context.securityGate.isAuthenticated else { return nil }
        displaySourceStateLock.lock()
        let state = displaySourceState
        let sessionIdentifier = displaySourceSessionIdentifier
        let snapshot = currentDisplaySourceSnapshot
        displaySourceStateLock.unlock()
        guard sessionIdentifier == context.identifier else { return nil }
        switch state {
        case .idle(.virtualDisplay):
            return context
        case .idle:
            return snapshot == nil ? nil : context
        case .switching, .awaitingReady:
            return nil
        }
    }

    func makeVirtualDisplaySnapshot(
        configuration: DisplayConfigurationPayload,
        bounds overrideBounds: CGRect? = nil
    ) -> DisplaySourceSnapshot? {
        let bounds = overrideBounds ?? virtualDisplayManager.currentBounds() ?? (displayStreamRebuildHookForTesting == nil
            ? nil
            : CGRect(x: 0, y: 0, width: configuration.logicalWidth, height: configuration.logicalHeight))
        guard let bounds else { return nil }
        return DisplaySourceSnapshot(
            target: .virtualDisplay,
            displayIdentifier: configuration.displayIdentifier,
            displayName: "",
            isMain: false,
            globalBounds: bounds,
            logicalWidth: configuration.logicalWidth,
            logicalHeight: configuration.logicalHeight,
            renderedPixelWidth: configuration.pixelWidth,
            renderedPixelHeight: configuration.pixelHeight,
            encodedPixelWidth: configuration.pixelWidth,
            encodedPixelHeight: configuration.pixelHeight,
            refreshRate: configuration.refreshRate,
            orientation: configuration.orientation
        )
    }

    func recordDisplaySourceOperation(_ operation: String) {
        displaySourceOperationRecorderForTesting?(operation)
    }

    func restoreAndDestroyVirtualDisplayForSwitch(snapshot overrideSnapshot: DisplaySourceSnapshot? = nil) {
        let snapshot: DisplaySourceSnapshot?
        if let liveSnapshotProvider = liveVirtualDisplaySnapshotProviderForTesting {
            snapshot = liveSnapshotProvider()
        } else if displayStreamRebuildHookForTesting == nil {
            guard virtualDisplayManager.activeDisplayID != kCGNullDirectDisplay,
                  let liveBounds = virtualDisplayManager.currentBounds() else { return }
            let liveConfiguration = virtualDisplayManager.currentConfigurationPayload(
                activeCodec: captureAndEncoder.activeCodec
            )
            snapshot = makeVirtualDisplaySnapshot(configuration: liveConfiguration, bounds: liveBounds)
        } else if let overrideSnapshot {
            snapshot = overrideSnapshot
        } else {
            displaySourceStateLock.lock()
            snapshot = currentDisplaySourceSnapshot
            displaySourceStateLock.unlock()
        }
        guard let snapshot, case .virtualDisplay = snapshot.target else { return }
        recordDisplaySourceOperation("restoreWindowsWithoutReconnectRecord")
        recordDisplaySourceOperation("restoreVirtualDisplayID:\(snapshot.displayIdentifier)")
        if displayStreamRebuildHookForTesting != nil {
            recordDisplaySourceOperation("waitForWindows")
            recordDisplaySourceOperation("destroyVirtualDisplay")
            return
        }
        let movedWindowIdentifiers = windowManager.restorePulledWindows(
            virtualDisplayID: snapshot.displayIdentifier,
            recordForReconnect: false
        )
        if !movedWindowIdentifiers.isEmpty, !snapshot.globalBounds.isNull {
            recordDisplaySourceOperation("waitForWindows")
            WindowAndApplicationManager.waitForWindowsToLeaveVirtualDisplay(
                windowIDs: movedWindowIdentifiers,
                virtualBounds: snapshot.globalBounds
            )
        }
        virtualDisplayManager.destroy()
        recordDisplaySourceOperation("destroyVirtualDisplay")
    }

    func cancelReadyTimeout() {
        readyTimeoutCancellation?()
        readyTimeoutCancellation = nil
    }

    private func pushDisplaySourceCatalogs() {
        sessionLock.lock()
        let contexts = allSessions.values.filter {
            $0.securityGate.isAuthenticated &&
                ($0.securityGate.authenticatedHello?.protocolVersion ?? 0) >=
                    ProtocolConstants.displaySourceMinimumProtocolVersion
        }.sorted { $0.identifier.uuidString < $1.identifier.uuidString }
        sessionLock.unlock()
        guard !contexts.isEmpty,
              let displays = try? physicalDisplayCatalog.physicalDisplays() else { return }
        for context in contexts {
            // requestID=0 表示 Mac 主动推送；已安装的协议 7 手机不按 requestID 过滤目录。
            sendDisplaySourceCatalog(requestID: 0, to: context, displays: displays)
        }
    }

    func sendDisplaySourceCatalog(
        requestID: UInt64,
        to context: ClientSessionContext,
        displays suppliedDisplays: [DisplaySourceSnapshot]? = nil,
        requiresActiveSession: Bool = false
    ) {
        if requiresActiveSession {
            guard isActiveSession(context) else { return }
        } else {
            sessionLock.lock()
            let isRegistered = allSessions[context.identifier] === context
            sessionLock.unlock()
            guard isRegistered else { return }
        }
        let displays = suppliedDisplays ?? ((try? physicalDisplayCatalog.physicalDisplays()) ?? [])
        if requiresActiveSession {
            guard isActiveSession(context) else { return }
        }
        let sortedDisplays = displays.sorted {
            if $0.isMain != $1.isMain { return $0.isMain }
            if $0.displayName != $1.displayName {
                return $0.displayName.localizedStandardCompare($1.displayName) == .orderedAscending
            }
            return $0.displayIdentifier < $1.displayIdentifier
        }
        let includedDisplays = Array(sortedDisplays.prefix(ProtocolConstants.maximumPhysicalDisplayCount))
        context.displaySourceCatalogSnapshotsByIdentifier = Dictionary(
            uniqueKeysWithValues: includedDisplays.map { ($0.displayIdentifier, $0) }
        )
        displaySourceStateLock.lock()
        let state = displaySourceState
        displaySourceStateLock.unlock()
        context.channel.send(.displaySourceListResult(DisplaySourceListResultPayload(
            requestID: requestID,
            entries: includedDisplays.map {
                PhysicalDisplayInfo(
                    displayIdentifier: $0.displayIdentifier,
                    name: DisplaySourceNameTruncator.truncate($0.displayName.isEmpty ? "显示器 \($0.displayIdentifier)" : $0.displayName),
                    logicalWidth: UInt32($0.logicalWidth.rounded()),
                    logicalHeight: UInt32($0.logicalHeight.rounded()),
                    renderedPixelWidth: $0.renderedPixelWidth,
                    renderedPixelHeight: $0.renderedPixelHeight,
                    isMain: $0.isMain
                )
            },
            currentTarget: state.currentTarget,
            isSwitching: state.isSwitching
        )))
    }

    private func enqueueDisplayReconfigurationCheck() {
        sessionSetupQueue.async { [weak self] in
            guard let self else { return }
            if self.displayReconfigurationPending {
                self.scheduleDisplaySourceCatalogPush()
                return
            }
            self.displayReconfigurationPending = true
            self.checkPhysicalDisplayReconfiguration()
            self.displayReconfigurationPending = false
            // 先完成采集与显示源状态处理，再把连续变化去抖为一次目录推送。
            self.scheduleDisplaySourceCatalogPush()
        }
    }

    private func scheduleDisplaySourceCatalogPush() {
        displayCatalogRefreshCancellation?()
        let handler: () -> Void = { [weak self] in
            guard let self else { return }
            let perform = {
                self.displayCatalogRefreshCancellation = nil
                self.pushDisplaySourceCatalogs()
            }
            if DispatchQueue.getSpecific(key: self.sessionSetupQueueKey) != nil {
                perform()
            } else {
                self.sessionSetupQueue.async(execute: perform)
            }
        }
        if let scheduler = displayCatalogRefreshSchedulerForTesting {
            displayCatalogRefreshCancellation = scheduler(0.5, handler)
        } else {
            let workItem = DispatchWorkItem(block: handler)
            displayCatalogRefreshCancellation = { workItem.cancel() }
            sessionSetupQueue.asyncAfter(deadline: .now() + 0.5, execute: workItem)
        }
    }

    internal static func displaySourceLogLine(snapshot: DisplaySourceSnapshot, result: String) -> String {
        let mode: String
        if case .physicalDisplay = snapshot.target { mode = "physical" } else { mode = "virtual" }
        return String(
            format: "[Display] mode=%@ id=%u points=%.0fx%.0f rendered=%ux%u encoded=%ux%u result=%@",
            mode,
            snapshot.displayIdentifier,
            snapshot.logicalWidth,
            snapshot.logicalHeight,
            snapshot.renderedPixelWidth,
            snapshot.renderedPixelHeight,
            snapshot.encodedPixelWidth,
            snapshot.encodedPixelHeight,
            result
        )
    }

    private func sendFileTransferMessage(
        _ message: ProtocolMessage,
        to identifier: UUID,
        completion: ((Error?) -> Void)?
    ) {
        sessionLock.lock()
        let context = allSessions.values.first {
            $0.identifier == identifier &&
                ($0.securityGate.authenticatedHello?.protocolVersion ?? 0) >=
                    ProtocolConstants.fileTransferMinimumProtocolVersion
        }
        sessionLock.unlock()
        guard let context else {
            completion?(TransportError.connectionClosed)
            return
        }
        context.channel.send(message, completion: completion)
    }

    private func sendAudioConfiguration(
        _ configuration: AudioConfigurationPayload,
        to identifiers: [UUID]
    ) {
        for context in audioContexts(for: identifiers) {
            context.channel.send(.audioConfiguration(configuration))
        }
    }

    private func sendAudioFrame(_ frame: AudioFramePayload, to identifiers: [UUID]) {
        for context in audioContexts(for: identifiers) {
            context.channel.send(.audioFrame(frame))
        }
    }

    private func audioContexts(for identifiers: [UUID]) -> [ClientSessionContext] {
        let identifierSet = Set(identifiers)
        sessionLock.lock()
        let contexts = allSessions.values.filter { context in
            identifierSet.contains(context.identifier) &&
                context.isAudioRequested &&
                (context.securityGate.authenticatedHello?.protocolVersion ?? 0) >=
                    ProtocolConstants.audioMinimumProtocolVersion
        }
        sessionLock.unlock()
        return contexts.sorted { $0.identifier.uuidString < $1.identifier.uuidString }
    }

    private func sendToAuthenticatedSession(_ message: ProtocolMessage) {
        sessionLock.lock()
        guard let ctx = activeSession, ctx.securityGate.isAuthenticated else {
            sessionLock.unlock()
            return
        }
        sessionLock.unlock()
        ctx.channel.send(message)
    }

    func teardownActiveSession(expected context: ClientSessionContext? = nil) {
        sessionLock.lock()
        if let context, activeSession?.identifier != context.identifier {
            sessionLock.unlock()
            return
        }
        let old = activeSession
        activeSession = nil
        if let oldID = old?.identifier {
            allSessions.removeValue(forKey: oldID)
        }
        if old != nil {
            DispatchQueue.main.async { [weak self] in
                self?.onActiveSessionChange?(nil)
            }
        }
        sessionLock.unlock()
        stopAndResetOverflowingPanelMonitor()

        let cleanup = { [weak self] in
            self?.performTeardownActiveSession(old)
        }
        if DispatchQueue.getSpecific(key: sessionSetupQueueKey) != nil {
            cleanup()
        } else if Thread.isMainThread {
            // 防御其他主线程调用：只投递，不再 semaphore.wait 或嵌套泵送主 run loop。
            sessionSetupQueue.async { _ = cleanup() }
        } else {
            sessionSetupQueue.sync(execute: cleanup)
        }
    }

    private func performTeardownActiveSession(_ old: ClientSessionContext?) {
        if let old {
            systemAuthorizationPromptMonitor.stop(for: old.identifier)
        }
        stopAndResetOverflowingPanelMonitor()
        cancelReadyTimeout()
        displayCatalogRefreshCancellation?()
        displayCatalogRefreshCancellation = nil
        setDisplaySourceState(.idle(current: .virtualDisplay), snapshot: nil, sessionIdentifier: nil)
        old?.isAudioRequested = false
        if let oldID = old?.identifier {
            audioSessionController.removeSession(oldID)
            fileTransferController.removeSession(oldID)
        }
        old?.channel.close()
        inputInjector.resetForDisplaySourceChange()
        sessionTeardownHookForTesting?()
        if displayStreamRebuildHookForTesting != nil {
            captureAndEncoder.stop()
            return
        }
        captureAndEncoder.stop()
        cursorMonitor.stop()
        clipboardManager.stopMonitoring()
        macStatusMonitor.stopMonitoring()
        let activeDisplayID = virtualDisplayManager.activeDisplayID
        let virtualBounds = activeDisplayID != kCGNullDirectDisplay ? CGDisplayBounds(activeDisplayID) : .null
        // Send pulled windows home while the virtual display still exists; once it is gone macOS relocates
        // them itself and usually maximizes them on another screen.
        let movedWindowIDs = windowManager.restorePulledWindows(virtualDisplayID: activeDisplayID)
        // Wait for WindowServer's CGWindowList to reflect that every moved window has left the virtual
        // display plus a brief settle margin before destroying it; otherwise macOS remembers those windows
        // on this display serial and snaps them back onto the virtual display on the next session start.
        if !movedWindowIDs.isEmpty, !virtualBounds.isNull {
            WindowAndApplicationManager.waitForWindowsToLeaveVirtualDisplay(
                windowIDs: movedWindowIDs,
                virtualBounds: virtualBounds
            )
        }
        virtualDisplayManager.destroy()
        powerManager.releaseAssertion()
    }

    public static func wideningFeedbackReason(
        requiredMinimumWidth: Double,
        finalDisplayWidth: Double,
        didWiden: Bool
    ) -> ProtocolReason? {
        guard requiredMinimumWidth > 0, finalDisplayWidth > 0 else { return nil }
        let required = String(Int(requiredMinimumWidth.rounded()))
        let final = String(Int(finalDisplayWidth.rounded()))
        if requiredMinimumWidth <= finalDisplayWidth + 1 {
            guard didWiden else { return nil }
            return ProtocolReason(.displayWidenedForWindow, required, final)
        }
        let clipped = String(max(1, Int((requiredMinimumWidth - finalDisplayWidth).rounded())))
        if didWiden {
            return ProtocolReason(.displayWidenedToLimitForWindow, required, final, clipped)
        }
        return ProtocolReason(.displayAtLimitForWindow, required, final, clipped)
    }

    private func installSystemLifecycleMonitor() {
        systemLifecycleMonitor.onWillSleep = { [weak self] in
            self?.sendSessionEndingAndWait(reason: .systemSleep)
            self?.powerManager.releaseAssertion()
        }
        systemLifecycleMonitor.onWillPowerOff = { [weak self] in
            guard let self, !self.isStopCleanupInProgress else { return }
            self.sendSessionEndingAndWait(reason: .systemPowerOff)
            self.stopAndCleanup()
        }
        systemLifecycleMonitor.onDidWake = { [weak self] in
            guard let self = self else { return }
            self.macRelayBridge?.recoverAfterWake()
            self.usbConnector?.recoverAfterWake()
            self.sessionLock.lock()
            let hasActiveSession = self.activeSession != nil
            self.sessionLock.unlock()
            if hasActiveSession, self.displayStreamRebuildHookForTesting == nil {
                self.powerManager.acquireAssertion()
            }
        }
        systemLifecycleMonitor.start()
    }

    private func installSignalHandlers() {
        terminationSignalSource.onSignal = { [weak self] _ in
            guard let self, !self.isStopCleanupInProgress else { return }
            self.sendSessionEndingAndWait(reason: .serviceStopping)
            self.stopAndCleanup(completion: self.processTerminationHandler)
        }
        terminationSignalSource.start()
    }

    /// 尽力把结束原因交给支持协议 3 的已认证手机；发送回执最多等待 300 ms，绝不拖延系统睡眠或退出。
    private func sendSessionEndingAndWait(reason: SessionEndingReason) {
        sessionLock.lock()
        let contexts = allSessions.values.filter {
            $0.securityGate.isAuthenticated &&
                ($0.securityGate.authenticatedHello?.protocolVersion ?? 0) >=
                ProtocolConstants.sessionEndingMinimumProtocolVersion
        }
        sessionLock.unlock()
        guard !contexts.isEmpty else { return }

        let sends = DispatchGroup()
        for context in contexts {
            sends.enter()
            context.channel.send(
                .sessionEnding(SessionEndingPayload(reason: reason))
            ) { _ in
                sends.leave()
            }
        }
        _ = sends.wait(timeout: .now() + .milliseconds(300))
    }

    public static func primaryLANIPv4Address() -> String {
        var address = "127.0.0.1"
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let firstAddr = ifaddr else {
            return address
        }
        defer { freeifaddrs(ifaddr) }

        var cursor: UnsafeMutablePointer<ifaddrs>? = firstAddr
        while let current = cursor {
            let interface = current.pointee
            let family = interface.ifa_addr.pointee.sa_family
            if family == UInt8(AF_INET) {
                let name = String(cString: interface.ifa_name)
                if name.hasPrefix("en") || name.hasPrefix("bridge") {
                    var hostname = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                    if getnameinfo(
                        interface.ifa_addr,
                        socklen_t(interface.ifa_addr.pointee.sa_len),
                        &hostname,
                        socklen_t(hostname.count),
                        nil,
                        0,
                        NI_NUMERICHOST
                    ) == 0 {
                        let candidate = String(cString: hostname)
                        if !candidate.hasPrefix("127.") && !candidate.hasPrefix("169.254.") {
                            address = candidate
                            break
                        }
                    }
                }
            }
            cursor = interface.ifa_next
        }
        return address
    }
}
