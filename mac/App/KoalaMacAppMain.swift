import Foundation
import AppKit
import Darwin
import KoalaMacKit

@main
enum KoalaMacAppMain {
    static func main() {
        // 1. 单实例保护：若已有另一个 Koala 实例在运行，激活已有实例并立即退出（在日志轮转前执行，避免干扰运行中实例的日志）。
        let currentPID = ProcessInfo.processInfo.processIdentifier
        if let bundleID = Bundle.main.bundleIdentifier {
            let otherInstances = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
                .filter { $0.processIdentifier != currentPID && !$0.isTerminated }
            if let existingInstance = otherInstances.first {
                existingInstance.activate()
                exit(0)
            }
        }

        // 2. 读取 UserDefaults 参数域中的测试覆盖项（如 `open Koala.app --args -KoalaPort 47911`，不持久化）。
        let launchOverrides = KoalaLaunchOverrides.fromArgumentDomain()

        // 3. 将 stdout / stderr 重定向到 ~/Library/Logs/Koala/koala.log（或 -KoalaLogPath 覆盖路径），启动时超过 5 MB 自动改名为 .1。
        let logFileURL = launchOverrides.logPath
            .map { URL(fileURLWithPath: $0, isDirectory: false) }
            ?? KoalaLogRedirector.defaultLogFileURL()
        KoalaLogRedirector.redirectStandardStreams(to: logFileURL)

        // 4. 启动常驻菜单栏应用（不进 Dock）。
        let application = NSApplication.shared
        application.setActivationPolicy(.accessory)
        let delegate = KoalaAppDelegate(overrides: launchOverrides)
        application.delegate = delegate
        application.run()
    }
}

@MainActor
final class KoalaAppDelegate: NSObject, NSApplicationDelegate {
    private let overrides: KoalaLaunchOverrides
    private var appController: KoalaAppController?
    private var statusBarController: KoalaStatusBarController?
    private var onboardingWindowController: KoalaOnboardingWindowController?

    init(overrides: KoalaLaunchOverrides) {
        self.overrides = overrides
        super.init()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let controller = KoalaAppController(overrides: overrides)
        let windowController = KoalaOnboardingWindowController(controller: controller)
        let statusController = KoalaStatusBarController(
            controller: controller,
            onShowQRCode: { [weak windowController] in
                windowController?.show(focusStep3: true)
            },
            onShowSettings: { [weak windowController] in
                windowController?.show(focusStep3: false)
            }
        )

        controller.onMenuBarNeedsRefresh = { [weak statusController] in
            statusController?.refresh()
        }

        self.appController = controller
        self.onboardingWindowController = windowController
        self.statusBarController = statusController

        controller.performInitialLaunchSetup()
        statusController.refresh()

        if controller.shouldAutomaticallyOpenOnboardingOnLaunch {
            windowController.show(focusStep3: false)
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag {
            onboardingWindowController?.show(focusStep3: false)
        }
        return true
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let controller = appController else {
            return .terminateNow
        }
        return controller.handleApplicationShouldTerminate()
    }
}
