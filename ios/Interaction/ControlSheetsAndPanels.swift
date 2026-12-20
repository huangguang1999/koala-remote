import SwiftUI
import UIKit
import KoalaShared

/// Sheet listing running Mac GUI applications (with icon PNGs) and open windows to pull them onto the phone screen.
public struct AppStackSheetView: View {
    @ObservedObject public var session: KoalaSessionClient
    @Environment(\.dismiss) private var dismiss

    public init(session: KoalaSessionClient) {
        self.session = session
    }

    public var body: some View {
        NavigationStack {
            ZStack {
                DesignSystem.Colors.pageBackground
                    .ignoresSafeArea()

                ScrollView {
                    VStack(alignment: .leading, spacing: 18) {
                        VStack(alignment: .leading, spacing: 8) {
                            KoalaSectionHeader(
                                "Mac 运行中应用（轻点拉到手机屏并铺满）",
                                badge: session.runningApplications.isEmpty ? nil : "\(session.runningApplications.count)"
                            )

                            if session.runningApplications.isEmpty {
                                HStack(spacing: 10) {
                                    ProgressView()
                                        .controlSize(.small)
                                        .tint(DesignSystem.Colors.primaryText)
                                    Text("正在获取 Mac 应用列表...")
                                        .font(DesignSystem.Typography.body)
                                        .foregroundStyle(DesignSystem.Colors.tertiaryText)
                                }
                                .koalaCard()
                            } else {
                                VStack(spacing: 0) {
                                    ForEach(Array(session.runningApplications.enumerated()), id: \.element.id) { index, app in
                                        if index > 0 {
                                            KoalaDivider()
                                        }
                                        Button {
                                            UIImpactFeedbackGenerator(style: .light).impactOccurred()
                                            session.activateAndPullApplication(app)
                                            dismiss()
                                        } label: {
                                            HStack(spacing: 12) {
                                                appIconView(app.iconPNGData)
                                                VStack(alignment: .leading, spacing: 2) {
                                                    Text(app.applicationName)
                                                        .font(DesignSystem.Typography.bodyLarge)
                                                        .foregroundStyle(DesignSystem.Colors.primaryText)
                                                        .lineLimit(1)
                                                    if !app.bundleIdentifier.isEmpty {
                                                        Text(app.bundleIdentifier)
                                                            .font(DesignSystem.Typography.caption)
                                                            .foregroundStyle(DesignSystem.Colors.tertiaryText)
                                                            .lineLimit(1)
                                                    }
                                                }
                                                Spacer(minLength: 8)
                                                if app.isActive {
                                                    KoalaStatusTag("前台", tone: .success, showDot: true)
                                                }
                                            }
                                            .padding(.horizontal, 14)
                                            .padding(.vertical, 11)
                                            .contentShape(Rectangle())
                                        }
                                        .buttonStyle(.plain)
                                    }
                                }
                                .koalaCard(padding: 0)
                            }
                        }

                        VStack(alignment: .leading, spacing: 8) {
                            KoalaSectionHeader(
                                "窗口管理",
                                badge: session.remoteWindows.isEmpty ? nil : "\(session.remoteWindows.count)"
                            )

                            if session.remoteWindows.isEmpty {
                                KoalaEmptyStateView("暂无可移动的普通窗口")
                            } else {
                                VStack(spacing: 0) {
                                    ForEach(Array(session.remoteWindows.enumerated()), id: \.element.id) { index, window in
                                        if index > 0 {
                                            KoalaDivider()
                                        }
                                        HStack(spacing: 12) {
                                            VStack(alignment: .leading, spacing: 3) {
                                                Text(window.windowTitle.isEmpty ? window.applicationName : window.windowTitle)
                                                    .font(DesignSystem.Typography.bodyMedium)
                                                    .foregroundStyle(DesignSystem.Colors.primaryText)
                                                    .lineLimit(1)
                                                HStack(spacing: 6) {
                                                    KoalaStatusDot(
                                                        color: window.isOnVirtualDisplay ? DesignSystem.Colors.success : DesignSystem.Colors.tertiaryText,
                                                        size: 6
                                                    )
                                                    Text("\(window.applicationName) · \(window.isOnVirtualDisplay ? String(localized: "已在手机屏") : String(localized: "Mac 屏幕"))")
                                                        .font(DesignSystem.Typography.caption)
                                                        .foregroundStyle(DesignSystem.Colors.tertiaryText)
                                                        .lineLimit(1)
                                                }
                                            }
                                            Spacer(minLength: 8)
                                            if window.isOnVirtualDisplay {
                                                Button("移回主屏") {
                                                    session.moveWindow(window, to: .toMainDisplay)
                                                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                                                        session.requestWindowList()
                                                    }
                                                }
                                                .buttonStyle(KoalaSecondaryButtonStyle(compact: true))
                                            } else {
                                                Button("移到手机屏") {
                                                    session.moveWindow(window, to: .toVirtualDisplay)
                                                    dismiss()
                                                }
                                                .buttonStyle(KoalaPrimaryButtonStyle(compact: true))
                                            }
                                        }
                                        .padding(.horizontal, 14)
                                        .padding(.vertical, 12)
                                    }
                                }
                                .koalaCard(padding: 0)
                            }
                        }
                    }
                    .padding(16)
                }
            }
            .navigationTitle("应用栈与窗口")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("刷新") {
                        session.requestApplicationList()
                        session.requestWindowList()
                    }
                    .foregroundStyle(DesignSystem.Colors.primaryText)
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("关闭") {
                        dismiss()
                    }
                    .foregroundStyle(DesignSystem.Colors.primaryText)
                }
            }
            .onAppear {
                session.requestApplicationList()
                session.requestWindowList()
            }
        }
    }

    @ViewBuilder
    private func appIconView(_ pngData: Data) -> some View {
        if !pngData.isEmpty, let uiImage = UIImage(data: pngData) {
            Image(uiImage: uiImage)
                .resizable()
                .interpolation(.high)
                .frame(width: 32, height: 32)
                .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
        } else {
            ZStack {
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(DesignSystem.Colors.subtleFill)
                Image(systemName: "app.fill")
                    .font(.system(size: 16, weight: .medium))
                    .foregroundStyle(DesignSystem.Colors.tertiaryText)
            }
            .frame(width: 32, height: 32)
        }
    }
}

/// Settings sheet for Touch Mode, 3-Tier Display Size, 3-Tier Video Quality, Local Zoom Reset, and Disconnect.
public struct StreamSettingsSheetView: View {
    @ObservedObject public var session: KoalaSessionClient
    public var currentCanvasSize: CGSize
    @Binding public var isLocalZoomModeActive: Bool
    @Environment(\.dismiss) private var dismiss
    @State private var hasCopiedDiagnostics = false
    @State private var diagnosticsCopyResetTask: Task<Void, Never>?

    public init(
        session: KoalaSessionClient,
        currentCanvasSize: CGSize,
        isLocalZoomModeActive: Binding<Bool>
    ) {
        self.session = session
        self.currentCanvasSize = currentCanvasSize
        self._isLocalZoomModeActive = isLocalZoomModeActive
    }

    public var body: some View {
        NavigationStack {
            ZStack {
                DesignSystem.Colors.pageBackground
                    .ignoresSafeArea()

                ScrollView {
                    VStack(alignment: .leading, spacing: 18) {
                        // Touch Mode
                        VStack(alignment: .leading, spacing: 8) {
                            KoalaSectionHeader("触控方式")

                            VStack(alignment: .leading, spacing: 10) {
                                KoalaSegmentedControl(
                                    options: TouchInteractionMode.allCases,
                                    selection: $session.interactionMode,
                                    title: { $0.localizedTitle }
                                )

                                Text(session.interactionMode == .trackpad
                                     ? "单指移动指针、轻点点按、按住移动拖拽、按住松开或双指轻点右键、三指轻点中键、双指滑动滚动、三指左右滑切桌面、三指上下滑调度中心/应用窗口、三指双击放大、四指轻点隐藏控件。"
                                     : "点哪里点哪里；单指滑动惯性滚动、按住移动拖拽、按住松开或双指轻点右键、双指捏合本地放大、三指左右滑切桌面、三指上下滑调度中心/应用窗口。")
                                    .font(DesignSystem.Typography.caption)
                                    .foregroundStyle(DesignSystem.Colors.tertiaryText)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            .koalaCard()
                        }

                        // View-Only Mode
                        VStack(alignment: .leading, spacing: 8) {
                            KoalaSectionHeader("观看模式")

                            VStack(alignment: .leading, spacing: 10) {
                                Toggle("只看不操作", isOn: $session.isViewOnlyModeEnabled)
                                    .font(DesignSystem.Typography.body)
                                    .foregroundStyle(DesignSystem.Colors.primaryText)
                                    .koalaToggleTint()

                                Text("打开后触摸、键盘、听写和剪贴板都不会发给 Mac。单指双击放大或还原，双指捏合缩放，放大后拖动可以移动画面。收发文件和在手机上输入密码解锁 Mac 不受影响。点顶栏的眼睛按钮可以退出。")
                                    .font(DesignSystem.Typography.caption)
                                    .foregroundStyle(DesignSystem.Colors.tertiaryText)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            .koalaCard()
                        }

                        if session.activeSessionSupportsDisplaySources {
                            displaySourceSection
                        }

                        // Display Size Tier
                        VStack(alignment: .leading, spacing: 8) {
                            KoalaSectionHeader("显示尺寸")

                            VStack(alignment: .leading, spacing: 10) {
                                KoalaSegmentedControl(
                                    options: DisplaySizeTier.allCases,
                                    selection: Binding(
                                        get: { session.displaySizeTier },
                                        set: { newTier in
                                            session.setDisplaySizeTier(
                                                newTier,
                                                currentViewportSize: currentCanvasSize,
                                                scale: UIScreen.main.scale
                                            )
                                        }
                                    ),
                                    title: { $0.localizedTitle }
                                )
                                if case .physicalDisplay = session.currentDisplaySourceTarget {
                                    Text("仅手机比例虚拟屏生效，切回后应用")
                                        .font(DesignSystem.Typography.caption)
                                        .foregroundStyle(DesignSystem.Colors.tertiaryText)
                                }
                            }
                            .koalaCard()
                        }

                        // Video Quality Preset
                        VStack(alignment: .leading, spacing: 8) {
                            KoalaSectionHeader("视频画质档位")

                            KoalaSegmentedControl(
                                options: VideoQualityPreset.allCases,
                                selection: Binding(
                                    get: { session.qualityPreset },
                                    set: { newPreset in
                                        session.setQualityPreset(newPreset)
                                    }
                                ),
                                title: { $0.localizedTitle }
                            )
                            .koalaCard()
                        }

                        if session.zoomTransform.scale > 1.01 || isLocalZoomModeActive {
                            VStack(alignment: .leading, spacing: 8) {
                                KoalaSectionHeader("本地画面缩放")

                                Button {
                                    isLocalZoomModeActive = false
                                    session.zoomTransform = .identity
                                } label: {
                                    Text("重置为 100% 原始比例")
                                        .frame(maxWidth: .infinity)
                                }
                                .buttonStyle(KoalaSecondaryButtonStyle())
                                .koalaCard()
                            }
                        }

                        VStack(alignment: .leading, spacing: 8) {
                            KoalaSectionHeader("后台显示")

                            Toggle("切到后台时用小窗继续显示", isOn: $session.isBackgroundPictureInPictureEnabled)
                                .font(DesignSystem.Typography.body)
                                .foregroundStyle(DesignSystem.Colors.primaryText)
                                .koalaToggleTint()
                                .padding(.horizontal, 14)
                                .padding(.vertical, 12)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .koalaCard(padding: 0)
                        }

                        VStack(alignment: .leading, spacing: 8) {
                            KoalaSectionHeader("声音")

                            VStack(spacing: 0) {
                                Toggle("播放 Mac 声音", isOn: $session.isMacAudioPlaybackEnabled)
                                    .font(DesignSystem.Typography.body)
                                    .foregroundStyle(DesignSystem.Colors.primaryText)
                                    .koalaToggleTint()
                                    .padding(.horizontal, 14)
                                    .padding(.vertical, 12)
                                if session.isMacAudioPlaybackEnabled {
                                    KoalaDivider()
                                    metricRow(
                                        label: "音频统计",
                                        value: session.macAudioStatisticsCompactDisplayText
                                    )
                                }
                            }
                            .koalaCard(padding: 0)
                        }

                        if let cfg = session.displayConfiguration {
                            VStack(alignment: .leading, spacing: 8) {
                                KoalaSectionHeader("实时链路状态")

                                VStack(spacing: 0) {
                                    metricRow(
                                        label: "连接路径",
                                        value: session.activeConnectionPath?.localizedTitle ?? String(localized: "直连")
                                    )
                                    KoalaDivider()
                                    metricRow(
                                        label: "显示器尺寸",
                                        value: "\(Int(cfg.logicalWidth))×\(Int(cfg.logicalHeight)) pt (\(DisplaySourceScaleFormatter.string(from: cfg.backingScaleFactor)))"
                                    )
                                    KoalaDivider()
                                    metricRow(
                                        label: "编码与刷新率",
                                        value: "\(cfg.activeCodec.displayName) · \(Int(cfg.refreshRate))Hz"
                                    )
                                    KoalaDivider()
                                    metricRow(
                                        label: "实时帧率 / RTT",
                                        value: "\(session.liveFramesPerSecond) fps · \(session.formattedRTTDisplayText)"
                                    )
                                    KoalaDivider()
                                    metricRow(
                                        label: "接收码率",
                                        value: session.formattedReceiveBitrateDisplayText
                                    )
                                    KoalaDivider()
                                    metricRow(
                                        label: "自动重连",
                                        value: String(localized: "\(String(session.connectionDiagnosticsSnapshot.automaticReconnectCount)) 次")
                                    )
                                    KoalaDivider()
                                    metricRow(
                                        label: "最近一次失败",
                                        value: session.mostRecentFailureDisplayText ?? "--",
                                        allowsMultiline: true
                                    )
                                }
                                .koalaCard(padding: 0)
                            }
                        }

                        VStack(alignment: .leading, spacing: 8) {
                            KoalaSectionHeader("跨网中继")

                            VStack(spacing: 0) {
                                metricRow(
                                    label: "中继服务器",
                                    value: session.relayHostDisplayText
                                )
                                KoalaDivider()
                                metricRow(
                                    label: "中继状态",
                                    value: session.relayStatusDisplayText
                                )
                            }
                            .koalaCard(padding: 0)

                            Button {
                                copyDiagnostics()
                            } label: {
                                Text(hasCopiedDiagnostics ? "已复制" : "复制诊断信息")
                                    .frame(maxWidth: .infinity)
                            }
                            .buttonStyle(KoalaSecondaryButtonStyle())
                        }

                        if MacSwitcherPresentation.shouldShowSection(hostCount: session.hostStore.savedHosts.count) {
                            macSwitcherSection
                        }

                        Button(role: .destructive) {
                            dismiss()
                            session.disconnect()
                        } label: {
                            Text("断开当前 Mac 连接")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(KoalaDangerButtonStyle())
                        .padding(.top, 2)
                    }
                    .padding(16)
                }
            }
            .navigationTitle(AppBrand.settingsTitle)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") {
                        dismiss()
                    }
                    .foregroundStyle(DesignSystem.Colors.primaryText)
                }
            }
            .onDisappear {
                diagnosticsCopyResetTask?.cancel()
            }
        }
    }

    /// 保存了 2 台及以上 Mac 时才显示；只有一台时设置界面完全不变。这里只放切换，不放删除等危险操作。
    private var macSwitcherSection: some View {
        let rows = MacSwitcherPresentation.rows(
            hosts: session.hostStore.savedHosts,
            currentHostID: MacSwitcherPresentation.currentHostID(
                activeCredentials: session.activeCredentialsForSwitcher,
                lastActiveHostID: session.hostStore.lastActiveHostID
            ),
            activeConnectionPath: session.activeConnectionPath,
            isConnected: session.connectionState.isConnected,
            switchingHostID: session.switchingMacHostID
        )
        return VStack(alignment: .leading, spacing: 8) {
            KoalaSectionHeader("Mac", badge: "\(rows.count)")

            VStack(spacing: 0) {
                ForEach(Array(rows.enumerated()), id: \.element.id) { index, row in
                    if index > 0 {
                        KoalaDivider()
                    }
                    Button {
                        guard !row.isCurrent, !row.isSwitching else { return }
                        UIImpactFeedbackGenerator(style: .light).impactOccurred()
                        session.switchToSavedMac(id: row.id)
                    } label: {
                        HStack(spacing: 12) {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(row.title)
                                    .font(DesignSystem.Typography.body)
                                    .foregroundStyle(DesignSystem.Colors.primaryText)
                                    .multilineTextAlignment(.leading)
                                    .lineLimit(1)
                                if row.isSwitching {
                                    HStack(spacing: 6) {
                                        ProgressView()
                                            .controlSize(.small)
                                            .tint(DesignSystem.Colors.primaryText)
                                        Text("正在切换…")
                                            .font(DesignSystem.Typography.caption)
                                            .foregroundStyle(DesignSystem.Colors.secondaryText)
                                    }
                                } else {
                                    Text(row.detail)
                                        .font(DesignSystem.Typography.caption)
                                        .monospacedDigit()
                                        .foregroundStyle(DesignSystem.Colors.tertiaryText)
                                        .lineLimit(1)
                                }
                            }
                            Spacer(minLength: 8)
                            if row.isCurrent {
                                Image(systemName: "checkmark")
                                    .font(.system(size: 13, weight: .semibold))
                                    .foregroundStyle(DesignSystem.Colors.accent)
                            } else if row.isSwitching {
                                ProgressView()
                                    .controlSize(.small)
                                    .tint(DesignSystem.Colors.primaryText)
                            }
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 12)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(row.isCurrent || row.isSwitching)
                    .accessibilityLabel(row.accessibilityLabel)
                    .accessibilityIdentifier(row.accessibilityIdentifier)
                }
            }
            .koalaCard(padding: 0)
        }
    }

    private var displaySourceSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            KoalaSectionHeader("显示内容")
            VStack(spacing: 0) {
                displaySourceRow(
                    target: .virtualDisplay,
                    title: String(localized: "手机比例虚拟屏（默认）"),
                    subtitle: nil,
                    isMain: false,
                    accessibilityIdentifier: "displaySource_virtual"
                )
                ForEach(session.availablePhysicalDisplays, id: \.displayIdentifier) { display in
                    KoalaDivider()
                    displaySourceRow(
                        target: .physicalDisplay(displayIdentifier: display.displayIdentifier),
                        title: DisplaySourceRowPresentation.primaryTitle(
                            for: display,
                            showsDisplayIdentifier: session.availablePhysicalDisplays.filter {
                                $0.name == display.name
                            }.count > 1
                        ),
                        subtitle: DisplaySourceRowPresentation.secondaryTitle(for: display),
                        isMain: display.isMain,
                        accessibilityIdentifier: "displaySource_physical_\(display.displayIdentifier)"
                    )
                }
                if session.isDisplaySourceSwitching {
                    KoalaDivider()
                    Text("正在切换显示内容…")
                        .font(DesignSystem.Typography.caption)
                        .foregroundStyle(DesignSystem.Colors.secondaryText)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 10)
                }
                if let notice = session.displaySourceNotice {
                    KoalaDivider()
                    Text(notice.text)
                        .font(DesignSystem.Typography.caption)
                        .foregroundStyle(DesignSystem.Colors.danger)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 10)
                }
            }
            .koalaCard(padding: 0)
        }
    }

    private func displaySourceRow(
        target: DisplaySourceTarget,
        title: String,
        subtitle: String?,
        isMain: Bool,
        accessibilityIdentifier: String
    ) -> some View {
        Button {
            session.selectDisplaySource(target)
        } label: {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 8) {
                        Text(title)
                            .font(DesignSystem.Typography.body)
                            .foregroundStyle(DesignSystem.Colors.primaryText)
                            .multilineTextAlignment(.leading)
                        if isMain {
                            Text("主屏")
                                .font(DesignSystem.Typography.captionMedium)
                                .foregroundStyle(DesignSystem.Colors.accent)
                        }
                    }
                    if let subtitle {
                        Text(subtitle)
                            .font(DesignSystem.Typography.caption)
                            .foregroundStyle(DesignSystem.Colors.tertiaryText)
                    }
                }
                Spacer(minLength: 8)
                Image(systemName: "checkmark")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(DesignSystem.Colors.accent)
                    .opacity(session.currentDisplaySourceTarget == target ? 1 : 0)
                    .accessibilityHidden(session.currentDisplaySourceTarget != target)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(session.isDisplaySourceSwitching)
        .accessibilityIdentifier(accessibilityIdentifier)
    }

    private func copyDiagnostics() {
        session.copyDiagnosticsToPasteboard()
        hasCopiedDiagnostics = true
        diagnosticsCopyResetTask?.cancel()
        diagnosticsCopyResetTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            guard !Task.isCancelled else { return }
            hasCopiedDiagnostics = false
        }
    }

    private func metricRow(label: LocalizedStringResource, value: String, allowsMultiline: Bool = false) -> some View {
        HStack(alignment: allowsMultiline ? .top : .center, spacing: 12) {
            Text(label)
                .font(DesignSystem.Typography.body)
                .foregroundStyle(DesignSystem.Colors.secondaryText)
            Spacer(minLength: 8)
            Text(value)
                .font(DesignSystem.Typography.bodyMedium)
                .monospacedDigit()
                .foregroundStyle(DesignSystem.Colors.primaryText)
                .lineLimit(allowsMultiline ? nil : 1)
                .multilineTextAlignment(.trailing)
                .fixedSize(horizontal: false, vertical: allowsMultiline)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
    }
}

/// Password entry sheet for unlocking a locked Mac over the authenticated session.
public struct UnlockMacSheetView: View {
    @ObservedObject public var session: KoalaSessionClient
    @Environment(\.dismiss) private var dismiss

    @State private var password: String = ""
    @FocusState private var isPasswordFieldFocused: Bool

    public init(session: KoalaSessionClient) {
        self.session = session
    }

    public var body: some View {
        NavigationStack {
            ZStack {
                DesignSystem.Colors.pageBackground
                    .ignoresSafeArea()

                VStack(alignment: .leading, spacing: 14) {
                    VStack(alignment: .leading, spacing: 12) {
                        Text("输入 Mac 登录密码以尝试远程解锁。密码仅经当前会话密钥加密传输，不会在手机或 Mac 上保存或写入日志。")
                            .font(DesignSystem.Typography.caption)
                            .foregroundStyle(DesignSystem.Colors.tertiaryText)
                            .fixedSize(horizontal: false, vertical: true)

                        SecureField("Mac 登录密码", text: $password)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled(true)
                            .textContentType(.password)
                            .submitLabel(.go)
                            .focused($isPasswordFieldFocused)
                            .koalaInputField()
                            .disabled(session.isUnlockingMac)
                            .onSubmit {
                                submitPassword()
                            }

                        if session.isUnlockingMac {
                            HStack(spacing: 8) {
                                ProgressView()
                                    .controlSize(.small)
                                    .tint(DesignSystem.Colors.primaryText)
                                Text("正在唤醒 Mac 并尝试解锁…")
                                    .font(DesignSystem.Typography.caption)
                                    .foregroundStyle(DesignSystem.Colors.tertiaryText)
                            }
                        } else if let feedback = session.latestUnlockFeedback, feedback.status != .succeeded {
                            HStack(alignment: .top, spacing: 8) {
                                KoalaStatusDot(color: DesignSystem.Colors.danger, size: 7)
                                    .padding(.top, 4)
                                Text(feedback.message)
                                    .font(DesignSystem.Typography.caption)
                                    .foregroundStyle(DesignSystem.Colors.danger)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }

                        Button {
                            submitPassword()
                        } label: {
                            Text(session.isUnlockingMac ? "正在解锁…" : "解锁 Mac")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(KoalaPrimaryButtonStyle())
                        .disabled(password.isEmpty || session.isUnlockingMac)
                    }
                    .koalaCard()

                    Spacer(minLength: 0)
                }
                .padding(16)
            }
            .navigationTitle("解锁 Mac 锁屏")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("取消") {
                        password = ""
                        dismiss()
                    }
                    .foregroundStyle(DesignSystem.Colors.primaryText)
                }
            }
            .onAppear {
                session.clearUnlockFeedback()
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                    isPasswordFieldFocused = true
                }
            }
            .onDisappear {
                password = ""
            }
            .onChange(of: session.shouldShowMacLockedBanner) { _, isLocked in
                if !isLocked {
                    password = ""
                    dismiss()
                }
            }
        }
    }

    private func submitPassword() {
        let candidate = password
        guard !candidate.isEmpty, !session.isUnlockingMac else { return }
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        password = ""
        _ = session.submitMacUnlockPassword(candidate)
    }
}
