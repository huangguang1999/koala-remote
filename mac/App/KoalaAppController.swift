import Foundation
import AppKit
import ApplicationServices
import CoreGraphics
import ServiceManagement
import KoalaShared
import KoalaMacKit

@MainActor
final class KoalaAppController: ObservableObject {
    // MARK: - UserDefaults Keys (持久化设置键，不与测试参数域覆盖键冲突)

    private static let onboardingCompletedKey = "KoalaOnboardingCompleted"
    private static let requestedScreenCapturePromptKey = "KoalaHasRequestedScreenCapturePrompt"
    private static let requestedAccessibilityPromptKey = "KoalaHasRequestedAccessibilityPrompt"
    private static let preventSleepOnACPowerKey = "KoalaPreventSleepOnACPower"
    private static let initializedLoginItemKey = "KoalaHasInitializedLoginItem"

    // MARK: - Dependencies & Overrides

    let overrides: KoalaLaunchOverrides
    let relayStore: RelayConfigurationFileStore
    private let defaults: UserDefaults
    private let keepAwakeController = KeepAwakeAssertionController()

    private var server: MacStreamServer?
    private var stoppingServers: [MacStreamServer] = []
    private var onStoppingServersDrained: (() -> Void)?
    private var isOnboardingWindowVisible = false
    private var permissionPollTimer: Timer?
    private var currentPermissionPollInterval: TimeInterval?
    private var isTerminating = false

    var onMenuBarNeedsRefresh: (() -> Void)?

    // MARK: - Published UI State

    @Published private(set) var hasScreenCapturePermission: Bool = false
    @Published private(set) var hasAccessibilityPermission: Bool = false
    @Published private(set) var showScreenCapturePostClickHint: Bool = false
    @Published private(set) var showAccessibilityPostClickHint: Bool = false

    @Published private(set) var isServerRunning: Bool = false
    @Published private(set) var pairingURI: String?
    @Published private(set) var serverFailureMessage: String?
    @Published private(set) var activeSession: MacActiveSessionSummary?

    @Published private(set) var isLoginItemEligible: Bool = false
    @Published private(set) var isLaunchAtLoginEnabled: Bool = false
    @Published private(set) var loginItemStatusHint: String?

    @Published private(set) var isKeepAwakeEnabled: Bool = true
    @Published private(set) var relayLoadState: RelayConfigurationLoadState = .notConfigured

    @Published var scrollToStep3Trigger: Int = 0
    @Published var forceRevealQRCodeWhileConnected: Bool = false

    init(
        overrides: KoalaLaunchOverrides,
        defaults: UserDefaults = .standard,
        relayStore: RelayConfigurationFileStore = RelayConfigurationFileStore()
    ) {
        self.overrides = overrides
        self.defaults = defaults
        self.relayStore = relayStore
    }

    // MARK: - Derived Status

    var hasAllPermissions: Bool {
        hasScreenCapturePermission && hasAccessibilityPermission
    }

    var shouldAutomaticallyOpenOnboardingOnLaunch: Bool {
        let completed = defaults.bool(forKey: Self.onboardingCompletedKey)
        return !completed || !hasAllPermissions
    }

    var menuBarIconState: KoalaMenuBarIconState {
        if serverFailureMessage != nil {
            return .attentionRequired
        }
        if !hasAllPermissions && !isServerRunning {
            return .attentionRequired
        }
        if activeSession != nil {
            return .connected
        }
        return .waitingForPhone
    }

    var menuBarStatusLineTitle: String {
        if serverFailureMessage != nil {
            return String(localized: "服务没能启动")
        }
        if !hasAllPermissions && !isServerRunning {
            return String(localized: "需要授权，点「设置…」")
        }
        if let summary = activeSession {
            return String(localized: "已连接：\(summary.deviceModel)（\(summary.connectionPath.localizedTitle)）")
        }
        return String(localized: "等待手机连接")
    }

    var relaySummaryText: String {
        switch relayLoadState {
        case .loaded(let config):
            return String(localized: "已配置（\(config.hostName)）")
        case .notConfigured:
            return String(localized: "未配置")
        case .invalid:
            return String(localized: "中继配置无效")
        }
    }

    var effectiveFilesDirectoryURL: URL {
        let path = overrides.filesDirectoryPath ?? NSString(string: "~/Koala").expandingTildeInPath
        return URL(fileURLWithPath: path, isDirectory: true)
    }

    // MARK: - Initial Launch Setup

    func performInitialLaunchSetup() {
        // 1. 防睡眠开关（默认开）
        let initialKeepAwake: Bool
        if defaults.object(forKey: Self.preventSleepOnACPowerKey) == nil {
            initialKeepAwake = true
            defaults.set(true, forKey: Self.preventSleepOnACPowerKey)
        } else {
            initialKeepAwake = defaults.bool(forKey: Self.preventSleepOnACPowerKey)
        }
        isKeepAwakeEnabled = initialKeepAwake
        keepAwakeController.setEnabled(initialKeepAwake)

        // 2. 登录项资格核验：只有位于 /Applications 或 ~/Applications 下才允许注册或自动开启
        isLoginItemEligible = KoalaLoginItemEligibility.isEligibleApplicationBundleURL(Bundle.main.bundleURL)
        if isLoginItemEligible {
            if !defaults.bool(forKey: Self.initializedLoginItemKey) {
                defaults.set(true, forKey: Self.initializedLoginItemKey)
                if SMAppService.mainApp.status != .enabled {
                    try? SMAppService.mainApp.register()
                }
            }
            refreshLoginItemStatus()
        } else {
            isLaunchAtLoginEnabled = false
            loginItemStatusHint = nil
        }

        // 3. 读取中继配置状态
        refreshRelayState()

        // 4. 静默查询两项权限（绝不弹窗），满足条件时启动服务，并按需开启后台静默轮询
        showScreenCapturePostClickHint = defaults.bool(forKey: Self.requestedScreenCapturePromptKey)
        showAccessibilityPostClickHint = defaults.bool(forKey: Self.requestedAccessibilityPromptKey)
        _ = updatePermissionSnapshotSilently()
        startServerIfEligible()
        updatePermissionPollTimer()
    }

    // MARK: - Silent Permission Checks & Polling

    /// 只调用不弹窗的静默接口更新两项权限快照，返回是否有状态变化。
    @discardableResult
    private func updatePermissionSnapshotSilently() -> Bool {
        let screenGranted = CGPreflightScreenCaptureAccess()
        let axGranted = AXIsProcessTrusted()

        var didChange = false
        if hasScreenCapturePermission != screenGranted {
            hasScreenCapturePermission = screenGranted
            didChange = true
        }
        if hasAccessibilityPermission != axGranted {
            hasAccessibilityPermission = axGranted
            didChange = true
        }
        return didChange
    }

    /// 只调用不弹窗的静默接口查询两项权限；当权限集齐且服务未启动时自动启动服务，并同步轮询周期。
    func refreshPermissionsSilently() {
        let didChange = updatePermissionSnapshotSilently()

        if hasAllPermissions && !isServerRunning && server == nil && serverFailureMessage == nil {
            startServerIfEligible()
        } else {
            updatePermissionPollTimer()
            if didChange {
                onMenuBarNeedsRefresh?()
            }
        }
    }

    func setOnboardingWindowVisible(_ isVisible: Bool) {
        isOnboardingWindowVisible = isVisible
        if isVisible {
            refreshPermissionsSilently()
            refreshLoginItemStatus()
            refreshRelayState()
        }
        updatePermissionPollTimer()
    }

    private func updatePermissionPollTimer() {
        let desiredInterval = KoalaPermissionPollSchedule.interval(
            isTerminating: isTerminating,
            isOnboardingWindowVisible: isOnboardingWindowVisible,
            hasAllPermissions: hasAllPermissions,
            isServerRunning: isServerRunning,
            hasServerFailure: serverFailureMessage != nil,
            startWithoutPermissions: overrides.startWithoutPermissions
        )

        if currentPermissionPollInterval == desiredInterval {
            if desiredInterval == nil {
                permissionPollTimer?.invalidate()
                permissionPollTimer = nil
            }
            return
        }

        permissionPollTimer?.invalidate()
        permissionPollTimer = nil
        currentPermissionPollInterval = desiredInterval

        guard let interval = desiredInterval else { return }
        let timer = Timer(timeInterval: interval, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.refreshPermissionsSilently()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        permissionPollTimer = timer
    }

    func handleMenuWillOpen() {
        refreshPermissionsSilently()
        refreshLoginItemStatus()
    }

    // MARK: - Explicit User-Initiated Permission Actions

    /// 用户在引导窗口点击第 1 步「打开设置」按钮时调用。
    func openScreenCaptureSettings() {
        showScreenCapturePostClickHint = true
        let hasRequestedBefore = defaults.bool(forKey: Self.requestedScreenCapturePromptKey)
        defaults.set(true, forKey: Self.requestedScreenCapturePromptKey)
        KoalaScreenCaptureSettingsAction.perform(
            hasRequestedBefore: hasRequestedBefore,
            requestAccess: { _ = CGRequestScreenCaptureAccess() },
            openPrivacyPane: { openPrivacyPane(anchor: "Privacy_ScreenCapture") }
        )
        refreshPermissionsSilently()
    }

    /// 用户在引导窗口点击第 2 步「打开设置」按钮时调用。
    func openAccessibilitySettings() {
        showAccessibilityPostClickHint = true
        if !defaults.bool(forKey: Self.requestedAccessibilityPromptKey) {
            defaults.set(true, forKey: Self.requestedAccessibilityPromptKey)
            let promptKey = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
            let options = [promptKey: true] as CFDictionary
            _ = AXIsProcessTrustedWithOptions(options)
        } else {
            openPrivacyPane(anchor: "Privacy_Accessibility")
        }
        refreshPermissionsSilently()
    }

    private func openPrivacyPane(anchor: String) {
        if let specificURL = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(anchor)"),
           NSWorkspace.shared.open(specificURL) {
            return
        }
        if let generalPrivacyURL = URL(string: "x-apple.systempreferences:com.apple.preference.security"),
           NSWorkspace.shared.open(generalPrivacyURL) {
            return
        }
        let settingsAppURL = URL(fileURLWithPath: "/System/Applications/System Settings.app")
        NSWorkspace.shared.open(settingsAppURL)
    }

    // MARK: - Server Lifecycle

    /// 用户在引导窗口第 3 步点击「重试」或在菜单栏点击「重新启动服务」时调用。
    func retryStartServer() {
        guard !isTerminating else { return }
        _ = updatePermissionSnapshotSilently()
        serverFailureMessage = nil
        startServerIfEligible()
    }

    func startServerIfEligible() {
        guard !isTerminating else { return }
        guard server == nil, !isServerRunning else {
            updatePermissionPollTimer()
            return
        }
        let canStart = hasAllPermissions || overrides.startWithoutPermissions
        guard canStart else {
            updatePermissionPollTimer()
            onMenuBarNeedsRefresh?()
            return
        }

        refreshRelayState()
        let effectiveRelay: RelayConfiguration?
        if overrides.enableRelay == false {
            effectiveRelay = nil
        } else if case .loaded(let loadedRelay) = relayLoadState {
            effectiveRelay = loadedRelay
        } else {
            effectiveRelay = nil
        }

        let options = MacServerOptions(
            port: overrides.port ?? ProtocolConstants.defaultServerPort,
            allowLAN: false,
            enableUSB: overrides.enableUSB ?? true,
            dataDirectoryPath: overrides.dataDirectoryPath,
            relayConfiguration: effectiveRelay,
            enableAudio: true,
            enableFiles: true,
            filesDirectoryPath: overrides.filesDirectoryPath,
            printsPairingToConsole: false
        )

        let newServer = MacStreamServer(options: options)
        newServer.onActiveSessionChange = { [weak self, weak newServer] summary in
            guard let self, let newServer, self.server === newServer else { return }
            self.activeSession = summary
            if summary != nil {
                self.defaults.set(true, forKey: Self.onboardingCompletedKey)
                self.forceRevealQRCodeWhileConnected = false
            }
            self.onMenuBarNeedsRefresh?()
        }
        newServer.onListenerFailure = { [weak self, weak newServer] reason in
            guard let self, let newServer, self.server === newServer else { return }
            self.failAndCleanupServer(newServer, message: reason)
        }

        self.server = newServer
        do {
            try newServer.start()
            if self.server === newServer {
                self.pairingURI = newServer.pairingURI
                self.isServerRunning = true
                self.serverFailureMessage = nil
                updatePermissionPollTimer()
                onMenuBarNeedsRefresh?()
            }
        } catch {
            failAndCleanupServer(newServer, message: MacStreamServer.localizedStartFailure(error))
        }
    }

    /// 对启动抛错或监听器异步失败的服务执行彻底清理（停止 USB、中继、系统生命周期监听、定时器与信号处理，不调用 exit），
    /// 并按对象身份隔离迟到的清理完成回调，防止旧服务的回调覆盖后来重试新建的服务状态。
    private func failAndCleanupServer(_ failedServer: MacStreamServer, message: String) {
        failedServer.onActiveSessionChange = nil
        failedServer.onListenerFailure = nil

        if self.server === failedServer {
            self.server = nil
            self.pairingURI = nil
            self.activeSession = nil
            self.isServerRunning = false
            self.serverFailureMessage = message
            updatePermissionPollTimer()
            onMenuBarNeedsRefresh?()
        }

        if !stoppingServers.contains(where: { $0 === failedServer }) {
            stoppingServers.append(failedServer)
        }

        failedServer.stopAndCleanup { [weak self, weak failedServer] in
            let handleCompletionOnMain: @MainActor () -> Void = {
                guard let self else { return }
                if let failedServer {
                    self.stoppingServers.removeAll { $0 === failedServer }
                    if self.server === failedServer {
                        self.server = nil
                        self.pairingURI = nil
                        self.activeSession = nil
                        self.isServerRunning = false
                        self.updatePermissionPollTimer()
                        self.onMenuBarNeedsRefresh?()
                    }
                }
                if self.stoppingServers.isEmpty {
                    let drainedCallback = self.onStoppingServersDrained
                    self.onStoppingServersDrained = nil
                    drainedCallback?()
                }
            }

            if Thread.isMainThread {
                MainActor.assumeIsolated {
                    handleCompletionOnMain()
                }
            } else {
                DispatchQueue.main.async {
                    handleCompletionOnMain()
                }
            }
        }
    }

    // MARK: - Login Item & Keep Awake & Files

    func refreshLoginItemStatus() {
        guard isLoginItemEligible else {
            isLaunchAtLoginEnabled = false
            loginItemStatusHint = nil
            return
        }
        let status = SMAppService.mainApp.status
        isLaunchAtLoginEnabled = (status == .enabled)
        if status == .requiresApproval {
            loginItemStatusHint = String(localized: "需要在「系统设置 → 通用 → 登录项」里允许 Koala。")
        } else {
            loginItemStatusHint = nil
        }
    }

    func setLaunchAtLogin(_ enabled: Bool) {
        guard isLoginItemEligible else { return }
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
            refreshLoginItemStatus()
        } catch {
            refreshLoginItemStatus()
            loginItemStatusHint = String(localized: "设置开机自动打开失败：\(error.localizedDescription)")
        }
        onMenuBarNeedsRefresh?()
    }

    func toggleLaunchAtLogin() {
        setLaunchAtLogin(!isLaunchAtLoginEnabled)
    }

    func setKeepAwake(_ enabled: Bool) {
        defaults.set(enabled, forKey: Self.preventSleepOnACPowerKey)
        keepAwakeController.setEnabled(enabled)
        isKeepAwakeEnabled = enabled
        onMenuBarNeedsRefresh?()
    }

    func toggleKeepAwake() {
        setKeepAwake(!isKeepAwakeEnabled)
    }

    func refreshRelayState() {
        relayLoadState = relayStore.loadState()
    }

    func openFilesDirectory() {
        let directoryURL = effectiveFilesDirectoryURL
        if !FileManager.default.fileExists(atPath: directoryURL.path) {
            try? FileManager.default.createDirectory(
                at: directoryURL,
                withIntermediateDirectories: true
            )
        }
        NSWorkspace.shared.open(directoryURL)
    }

    // MARK: - Relaunch & Terminate

    /// 启动独立 `/bin/sh -c` 子进程等待当前进程退出后重新打开本 App（pid 与路径通过位置参数传入，不拼接进 shell 字符串）。
    func relaunchApplication() {
        let currentPID = String(ProcessInfo.processInfo.processIdentifier)
        let bundlePath = Bundle.main.bundleURL.path
        let waitAndOpenScript = """
        pid="$1"
        app_path="$2"
        while kill -0 "$pid" 2>/dev/null; do
            sleep 0.1
        done
        /usr/bin/open "$app_path"
        """

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", waitAndOpenScript, "koala-relaunch", currentPID, bundlePath]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice

        do {
            try process.run()
        } catch {
            fputs("[Koala] 启动重开辅助进程失败：\(error.localizedDescription)\n", stderr)
            return
        }
        NSApp.terminate(nil)
    }

    func quitApplication() {
        NSApp.terminate(nil)
    }

    func handleApplicationShouldTerminate() -> NSApplication.TerminateReply {
        if isTerminating {
            return .terminateLater
        }
        isTerminating = true
        updatePermissionPollTimer()
        keepAwakeController.setEnabled(false)

        if server == nil && stoppingServers.isEmpty {
            return .terminateNow
        }

        var didReply = false
        let replyOnce: @MainActor () -> Void = {
            guard !didReply else { return }
            didReply = true
            NSApp.reply(toApplicationShouldTerminate: true)
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + 3.0) {
            replyOnce()
        }

        if let runningServer = server {
            runningServer.shutdown {
                DispatchQueue.main.async {
                    if self.stoppingServers.isEmpty {
                        replyOnce()
                    } else {
                        self.onStoppingServersDrained = {
                            replyOnce()
                        }
                    }
                }
            }
        } else {
            onStoppingServersDrained = {
                replyOnce()
            }
        }
        return .terminateLater
    }
}
