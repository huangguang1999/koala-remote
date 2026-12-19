import Foundation
import AppKit
import KoalaMacKit

@MainActor
final class KoalaStatusBarController: NSObject, NSMenuDelegate {
    private let controller: KoalaAppController
    private let onShowQRCode: () -> Void
    private let onShowSettings: () -> Void

    private let statusItem: NSStatusItem
    private let menu: NSMenu

    private let statusLineItem: NSMenuItem
    private let restartServerItem: NSMenuItem
    private let showQRCodeItem: NSMenuItem
    private let settingsItem: NSMenuItem
    private let launchAtLoginItem: NSMenuItem
    private let keepAwakeItem: NSMenuItem
    private let openFilesDirectoryItem: NSMenuItem
    private let quitItem: NSMenuItem

    init(
        controller: KoalaAppController,
        onShowQRCode: @escaping () -> Void,
        onShowSettings: @escaping () -> Void
    ) {
        self.controller = controller
        self.onShowQRCode = onShowQRCode
        self.onShowSettings = onShowSettings

        self.statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        self.menu = NSMenu()
        self.menu.autoenablesItems = false

        self.statusLineItem = NSMenuItem(title: String(localized: "等待手机连接"), action: nil, keyEquivalent: "")
        self.statusLineItem.isEnabled = false

        self.restartServerItem = NSMenuItem(title: String(localized: "重新启动服务"), action: #selector(handleRestartServer), keyEquivalent: "")
        self.restartServerItem.isHidden = true
        self.showQRCodeItem = NSMenuItem(title: String(localized: "显示配对二维码…"), action: #selector(handleShowQRCode), keyEquivalent: "")
        self.settingsItem = NSMenuItem(title: String(localized: "设置…"), action: #selector(handleShowSettings), keyEquivalent: ",")
        self.launchAtLoginItem = NSMenuItem(title: String(localized: "开机时自动打开"), action: #selector(handleToggleLaunchAtLogin), keyEquivalent: "")
        self.keepAwakeItem = NSMenuItem(title: String(localized: "接电源时不让 Mac 睡眠"), action: #selector(handleToggleKeepAwake), keyEquivalent: "")
        self.openFilesDirectoryItem = NSMenuItem(title: String(localized: "打开收发文件夹"), action: #selector(handleOpenFilesDirectory), keyEquivalent: "")
        self.quitItem = NSMenuItem(title: String(localized: "退出 Koala"), action: #selector(handleQuit), keyEquivalent: "q")

        super.init()

        self.menu.delegate = self

        for item in [
            restartServerItem,
            showQRCodeItem,
            settingsItem,
            launchAtLoginItem,
            keepAwakeItem,
            openFilesDirectoryItem,
            quitItem
        ] {
            item.target = self
        }

        menu.addItem(statusLineItem)
        menu.addItem(restartServerItem)
        menu.addItem(showQRCodeItem)
        menu.addItem(settingsItem)
        menu.addItem(.separator())
        menu.addItem(launchAtLoginItem)
        menu.addItem(keepAwakeItem)
        menu.addItem(openFilesDirectoryItem)
        menu.addItem(.separator())
        menu.addItem(quitItem)

        statusItem.menu = menu
        refresh()
    }

    func refresh() {
        let iconState = controller.menuBarIconState
        if let button = statusItem.button {
            if let image = iconState.makeTemplateImage(accessibilityDescription: "Koala") {
                button.image = image
                button.title = ""
            } else {
                button.image = nil
                button.title = "Koala"
            }
            button.toolTip = String(localized: "Koala — \(controller.menuBarStatusLineTitle)")
        }

        statusLineItem.title = controller.menuBarStatusLineTitle
        statusLineItem.isEnabled = false

        let hasFailure = (controller.serverFailureMessage != nil)
        restartServerItem.isHidden = !hasFailure
        restartServerItem.isEnabled = hasFailure

        if controller.isLoginItemEligible {
            launchAtLoginItem.isEnabled = true
            launchAtLoginItem.state = controller.isLaunchAtLoginEnabled ? .on : .off
            launchAtLoginItem.toolTip = controller.loginItemStatusHint
        } else {
            launchAtLoginItem.isEnabled = false
            launchAtLoginItem.state = .off
            launchAtLoginItem.toolTip = String(localized: "把 Koala 放进「应用程序」文件夹后才能开机自动打开")
        }

        keepAwakeItem.isEnabled = true
        keepAwakeItem.state = controller.isKeepAwakeEnabled ? .on : .off
    }

    // MARK: - NSMenuDelegate

    func menuWillOpen(_ menu: NSMenu) {
        controller.handleMenuWillOpen()
        refresh()
    }

    // MARK: - Actions

    @objc private func handleRestartServer() {
        controller.retryStartServer()
        refresh()
    }

    @objc private func handleShowQRCode() {
        onShowQRCode()
    }

    @objc private func handleShowSettings() {
        onShowSettings()
    }

    @objc private func handleToggleLaunchAtLogin() {
        controller.toggleLaunchAtLogin()
        refresh()
    }

    @objc private func handleToggleKeepAwake() {
        controller.toggleKeepAwake()
        refresh()
    }

    @objc private func handleOpenFilesDirectory() {
        controller.openFilesDirectory()
    }

    @objc private func handleQuit() {
        controller.quitApplication()
    }
}
