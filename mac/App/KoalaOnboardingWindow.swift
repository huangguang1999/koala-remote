import Foundation
import AppKit
import SwiftUI
import UniformTypeIdentifiers
import KoalaShared
import KoalaMacKit

@MainActor
final class KoalaOnboardingWindowController: NSObject, NSWindowDelegate {
    static let fixedWindowWidth: CGFloat = 540
    static let defaultWindowHeight: CGFloat = 680

    private let controller: KoalaAppController
    private var window: NSWindow?

    init(controller: KoalaAppController) {
        self.controller = controller
        super.init()
    }

    func show(focusStep3: Bool) {
        let targetWindow: NSWindow
        if let existing = window {
            targetWindow = existing
        } else {
            let rootView = KoalaOnboardingView(
                controller: controller,
                onClose: { [weak self] in
                    self?.close()
                }
            )
            let hostingController = NSHostingController(rootView: rootView)
            let created = NSWindow(
                contentRect: NSRect(
                    x: 0,
                    y: 0,
                    width: Self.fixedWindowWidth,
                    height: Self.defaultWindowHeight
                ),
                styleMask: [.titled, .closable, .miniaturizable],
                backing: .buffered,
                defer: false
            )
            created.title = String(localized: "设置 Koala")
            created.isReleasedWhenClosed = false
            created.contentViewController = hostingController
            // The view below is exactly this size, so fix the content area, not the frame:
            // minSize and maxSize include the title bar, and a frame of this height left the
            // content one title bar short, which cut off the bottom of the Done button.
            created.contentMinSize = NSSize(width: Self.fixedWindowWidth, height: Self.defaultWindowHeight)
            created.contentMaxSize = NSSize(width: Self.fixedWindowWidth, height: Self.defaultWindowHeight)
            created.setContentSize(NSSize(width: Self.fixedWindowWidth, height: Self.defaultWindowHeight))
            created.center()
            created.delegate = self
            self.window = created
            targetWindow = created
        }

        if focusStep3 {
            if controller.activeSession != nil {
                controller.forceRevealQRCodeWhileConnected = true
            }
            controller.scrollToStep3Trigger &+= 1
        }

        controller.setOnboardingWindowVisible(true)
        NSApp.activate(ignoringOtherApps: true)
        targetWindow.makeKeyAndOrderFront(nil)
    }

    func close() {
        window?.close()
    }

    func windowWillClose(_ notification: Notification) {
        controller.setOnboardingWindowVisible(false)
    }
}

struct KoalaOnboardingView: View {
    @ObservedObject var controller: KoalaAppController
    let onClose: () -> Void

    @State private var isPresentingRelaySheet = false

    private var canPresentServerStep: Bool {
        controller.hasAllPermissions || controller.overrides.startWithoutPermissions
    }

    var body: some View {
        VStack(spacing: 0) {
            ScrollViewReader { scrollProxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        headerSection

                        stepCard(
                            stepNumber: 1,
                            title: String(localized: "屏幕录制"),
                            subtitle: String(localized: "让手机看到这台 Mac 的画面。"),
                            isGranted: controller.hasScreenCapturePermission,
                            showPostClickHint: controller.showScreenCapturePostClickHint,
                            onOpenSettings: { controller.openScreenCaptureSettings() },
                            onRelaunch: { controller.relaunchApplication() }
                        )

                        stepCard(
                            stepNumber: 2,
                            title: SystemSettingsPageName.accessibility(),
                            subtitle: String(localized: "让手机能点按、打字和滚动。"),
                            isGranted: controller.hasAccessibilityPermission,
                            showPostClickHint: controller.showAccessibilityPostClickHint,
                            onOpenSettings: { controller.openAccessibilitySettings() },
                            onRelaunch: { controller.relaunchApplication() }
                        )

                        step3Card
                            .id("step3")

                        Divider()
                            .padding(.vertical, 4)

                        preferencesSection
                    }
                    .padding(24)
                }
                .onChange(of: controller.scrollToStep3Trigger) { _, _ in
                    withAnimation(.easeInOut(duration: 0.2)) {
                        scrollProxy.scrollTo("step3", anchor: .bottom)
                    }
                }
            }

            Divider()

            HStack {
                Spacer()
                Button("完成") {
                    onClose()
                }
                .keyboardShortcut(.defaultAction)
                .controlSize(.large)
            }
            .padding(.horizontal, 24)
            .padding(.vertical, 14)
            .background(Color(nsColor: .windowBackgroundColor))
        }
        .frame(
            width: KoalaOnboardingWindowController.fixedWindowWidth,
            height: KoalaOnboardingWindowController.defaultWindowHeight
        )
        .sheet(isPresented: $isPresentingRelaySheet) {
            RelaySettingsSheetView(controller: controller)
        }
    }

    private var headerSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("设置 Koala")
                .font(.title2.weight(.semibold))
            Text("完成下面三步，就能用手机远程查看和操作这台 Mac。")
                .font(.subheadline)
                .foregroundStyle(.secondary)
        }
    }

    private func stepCard(
        stepNumber: Int,
        title: String,
        subtitle: String,
        isGranted: Bool,
        showPostClickHint: Bool,
        onOpenSettings: @escaping () -> Void,
        onRelaunch: @escaping () -> Void
    ) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .center, spacing: 12) {
                stepBadge(number: stepNumber, isCompleted: isGranted, isDimmed: false)

                VStack(alignment: .leading, spacing: 2) {
                    Text("第 \(stepNumber) 步：\(title)")
                        .font(.headline)
                    Text(subtitle)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }

                Spacer()

                if isGranted {
                    HStack(spacing: 5) {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundStyle(.green)
                        Text("已开启")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(.green)
                    }
                } else {
                    Button("打开设置") {
                        onOpenSettings()
                    }
                }
            }

            if !isGranted && showPostClickHint {
                VStack(alignment: .leading, spacing: 6) {
                    Text("在列表里打开 Koala 的开关。系统提示「退出并重新打开」时点它。")
                        .font(.caption)
                        .foregroundStyle(.secondary)

                    Button("已经打开但这里还没变？重新打开 Koala") {
                        onRelaunch()
                    }
                    .buttonStyle(.link)
                    .font(.caption)
                }
                .padding(.leading, 38)
            }
        }
        .padding(14)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(Color(nsColor: .controlBackgroundColor))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .stroke(Color.primary.opacity(0.08), lineWidth: 1)
        )
    }

    private var step3Card: some View {
        let isConnected = (controller.activeSession != nil)
        let isStepDimmed = !canPresentServerStep && controller.serverFailureMessage == nil

        return VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .center, spacing: 12) {
                stepBadge(number: 3, isCompleted: isConnected, isDimmed: isStepDimmed)

                VStack(alignment: .leading, spacing: 2) {
                    Text("第 3 步：用手机扫码")
                        .font(.headline)
                    if isStepDimmed {
                        Text("先完成上面两步")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                }

                Spacer()

                if isConnected && controller.pairingURI != nil {
                    Button(controller.forceRevealQRCodeWhileConnected ? "收起二维码" : "显示二维码") {
                        controller.forceRevealQRCodeWhileConnected.toggle()
                    }
                    .controlSize(.small)
                }
            }

            if let failureMessage = controller.serverFailureMessage {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                        VStack(alignment: .leading, spacing: 4) {
                            Text("服务没能启动")
                                .font(.subheadline.weight(.medium))
                            Text(failureMessage)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }

                    Button("重试") {
                        controller.retryStartServer()
                    }
                    .padding(.leading, 24)
                }
                .padding(.leading, 38)
            } else if canPresentServerStep {
                if let summary = controller.activeSession {
                    HStack(spacing: 6) {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundStyle(.green)
                        Text("已连接：\(summary.deviceModel)（\(summary.connectionPath.localizedTitle)）")
                            .font(.subheadline.weight(.medium))
                    }
                    .padding(.leading, 38)

                    if controller.forceRevealQRCodeWhileConnected {
                        qrCodeBlock
                    }
                } else if controller.isServerRunning {
                    qrCodeBlock
                } else {
                    Text("正在启动本地服务…")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .padding(.leading, 38)
                }
            }
        }
        .padding(14)
        .opacity(isStepDimmed ? 0.55 : 1.0)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(Color(nsColor: .controlBackgroundColor))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .stroke(Color.primary.opacity(0.08), lineWidth: 1)
        )
    }

    @ViewBuilder
    private var qrCodeBlock: some View {
        if let uri = controller.pairingURI,
           let qrImage = PairingQRCodeImageRenderer.renderNSImage(for: uri, pointSize: 208) {
            VStack(spacing: 10) {
                Image(nsImage: qrImage)
                    .interpolation(.none)
                    .resizable()
                    .frame(width: 208, height: 208)
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .stroke(Color.black.opacity(0.08), lineWidth: 1)
                    )

                Text("打开手机上的 Koala，点「扫码配对」，扫这个二维码。")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
            .frame(maxWidth: .infinity)
            .padding(.top, 4)
        } else {
            Text("正在生成配对二维码…")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .padding(.leading, 38)
        }
    }

    private var preferencesSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Toggle(
                    "开机时自动打开 Koala",
                    isOn: Binding(
                        get: { controller.isLaunchAtLoginEnabled },
                        set: { controller.setLaunchAtLogin($0) }
                    )
                )
                .disabled(!controller.isLoginItemEligible)

                if !controller.isLoginItemEligible {
                    Text("把 Koala 放进「应用程序」文件夹后才能开机自动打开")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else if let hint = controller.loginItemStatusHint {
                    Text(hint)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Toggle(
                "接电源时不让 Mac 睡眠",
                isOn: Binding(
                    get: { controller.isKeepAwakeEnabled },
                    set: { controller.setKeepAwake($0) }
                )
            )

            HStack(alignment: .center, spacing: 10) {
                Text("外网连接（中继）")
                    .font(.body)

                Spacer()

                Text(controller.relaySummaryText)
                    .font(.subheadline)
                    .foregroundStyle(isRelayInvalid ? Color.orange : Color.secondary)

                Button("设置…") {
                    isPresentingRelaySheet = true
                }
            }
            .padding(.top, 2)
        }
    }

    private var isRelayInvalid: Bool {
        if case .invalid = controller.relayLoadState {
            return true
        }
        return false
    }

    private func stepBadge(number: Int, isCompleted: Bool, isDimmed: Bool) -> some View {
        ZStack {
            Circle()
                .fill(isCompleted ? Color.green.opacity(0.16) : Color.accentColor.opacity(isDimmed ? 0.10 : 0.16))
                .frame(width: 26, height: 26)
            Text("\(number)")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(isCompleted ? Color.green : Color.accentColor)
        }
    }
}

struct RelaySettingsSheetView: View {
    @ObservedObject var controller: KoalaAppController
    @Environment(\.dismiss) private var dismiss

    @State private var urlInput: String = ""
    @State private var tokenInput: String = ""
    @State private var hasSavedTokenOnDisk: Bool = false
    @State private var didImportFromFile: Bool = false
    @State private var importedToken: String?
    @State private var errorMessage: String?
    @State private var didSaveWithoutRelaunch: Bool = false

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text("外网连接（中继）")
                    .font(.title3.weight(.semibold))
                Spacer()
                Button("从文件导入…") {
                    importFromJSONFile()
                }
            }

            VStack(alignment: .leading, spacing: 6) {
                Text("中继地址")
                    .font(.subheadline.weight(.medium))
                TextField("wss://relay.example.com", text: $urlInput)
                    .textFieldStyle(.roundedBorder)
            }

            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    Text("令牌")
                        .font(.subheadline.weight(.medium))
                    if hasSavedTokenOnDisk || (didImportFromFile && importedToken != nil) {
                        Text("已保存")
                            .font(.caption2.weight(.medium))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(
                                Capsule()
                                    .fill(Color.green.opacity(0.16))
                            )
                            .foregroundStyle(.green)
                    }
                }

                SecureField(
                    (hasSavedTokenOnDisk || (didImportFromFile && importedToken != nil))
                        ? "已保存（留空表示保持原令牌）"
                        : "可选，留空表示不使用令牌",
                    text: $tokenInput
                )
                .textFieldStyle(.roundedBorder)
            }

            if let errorMessage {
                HStack(alignment: .top, spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.red)
                    Text(errorMessage)
                        .font(.caption)
                        .foregroundStyle(.red)
                }
            }

            HStack(alignment: .top, spacing: 6) {
                Image(systemName: didSaveWithoutRelaunch ? "checkmark.circle.fill" : "info.circle")
                    .foregroundStyle(didSaveWithoutRelaunch ? Color.green : Color.secondary)
                Text("保存后需要重新打开 Koala 才生效，手机要重新扫码才能用外网连接")
                    .font(.caption)
                    .foregroundStyle(didSaveWithoutRelaunch ? Color.primary : Color.secondary)
            }

            Divider()

            HStack {
                Button("取消") {
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)

                Spacer()

                Button("仅保存") {
                    if persistRelayConfiguration() {
                        didSaveWithoutRelaunch = true
                    }
                }

                Button("保存并重新打开") {
                    if persistRelayConfiguration() {
                        dismiss()
                        controller.relaunchApplication()
                    }
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(22)
        .frame(width: 440)
        .onAppear {
            loadInitialRelayFields()
        }
    }

    private func loadInitialRelayFields() {
        switch controller.relayStore.loadState() {
        case .loaded(let config):
            urlInput = config.url
            hasSavedTokenOnDisk = (config.token?.isEmpty == false)
        case .notConfigured, .invalid:
            urlInput = ""
            hasSavedTokenOnDisk = false
        }
        tokenInput = ""
        didImportFromFile = false
        importedToken = nil
        errorMessage = nil
        didSaveWithoutRelaunch = false
    }

    private func importFromJSONFile() {
        let panel = NSOpenPanel()
        panel.title = String(localized: "选择中继配置文件")
        panel.allowedContentTypes = [.json]
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false

        guard panel.runModal() == .OK, let selectedURL = panel.url else {
            return
        }

        do {
            let imported = try controller.relayStore.loadExternalConfiguration(at: selectedURL)
            urlInput = imported.url
            importedToken = imported.token
            didImportFromFile = true
            tokenInput = ""
            errorMessage = nil
            didSaveWithoutRelaunch = false
        } catch {
            errorMessage = (error as? RelayConfigurationStoreError)?.localizedMessage ?? error.localizedDescription
        }
    }

    @discardableResult
    private func persistRelayConfiguration() -> Bool {
        errorMessage = nil
        let trimmedManualToken = tokenInput.trimmingCharacters(in: .whitespacesAndNewlines)

        do {
            if !trimmedManualToken.isEmpty {
                _ = try controller.relayStore.save(
                    url: urlInput,
                    tokenInput: trimmedManualToken,
                    keepExistingTokenWhenEmpty: false
                )
            } else if didImportFromFile {
                let config = try RelayConfiguration(url: urlInput, token: importedToken)
                try controller.relayStore.saveConfiguration(config)
            } else {
                _ = try controller.relayStore.save(
                    url: urlInput,
                    tokenInput: nil,
                    keepExistingTokenWhenEmpty: true
                )
            }

            controller.refreshRelayState()
            if case .loaded(let saved) = controller.relayLoadState {
                hasSavedTokenOnDisk = (saved.token?.isEmpty == false)
            }
            tokenInput = ""
            didImportFromFile = false
            importedToken = nil
            return true
        } catch {
            let sanitized = (error as? RelayConfigurationStoreError)
                ?? RelayConfigurationStoreError.sanitize(error)
            errorMessage = sanitized.localizedMessage
            return false
        }
    }
}
