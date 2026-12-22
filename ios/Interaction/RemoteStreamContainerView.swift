import SwiftUI
import UIKit
import KoalaShared

/// Full remote screen interaction container (`Interaction` layer) built atop `StreamCore`.
/// - Portrait: compact icon controls inside top safe-area row; Mac screen directly below down to bottom screen edge.
/// - Landscape: compact icon controls inside left and right safe-area vertical strips; Mac screen fills center top-to-bottom.
/// - 4-finger tap hides/shows control bars.
/// - Floating translucent keyboard + top Mac key bar never pushes or shrinks the Mac video canvas.
public struct RemoteStreamContainerView: View {
    @ObservedObject public var session: KoalaSessionClient
    @StateObject private var keyboardObserver = SoftwareKeyboardFrameObserver()

    @State private var areControlsHidden: Bool = false
    @State private var isKeyboardPresented: Bool = false
    @State private var isLocalZoomModeActive: Bool = false
    @State private var modifierState = OneShotModifierBarState()
    @State private var showAppStackSheet: Bool = false
    @State private var showSettingsSheet: Bool = false
    @State private var showUnlockMacSheet: Bool = false
    @State private var activeCanvasSize: CGSize = CGSize(width: 440, height: 894)
    @State private var lastSentCanvasSize: CGSize = .zero
    @State private var toastBannerText: String?

    public init(session: KoalaSessionClient) {
        self.session = session
    }

    public var body: some View {
        Group {
            GeometryReader { fullGeo in
                let fullSize = fullGeo.size
                let safeInsets = fullGeo.safeAreaInsets
                let isLandscape = fullSize.width > fullSize.height
                let isShortcutBarVisible = !session.isViewOnlyModeEnabled && (isKeyboardPresented || keyboardObserver.overlappingHeight > 20)
                let shortcutBarLayout = FloatingShortcutBarBottomLayout.compute(
                    overlappingHeight: keyboardObserver.overlappingHeight,
                    bottomSafeAreaInset: safeInsets.bottom
                )

                ZStack(alignment: .bottom) {
                    // Layer 1: Immutable full-screen layout that ignores keyboard safe-area so keyboard never pushes or scales the video
                    ZStack {
                        DesignSystem.Colors.streamCanvasBlack.ignoresSafeArea()

                        if isLandscape {
                            HStack(spacing: 0) {
                                if !areControlsHidden {
                                    landscapeLeadingBar(width: max(46, safeInsets.leading))
                                }
                                streamCanvasArea
                                if !areControlsHidden {
                                    landscapeTrailingBar(width: max(46, safeInsets.trailing))
                                }
                            }
                            .ignoresSafeArea()
                        } else {
                            VStack(spacing: 0) {
                                if !areControlsHidden {
                                    portraitTopSafeBar(topSafeInset: safeInsets.top)
                                }
                                streamCanvasArea
                            }
                            .ignoresSafeArea()
                        }
                    }
                    .ignoresSafeArea(.keyboard, edges: .all)

                    // Layer 2: Hidden 2x2 responder bridging external hardware keyboard shortcuts, Chinese IME markedText filter & dictation
                    FloatingKeyboardResponderRepresentable(
                        session: session,
                        isKeyboardPresented: $isKeyboardPresented,
                        modifierState: $modifierState
                    )
                    .frame(width: 2, height: 2)
                    .opacity(0.01)
                    .allowsHitTesting(false)

                    // Layer 3: Floating Mac shortcut bar docked directly above software keyboard (or bottom edge when hardware keyboard toggled)
                    if isShortcutBarVisible {
                        FloatingMacShortcutBarView(
                            session: session,
                            modifierState: $modifierState,
                            isKeyboardPresented: $isKeyboardPresented,
                            safeAreaBackgroundExtension: shortcutBarLayout.safeAreaBackgroundExtension,
                            onOpenAppStack: {
                                showAppStackSheet = true
                            }
                        )
                        .padding(.bottom, shortcutBarLayout.bottomSpacing)
                        .transition(.opacity)
                    }

                    // Optional brief toast banner (e.g. clipboard pasted / dictation ready)
                    if let toast = toastBannerText {
                        Text(toast)
                            .font(DesignSystem.Typography.captionMedium)
                            .foregroundStyle(DesignSystem.Colors.primaryText)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 8)
                            .koalaFloatingSurface(cornerRadius: DesignSystem.Radius.control)
                            .padding(
                                .bottom,
                                FloatingShortcutBarBottomLayout.toastBottomSpacing(
                                    overlappingHeight: keyboardObserver.overlappingHeight,
                                    bottomSafeAreaInset: safeInsets.bottom,
                                    isShortcutBarVisible: isShortcutBarVisible
                                )
                            )
                            .allowsHitTesting(false)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
                .environment(\.colorScheme, .dark)
            }
            .ignoresSafeArea(.keyboard, edges: .all)
        }
        .ignoresSafeArea(.keyboard, edges: .all)
        .onChange(of: session.windowActionNotice, initial: true) { _, notice in
            if let notice {
                showToast(notice.text, duration: 3.0)
            }
        }
        .onChange(of: session.displaySourceNotice, initial: true) { _, notice in
            if let notice {
                showToast(notice.text, duration: 3.2)
            }
        }
        .onChange(of: session.zoomTransform) { _, transform in
            if transform == .identity {
                isLocalZoomModeActive = false
            } else if transform == session.systemAuthorizationPromptZoom {
                // The zoom onto an authorization prompt behaves like a double-tap zoom: pan and pinch stay local.
                isLocalZoomModeActive = true
            }
        }
        .onChange(of: session.isViewOnlyModeEnabled, initial: true) { _, isViewOnly in
            if isViewOnly {
                isKeyboardPresented = false
                modifierState = OneShotModifierBarState()
                showAppStackSheet = false
                isLocalZoomModeActive = session.zoomTransform.isZoomed
            } else {
                isLocalZoomModeActive = session.zoomTransform.isZoomed
            }
        }
        .onChange(of: session.latestUnlockFeedback) { _, feedback in
            guard let feedback else { return }
            switch feedback.status {
            case .succeeded, .notLocked:
                showUnlockMacSheet = false
                showToast(feedback.message, duration: 2.5)
            default:
                if !showUnlockMacSheet {
                    showToast(feedback.message, duration: 3.2)
                }
            }
        }
        .onChange(of: session.shouldShowMacLockedBanner) { _, isLocked in
            if !isLocked {
                showUnlockMacSheet = false
            }
        }
        .statusBarHidden(true)
        .persistentSystemOverlays(.hidden)
        .sheet(isPresented: $showAppStackSheet) {
            AppStackSheetView(session: session)
                .presentationDetents([.medium, .large])
        }
        .sheet(isPresented: $showSettingsSheet) {
            StreamSettingsSheetView(
                session: session,
                currentCanvasSize: activeCanvasSize,
                isLocalZoomModeActive: $isLocalZoomModeActive
            )
            .presentationDetents([.medium, .large])
        }
        .sheet(isPresented: $showUnlockMacSheet) {
            UnlockMacSheetView(session: session)
                .presentationDetents([.height(280), .medium])
        }
    }

    // MARK: - Video & Gesture Canvas

    private var streamCanvasArea: some View {
        GeometryReader { canvasGeo in
            let canvasSize = canvasGeo.size
            ZStack(alignment: .top) {
                StreamSurfaceRepresentable(
                    session: session,
                    showLocalCursor: true
                )

                TouchGestureOverlayRepresentable(
                    session: session,
                    areControlsHidden: $areControlsHidden,
                    isLocalZoomModeActive: $isLocalZoomModeActive,
                    modifierState: $modifierState
                )

                if session.shouldShowAccessibilityPermissionBanner || session.shouldShowMacLockedBanner
                    || session.systemAuthorizationPromptBanner != nil {
                    macStatusBannersOverlay
                        .padding(.top, 26)
                        .padding(.horizontal, 10)
                        .transition(.opacity)
                }
            }
            .onAppear {
                activeCanvasSize = canvasSize
                notifyViewportIfChanged(canvasSize)
            }
            .onChange(of: canvasSize) { _, newSize in
                activeCanvasSize = newSize
                notifyViewportIfChanged(newSize)
            }
        }
        .ignoresSafeArea(.keyboard, edges: .all)
    }

    private var macStatusBannersOverlay: some View {
        VStack(spacing: 8) {
            if let promptBanner = session.systemAuthorizationPromptBanner {
                SystemAuthorizationPromptBannerView(session: session, banner: promptBanner)
            }

            if session.shouldShowAccessibilityPermissionBanner {
                HStack(alignment: .top, spacing: 10) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(DesignSystem.Colors.warning)
                        .padding(.top, 1)

                    Text(KoalaSessionClient.accessibilityPermissionBannerText)
                        .font(DesignSystem.Typography.caption)
                        .foregroundStyle(DesignSystem.Colors.primaryText)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)

                    Button {
                        UIImpactFeedbackGenerator(style: .light).impactOccurred()
                        withAnimation(.easeInOut(duration: 0.18)) {
                            session.dismissAccessibilityPermissionBanner()
                        }
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(DesignSystem.Colors.secondaryText)
                            .frame(width: 24, height: 24)
                            .background(DesignSystem.Colors.subtleFill)
                            .clipShape(RoundedRectangle(cornerRadius: DesignSystem.Radius.tag, style: .continuous))
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("关闭辅助功能权限提示")
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
                .koalaFloatingSurface(cornerRadius: DesignSystem.Radius.card)
            }

            if session.shouldShowMacLockedBanner {
                HStack(spacing: 10) {
                    Image(systemName: "lock.fill")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(DesignSystem.Colors.primaryText)

                    Text("Mac 已锁屏")
                        .font(DesignSystem.Typography.captionMedium)
                        .foregroundStyle(DesignSystem.Colors.primaryText)

                    Spacer(minLength: 4)

                    if session.isUnlockingMac {
                        HStack(spacing: 6) {
                            ProgressView()
                                .controlSize(.mini)
                                .tint(DesignSystem.Colors.primaryText)
                            Text("正在解锁…")
                                .font(DesignSystem.Typography.caption)
                                .foregroundStyle(DesignSystem.Colors.secondaryText)
                        }
                    } else {
                        Button {
                            UIImpactFeedbackGenerator(style: .light).impactOccurred()
                            isKeyboardPresented = false
                            showUnlockMacSheet = true
                        } label: {
                            Text("在手机上输入密码解锁")
                        }
                        .buttonStyle(KoalaPrimaryButtonStyle(compact: true))
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .koalaFloatingSurface(cornerRadius: DesignSystem.Radius.card)
            }
        }
        .animation(.easeInOut(duration: 0.18), value: session.shouldShowAccessibilityPermissionBanner)
        .animation(.easeInOut(duration: 0.18), value: session.shouldShowMacLockedBanner)
        .animation(.easeInOut(duration: 0.18), value: session.systemAuthorizationPromptBanner)
    }

    // MARK: - Portrait Top Safe-Area Controls (Status Bar & Dynamic Island Row)

    private func portraitTopSafeBar(topSafeInset: CGFloat) -> some View {
        let topButtonPadding: CGFloat = topSafeInset > 48 ? 14 : 8
        let barHeight: CGFloat = session.connectionPathAndRTTSummaryText != nil
            ? max(66, topSafeInset + 10)
            : max(50, topSafeInset)

        return VStack(spacing: 4) {
            HStack(spacing: 8) {
                // Left cluster: Dictation, Touch Mode / View-Only Exit, Keyboard
                streamBarIconButton(
                    systemName: "mic",
                    accessibilityLabel: "语音听写输入",
                    isDisabled: session.isViewOnlyModeEnabled,
                    iconSize: 13.5,
                    frameSize: 28
                ) {
                    activateDictationInput()
                }

                streamBarIconButton(
                    systemName: session.isViewOnlyModeEnabled
                        ? "eye"
                        : (session.interactionMode == .trackpad ? "hand.point.up.left" : "hand.tap"),
                    accessibilityLabel: session.isViewOnlyModeEnabled ? "退出观看模式" : "切换触控模式",
                    isActive: session.isViewOnlyModeEnabled || session.interactionMode == .directTouch,
                    iconSize: 13.5,
                    frameSize: 28
                ) {
                    handleTouchModeOrExitViewOnlyTap()
                }

                streamBarIconButton(
                    systemName: (!session.isViewOnlyModeEnabled && isKeyboardPresented) ? "keyboard.fill" : "keyboard",
                    accessibilityLabel: "开关悬浮键盘",
                    isActive: !session.isViewOnlyModeEnabled && isKeyboardPresented,
                    isDisabled: session.isViewOnlyModeEnabled,
                    iconSize: 13.5,
                    frameSize: 28
                ) {
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    isKeyboardPresented.toggle()
                }

                Spacer(minLength: 36)

                // Right cluster: Files, Clipboard Paste, App Stack, More Settings (•••)
                streamBarIconButton(
                    systemName: "arrow.up.arrow.down.square",
                    accessibilityLabel: "收发文件",
                    iconSize: 13.5,
                    frameSize: 28
                ) {
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    session.isFileSheetPresented = true
                }

                streamBarIconButton(
                    systemName: "doc.on.clipboard",
                    accessibilityLabel: "粘贴手机剪贴板到 Mac",
                    isDisabled: session.isViewOnlyModeEnabled,
                    iconSize: 13.5,
                    frameSize: 28
                ) {
                    pasteClipboardToMac()
                }

                streamBarIconButton(
                    systemName: "square.stack.3d.up",
                    accessibilityLabel: "Mac 应用栈与窗口",
                    isDisabled: session.isViewOnlyModeEnabled,
                    iconSize: 13.5,
                    frameSize: 28
                ) {
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    showAppStackSheet = true
                }

                streamBarIconButton(
                    systemName: "ellipsis.circle",
                    accessibilityLabel: "更多设置",
                    iconSize: 14.5,
                    frameSize: 28
                ) {
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    showSettingsSheet = true
                }
            }

            if let summaryText = session.connectionPathAndRTTSummaryText {
                Button {
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    showSettingsSheet = true
                } label: {
                    HStack(spacing: 5) {
                        KoalaStatusDot(color: connectionPathDotColor, size: 5.5)
                        Text(summaryText)
                            .font(.system(size: 11, weight: .medium))
                            .monospacedDigit()
                            .foregroundStyle(DesignSystem.Colors.secondaryText)
                            .lineLimit(1)
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 2)
                    .background(DesignSystem.Colors.subtleFill)
                    .clipShape(RoundedRectangle(cornerRadius: DesignSystem.Radius.tag, style: .continuous))
                }
                .buttonStyle(.plain)
                .accessibilityLabel("连接路径与延迟：\(summaryText)")
            }
        }
        .padding(.horizontal, 14)
        .padding(.top, topButtonPadding)
        .padding(.bottom, 4)
        .frame(minHeight: barHeight)
        .background(DesignSystem.Colors.streamCanvasBlack)
    }

    // MARK: - Landscape Left & Right Safe-Area Vertical Strips

    private func landscapeLeadingBar(width: CGFloat) -> some View {
        VStack(spacing: 14) {
            streamBarIconButton(
                systemName: "mic",
                accessibilityLabel: "语音听写输入",
                isDisabled: session.isViewOnlyModeEnabled,
                iconSize: 14.5,
                frameSize: 32
            ) {
                activateDictationInput()
            }

            streamBarIconButton(
                systemName: session.isViewOnlyModeEnabled
                    ? "eye"
                    : (session.interactionMode == .trackpad ? "hand.point.up.left" : "hand.tap"),
                accessibilityLabel: session.isViewOnlyModeEnabled ? "退出观看模式" : "切换触控模式",
                isActive: session.isViewOnlyModeEnabled || session.interactionMode == .directTouch,
                iconSize: 14.5,
                frameSize: 32
            ) {
                handleTouchModeOrExitViewOnlyTap()
            }

            streamBarIconButton(
                systemName: (!session.isViewOnlyModeEnabled && isKeyboardPresented) ? "keyboard.fill" : "keyboard",
                accessibilityLabel: "开关悬浮键盘",
                isActive: !session.isViewOnlyModeEnabled && isKeyboardPresented,
                isDisabled: session.isViewOnlyModeEnabled,
                iconSize: 14.5,
                frameSize: 32
            ) {
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                isKeyboardPresented.toggle()
            }

            Spacer()
        }
        .padding(.vertical, 18)
        .frame(width: width)
        .background(DesignSystem.Colors.streamCanvasBlack)
    }

    private func landscapeTrailingBar(width: CGFloat) -> some View {
        VStack(spacing: 14) {
            streamBarIconButton(
                systemName: "arrow.up.arrow.down.square",
                accessibilityLabel: "收发文件",
                iconSize: 14.5,
                frameSize: 32
            ) {
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                session.isFileSheetPresented = true
            }

            streamBarIconButton(
                systemName: "doc.on.clipboard",
                accessibilityLabel: "粘贴手机剪贴板到 Mac",
                isDisabled: session.isViewOnlyModeEnabled,
                iconSize: 14.5,
                frameSize: 32
            ) {
                pasteClipboardToMac()
            }

            streamBarIconButton(
                systemName: "square.stack.3d.up",
                accessibilityLabel: "Mac 应用栈与窗口",
                isDisabled: session.isViewOnlyModeEnabled,
                iconSize: 14.5,
                frameSize: 32
            ) {
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                showAppStackSheet = true
            }

            Spacer()

            if let path = session.activeConnectionPath {
                Button {
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    showSettingsSheet = true
                } label: {
                    VStack(spacing: 2) {
                        HStack(spacing: 3) {
                            KoalaStatusDot(color: connectionPathDotColor, size: 5)
                            Text(path.localizedTitle)
                                .font(.system(size: 9.5, weight: .semibold))
                                .foregroundStyle(DesignSystem.Colors.secondaryText)
                                .lineLimit(1)
                        }
                        Text(session.formattedRTTDisplayText)
                            .font(.system(size: 9, weight: .medium))
                            .monospacedDigit()
                            .foregroundStyle(DesignSystem.Colors.tertiaryText)
                            .lineLimit(1)
                    }
                    .padding(.horizontal, 4)
                    .padding(.vertical, 4)
                    .background(DesignSystem.Colors.subtleFill)
                    .clipShape(RoundedRectangle(cornerRadius: DesignSystem.Radius.tag, style: .continuous))
                }
                .buttonStyle(.plain)
                .accessibilityLabel("连接路径与延迟：\(path.localizedTitle) \(session.formattedRTTDisplayText)")
            }

            streamBarIconButton(
                systemName: "ellipsis.circle",
                accessibilityLabel: "更多设置",
                iconSize: 15.5,
                frameSize: 32
            ) {
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                showSettingsSheet = true
            }
        }
        .padding(.vertical, 18)
        .frame(width: width)
        .background(DesignSystem.Colors.streamCanvasBlack)
    }

    private var connectionPathDotColor: Color {
        switch session.activeConnectionPath {
        case .usb, .lan:
            return DesignSystem.Colors.success
        case .relay:
            return DesignSystem.Colors.relayPathIndicator
        case nil:
            return DesignSystem.Colors.tertiaryText
        }
    }

    private func streamBarIconButton(
        systemName: String,
        accessibilityLabel: LocalizedStringResource,
        isActive: Bool = false,
        isDisabled: Bool = false,
        iconSize: CGFloat,
        frameSize: CGFloat,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: iconSize, weight: .medium))
                .foregroundStyle(
                    isDisabled
                        ? DesignSystem.Colors.tertiaryText.opacity(0.55)
                        : (isActive ? DesignSystem.Colors.accent : DesignSystem.Colors.primaryText.opacity(0.92))
                )
                .frame(width: frameSize, height: frameSize)
                .background(
                    isActive && !isDisabled
                        ? DesignSystem.Colors.accent.opacity(0.16)
                        : DesignSystem.Colors.subtleFill.opacity(isDisabled ? 0.5 : 1.0)
                )
                .clipShape(RoundedRectangle(cornerRadius: DesignSystem.Radius.control, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: DesignSystem.Radius.control, style: .continuous)
                        .strokeBorder(
                            isActive && !isDisabled
                                ? DesignSystem.Colors.accent.opacity(0.4)
                                : DesignSystem.Colors.border.opacity(isDisabled ? 0.3 : 0.65),
                            lineWidth: 0.75
                        )
                )
        }
        .buttonStyle(.plain)
        .disabled(isDisabled)
        .accessibilityLabel(Text(accessibilityLabel))
    }

    // MARK: - Actions

    private func handleTouchModeOrExitViewOnlyTap() {
        if session.isViewOnlyModeEnabled {
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            session.isViewOnlyModeEnabled = false
            isLocalZoomModeActive = session.zoomTransform.isZoomed
            showToast(String(localized: "已退出观看模式"))
        } else {
            toggleTouchMode()
        }
    }

    private func toggleTouchMode() {
        InputDebugLog.log(
            "toggleTouchMode from=\(session.interactionMode.rawValue) stack=\(Thread.callStackSymbols.prefix(14).joined(separator: " | "))"
        )
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        session.interactionMode = (session.interactionMode == .trackpad) ? .directTouch : .trackpad
        showToast(String(localized: "已切换为\(String(localized: session.interactionMode.localizedTitle))模式"))
    }

    private func activateDictationInput() {
        guard !session.isViewOnlyModeEnabled else { return }
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        isKeyboardPresented = true
        showToast(String(localized: "点击键盘右下角麦克风即可语音输入到 Mac"))
    }

    private func pasteClipboardToMac() {
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        session.pasteClipboardToMac()
    }

    private func showToast(_ text: String, duration: TimeInterval = 1.4) {
        withAnimation(.easeInOut(duration: 0.18)) {
            toastBannerText = text
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + duration) {
            if toastBannerText == text {
                withAnimation(.easeInOut(duration: 0.2)) {
                    toastBannerText = nil
                }
            }
        }
    }

    private func notifyViewportIfChanged(_ size: CGSize) {
        guard size.width > 80, size.height > 80 else { return }
        if hypot(size.width - lastSentCanvasSize.width, size.height - lastSentCanvasSize.height) < 2.0 {
            return
        }
        lastSentCanvasSize = size
        let orientation: ScreenOrientation = size.width > size.height ? .landscape : .portrait
        let scale = Double(UIScreen.main.scale)
        let maxHz = Double(max(60, UIScreen.main.maximumFramesPerSecond))
        session.updateViewport(
            ViewportConfigurationPayload(
                availableWidthPoints: Double(size.width),
                availableHeightPoints: Double(size.height),
                screenScale: scale,
                orientation: orientation,
                displaySizeTier: session.displaySizeTier,
                preferredRefreshRate: maxHz
            )
        )
    }
}
