import SwiftUI
import UIKit
import KoalaShared

public struct ConnectionHomeView: View {
    @ObservedObject public var session: KoalaSessionClient
    @StateObject private var bonjourBrowser = BonjourHostBrowser()

    private enum InputField: Hashable {
        case pairing
        case manualHostPort
    }

    /// 手动连接页 TLS-PSK 开关的来源：`automatic` 按当前输入的主机地址取默认值（非回环默认开启、回环默认关闭）；
    /// `explicit` 表示用户手动切换过或来自配对串 / 扫码，此后以用户或配对串为准，不再随地址变化改写。
    private enum TLSOverrideSource {
        case automatic
        case explicit
    }

    @State private var pairingInput: String = ""
    @State private var manualHostPort: String = "127.0.0.1:47800"
    @State private var useTLSOverride: Bool = false
    @State private var tlsOverrideSource: TLSOverrideSource = .automatic
    @State private var showQRScanner: Bool = false
    @State private var localAlertMessage: String?
    @FocusState private var focusedField: InputField?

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
                        pageHeader
                        statusBanner

                        // Pairing String & Direct Connect Section
                        VStack(alignment: .leading, spacing: 8) {
                            KoalaSectionHeader("配对与直连")

                            VStack(alignment: .leading, spacing: 12) {
                                TextField("粘贴 koala:// 配对串或密钥", text: $pairingInput)
                                    .textInputAutocapitalization(.never)
                                    .autocorrectionDisabled()
                                    .focused($focusedField, equals: .pairing)
                                    .koalaInputField()

                                HStack(spacing: 10) {
                                    Button {
                                        dismissKeyboard()
                                        // 在主线程以外读取：iOS 问「允许粘贴」时界面不会卡住。用户不允许时什么也不做。
                                        session.readClipboardTextForPairing { result in
                                            if result == .notAllowed { return }
                                            guard case .text(let clip) = result,
                                                  !clip.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                                                session.presentPairingFormatError(String(localized: "配对串格式错误：剪贴板为空，请先复制 Mac 上显示的配对串"))
                                                return
                                            }
                                            pairingInput = clip
                                            populateFieldsFromPairingIfValid(clip)
                                            session.applyPairingString(clip)
                                        }
                                    } label: {
                                        Label("粘贴", systemImage: "doc.on.clipboard")
                                            .frame(maxWidth: .infinity)
                                    }
                                    .buttonStyle(KoalaSecondaryButtonStyle())

                                    Button {
                                        dismissKeyboard()
                                        showQRScanner = true
                                    } label: {
                                        Label("扫码配对", systemImage: "qrcode.viewfinder")
                                            .frame(maxWidth: .infinity)
                                    }
                                    .buttonStyle(KoalaSecondaryButtonStyle())
                                }

                                TextField("主机与端口 (如 127.0.0.1:47800 或 Tailscale IP)", text: $manualHostPort)
                                    .textInputAutocapitalization(.never)
                                    .autocorrectionDisabled()
                                    .keyboardType(.numbersAndPunctuation)
                                    .monospacedDigit()
                                    .focused($focusedField, equals: .manualHostPort)
                                    .koalaInputField()

                                KoalaDivider()

                                Toggle(isOn: Binding(
                                    get: { useTLSOverride },
                                    set: { newValue in
                                        useTLSOverride = newValue
                                        tlsOverrideSource = .explicit
                                    }
                                )) {
                                    Text("启用 TLS-PSK 加密（局域网 / 远程必填）")
                                        .font(DesignSystem.Typography.body)
                                        .foregroundStyle(DesignSystem.Colors.primaryText)
                                }
                                .koalaToggleTint()

                                Button {
                                    connectWithCurrentInputs()
                                } label: {
                                    Text(AppBrand.connectButtonTitle)
                                        .frame(maxWidth: .infinity)
                                }
                                .buttonStyle(KoalaPrimaryButtonStyle())
                                .accessibilityLabel(AppBrand.connectButtonAccessibilityLabel)
                            }
                            .koalaCard()
                        }

                        // USB Mode Section
                        VStack(alignment: .leading, spacing: 8) {
                            KoalaSectionHeader("USB 有线")

                            VStack(alignment: .leading, spacing: 12) {
                                HStack(spacing: 10) {
                                    Label("USB 有线自动连接", systemImage: "cable.connector")
                                        .font(DesignSystem.Typography.bodyMedium)
                                        .foregroundStyle(DesignSystem.Colors.primaryText)
                                    Spacer()
                                    Toggle("", isOn: Binding(
                                        get: { session.hostStore.isUSBAutoListenEnabled },
                                        set: { enabled in
                                            session.hostStore.isUSBAutoListenEnabled = enabled
                                            if enabled {
                                                startUSBListeningWithCurrentOrSavedKey()
                                            } else {
                                                session.stopUSBAutoListener()
                                            }
                                        }
                                    ))
                                    .labelsHidden()
                                    .koalaToggleTint()
                                }

                                // String(...) keeps SwiftUI from formatting the port with a thousands separator ("47,801").
                                Text("监听本机 127.0.0.1:\(String(ProtocolConstants.defaultUSBDevicePort))，插上数据线且 Mac 运行 `serve --usb` 时自动建立低延迟画面。")
                                    .font(DesignSystem.Typography.caption)
                                    .monospacedDigit()
                                    .foregroundStyle(DesignSystem.Colors.tertiaryText)
                                    .fixedSize(horizontal: false, vertical: true)

                                Button {
                                    startUSBListeningWithCurrentOrSavedKey()
                                } label: {
                                    Text("立即启动 USB 监听")
                                        .frame(maxWidth: .infinity)
                                }
                                .buttonStyle(KoalaSecondaryButtonStyle())
                            }
                            .koalaCard()
                        }

                        // Bonjour LAN Discovery Section
                        if !bonjourBrowser.discoveredHosts.isEmpty {
                            VStack(alignment: .leading, spacing: 8) {
                                KoalaSectionHeader(
                                    "局域网发现 (Bonjour)",
                                    badge: "\(bonjourBrowser.discoveredHosts.count)"
                                )

                                VStack(spacing: 0) {
                                    ForEach(Array(bonjourBrowser.discoveredHosts.enumerated()), id: \.element.id) { index, host in
                                        if index > 0 {
                                            KoalaDivider()
                                        }
                                        Button {
                                            connectToBonjour(host)
                                        } label: {
                                            HStack(spacing: 10) {
                                                Image(systemName: "desktopcomputer")
                                                    .font(.system(size: 15, weight: .medium))
                                                    .foregroundStyle(DesignSystem.Colors.secondaryText)
                                                    .frame(width: 22)
                                                Text(host.serviceName)
                                                    .font(DesignSystem.Typography.bodyMedium)
                                                    .foregroundStyle(DesignSystem.Colors.primaryText)
                                                    .lineLimit(1)
                                                Spacer(minLength: 8)
                                                KoalaStatusTag("TLS 连接", tone: .accent)
                                                Image(systemName: "chevron.right")
                                                    .font(.system(size: 11, weight: .semibold))
                                                    .foregroundStyle(DesignSystem.Colors.tertiaryText)
                                            }
                                            .padding(.horizontal, 14)
                                            .padding(.vertical, 12)
                                            .contentShape(Rectangle())
                                        }
                                        .buttonStyle(.plain)
                                    }
                                }
                                .koalaCard(padding: 0)
                            }
                        }

                        // Saved Macs Section
                        if !session.hostStore.savedHosts.isEmpty {
                            VStack(alignment: .leading, spacing: 8) {
                                KoalaSectionHeader(
                                    "最近连接过的 Mac",
                                    badge: "\(session.hostStore.savedHosts.count)"
                                )

                                VStack(spacing: 0) {
                                    ForEach(Array(session.hostStore.savedHosts.enumerated()), id: \.element.id) { index, saved in
                                        if index > 0 {
                                            KoalaDivider()
                                        }
                                        HStack(spacing: 10) {
                                            Button {
                                                if let creds = try? saved.toPairingCredentials() {
                                                    session.applyPairingCredentials(creds)
                                                } else {
                                                    session.presentPairingFormatError(String(localized: "保存的配对密钥已损坏，请重新扫码或粘贴配对串"))
                                                }
                                            } label: {
                                                HStack(spacing: 10) {
                                                    VStack(alignment: .leading, spacing: 3) {
                                                        Text(saved.displayName)
                                                            .font(DesignSystem.Typography.bodySemibold)
                                                            .foregroundStyle(DesignSystem.Colors.primaryText)
                                                            .lineLimit(1)
                                                        Text(Self.savedHostSubtitle(saved))
                                                            .font(DesignSystem.Typography.caption)
                                                            .monospacedDigit()
                                                            .foregroundStyle(DesignSystem.Colors.tertiaryText)
                                                            .lineLimit(1)
                                                    }
                                                    Spacer(minLength: 8)
                                                    Image(systemName: "chevron.right")
                                                        .font(.system(size: 11, weight: .semibold))
                                                        .foregroundStyle(DesignSystem.Colors.tertiaryText)
                                                }
                                                .contentShape(Rectangle())
                                            }
                                            .buttonStyle(.plain)

                                            Button(role: .destructive) {
                                                session.hostStore.remove(id: saved.id)
                                            } label: {
                                                Image(systemName: "trash")
                                                    .font(.system(size: 13, weight: .medium))
                                                    .frame(width: 16, height: 16)
                                            }
                                            .buttonStyle(KoalaDangerButtonStyle(compact: true))
                                        }
                                        .padding(.horizontal, 14)
                                        .padding(.vertical, 12)
                                    }
                                }
                                .koalaCard(padding: 0)
                            }
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.top, 12)
                    .padding(.bottom, 24)
                }
            }
            // Dragging the page or tapping 完成 above the keyboard puts the keyboard away.
            .scrollDismissesKeyboard(.immediately)
            .toolbar(.hidden, for: .navigationBar)
            .toolbar {
                ToolbarItemGroup(placement: .keyboard) {
                    Spacer()
                    Button("完成") {
                        UIApplication.shared.sendAction(
                            #selector(UIResponder.resignFirstResponder),
                            to: nil,
                            from: nil,
                            for: nil
                        )
                    }
                    .foregroundStyle(DesignSystem.Colors.primaryText)
                }
            }
            .onAppear {
                bonjourBrowser.startBrowsing()
            }
            .onDisappear {
                bonjourBrowser.stopBrowsing()
            }
            .onChange(of: pairingInput) { _, newValue in
                populateFieldsFromPairingIfValid(newValue)
            }
            .onChange(of: manualHostPort) { _, newValue in
                applyDefaultTLSOverrideIfAutomatic(forManualHostPort: newValue)
            }
            .sheet(isPresented: $showQRScanner) {
                NavigationStack {
                    QRCodeScannerSheet { scanned in
                        showQRScanner = false
                        pairingInput = scanned
                        populateFieldsFromPairingIfValid(scanned)
                        session.applyPairingString(scanned)
                    }
                    .navigationTitle("扫描 Mac 配对二维码")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("关闭") { showQRScanner = false }
                                .foregroundStyle(DesignSystem.Colors.primaryText)
                        }
                    }
                }
            }
            .alert("连接提示", isPresented: Binding(
                get: { localAlertMessage != nil },
                set: { if !$0 { localAlertMessage = nil } }
            )) {
                Button("确定", role: .cancel) { localAlertMessage = nil }
            } message: {
                Text(localAlertMessage ?? "")
            }
        }
    }

    // MARK: - Left-Aligned Magpie Page Header

    private var pageHeader: some View {
        HStack(alignment: .center, spacing: 12) {
            Image(AppBrand.markImageName)
                .resizable()
                .scaledToFill()
                .frame(width: 42, height: 42)
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(DesignSystem.Colors.border, lineWidth: DesignSystem.Border.width)
                )
                .shadow(
                    color: DesignSystem.Colors.cardShadow,
                    radius: DesignSystem.Shadow.cardBlur,
                    x: DesignSystem.Shadow.cardX,
                    y: DesignSystem.Shadow.cardY
                )
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 3) {
                Text(AppBrand.displayName)
                    .font(DesignSystem.Typography.pageTitle)
                    .foregroundStyle(DesignSystem.Colors.primaryText)

                HStack(spacing: 6) {
                    KoalaStatusDot(color: headerStatusDotColor, size: 7)
                    Text(headerStatusText)
                        .font(DesignSystem.Typography.caption)
                        .monospacedDigit()
                        .foregroundStyle(DesignSystem.Colors.tertiaryText)
                        .lineLimit(1)
                }
            }

            Spacer(minLength: 0)
        }
        .padding(.top, 4)
    }

    private var headerStatusDotColor: Color {
        switch session.connectionState {
        case .connected:
            return DesignSystem.Colors.success
        case .connecting, .reconnecting:
            return DesignSystem.Colors.warning
        case .listeningUSB:
            return session.isLANBackoffReconnectActive ? DesignSystem.Colors.warning : DesignSystem.Colors.tertiaryText
        case .disconnected, .failed:
            return session.sessionTakeover != nil ? DesignSystem.Colors.warning : DesignSystem.Colors.tertiaryText
        }
    }

    private var headerStatusText: LocalizedStringResource {
        switch session.connectionState {
        case .connected:
            if let summary = session.connectionPathAndRTTSummaryText {
                return "已连接 · \(summary)"
            }
            return "已连接"
        case .connecting(let target):
            if session.isRelayLegInFlight && session.forceRelayMode {
                return "正在通过中继连接 \(target)"
            }
            return "正在连接 \(target)"
        case .reconnecting:
            return "正在重试连接"
        case .listeningUSB(let port):
            if session.isLANBackoffReconnectActive {
                return "重试中 · USB 监听 :\(String(port))"
            }
            return "未连接 · USB 监听 :\(String(port))"
        case .disconnected, .failed:
            if session.sessionTakeover != nil {
                return "已被另一台设备接管"
            }
            if let relayHost = session.effectiveRelayConfiguration?.hostName {
                return "未连接 · 中继 \(relayHost)"
            }
            return "未连接"
        }
    }

    // MARK: - Status Banners

    @ViewBuilder
    private var statusBanner: some View {
        let hasFailure = session.lastConnectionError != nil && !session.connectionState.isConnected
        let takeoverMessage = session.connectionState.isConnected ? nil : session.sessionTakeoverMessage
        let hasActiveStateBanner: Bool = {
            switch session.connectionState {
            case .connecting, .listeningUSB, .reconnecting, .connected:
                return true
            case .failed:
                return session.lastConnectionError == nil
            case .disconnected:
                return false
            }
        }()

        if hasFailure || hasActiveStateBanner || takeoverMessage != nil {
            VStack(alignment: .leading, spacing: 10) {
                if let takeoverMessage {
                    sessionTakeoverCard(message: takeoverMessage)
                }
                if let failure = session.lastConnectionError, !session.connectionState.isConnected {
                    connectionErrorCard(message: failure.message, canRetry: failure.canRetry)
                }

                switch session.connectionState {
                case .disconnected:
                    EmptyView()
                case .connected:
                    HStack(spacing: 10) {
                        KoalaStatusTag(
                            verbatim: session.activeConnectionPath?.localizedTitle ?? String(localized: "已连接"),
                            tone: .success,
                            showDot: true
                        )
                        Text("当前路径：\(session.activeConnectionPath?.localizedTitle ?? String(localized: "直连")) · RTT \(session.formattedRTTDisplayText)")
                            .font(DesignSystem.Typography.bodyMedium)
                            .monospacedDigit()
                            .foregroundStyle(DesignSystem.Colors.primaryText)
                            .lineLimit(1)
                    }
                    .koalaCard(padding: 12)
                case .connecting(let target):
                    HStack(spacing: 10) {
                        ProgressView()
                            .controlSize(.small)
                            .tint(DesignSystem.Colors.primaryText)
                        KoalaStatusTag("连接中", tone: .warning, showDot: true)
                        Text(connectingBannerText(target: target))
                            .font(DesignSystem.Typography.bodyMedium)
                            .monospacedDigit()
                            .foregroundStyle(DesignSystem.Colors.primaryText)
                            .lineLimit(2)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .koalaCard(padding: 12)
                case .listeningUSB(let port):
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: 8) {
                            KoalaStatusTag(
                                session.isLANBackoffReconnectActive ? "重试中" : "USB 就绪",
                                tone: session.isLANBackoffReconnectActive ? .warning : .success,
                                showDot: true
                            )
                            Text(session.usbListeningBannerTitle)
                                .font(DesignSystem.Typography.bodySemibold)
                                .foregroundStyle(DesignSystem.Colors.primaryText)
                                .lineLimit(1)
                        }
                        Text(session.usbListeningBannerSubtitle)
                            .font(DesignSystem.Typography.caption)
                            .foregroundStyle(DesignSystem.Colors.secondaryText)
                            .fixedSize(horizontal: false, vertical: true)
                        Text("本地 USB 监听端口：127.0.0.1:\(String(port))")
                            .font(DesignSystem.Typography.caption)
                            .monospacedDigit()
                            .foregroundStyle(DesignSystem.Colors.tertiaryText)
                        if !session.isPhoneNetworkUnavailable,
                           session.isLANBackoffReconnectActive,
                           let knownState = session.lastKnownMacState,
                           session.lastConnectionError?.message != knownState.displayText {
                            Text(knownState.displayText)
                                .font(DesignSystem.Typography.caption)
                                .foregroundStyle(DesignSystem.Colors.secondaryText)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .koalaCard(padding: 12)
                case .reconnecting(let reason):
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(spacing: 10) {
                            ProgressView()
                                .controlSize(.small)
                                .tint(DesignSystem.Colors.primaryText)
                            KoalaStatusTag("重连中", tone: .warning, showDot: true)
                            Text("正在自动重连（\(reason)）...")
                                .font(DesignSystem.Typography.caption)
                                .foregroundStyle(DesignSystem.Colors.secondaryText)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        if !session.isPhoneNetworkUnavailable,
                           let knownState = session.lastKnownMacState,
                           session.lastConnectionError?.message != knownState.displayText {
                            Text(knownState.displayText)
                                .font(DesignSystem.Typography.caption)
                                .foregroundStyle(DesignSystem.Colors.secondaryText)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .koalaCard(padding: 12)
                case .failed(let msg):
                    if session.lastConnectionError == nil {
                        connectionErrorCard(message: msg, canRetry: false)
                    }
                }
            }
        }
    }

    private func connectingBannerText(target: String) -> String {
        let base = session.isRelayLegInFlight && session.forceRelayMode
            ? String(localized: "正在通过中继连接 \(target)")
            : String(localized: "正在连接 \(target)")
        guard let stage = session.connectionDiagnosticsSnapshot.displayStage else {
            return "\(base)..."
        }
        return "\(base) · \(stage.displayTitle)"
    }

    /// Protocol 11: another device took over this phone's session. Nothing reconnects until the user acts.
    private func sessionTakeoverCard(message: String) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .center, spacing: 8) {
                KoalaStatusTag("已被接管", tone: .warning, showDot: true)
                Spacer(minLength: 8)
                Button("重新连接") {
                    session.reconnectAfterSessionTakeover()
                }
                .buttonStyle(KoalaPrimaryButtonStyle(compact: true))
            }
            Text(message)
                .font(DesignSystem.Typography.caption)
                .foregroundStyle(DesignSystem.Colors.secondaryText)
                .fixedSize(horizontal: false, vertical: true)
        }
        .koalaCard(padding: 12)
    }

    private func connectionErrorCard(message: String, canRetry: Bool) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .center, spacing: 8) {
                KoalaStatusTag("连接失败", tone: .danger, showDot: true)
                Spacer(minLength: 8)
                if canRetry {
                    Button("重试") {
                        session.retryLastDirectConnection()
                    }
                    .buttonStyle(KoalaPrimaryButtonStyle(compact: true))
                }
            }
            Text(message)
                .font(DesignSystem.Typography.caption)
                .foregroundStyle(DesignSystem.Colors.secondaryText)
                .fixedSize(horizontal: false, vertical: true)
            if let failure = session.connectionDiagnosticsSnapshot.displayedFailure {
                Text("失败阶段：\(failure.path.localizedTitle) · \(failure.stage.displayTitle)")
                    .font(DesignSystem.Typography.caption)
                    .foregroundStyle(DesignSystem.Colors.tertiaryText)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .koalaCard(padding: 12)
    }

    static func savedHostSubtitle(_ saved: SavedMacHost) -> String {
        let hostText = saved.host.contains(":") ? "[\(saved.host)]:\(String(saved.port))" : "\(saved.host):\(String(saved.port))"
        let relaySuffix = saved.relayConfiguration != nil ? " · " + String(localized: "中继已配置") : ""
        if PairingCredentials.isLoopbackHost(saved.host) {
            return String(localized: "\(hostText) · USB 自动连接\(relaySuffix)")
        }
        let modeText = saved.useTLS ? "TLS-PSK" : String(localized: "明文直连")
        if saved.usbAvailable {
            return String(localized: "\(hostText) · \(modeText)（失败回退 USB）\(relaySuffix)")
        }
        return "\(hostText) · \(modeText)\(relaySuffix)"
    }

    private func dismissKeyboard() {
        focusedField = nil
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
    }

    /// 手动输入非回环主机（局域网 / Tailscale 等直连）时默认开启 TLS-PSK：Mac 端 `serve --lan` 强制 TLS-PSK，
    /// 非回环直连只有开启 TLS 才能连上；回环地址（默认 `serve` 与 USB）的监听器不支持 TLS，保持默认关闭。
    static func defaultUseTLSOverride(forManualHostPort raw: String) -> Bool {
        let (host, _) = PairingCredentials.parseHostAndPort(raw)
        return !PairingCredentials.isLoopbackHost(host)
    }

    /// 仅在开关仍为自动默认时，按主机地址更新默认值；用户手动改过或来自配对串时保持不动。
    private func applyDefaultTLSOverrideIfAutomatic(forManualHostPort raw: String) {
        guard tlsOverrideSource == .automatic else { return }
        useTLSOverride = Self.defaultUseTLSOverride(forManualHostPort: raw)
    }

    private func populateFieldsFromPairingIfValid(_ raw: String) {
        guard raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().hasPrefix("koala://"),
              let parsed = try? PairingCredentials.parse(pairingString: raw) else {
            return
        }
        if parsed.host.contains(":") {
            manualHostPort = "[\(parsed.host)]:\(parsed.port)"
        } else {
            manualHostPort = "\(parsed.host):\(parsed.port)"
        }
        // 配对串自带 tls 标志：以配对串为准，不被主机地址触发的默认值覆盖。
        useTLSOverride = parsed.useTLS
        tlsOverrideSource = .explicit
    }

    private func connectWithCurrentInputs() {
        dismissKeyboard()
        let (host, port) = PairingCredentials.parseHostAndPort(manualHostPort)
        let trimmedPairing = pairingInput.trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            var creds: PairingCredentials
            if !trimmedPairing.isEmpty {
                let parsed = try PairingCredentials.parse(
                    pairingString: trimmedPairing,
                    fallbackHost: host,
                    fallbackPort: port,
                    fallbackTLS: useTLSOverride
                )
                creds = parsed
                let hostChanged = host.caseInsensitiveCompare(parsed.host) != .orderedSame
                creds.host = host
                creds.port = port
                creds.useTLS = useTLSOverride
                if hostChanged && !PairingCredentials.isLoopbackHost(host) {
                    // 用户手动改成了非回环地址（如局域网或 Tailscale IP），按新地址直连。
                    creds.usbAvailable = false
                }
            } else if var recent = session.hostStore.mostRecentCredentials {
                let hostChanged = host.caseInsensitiveCompare(recent.host) != .orderedSame
                recent.host = host
                recent.port = port
                recent.useTLS = useTLSOverride
                if hostChanged && !PairingCredentials.isLoopbackHost(host) {
                    recent.usbAvailable = false
                }
                creds = recent
            } else {
                session.presentPairingFormatError(String(localized: "首次连接请粘贴或扫描 Mac 上显示的配对串"))
                return
            }
            session.applyPairingCredentials(creds)
        } catch {
            session.presentPairingFormatError(ConnectionErrorFormatter.localizedText(error))
        }
    }

    private func startUSBListeningWithCurrentOrSavedKey() {
        // Starting USB listening by hand is the user's decision to connect again after a takeover.
        session.clearSessionTakeover()
        let trimmedPairing = pairingInput.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedPairing.isEmpty {
            do {
                let parsed = try PairingCredentials.parse(pairingString: trimmedPairing)
                session.hostStore.upsert(from: parsed)
                session.startUSBAutoListener(port: parsed.usbPort, secretKey: parsed.secretKey)
            } catch {
                session.presentPairingFormatError(ConnectionErrorFormatter.localizedText(error))
            }
        } else if let saved = session.hostStore.mostRecentCredentials {
            session.startUSBAutoListener(port: saved.usbPort, secretKey: saved.secretKey)
        } else {
            session.startUSBAutoListener()
        }
    }

    private func connectToBonjour(_ host: DiscoveredBonjourHost) {
        let keyData: Data?
        if !pairingInput.isEmpty, let parsed = try? PairingCredentials.parse(pairingString: pairingInput) {
            keyData = parsed.secretKey
        } else {
            keyData = session.hostStore.mostRecentCredentials?.secretKey
        }
        guard let secret = keyData else {
            localAlertMessage = String(localized: "连接局域网 Mac 前请先粘贴或扫码输入一次配对串密钥。")
            return
        }
        session.connectToBonjourEndpoint(host.endpoint, serviceName: host.serviceName, secretKey: secret, useTLS: true)
    }
}
