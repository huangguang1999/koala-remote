import Foundation
import UIKit
import Network
import OSLog
import Combine
import CryptoKit
import QuartzCore
import KoalaShared

@MainActor
public final class KoalaSessionClient: ObservableObject {
    public enum ConnectionState: Equatable {
        case disconnected
        case connecting(String)
        case listeningUSB(UInt16)
        case connected(DisplayConfigurationPayload)
        case reconnecting(String)
        case failed(String)

        public var isConnected: Bool {
            if case .connected = self { return true }
            return false
        }

        public var isConnecting: Bool {
            if case .connecting = self { return true }
            return false
        }

        public var isListeningUSB: Bool {
            if case .listeningUSB = self { return true }
            return false
        }

        fileprivate var logName: String {
            switch self {
            case .disconnected: return "disconnected"
            case .connecting: return "connecting"
            case .listeningUSB: return "listeningUSB"
            case .connected: return "connected"
            case .reconnecting: return "reconnecting"
            case .failed: return "failed"
            }
        }
    }

    internal enum RetryTarget {
        case credentials(PairingCredentials)
        case bonjour(endpoint: NWEndpoint, serviceName: String, secretKey: Data, useTLS: Bool)
    }

    /// 跨多次 USB 握手共享的选 Mac 状态（协议 8 keyHint 匹配与协议 7 无 hint 轮换、提示去重）。
    @MainActor
    final class USBKeySelectionRuntime {
        /// 放弃后沉寂超过该时长才视为「重新插线」：必须大于 Mac 端未认证退避上限 30 秒，
        /// 否则插着未配对 Mac 时会被 30 秒一次的重连反复重置成死循环提示。
        static let replugQuietWindowSeconds: TimeInterval = 45
        private let selector = USBKeySelector()
        private var state = USBKeySelectorState()
        private var selectedCandidate: MacKeyHintCandidate?
        private var lastDecisionWasHintBased = false
        private var lastDecisionUptime: TimeInterval?
        /// 已判定插着的 Mac 未配对（或 keyHint 命中的 Mac 认证被拒）：在重新插线或回到前台前不再试探握手。
        private var abandonedUntilReplug = false

        func decide(
            candidates: [MacKeyHintCandidate],
            keyHint: Data?,
            serverNonce: Data,
            activeAuthenticatedMacID: String?,
            isNewPlugOpportunity: Bool = false
        ) -> USBKeySelection {
            let now = ProcessInfo.processInfo.systemUptime
            if isNewPlugOpportunity {
                prepareForForeground()
            } else if let last = lastDecisionUptime,
                      now - last >= Self.replugQuietWindowSeconds {
                // 长时间没有握手尝试，视为重新插线：恢复轮换并允许一次新的提示。
                prepareForForeground()
            }
            lastDecisionUptime = now
            lastDecisionWasHintBased = (keyHint?.isEmpty == false)
            if abandonedUntilReplug {
                selectedCandidate = nil
                return .abandon(notice: nil)
            }
            let decision = selector.decide(
                keyHint: keyHint,
                serverNonce: serverNonce,
                candidates: candidates,
                activeAuthenticatedMacID: activeAuthenticatedMacID,
                state: &state
            )
            if case .use(let candidateID) = decision {
                selectedCandidate = candidates.first(where: { $0.id == candidateID })
            } else {
                selectedCandidate = nil
            }
            return decision
        }

        var usedKeyHintForCurrentDecision: Bool { lastDecisionWasHintBased }

        func takeSelectedCandidate() -> MacKeyHintCandidate? {
            defer { selectedCandidate = nil }
            return selectedCandidate
        }

        func reset() {
            state.reset()
            selectedCandidate = nil
            abandonedUntilReplug = false
        }

        func prepareForForeground() {
            state.prepareForForeground()
            abandonedUntilReplug = false
            state.notifiedMismatchForMacID = nil
            lastDecisionUptime = nil
        }

        var isAbandoned: Bool { abandonedUntilReplug }

        /// keyHint 命中的 Mac 认证被拒或未配对：标记放弃直到重新插线或回到前台。
        func markAbandonedUntilReplug() {
            abandonedUntilReplug = true
            selectedCandidate = nil
        }

        func snapshotState() -> USBKeySelectorState {
            state
        }

        func hasRemainingRotationCandidates(_ candidates: [MacKeyHintCandidate]) -> Bool {
            selector.hasRemainingRotationCandidates(candidates: candidates, state: state)
        }

        func rotationExhausted() -> Bool {
            state.rotationExhausted
        }

        func seedForTesting(_ state: USBKeySelectorState) {
            self.state = state
        }

        /// 已知插线 Mac 之后（例如通过 keyHint 匹配）清掉上一台的去重标记。
        func clearUnpairedNoticeFlag() {
            state.notifiedUnpaired = false
        }

        func clearMismatchNoticeFlag() {
            state.notifiedMismatchForMacID = nil
        }

        /// 无 keyHint 轮换全部失败时调用：标记耗尽并返回一次「还没配对」提示。
        func exhaustRotation() -> USBSelectionNotice? {
            state.rotationExhausted = true
            guard !state.notifiedUnpaired else { return nil }
            state.notifiedUnpaired = true
            return .unpaired
        }
    }

    /// 自动选择密钥的 USB 入站握手在探测阶段（等待认证挑战）所需的上下文。
    @MainActor
    final class USBAutoProbeContext {
        let channel: ClientSessionTransportChannel
        let helloProtocolVersion: UInt16
        var isResolved = false
        var timeoutTask: Task<Void, Never>?

        init(channel: ClientSessionTransportChannel, helloProtocolVersion: UInt16) {
            self.channel = channel
            self.helloProtocolVersion = helloProtocolVersion
        }
    }

    /// 跟踪局域网/中继并发竞速期间的单条候选链路上下文，隔离各自的挑战随机数、超时任务与回环桥接生命周期。
    @MainActor
    final class CandidateLegContext {
        let attemptIdentifier: UInt64
        let leg: ConnectionRaceLeg
        let isTLS: Bool
        var channel: ClientSessionTransportChannel?
        var relayBridge: PhoneRelayBridging?
        var attemptState: ChannelAttemptState?
        var hasReachedReady: Bool = false
        var isAuthenticated: Bool = false
        var hasResolvedTerminalFailure: Bool = false
        var isCancelled: Bool = false
        var isRelayPaired: Bool = false
        var serverNonce: Data = Data()
        var clientNonce: Data = Data()
        var authTimeoutTask: Task<Void, Never>?

        init(attemptIdentifier: UInt64, leg: ConnectionRaceLeg, isTLS: Bool) {
            self.attemptIdentifier = attemptIdentifier
            self.leg = leg
            self.isTLS = isTLS
        }

        func cancelAndCleanup() {
            guard !isCancelled else { return }
            isCancelled = true
            hasResolvedTerminalFailure = true
            attemptState?.promotionGate.rejectAndClear()
            attemptState = nil
            authTimeoutTask?.cancel()
            authTimeoutTask = nil
            SecureZeroing.wipe(&serverNonce)
            SecureZeroing.wipe(&clientNonce)
            let oldChannel = channel
            channel = nil
            oldChannel?.close()
            let oldBridge = relayBridge
            relayBridge = nil
            oldBridge?.stop()
        }
    }

    /// 网络路径快照同时记录物理接口与其他接口。VPN 隧道本身 satisfied 不代表手机仍有物理网络。
    internal struct NetworkPathSnapshot: Equatable, Sendable {
        let status: NWPath.Status
        let primaryInterfaceSignature: String
        let hasPhysicalInterface: Bool
        let physicalInterfaceSignature: String
        let otherInterfaceSignature: String

        /// 唯一的手机有无网络判定；requiresConnection 只要仍有物理接口就允许发起连接。
        var isNetworkUnavailable: Bool {
            status == .unsatisfied || !hasPhysicalInterface
        }

        init(
            status: NWPath.Status,
            primaryInterfaceSignature: String,
            hasPhysicalInterface: Bool,
            physicalInterfaceSignature: String,
            otherInterfaceSignature: String = "none"
        ) {
            self.status = status
            self.primaryInterfaceSignature = primaryInterfaceSignature
            self.hasPhysicalInterface = hasPhysicalInterface
            self.physicalInterfaceSignature = physicalInterfaceSignature
            self.otherInterfaceSignature = otherInterfaceSignature
        }

        init(path: NWPath) {
            let physicalTypes: Set<NWInterface.InterfaceType> = [.wifi, .cellular, .wiredEthernet]
            let physicalInterfaces = path.availableInterfaces.filter { physicalTypes.contains($0.type) }
            let otherInterfaces = path.availableInterfaces.filter { !physicalTypes.contains($0.type) }
            self.status = path.status
            self.primaryInterfaceSignature = Self.interfaceSignature(
                path.availableInterfaces.first.map { [$0] } ?? []
            )
            self.hasPhysicalInterface = !physicalInterfaces.isEmpty
            self.physicalInterfaceSignature = Self.interfaceSignature(physicalInterfaces)
            self.otherInterfaceSignature = Self.interfaceSignature(otherInterfaces)
        }

        private static func interfaceSignature(_ interfaces: [NWInterface]) -> String {
            let signature = interfaces
                .map { "\($0.type):\($0.name)" }
                .sorted()
                .joined(separator: ",")
            return signature.isEmpty ? "none" : signature
        }
    }

    internal typealias DirectChannelFactory = (PairingCredentials) throws -> ClientSessionTransportChannel
    internal typealias LegChannelFactory = (ConnectionRaceLeg, PairingCredentials) throws -> ClientSessionTransportChannel
    /// 生产环境每次创建 `HardwareVideoDecoder`；单测注入可控的解码器。
    internal typealias VideoDecoderFactory = () -> SessionVideoDecoding
    /// 无中继配置的 Bonjour 单通道连接：单测注入内存通道，生产环境为 nil，使用 `NWConnection`。
    internal typealias BonjourChannelFactory = (NWEndpoint, NWParameters) -> ClientSessionTransportChannel
    internal typealias PhoneRelayBridgeFactory = (
        RelayConfiguration,
        String,
        TimeInterval,
        TimeInterval
    ) -> PhoneRelayBridging

    public nonisolated static let directConnectAuthenticationTimeoutSeconds: TimeInterval = 8.0
    public nonisolated static let relayConnectMinimumAuthenticationTimeoutSeconds: TimeInterval = 16.0
    public nonisolated static let defaultUSBRelayGracePeriodSeconds: TimeInterval = 2.0
    public nonisolated static let defaultUSBListenerRetryBudgetSeconds: TimeInterval = 3.0
    public nonisolated static let defaultUSBListenerInitialRetryDelaySeconds: TimeInterval = 0.2
    public nonisolated static let defaultFastReconnectDelaySeconds: TimeInterval = 1.5
    public nonisolated static let defaultBackoffReconnectIntervalsSeconds: [TimeInterval] = [2.0, 4.0, 8.0, 16.0, 30.0]
    internal static let maxLiveSessionReconnectAttempts: Int = 3
    internal static let networkLogger = Logger(subsystem: KoalaIdentifiers.logSubsystem, category: "network")
    internal static let sessionLogger = Logger(subsystem: KoalaIdentifiers.logSubsystem, category: "session")

    @Published public internal(set) var connectionState: ConnectionState = .disconnected {
        didSet {
            if oldValue != connectionState {
                // 切换 Mac 的进行中状态只在连接/重连/监听过程中保留，稳定或失败后清掉。
                switch connectionState {
                case .connected, .failed, .disconnected:
                    switchingMacHostID = nil
                case .connecting, .reconnecting, .listeningUSB:
                    break
                }
            }
            guard oldValue != connectionState else { return }
            Self.sessionLogger.notice(
                "state \(oldValue.logName, privacy: .public) -> \(self.connectionState.logName, privacy: .public) path=\(self.activeConnectionPath?.rawValue ?? self.connectionDiagnosticsSnapshot.displayPath?.rawValue ?? "none", privacy: .public)"
            )
        }
    }
    @Published public internal(set) var lastConnectionError: DirectConnectionFailure?
    @Published public internal(set) var displayConfiguration: DisplayConfigurationPayload?
    @Published public internal(set) var activeSessionSupportsDisplaySources = false
    @Published public internal(set) var availablePhysicalDisplays: [PhysicalDisplayInfo] = []
    @Published public internal(set) var currentDisplaySourceTarget: DisplaySourceTarget = .virtualDisplay
    @Published public internal(set) var isDisplaySourceSwitching = false {
        didSet {
            if oldValue, !isDisplaySourceSwitching {
                systemAuthorizationPromptDisplaySourceSwitchDidEnd()
            }
        }
    }
    @Published public internal(set) var displaySourceNotice: DisplaySourceNotice?
    @Published public internal(set) var pointerPositionInDisplay: CGPoint = CGPoint(x: 260, y: 500)
    @Published public internal(set) var cursorShape: CursorShapePayload?
    @Published public var zoomTransform: ViewportZoomTransform = .identity
    /// 是否强制跳过局域网只走中继（支持 `--force-relay` 启动参数与测试注入）。
    @Published public var forceRelayMode: Bool
    public static let viewOnlyModeBlockedNoticeText = String(localized: "观看模式下不发送到 Mac")
    public static let viewOnlyTouchIgnoredNoticeText = String(localized: "观看模式：触摸不会发给 Mac")
    public static let viewOnlyTouchNoticeMinimumIntervalSeconds: TimeInterval = 10.0

    /// Remembered across launches: iOS can terminate the app in the background, and falling back to the
    /// default on relaunch looked to the user as if the touch mode had switched by itself.
    @Published public var interactionMode: TouchInteractionMode {
        didSet {
            guard interactionMode != oldValue else { return }
            userDefaults.set(interactionMode.rawValue, forKey: Self.interactionModeDefaultsKey)
            InputDebugLog.log("interactionMode \(oldValue.rawValue) -> \(interactionMode.rawValue)")
        }
    }
    /// 观看模式（只看不操作）：跨重启持久化，与 `interactionMode` 相互独立。
    @Published public var isViewOnlyModeEnabled: Bool {
        willSet {
            guard newValue != isViewOnlyModeEnabled else { return }
            if newValue {
                releaseActiveDragAndDiscardPendingPointerInputBeforeViewOnlyBlock()
            }
        }
        didSet {
            guard isViewOnlyModeEnabled != oldValue else { return }
            userDefaults.set(isViewOnlyModeEnabled, forKey: Self.viewOnlyModeDefaultsKey)
            InputDebugLog.log("isViewOnlyModeEnabled \(oldValue) -> \(isViewOnlyModeEnabled)")
            if isViewOnlyModeEnabled {
                displayLink?.invalidate()
                displayLink = nil
                discardPendingClipboardReadForUserAction()
            } else {
                startPointerDisplayLinkIfNeeded()
            }
            notifyViewOnlyModeObservers()
        }
    }
    @Published public var displaySizeTier: DisplaySizeTier {
        didSet {
            guard displaySizeTier != oldValue else { return }
            userDefaults.set(Int(displaySizeTier.rawValue), forKey: Self.displaySizeTierDefaultsKey)
            if var viewport = pendingViewport, viewport.displaySizeTier != displaySizeTier {
                viewport.displaySizeTier = displaySizeTier
                pendingViewport = viewport
            }
        }
    }
    @Published public var qualityPreset: VideoQualityPreset {
        didSet {
            guard qualityPreset != oldValue else { return }
            userDefaults.set(Int(qualityPreset.rawValue), forKey: Self.qualityPresetDefaultsKey)
        }
    }
    @Published public var isMacAudioPlaybackEnabled: Bool {
        didSet {
            guard isMacAudioPlaybackEnabled != oldValue else { return }
            userDefaults.set(isMacAudioPlaybackEnabled, forKey: Self.macAudioPlaybackDefaultsKey)
            updateMacAudioRequestAndPlayback()
        }
    }
    @Published public var isBackgroundPictureInPictureEnabled: Bool {
        didSet {
            guard isBackgroundPictureInPictureEnabled != oldValue else { return }
            userDefaults.set(
                isBackgroundPictureInPictureEnabled,
                forKey: Self.backgroundPictureInPictureDefaultsKey
            )
            updatePictureInPictureAutomaticStartAvailability(stopReason: .settingDisabled)
            if isBackgroundPictureInPictureEnabled {
                MacAudioSessionPreparer.prepareForPictureInPicture()
            } else if isAppInBackground {
                performLegacyBackgroundSessionFlow()
            }
        }
    }
    @Published public internal(set) var macAudioStatistics = MacAudioPlaybackStatistics()
    @Published public var isFileSheetPresented = false
    @Published public internal(set) var remoteWindows: [WindowInformation] = []
    @Published public internal(set) var runningApplications: [RunningApplicationInfo] = []
    @Published public internal(set) var latestRTTMilliseconds: Double = 0
    @Published public internal(set) var hasMeasuredRTT: Bool = false
    @Published public internal(set) var liveFramesPerSecond: Int = 0
    @Published public internal(set) var liveReceiveBitrateMbps: Double = 0
    @Published private(set) var connectionDiagnosticsSnapshot: ConnectionDiagnosticsSnapshot = .empty
    /// 当前已认证会话所走的实际路径（`USB` / `局域网` / `中继`）。
    @Published public internal(set) var activeConnectionPath: SessionConnectionPath? {
        didSet { updateReceiveGateSnapshot() }
    }
    /// 最近一次中继链路返回的标准化错误，供设置页展示中继状态（不含令牌）。
    @Published public internal(set) var lastRelayConnectionError: RelayConnectionError?
    /// 当前是否有中继候选链路正在连接或认证中。
    @Published public internal(set) var isRelayLegInFlight: Bool = false
    /// A message from the Mac about pulling a window or app that the user should see: a failure, or the
    /// display being widened because the window cannot shrink to the phone width. Routine successes stay silent.
    @Published public internal(set) var windowActionNotice: WindowActionNotice?
    /// 最近一次 USB 自动选 Mac 的提示文本（供测试与诊断，界面经 windowActionNotice toast 展示）。
    internal var usbAutoSelectionNoticeText: String?
    /// 设置页「Mac」分组里正在切换的目标 Mac id（供行内显示进行中状态）。
    @Published public private(set) var switchingMacHostID: String?
    /// Live Mac lock-screen & permission status pushed by the server right after auth and on every change.
    @Published public internal(set) var macStatus: MacStatusPayload?
    /// From protocol 10: the banner about a macOS authorization prompt on the Mac
    /// (`KoalaSessionClient+SystemAuthorizationPrompt.swift`).
    @Published public internal(set) var systemAuthorizationPromptBanner: SystemAuthorizationPromptBanner?
    internal var systemAuthorizationPromptTracking = SystemAuthorizationPromptTracking()
    internal var systemAuthorizationPromptReturnOfferCancellation: (() -> Void)?
    internal var systemAuthorizationPromptTimerSchedulerForTesting:
        ((TimeInterval, @escaping @MainActor () -> Void) -> () -> Void)?
    /// 当前 Mac 最近一次明确告知的睡眠、关机、服务停止或采集权限状态，跨 App 重启保留。
    @Published public internal(set) var lastKnownMacState: LastKnownMacState?
    /// From protocol 11: set when the Mac reports that another device took over this phone's session. While it
    /// is set the phone makes no connection on its own (`KoalaSessionClient+SessionTakeover.swift`).
    @Published public internal(set) var sessionTakeover: SessionTakeoverNotice?
    /// Tests set this to hold back the main-actor task of a `sessionTakenOver` notice, so that the disconnect
    /// that follows it runs first.
    internal var sessionTakenOverNoticeDelayNanosecondsForTesting: UInt64 = 0
    /// Sent to a Mac on protocol 11 or later with the authentication response (`PhoneInstallationIdentifier`).
    internal nonisolated let installationIdentifier: Data
    @Published public internal(set) var isAccessibilityBannerDismissed: Bool = false
    @Published public internal(set) var isUnlockingMac: Bool = false
    @Published public internal(set) var latestUnlockFeedback: UnlockMacFeedback?
    /// 当从局域网直连失败回退到 USB 监听时为 true，供等待框展示兼顾局域网与 USB 的提示文案。
    @Published public internal(set) var isFallbackToUSBFromDirectConnect: Bool = false
    /// 当断线后处于持续退避重试局域网状态时为 true。
    @Published public internal(set) var isLANBackoffReconnectActive: Bool = false

    public let hostStore: SavedHostStore

    /// App 生命周期内唯一的视频视图；SwiftUI 只负责把它挂载到临时容器。
    public let streamSurfaceView = StreamSurfaceUIView(frame: .zero)
    internal private(set) var surfaceMountChangeCountForTesting = 0
    internal weak var surfaceView: StreamSurfaceUIView?
    private var decoder: SessionVideoDecoding
    private let makeVideoDecoder: VideoDecoderFactory
    internal private(set) var decoderGeneration: UInt64 = 0
    internal var activeChannel: MessageTransportChannel? {
        didSet { updateReceiveGateSnapshot() }
    }
    internal var activeRelayBridge: PhoneRelayBridging?
    internal var racePlanner: ConnectionRacePlanner
    private var diagnosticsRecorder = ConnectionDiagnosticsRecorder()
    internal var candidateLegs: [ConnectionRaceLeg: CandidateLegContext] = [:]
    /// 所有由会话创建且尚未停止的中继桥接；候选字典丢失时仍能按尝试统一清理。
    private var registeredRelayBridges: [ObjectIdentifier: (attemptIdentifier: UInt64, bridge: PhoneRelayBridging)] = [:]
    /// Bonjour 已配置中继时，局域网候选仍连接原 service endpoint；普通直连与无中继 Bonjour 不使用该覆盖值。
    internal var currentAttemptLANEndpointOverride: NWEndpoint?
    internal var relayFallbackTimerTask: Task<Void, Never>?
    internal var usbRelayGraceTask: Task<Void, Never>?
    internal var networkTransitionLivenessTask: Task<Void, Never>?
    internal var lastInboundTrafficUptimeNs: UInt64 = 0
    internal var usbListener: NWListener?
    internal var cancellingUSBListener: NWListener?
    internal var usbListenerState: USBListenerLifecycleState = .idle
    internal var usbListenerPort: UInt16?
    internal var usbListenerSecretKey: Data?
    internal var pendingUSBListenerRequest: USBListenerStartRequest?
    internal var pendingUSBListenerRetryContext: USBListenerRetryContext?
    internal var usbListenerRetryTask: Task<Void, Never>?
    /// 记录实际创建的 `NWListener` 次数，供单元测试验证 `forceRestart` 幂等性。
    internal var usbListenerCreationCount: Int = 0
    internal let usbKeySelection = USBKeySelectionRuntime()
    /// 自动 USB 握手在协议版本被服务端拒绝后临时降低的 hello 版本上限（内存态，认证成功后复位）。
    internal var usbAutoHelloProtocolVersionCeiling: UInt16?
    internal var activeUSBAutoProbe: USBAutoProbeContext?
    internal var usbAutoPreferredSecretKey: Data?
    internal var hasUSBListenerForTesting: Bool {
        usbListener != nil
    }
    internal var pathMonitor: NWPathMonitor?
    internal var lastObservedPathSnapshot: NetworkPathSnapshot?
    internal var foregroundObserver: NSObjectProtocol?
    internal var backgroundObserver: NSObjectProtocol?
    internal var becomeActiveObserver: NSObjectProtocol?
    internal var screenLockObserver: NSObjectProtocol?

    internal var activeCredentials: PairingCredentials?
    internal var maximumProtocolVersionByMacIdentifier: [String: UInt16] = [:]
    internal var lastRetryTarget: RetryTarget?
    internal var pendingViewport: ViewportConfigurationPayload?
    internal var isUserInitiatedDisconnect = false
    internal var reconnectTask: Task<Void, Never>?
    internal var authenticationTimeoutTask: Task<Void, Never>?
    internal var isCurrentChannelAuthenticated = false {
        didSet { updateReceiveGateSnapshot() }
    }
    internal var activeConnectionWasUSB = false
    internal var activeSessionSupportsAtomicClipboardPaste = false
    internal var activeSessionSupportsAudio = false {
        didSet { updateReceiveGateSnapshot() }
    }
    internal var activeSessionSupportsFiles = false {
        didSet { updateReceiveGateSnapshot() }
    }

    internal struct PendingDisplaySourceConfirmation {
        let result: DisplaySourceSelectionResultPayload
        let failureDisplayIdentifier: UInt32?
        var hasHandledFailure = false
    }

    internal enum LocalDisplaySourceDisconnectReason: Equatable {
        case appBackground
        case screenLocked
        case phoneNetworkUnavailable
    }

    internal var displaySourceMemoryStore = DisplaySourceMemoryStore()
    internal var preferredDisplaySourceByMac: [Data: DisplaySourceTarget] {
        displaySourceMemoryStore.preferredDisplaySourceByMac
    }
    private var nextDisplaySourceRequestIdentifier: UInt64 = 0
    internal var displaySourceSelectionRequestIdentifier: UInt64?
    internal var displaySourceSelectionTarget: DisplaySourceTarget?
    internal var awaitingDisplaySourceChangeID: UInt64?
    internal var lastHandledDisplaySourceChangeID: UInt64 = 0
    internal var pendingDisplaySourceConfirmation: PendingDisplaySourceConfirmation?
    internal var pendingDisplaySourceConfiguration: DisplayConfigurationPayload?
    internal var deferredDisplayConfigurationTask: Task<Void, Never>?
    internal var initialDisplaySourceTargetForActiveSession: DisplaySourceTarget?
    internal var hasPresentedPhysicalDisplayDisconnectNotice = false
    internal var localDisplaySourceDisconnectReason: LocalDisplaySourceDisconnectReason?
    private struct ViewOnlyModeObserverEntry {
        weak var owner: AnyObject?
        let handler: (Bool) -> Void
    }
    internal var displaySourceInteractionResetHandler: (() -> Void)?
    internal var displaySourceCleanupRecorderForTesting: ((String) -> Void)?
    private var viewOnlyModeObservers: [ViewOnlyModeObserverEntry] = []
    internal var lastViewOnlyTouchNoticeUptime: TimeInterval?
    internal let audioPlaybackController: MacAudioPlaybackController
    public let fileTransferController: PhoneFileTransferController
    internal var liveSessionReconnectAttempts = 0
    internal var lanBackoffAttemptCount = 0
    internal var lastFailureRetryPolicy: ConnectionFailureRetryPolicy = .standard
    internal var isSilentBackoffAttemptInFlight = false
    /// nil 表示当前没有网络外呼；false 表示手动外呼，即使路径被判为无网也允许它失败后再提示。
    internal var isCurrentNetworkAttemptAutomatic: Bool?
    internal var isAppInBackground = false {
        didSet {
            guard oldValue != isAppInBackground else { return }
            Self.sessionLogger.notice("lifecycle background=\(self.isAppInBackground, privacy: .public)")
            updateReceiveGateSnapshot()
        }
    }
    internal let pictureInPictureSession: PictureInPictureSessionControlling
    internal let pictureInPictureInitialStartTimeoutSeconds: TimeInterval
    internal let pictureInPictureWillStartTimeoutSeconds: TimeInterval
    internal var hasPictureInPictureDisplayableContent = false
    internal var isAwaitingAutomaticPictureInPictureStart = false
    internal var isPictureInPictureStarting = false
    internal var pictureInPictureStartTimeoutTask: Task<Void, Never>?
    internal var isRestoringFromPictureInPicture = false
    internal var didApplyLegacyBackgroundFlow = false
    internal var legacyBackgroundFlowCountForTesting = 0

    public var isPictureInPictureActive: Bool { pictureInPictureSession.isActive }
    internal var isAppInBackgroundForTesting: Bool { isAppInBackground }
    internal var shouldSuspendSessionInBackground: Bool {
        isAppInBackground && !pictureInPictureSession.isActive
    }
    internal var isRemoteInputSuspended: Bool {
        isAppInBackground || isDisplaySourceInputBlocked || isViewOnlyModeEnabled
    }

    internal var currentConnectionAttemptIdentifier: UInt64 {
        racePlanner.currentAttemptIdentifier
    }

    internal var isConnectAttemptInFlight: Bool {
        activeChannel != nil || !candidateLegs.isEmpty
    }

    internal func registerRelayBridge(_ bridge: PhoneRelayBridging, attemptIdentifier: UInt64) {
        registeredRelayBridges[ObjectIdentifier(bridge)] = (attemptIdentifier, bridge)
    }

    internal func forgetRelayBridge(_ bridge: PhoneRelayBridging?) {
        guard let bridge else { return }
        registeredRelayBridges.removeValue(forKey: ObjectIdentifier(bridge))
    }

    internal func stopAllRegisteredRelayBridges() {
        let bridges = Array(registeredRelayBridges.values)
        registeredRelayBridges.removeAll()
        for entry in bridges {
            entry.bridge.stop()
        }
    }

    internal func updateDiagnostics(_ update: (inout ConnectionDiagnosticsRecorder) -> Void) {
        update(&diagnosticsRecorder)
        connectionDiagnosticsSnapshot = diagnosticsRecorder.snapshot
        updateReceiveGateSnapshot()
    }

    internal func beginDiagnosticAttempt(
        path: SessionConnectionPath,
        preserveDisplayedFailure: Bool = false
    ) {
        updateDiagnostics {
            $0.beginAttempt(
                path: path,
                at: Date(),
                preserveDisplayedFailure: preserveDisplayedFailure
            )
        }
    }

    internal func startDiagnosticLeg(_ path: SessionConnectionPath) {
        updateDiagnostics { $0.startLeg(path: path, at: Date()) }
    }

    internal func advanceDiagnostic(path: SessionConnectionPath, to stage: ConnectionStage) {
        updateDiagnostics { $0.advance(path: path, to: stage, at: Date()) }
    }

    internal func recordDiagnosticFailure(path: SessionConnectionPath, reason: String) {
        updateDiagnostics { $0.recordFailure(path: path, reason: reason, at: Date()) }
    }

    internal func presentDiagnosticFailure(path: SessionConnectionPath, reason: String) {
        updateDiagnostics { $0.presentFailure(path: path, reason: reason, at: Date()) }
    }

    internal func clearDisplayedDiagnosticFailure() {
        updateDiagnostics { $0.clearDisplayedFailure() }
    }

    internal func recordAutomaticDiagnosticReconnect() {
        updateDiagnostics { $0.recordAutomaticReconnect(at: Date()) }
    }

    private func markOperationalFromDecodedFrame(attemptIdentifier: UInt64) {
        guard isCurrentChannelAuthenticated, let path = activeConnectionPath else { return }
        updateDiagnostics {
            $0.markOperational(path: path, attemptIdentifier: attemptIdentifier, at: Date())
        }
    }

    /// 单测复用首帧回调的同一入口，不创建真实视频帧或操作硬件解码器。
    internal func markOperationalFromDecodedFrameForTesting() {
        guard let attemptIdentifier = connectionDiagnosticsSnapshot.currentAttemptIdentifier else { return }
        markOperationalFromDecodedFrame(attemptIdentifier: attemptIdentifier)
    }

    func makeDiagnosticsText() -> String {
        let configuration = displayConfiguration
        let report = ConnectionDiagnosticReport(
            generatedAt: Date(),
            appVersion: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "--",
            buildNumber: Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "--",
            systemVersion: UIDevice.current.systemVersion,
            deviceModel: ProcessInfo.processInfo.environment["SIMULATOR_MODEL_IDENTIFIER"] ?? UIDevice.current.model,
            currentPath: activeConnectionPath?.localizedTitle ?? String(localized: "未连接"),
            roundTripTime: formattedRTTDisplayText,
            framesPerSecond: liveFramesPerSecond,
            receiveBitrateMbps: liveReceiveBitrateMbps,
            audioStatistics: audioPlaybackController.statistics,
            codecAndRefreshRate: configuration.map {
                "\($0.activeCodec.displayName) · \(Int($0.refreshRate))Hz"
            } ?? "--",
            virtualDisplaySize: configuration.map {
                "\(Int($0.logicalWidth))×\(Int($0.logicalHeight)) pt (\(DisplaySourceScaleFormatter.string(from: $0.backingScaleFactor)))"
            } ?? "--",
            relayHost: relayHostDisplayText,
            relayStatus: relayStatusDisplayText,
            lastKnownMacState: lastKnownMacState?.displayText ?? String(localized: "无"),
            automaticReconnectCount: connectionDiagnosticsSnapshot.automaticReconnectCount,
            connectionDuration: connectionDiagnosticsSnapshot.connectionDuration,
            events: connectionDiagnosticsSnapshot.events
        )
        return ConnectionDiagnosticsTextBuilder.makeText(
            report: report,
            sensitiveValues: diagnosticSensitiveValues
        )
    }

    /// 诊断文本只留在手机；同步计数可防止下次回前台把它当作外部文字发送到 Mac。
    func copyDiagnosticsToPasteboard() {
        pasteboard.string = makeDiagnosticsText()
        lastLocalPasteboardCount = pasteboard.changeCount
    }

    /// 只把已持有的敏感值交给最终遮蔽器；诊断事件本身从不记录配对串、密码、输入或剪贴板正文。
    private var diagnosticSensitiveValues: [String] {
        var values: [String] = availablePhysicalDisplays.map(\.name)
        if let credentials = activeCredentials {
            values.append(credentials.secretKeyHex)
            values.append(credentials.secretKey.map { String(format: "%02x", $0) }.joined())
            if let token = credentials.relayConfiguration?.token {
                values.append(token)
            }
        }
        for host in hostStore.savedHosts {
            values.append(host.secretKeyHex)
            if let token = host.relayConfiguration?.token {
                values.append(token)
            }
        }
        if let secret = activeSessionSecretKey {
            values.append(secret.map { String(format: "%02x", $0) }.joined())
        }
        if !serverNonce.isEmpty {
            values.append(serverNonce.map { String(format: "%02x", $0) }.joined())
        }
        if !clientNonce.isEmpty {
            values.append(clientNonce.map { String(format: "%02x", $0) }.joined())
        }
        if let clipboard = lastAppliedRemoteClipboardText {
            values.append(clipboard)
        }
        return values
    }

    /// 任何非握手消息都只能经当前已完成双向认证的通道发送；抢占期间旧连接状态不代表新通道已认证。
    internal var authenticatedActiveChannel: MessageTransportChannel? {
        guard isCurrentChannelAuthenticated else { return nil }
        return activeChannel
    }

    internal func configureAudioAfterAuthentication(path: SessionConnectionPath) {
        audioPlaybackController.resetForNewSession()
        audioPlaybackController.setTarget(path: path)
        macAudioStatistics = MacAudioPlaybackStatistics()
        updateMacAudioRequestAndPlayback()
    }

    internal func configureFilesAfterAuthentication(path: SessionConnectionPath) {
        let supportsFiles = activeSessionSupportsFiles
        fileTransferController.updateConnection(
            isAuthenticated: isCurrentChannelAuthenticated,
            supportsFiles: supportsFiles,
            path: path
        )
        if supportsFiles {
            fileTransferController.refreshRemoteFiles()
        }
    }

    private func sendFileTransferMessage(_ message: ProtocolMessage, completion: ((Error?) -> Void)?) {
        guard activeSessionSupportsFiles, let channel = authenticatedActiveChannel else {
            completion?(TransportError.connectionClosed)
            return
        }
        channel.send(message, completion: completion)
    }

    private func updateReceiveGateSnapshot() {
        receiveGateStore.update(SessionReceiveGateSnapshot(
            channel: activeChannel,
            decoder: decoder,
            decoderGeneration: decoderGeneration,
            isAuthenticated: isCurrentChannelAuthenticated,
            diagnosticAttemptIdentifier: connectionDiagnosticsSnapshot.currentAttemptIdentifier,
            supportsAudio: activeSessionSupportsAudio,
            isAudioPlaybackEnabled: isMacAudioPlaybackEnabled,
            shouldSuspendAudioInBackground: shouldSuspendSessionInBackground,
            audioPath: activeConnectionPath,
            supportsFiles: activeSessionSupportsFiles,
            isAppInBackground: isAppInBackground
        ))
    }

    internal func updateMacAudioRequestAndPlayback() {
        updateReceiveGateSnapshot()
        let shouldPlay = isMacAudioPlaybackEnabled &&
            !shouldSuspendSessionInBackground &&
            activeSessionSupportsAudio &&
            isCurrentChannelAuthenticated
        audioPlaybackController.setEnabled(shouldPlay)
        guard activeSessionSupportsAudio, let channel = authenticatedActiveChannel else { return }
        channel.send(.audioStreamRequest(AudioStreamRequestPayload(isEnabled: shouldPlay)))
    }

    /// 运行环境是否为模拟器；允许在单元测试中注入以分别覆盖真机与模拟器分流策略。
    public let isSimulatorEnvironment: Bool
    internal let directConnectTimeoutSeconds: TimeInterval
    internal let usbListenerRetryBudgetSeconds: TimeInterval
    internal let usbListenerInitialRetryDelaySeconds: TimeInterval
    internal let fastReconnectDelaySeconds: TimeInterval
    internal let backoffReconnectIntervalsSeconds: [TimeInterval]
    internal let usbRelayGracePeriodSeconds: TimeInterval
    internal let clipboardPasteTimeoutSeconds: TimeInterval
    internal let directChannelFactory: DirectChannelFactory?
    internal let legChannelFactory: LegChannelFactory?
    internal let bonjourChannelFactory: BonjourChannelFactory?
    internal let relayWebSocketConnector: RelayWebSocketConnector
    internal let relayBridgeFactory: PhoneRelayBridgeFactory?
    internal let batteryStateProvider: () -> UIDevice.BatteryState
    internal let isNetworkPathMonitorEnabled: Bool

    internal var activeSessionSecretKey: Data?
    internal var serverNonce = Data()
    internal var clientNonce = Data()
    internal var unlockResponseTimeoutTask: Task<Void, Never>?

    internal var retainedSessionNonces: (serverNonce: Data, clientNonce: Data)? {
        guard serverNonce.count >= 16, clientNonce.count >= 16 else { return nil }
        return (serverNonce, clientNonce)
    }

    // DisplayLink frame-coalesced pointerMove & drag transmitter
    internal var displayLink: CADisplayLink?
    internal var hasPendingPointerMove = false
    internal var pendingPointerModifiers: InputModifierFlags = []
    internal var isPointerDragging = false
    internal var activeDragButton: MouseButton = .left

    internal var hasPendingPointerInputForTesting: Bool {
        hasPendingPointerMove || !pendingPointerModifiers.isEmpty || displayLink != nil
    }

    // 1Hz statistics & ping/pong timers
    private var telemetryTimer: Timer?
    internal var pingSequence: UInt64 = 0
    internal var pendingPingTimestampNs: UInt64 = 0
    internal let statsLock = NSLock()
    internal nonisolated let receiveGateStore = SessionReceiveGateStore()
    /// 通道说不出自己的接收队列时（单测里的内存通道），认证后在这条串行队列上排空暂存消息；生产环境的通道都提供接收队列。
    internal nonisolated let heldMessageDrainFallbackQueue = DispatchQueue(
        label: KoalaIdentifiers.queueLabel("session.held-messages"),
        qos: .userInteractive
    )
    /// 换下来的解码器在这条串行队列上作废。`VTDecompressionSessionInvalidate` 要等在途帧结束，放在主线程会卡住界面。
    /// utility 优先级不高于 VideoToolbox 不带 QoS 的工作线程（基础优先级 31），在这里等它不构成优先级反转；
    /// 作废只是清理，新解码器在这之前已经接管画面。
    internal nonisolated let decoderInvalidationQueue = DispatchQueue(
        label: KoalaIdentifiers.queueLabel("session.decoder-invalidation"),
        qos: .utility
    )
    private var intervalReceivedFrames: UInt32 = 0
    private var intervalDecodeTimesUs: [UInt32] = []
    internal var receivedVideoBitrateMeter = ReceivedVideoBitrateMeter()
    /// 帧序号到诊断尝试的映射只用于阻止旧解码回调推进新尝试，最多保留 128 条。
    internal var diagnosticFrameAttempts: [UInt64: UInt64] = [:]
    private var decodeFailureCount: UInt64 = 0
    /// 当前解码器收到第一组参数集之前，缺参数集的帧静默丢弃；由 `statsLock` 保护，`replaceDecoder` 换代时重置。
    private var videoParameterSetWait = VideoParameterSetWait(generation: 0)
    /// `videoParameterSetWait` 的时钟（开机后的纳秒数）。单测注入手动时钟，不用墙钟等待。
    internal nonisolated let videoParameterSetWaitClock: @Sendable () -> UInt64
    private var lastDecodeFailureLogUptimeNs: UInt64 = 0
    private var lastLoggedDecodeFailureCount: UInt64 = 0
    private var hasLoggedFirstDecodedFrameForSession = false
    internal var onVideoFrameDecodeErrorBeforeHandlingForTesting: (() -> Void)?
    /// 单测用：视频参数集或视频帧即将交给解码器时同步回调，用来核对认证前不送达、认证后按到达顺序送达。
    internal var onVideoMessageReachingDecoderForTesting: ((ProtocolMessage) -> Void)?

    internal var decodeFailureCountForTesting: UInt64 {
        statsLock.lock()
        defer { statsLock.unlock() }
        return decodeFailureCount
    }

    internal let pasteboard: SessionPasteboard
    internal var lastLocalPasteboardCount: Int = 0
    internal var lastAppliedRemoteClipboardText: String?
    internal var outboundClipboardSeq: UInt64 = 0
    internal var pendingClipboardPasteSequence: UInt64?
    internal var clipboardPasteTimeoutTask: Task<Void, Never>?
    /// 剪贴板文字在这条串行队列上读取，不在主线程：读取可能一直阻塞到用户回答 iOS 的「允许粘贴」
    /// （见 `ios/StreamCore/KoalaSessionClient+Clipboard.swift`）。
    internal nonisolated let clipboardReadQueue = DispatchQueue(
        label: KoalaIdentifiers.queueLabel("session.clipboard-read"),
        qos: .userInitiated
    )
    /// 正在进行的那一次剪贴板读取；同一时间只有一次。
    internal var pendingClipboardRead: PendingClipboardRead?
    internal var clipboardReadSequence: UInt64 = 0

    private let userDefaults: UserDefaults

    private static let interactionModeDefaultsKey = "Koala.interactionMode"
    private static let viewOnlyModeDefaultsKey = "Koala.isViewOnlyModeEnabled"
    private static let displaySizeTierDefaultsKey = "Koala.displaySizeTier"
    private static let qualityPresetDefaultsKey = "Koala.qualityPreset"
    private static let macAudioPlaybackDefaultsKey = "Koala.isMacAudioPlaybackEnabled"
    private static let backgroundPictureInPictureDefaultsKey = "Koala.isBackgroundPictureInPictureEnabled"

    private static func storedInteractionMode(from defaults: UserDefaults) -> TouchInteractionMode {
        guard let raw = defaults.string(forKey: interactionModeDefaultsKey),
              let mode = TouchInteractionMode(rawValue: raw) else { return .trackpad }
        return mode
    }

    private static func storedDisplaySizeTier(from defaults: UserDefaults) -> DisplaySizeTier {
        guard let number = defaults.object(forKey: displaySizeTierDefaultsKey) as? NSNumber,
              let raw = UInt8(exactly: number.intValue),
              let tier = DisplaySizeTier(rawValue: raw) else { return .largeText }
        return tier
    }

    private static func storedQualityPreset(from defaults: UserDefaults) -> VideoQualityPreset {
        guard let number = defaults.object(forKey: qualityPresetDefaultsKey) as? NSNumber,
              let raw = UInt8(exactly: number.intValue),
              let preset = VideoQualityPreset(rawValue: raw) else { return .automatic }
        return preset
    }

    public convenience init(
        hostStore: SavedHostStore? = nil,
        isSimulatorEnvironment: Bool? = nil,
        directConnectTimeoutSeconds: TimeInterval = KoalaSessionClient.directConnectAuthenticationTimeoutSeconds,
        forceRelayMode: Bool? = nil
    ) {
        self.init(
            hostStore: hostStore,
            userDefaults: .standard,
            isSimulatorEnvironment: isSimulatorEnvironment,
            directConnectTimeoutSeconds: directConnectTimeoutSeconds,
            usbListenerRetryBudgetSeconds: Self.defaultUSBListenerRetryBudgetSeconds,
            usbListenerInitialRetryDelaySeconds: Self.defaultUSBListenerInitialRetryDelaySeconds,
            fastReconnectDelaySeconds: Self.defaultFastReconnectDelaySeconds,
            backoffReconnectIntervalsSeconds: Self.defaultBackoffReconnectIntervalsSeconds,
            forceRelayMode: forceRelayMode,
            relayRaceDelaySeconds: ConnectionRacePlanner.defaultRelayFallbackDelaySeconds,
            usbRelayGracePeriodSeconds: Self.defaultUSBRelayGracePeriodSeconds,
            directChannelFactory: nil,
            legChannelFactory: nil,
            relayWebSocketConnector: .shared,
            relayBridgeFactory: nil
        )
    }

    internal init(
        hostStore: SavedHostStore? = nil,
        userDefaults: UserDefaults = .standard,
        isSimulatorEnvironment: Bool? = nil,
        directConnectTimeoutSeconds: TimeInterval = KoalaSessionClient.directConnectAuthenticationTimeoutSeconds,
        usbListenerRetryBudgetSeconds: TimeInterval = KoalaSessionClient.defaultUSBListenerRetryBudgetSeconds,
        usbListenerInitialRetryDelaySeconds: TimeInterval = KoalaSessionClient.defaultUSBListenerInitialRetryDelaySeconds,
        fastReconnectDelaySeconds: TimeInterval = KoalaSessionClient.defaultFastReconnectDelaySeconds,
        backoffReconnectIntervalsSeconds: [TimeInterval] = KoalaSessionClient.defaultBackoffReconnectIntervalsSeconds,
        forceRelayMode: Bool? = nil,
        relayRaceDelaySeconds: TimeInterval = ConnectionRacePlanner.defaultRelayFallbackDelaySeconds,
        usbRelayGracePeriodSeconds: TimeInterval = KoalaSessionClient.defaultUSBRelayGracePeriodSeconds,
        clipboardPasteTimeoutSeconds: TimeInterval = 2.0,
        directChannelFactory: DirectChannelFactory? = nil,
        legChannelFactory: LegChannelFactory? = nil,
        bonjourChannelFactory: BonjourChannelFactory? = nil,
        videoDecoderFactory: VideoDecoderFactory? = nil,
        videoParameterSetWaitClock: (@Sendable () -> UInt64)? = nil,
        relayWebSocketConnector: RelayWebSocketConnector = .shared,
        relayBridgeFactory: PhoneRelayBridgeFactory? = nil,
        pasteboard: SessionPasteboard = UIPasteboard.general,
        batteryStateProvider: (() -> UIDevice.BatteryState)? = nil,
        enableNetworkPathMonitor: Bool = true,
        audioOutput: MacAudioOutput? = nil,
        pictureInPictureSession: PictureInPictureSessionControlling? = nil,
        pictureInPictureInitialStartTimeoutSeconds: TimeInterval = 1.0,
        pictureInPictureWillStartTimeoutSeconds: TimeInterval = 3.0
    ) {
        self.userDefaults = userDefaults
        self.installationIdentifier = PhoneInstallationIdentifier.loadOrCreate(in: userDefaults)
        self.pasteboard = pasteboard
        if let batteryStateProvider {
            self.batteryStateProvider = batteryStateProvider
        } else {
            UIDevice.current.isBatteryMonitoringEnabled = true
            self.batteryStateProvider = { UIDevice.current.batteryState }
        }
        self.lastLocalPasteboardCount = pasteboard.changeCount
        self._forceRelayMode = Published(
            initialValue: forceRelayMode ?? ProcessInfo.processInfo.arguments.contains("--force-relay")
        )
        self._interactionMode = Published(initialValue: Self.storedInteractionMode(from: userDefaults))
        self._isViewOnlyModeEnabled = Published(
            initialValue: userDefaults.object(forKey: Self.viewOnlyModeDefaultsKey) as? Bool ?? false
        )
        self._displaySizeTier = Published(initialValue: Self.storedDisplaySizeTier(from: userDefaults))
        self._qualityPreset = Published(initialValue: Self.storedQualityPreset(from: userDefaults))
        self._isMacAudioPlaybackEnabled = Published(
            initialValue: userDefaults.object(forKey: Self.macAudioPlaybackDefaultsKey) as? Bool ?? true
        )
        self._isBackgroundPictureInPictureEnabled = Published(
            initialValue: userDefaults.object(
                forKey: Self.backgroundPictureInPictureDefaultsKey
            ) as? Bool ?? true
        )
        self.pictureInPictureSession = pictureInPictureSession ?? StreamPictureInPictureController()
        self.pictureInPictureInitialStartTimeoutSeconds = max(0.01, pictureInPictureInitialStartTimeoutSeconds)
        self.pictureInPictureWillStartTimeoutSeconds = max(0.01, pictureInPictureWillStartTimeoutSeconds)
        self.audioPlaybackController = MacAudioPlaybackController(
            output: audioOutput ?? AVAudioEngineMacAudioOutput()
        )
        self.fileTransferController = PhoneFileTransferController()
        self.hostStore = hostStore ?? SavedHostStore()
        self.racePlanner = ConnectionRacePlanner(relayFallbackDelaySeconds: relayRaceDelaySeconds)
        #if targetEnvironment(simulator)
        self.isSimulatorEnvironment = isSimulatorEnvironment ?? true
        #else
        self.isSimulatorEnvironment = isSimulatorEnvironment ?? false
        #endif
        self.directConnectTimeoutSeconds = directConnectTimeoutSeconds
        self.usbListenerRetryBudgetSeconds = usbListenerRetryBudgetSeconds
        self.usbListenerInitialRetryDelaySeconds = usbListenerInitialRetryDelaySeconds
        self.fastReconnectDelaySeconds = fastReconnectDelaySeconds
        self.backoffReconnectIntervalsSeconds = backoffReconnectIntervalsSeconds
        self.usbRelayGracePeriodSeconds = max(0.0, usbRelayGracePeriodSeconds)
        self.clipboardPasteTimeoutSeconds = max(0.05, clipboardPasteTimeoutSeconds)
        self.directChannelFactory = directChannelFactory
        self.legChannelFactory = legChannelFactory
        self.bonjourChannelFactory = bonjourChannelFactory
        let makeVideoDecoder = videoDecoderFactory ?? { HardwareVideoDecoder() }
        self.makeVideoDecoder = makeVideoDecoder
        self.decoder = makeVideoDecoder()
        self.videoParameterSetWaitClock = videoParameterSetWaitClock ?? { DispatchTime.now().uptimeNanoseconds }
        self.relayWebSocketConnector = relayWebSocketConnector
        self.relayBridgeFactory = relayBridgeFactory
        self.isNetworkPathMonitorEnabled = enableNetworkPathMonitor
        if let credentials = self.hostStore.mostRecentCredentials {
            self.lastKnownMacState = self.hostStore.lastKnownMacState(for: credentials)
        }
        self.fileTransferController.messageSender = { [weak self] message, completion in
            guard let self else {
                completion?(TransportError.connectionClosed)
                return
            }
            DispatchQueue.main.async {
                self.sendFileTransferMessage(message, completion: completion)
            }
        }
        setupPictureInPictureCallbacks()
        attachSurfaceView(streamSurfaceView)
        updatePictureInPictureAutomaticStartAvailability()
        if isBackgroundPictureInPictureEnabled {
            MacAudioSessionPreparer.prepareForPictureInPicture()
        }
        setupDecoderCallback()
        updateReceiveGateSnapshot()
        setupLifecycleAndNetworkObservers()
    }

    deinit {
        if let observer = foregroundObserver {
            NotificationCenter.default.removeObserver(observer)
        }
        if let observer = backgroundObserver {
            NotificationCenter.default.removeObserver(observer)
        }
        if let observer = becomeActiveObserver {
            NotificationCenter.default.removeObserver(observer)
        }
        if let observer = screenLockObserver {
            NotificationCenter.default.removeObserver(observer)
        }
        relayFallbackTimerTask?.cancel()
        usbRelayGraceTask?.cancel()
        networkTransitionLivenessTask?.cancel()
        pictureInPictureStartTimeoutTask?.cancel()
        pathMonitor?.cancel()
        audioPlaybackController.setEnabled(false)
    }

    public func mountStreamSurfaceView(in container: StreamSurfaceContainerUIView) {
        attachSurfaceView(streamSurfaceView)
        let preservedOriginalSize = container.bounds.isEmpty && !streamSurfaceView.bounds.isEmpty
        guard streamSurfaceView.superview !== container else { return }
        surfaceMountChangeCountForTesting += 1
        (streamSurfaceView.superview as? StreamSurfaceContainerUIView)?.mountedSurfaceView = nil
        streamSurfaceView.removeFromSuperview()
        container.addSubview(streamSurfaceView)
        container.mountedSurfaceView = streamSurfaceView
        container.setNeedsLayout()
        Self.sessionLogger.notice(
            "surfaceMount container=\(Double(container.bounds.width), privacy: .public)x\(Double(container.bounds.height), privacy: .public) preserved=\(preservedOriginalSize, privacy: .public)"
        )
    }

    public func attachSurfaceView(_ view: StreamSurfaceUIView) {
        guard surfaceView !== view else { return }
        surfaceView = view
        pictureInPictureSession.attach(sampleBufferDisplayLayer: view.sampleBufferDisplayLayer)
        view.updateDisplayConfiguration(displayConfiguration)
        view.updateZoomTransform(zoomTransform)
        view.updateCursorShape(cursorShape)
        view.updatePointerPosition(pointerPositionInDisplay)
    }

    // MARK: - Connection Management

    /// 统一的配对串应用入口（供 `--auto-pair`、`onOpenURL`、扫码、粘贴和手动提交共用）。
    /// - 解析失败时给出明确的中文格式错误提示，不打断已有 USB 监听。
    /// - 真机上遇到回环地址时立即保存密钥并进入 USB 自动监听，不再直连回环地址；
    ///   非回环地址先尝试直连，若带 `usb=1` 或已保存密钥且开启 USB 自动连接，则直连失败或超时后自动回退 USB 监听。
    /// - 模拟器上保留回环地址直连原行为。
    @discardableResult
    public func applyPairingString(
        _ raw: String,
        fallbackHost: String = "127.0.0.1",
        fallbackPort: UInt16 = ProtocolConstants.defaultServerPort,
        fallbackTLS: Bool = false
    ) -> Bool {
        do {
            let creds = try PairingCredentials.parse(
                pairingString: raw,
                fallbackHost: fallbackHost,
                fallbackPort: fallbackPort,
                fallbackTLS: fallbackTLS
            )
            applyPairingCredentials(creds)
            return true
        } catch {
            let message = ConnectionErrorFormatter.localizedText(error)
            presentPairingFormatError(message)
            return false
        }
    }

    public func presentPairingFormatError(_ message: String) {
        clearDisplayedDiagnosticFailure()
        lastConnectionError = DirectConnectionFailure(message: message, canRetry: false)
        if !connectionState.isConnected {
            if case .listeningUSB = connectionState {
                // Keep existing USB listener active while surfacing the format error banner.
            } else {
                connectionState = .failed(message)
            }
        }
    }

    public func applyPairingCredentials(
        _ credentials: PairingCredentials,
        initialViewport: ViewportConfigurationPayload? = nil
    ) {
        let resolvedCredentials = hydrateRelayConfigurationIfAvailable(for: credentials)
        lastKnownMacState = hostStore.lastKnownMacState(for: resolvedCredentials)
        sessionTakeover = nil
        isUserInitiatedDisconnect = false
        isLANBackoffReconnectActive = false
        isFallbackToUSBFromDirectConnect = false
        isSilentBackoffAttemptInFlight = false
        liveSessionReconnectAttempts = 0
        lanBackoffAttemptCount = 0
        lastFailureRetryPolicy = .standard
        lastRelayConnectionError = nil
        reconnectTask?.cancel()
        reconnectTask = nil
        cancelAuthenticationTimeout()
        lastConnectionError = nil

        if let vp = initialViewport {
            pendingViewport = vp
        }

        if forceRelayMode {
            connectDirect(
                credentials: resolvedCredentials,
                initialViewport: initialViewport,
                isAutoReconnect: false
            )
            return
        }

        switch resolvedCredentials.resolveConnectionAction(isSimulator: isSimulatorEnvironment) {
        case .listenUSB(let usbPort):
            cancelActiveRaceAndCandidateLegs(invalidateAttempt: true)
            closeActiveChannelOnly()
            connectionState = .disconnected
            activeCredentials = resolvedCredentials
            if resolvedCredentials.relayConfiguration != nil {
                lastRetryTarget = .credentials(resolvedCredentials)
            }
            hostStore.upsert(from: resolvedCredentials)
            hostStore.isUSBAutoListenEnabled = true
            startUSBAutoListener(
                port: usbPort,
                secretKey: resolvedCredentials.secretKey,
                preserveConnectionError: false
            )
            if resolvedCredentials.relayConfiguration != nil {
                scheduleRelayAfterUSBGrace(
                    credentials: resolvedCredentials,
                    initialViewport: initialViewport,
                    isAutoReconnect: false,
                    showConnectingState: true
                )
            }
        case .directConnect:
            connectDirect(
                credentials: resolvedCredentials,
                initialViewport: initialViewport,
                isAutoReconnect: false
            )
        }
    }

    public func connect(
        credentials: PairingCredentials,
        initialViewport: ViewportConfigurationPayload? = nil
    ) {
        applyPairingCredentials(credentials, initialViewport: initialViewport)
    }

    /// 设置页「Mac」分组点击另一台已保存 Mac：先走与「断开当前 Mac 连接」相同的正常断开流程
    /// （让 Mac 归还拉到手机屏的窗口），再连接选中的那台；切换期间把该行标为进行中。
    public func switchToSavedMac(id: String) {
        guard let saved = hostStore.savedHosts.first(where: { $0.id == id }) else { return }
        let credentials: PairingCredentials
        do {
            credentials = try saved.toPairingCredentials()
        } catch {
            presentPairingFormatError(String(localized: "保存的配对密钥已损坏，请重新扫码或粘贴配对串"))
            return
        }
        if connectionState.isConnected
            || connectionState.isConnecting
            || connectionState.isListeningUSB
            || isConnectAttemptInFlight {
            disconnect()
        }
        switchingMacHostID = id
        applyPairingCredentials(credentials)
    }

    public func connectToBonjourEndpoint(
        _ endpoint: NWEndpoint,
        serviceName: String,
        secretKey: Data,
        useTLS: Bool = true,
        initialViewport: ViewportConfigurationPayload? = nil
    ) {
        sessionTakeover = nil
        let secretHex = secretKey.map { String(format: "%02x", $0) }.joined()
        let savedCredentials = hostStore.savedHosts.first(where: {
            $0.secretKeyHex.caseInsensitiveCompare(secretHex) == .orderedSame
        }).flatMap { try? $0.toPairingCredentials() }

        if forceRelayMode {
            guard let credentials = savedCredentials else {
                presentPairingFormatError(RelayConnectionError.notConfigured.localizedText)
                return
            }
            connectDirect(
                credentials: credentials,
                initialViewport: initialViewport,
                isAutoReconnect: false
            )
            return
        }

        if let credentials = savedCredentials, credentials.relayConfiguration != nil {
            connectDirect(
                credentials: credentials,
                initialViewport: initialViewport,
                isAutoReconnect: false,
                lanEndpointOverride: endpoint
            )
            connectionState = .connecting(serviceName)
            return
        }

        isUserInitiatedDisconnect = false
        localDisplaySourceDisconnectReason = nil
        reconnectTask?.cancel()
        reconnectTask = nil
        cancelAuthenticationTimeout()
        cancelActiveRaceAndCandidateLegs(invalidateAttempt: true)
        closeActiveChannelOnly()
        beginDiagnosticAttempt(path: .lan)
        liveSessionReconnectAttempts = 0
        lastFailureRetryPolicy = .standard
        lastConnectionError = nil
        activeConnectionWasUSB = false
        lastRetryTarget = .bonjour(
            endpoint: endpoint,
            serviceName: serviceName,
            secretKey: secretKey,
            useTLS: useTLS
        )

        if let vp = initialViewport {
            pendingViewport = vp
        }
        connectionState = .connecting(serviceName)

        do {
            let parameters = try NetworkParametersBuilder.makeParameters(
                enableTLS: useTLS,
                masterSecret: secretKey
            )
            let channel = bonjourChannelFactory?(endpoint, parameters) ?? FairMessageTransportChannel(
                wrapping: NWConnectionTransportChannel(connection: NWConnection(to: endpoint, using: parameters))
            )
            bindAndStartClientHandshake(
                on: channel,
                secretKey: secretKey,
                saveOnSuccess: nil,
                isAlreadyReady: false,
                isDirectOutbound: true,
                isTLS: useTLS,
                isAutoReconnect: false,
                connectionPath: .lan
            )
        } catch {
            handleDirectConnectionFailure(
                error: error,
                isTLS: useTLS,
                duringAuthentication: true,
                hasReachedReady: false,
                wasAuthenticated: false,
                isAutoReconnect: false
            )
        }
    }

    public func disconnect() {
        isUserInitiatedDisconnect = true
        sessionTakeover = nil
        discardPendingClipboardReadForUserAction()
        switchingMacHostID = nil
        usbKeySelection.reset()
        usbAutoHelloProtocolVersionCeiling = nil
        activeUSBAutoProbe?.channel.close()
        activeUSBAutoProbe = nil
        resetPictureInPictureStartWait()
        setPictureInPictureDisplayableContent(false, stopReason: .userDisconnect)
        localDisplaySourceDisconnectReason = nil
        displaySourceNotice = nil
        resetSystemAuthorizationPrompt()
        isLANBackoffReconnectActive = false
        isFallbackToUSBFromDirectConnect = false
        isSilentBackoffAttemptInFlight = false
        liveSessionReconnectAttempts = 0
        lanBackoffAttemptCount = 0
        lastFailureRetryPolicy = .standard
        reconnectTask?.cancel()
        reconnectTask = nil
        cancelAuthenticationTimeout()
        cancelActiveRaceAndCandidateLegs(invalidateAttempt: true)
        stopUSBAutoListener()
        closeActiveChannelOnly()
        lastConnectionError = nil
        lastRelayConnectionError = nil
        connectionState = .disconnected
        displayConfiguration = nil
    }

    internal func sendPendingViewportAfterAuthenticationIfNeeded(
        on channel: MessageTransportChannel,
        helloViewport: ViewportConfigurationPayload?
    ) {
        guard isCurrentChannelAuthenticated,
              activeChannel === channel,
              let pendingViewport = pendingViewport,
              pendingViewport != helloViewport else {
            return
        }
        authenticatedActiveChannel?.send(.updateViewport(pendingViewport))
    }

    internal func videoCodecOSStatus(from error: Error) -> OSStatus {
        switch error {
        case VideoCodecError.formatDescriptionExtractionFailed(let status),
             VideoCodecError.formatDescriptionCreationFailed(let status),
             VideoCodecError.blockBufferCreationFailed(let status),
             VideoCodecError.sampleBufferCreationFailed(let status),
             VideoCodecError.decompressionSessionCreationFailed(let status),
             VideoCodecError.decodeFrameFailed(let status):
            return status
        default:
            return -1
        }
    }

    internal func recordDecodeFailure(_ error: Error, generation: UInt64) {
        guard receiveGateStore.snapshot().decoderGeneration == generation else { return }
        let nowNs = DispatchTime.now().uptimeNanoseconds
        statsLock.lock()
        decodeFailureCount &+= 1
        let count = decodeFailureCount
        let shouldLog = count == 1 || nowNs >= lastDecodeFailureLogUptimeNs + 1_000_000_000
        let suppressedCount = shouldLog ? count - lastLoggedDecodeFailureCount - 1 : 0
        if shouldLog {
            lastDecodeFailureLogUptimeNs = nowNs
            lastLoggedDecodeFailureCount = count
        }
        statsLock.unlock()
        guard shouldLog else { return }
        Self.sessionLogger.notice(
            "decodeFailed generation=\(generation, privacy: .public) count=\(count, privacy: .public) suppressed=\(suppressedCount, privacy: .public) status=\(self.videoCodecOSStatus(from: error), privacy: .public)"
        )
    }

    /// 视频参数集到了 `generation` 这一代解码器（在接收队列上调用）。此后缺参数集的失败照常计数。
    internal func recordVideoParameterSetsArrived(generation: UInt64) {
        statsLock.lock()
        let droppedBeforeParameterSets = videoParameterSetWait.generation == generation
            ? videoParameterSetWait.recordParameterSets()
            : nil
        statsLock.unlock()
        guard let droppedBeforeParameterSets, droppedBeforeParameterSets > 0 else { return }
        Self.sessionLogger.notice(
            "parameterSetsArrivedAfterDroppedFrames generation=\(generation, privacy: .public) dropped=\(droppedBeforeParameterSets, privacy: .public)"
        )
    }

    /// `generation` 这一代解码器因缺参数集（`missingFormatDescription`）解不了一帧（在接收队列上调用）。
    /// 解码器已换代时这次失败与当前画面无关，静默丢弃，与 `recordDecodeFailure` 忽略过期代次一致。
    internal func decideForFrameMissingParameterSets(generation: UInt64) -> VideoParameterSetWait.FrameDecision {
        let nowNs = videoParameterSetWaitClock()
        statsLock.lock()
        guard videoParameterSetWait.generation == generation else {
            statsLock.unlock()
            return .dropSilently
        }
        let decision = videoParameterSetWait.decideForFrameMissingParameterSets(nowUptimeNs: nowNs)
        let droppedFrameCount = videoParameterSetWait.droppedFrameCount
        statsLock.unlock()
        if decision == .dropAndRequestKeyframe {
            Self.sessionLogger.notice(
                "parameterSetsOverdue generation=\(generation, privacy: .public) dropped=\(droppedFrameCount, privacy: .public) trigger=frame"
            )
        }
        return decision
    }

    /// 每秒的统计节拍：当前解码器丢弃第一帧后等满时间上限、参数集仍没到时请求一次关键帧。
    /// 帧不再到达（画面静止）时，靠这里而不是靠下一帧来补请求。
    private func requestKeyframeIfParameterSetsOverdue() {
        let nowNs = videoParameterSetWaitClock()
        statsLock.lock()
        let generation = videoParameterSetWait.generation
        let isOverdue = videoParameterSetWait.shouldRequestKeyframeOnTelemetryTick(nowUptimeNs: nowNs)
        let droppedFrameCount = videoParameterSetWait.droppedFrameCount
        statsLock.unlock()
        guard isOverdue else { return }
        Self.sessionLogger.notice(
            "parameterSetsOverdue generation=\(generation, privacy: .public) dropped=\(droppedFrameCount, privacy: .public) trigger=tick"
        )
        authenticatedActiveChannel?.send(.requestKeyframe)
    }

    // MARK: - Display Source Selection & Confirmation

    public var isDisplaySourceInputBlocked: Bool {
        activeSessionSupportsDisplaySources && isDisplaySourceSwitching
    }

    internal func initialDisplaySource(secretKey: Data, protocolVersion: UInt16) -> DisplaySourceTarget {
        guard protocolVersion >= ProtocolConstants.displaySourceMinimumProtocolVersion else {
            return .virtualDisplay
        }
        return displaySourceMemoryStore.initialTarget(secretKey: secretKey)
    }

    internal func configureDisplaySourcesAfterAuthentication(
        protocolVersion: UInt16,
        initialTarget: DisplaySourceTarget,
        on channel: MessageTransportChannel
    ) {
        resetSystemAuthorizationPrompt()
        activeSessionSupportsDisplaySources = protocolVersion >= ProtocolConstants.displaySourceMinimumProtocolVersion
        availablePhysicalDisplays = []
        currentDisplaySourceTarget = .virtualDisplay
        pendingDisplaySourceConfiguration = nil
        pendingDisplaySourceConfirmation = nil
        awaitingDisplaySourceChangeID = nil
        lastHandledDisplaySourceChangeID = 0
        displaySourceSelectionRequestIdentifier = nil
        displaySourceSelectionTarget = nil
        hasPresentedPhysicalDisplayDisconnectNotice = false
        guard activeSessionSupportsDisplaySources else {
            initialDisplaySourceTargetForActiveSession = nil
            isDisplaySourceSwitching = false
            return
        }
        initialDisplaySourceTargetForActiveSession = initialTarget
        isDisplaySourceSwitching = initialTarget != .virtualDisplay
        requestDisplaySourceList()
    }

    public func requestDisplaySourceList() {
        guard activeSessionSupportsDisplaySources,
              let channel = authenticatedActiveChannel else { return }
        nextDisplaySourceRequestIdentifier &+= 1
        if nextDisplaySourceRequestIdentifier == 0 { nextDisplaySourceRequestIdentifier = 1 }
        channel.send(.displaySourceListRequest(DisplaySourceListRequestPayload(
            requestID: nextDisplaySourceRequestIdentifier
        )))
    }

    @discardableResult
    public func selectDisplaySource(_ target: DisplaySourceTarget) -> Bool {
        guard activeSessionSupportsDisplaySources,
              !isDisplaySourceSwitching,
              let channel = authenticatedActiveChannel else { return false }
        nextDisplaySourceRequestIdentifier &+= 1
        if nextDisplaySourceRequestIdentifier == 0 { nextDisplaySourceRequestIdentifier = 1 }
        let requestIdentifier = nextDisplaySourceRequestIdentifier
        displaySourceSelectionRequestIdentifier = requestIdentifier
        displaySourceSelectionTarget = target
        displaySourceNotice = nil
        hasPresentedPhysicalDisplayDisconnectNotice = false
        isDisplaySourceSwitching = true
        channel.send(.displaySourceSelectionRequest(DisplaySourceSelectionRequestPayload(
            requestID: requestIdentifier,
            requestedTarget: target
        )))
        return true
    }

    internal func recordDisplaySourceDisconnectBeforeConfirmationIfNeeded(reason: String) {
        guard activeSessionSupportsDisplaySources,
              isDisplaySourceSwitching,
              !isUserInitiatedDisconnect,
              localDisplaySourceDisconnectReason == nil else { return }
        if let confirmation = pendingDisplaySourceConfirmation, confirmation.hasHandledFailure {
            return
        }
        let displayIdentifier: UInt32?
        if let confirmation = pendingDisplaySourceConfirmation {
            displayIdentifier = confirmation.failureDisplayIdentifier
        } else if let selectionTarget = displaySourceSelectionTarget,
                  case .physicalDisplay(let identifier) = selectionTarget {
            displayIdentifier = identifier
        } else if let initialTarget = initialDisplaySourceTargetForActiveSession,
                  case .physicalDisplay(let identifier) = initialTarget {
            displayIdentifier = identifier
        } else {
            displayIdentifier = nil
        }
        recordDisplaySourceFailure(displayIdentifier: displayIdentifier, reason: reason)
        if var confirmation = pendingDisplaySourceConfirmation {
            confirmation.hasHandledFailure = true
            pendingDisplaySourceConfirmation = confirmation
        }
    }

    internal func applyDisplayConfiguration(
        _ configuration: DisplayConfigurationPayload,
        recenterPointer: Bool
    ) {
        let previous = displayConfiguration
        displayConfiguration = configuration
        lastConnectionError = nil
        isCurrentNetworkAttemptAutomatic = nil
        connectionState = .connected(configuration)
        setPictureInPictureDisplayableContent(true)
        surfaceView?.updateDisplayConfiguration(configuration)
        if previous == nil || recenterPointer {
            pointerPositionInDisplay = CGPoint(
                x: configuration.logicalWidth / 2.0,
                y: configuration.logicalHeight / 2.0
            )
            sendImmediatePingSample()
        } else {
            pointerPositionInDisplay = CGPoint(
                x: min(CGFloat(configuration.logicalWidth - 1), max(1, pointerPositionInDisplay.x)),
                y: min(CGFloat(configuration.logicalHeight - 1), max(1, pointerPositionInDisplay.y))
            )
        }
        surfaceView?.updatePointerPosition(pointerPositionInDisplay)
        zoomToSystemAuthorizationPromptIfShown()
    }

    internal func discardPendingPointerInputForDisplaySourceChange(recordStage: Bool) {
        if recordStage { recordDisplaySourceCleanupStage("discardPointerInput") }
        displayLink?.invalidate()
        displayLink = nil
        hasPendingPointerMove = false
        pendingPointerModifiers = []
        isPointerDragging = false
    }

    internal func registerDisplaySourceInteractionResetHandler(_ handler: @escaping () -> Void) {
        displaySourceInteractionResetHandler = handler
    }

    internal func registerViewOnlyModeObserver(
        owner: AnyObject,
        handler: @escaping (Bool) -> Void
    ) {
        viewOnlyModeObservers.removeAll { $0.owner == nil || $0.owner === owner }
        viewOnlyModeObservers.append(ViewOnlyModeObserverEntry(owner: owner, handler: handler))
    }

    private func notifyViewOnlyModeObservers() {
        viewOnlyModeObservers.removeAll { $0.owner == nil }
        let current = isViewOnlyModeEnabled
        for entry in viewOnlyModeObservers where entry.owner != nil {
            entry.handler(current)
        }
    }

    private func releaseActiveDragAndDiscardPendingPointerInputBeforeViewOnlyBlock() {
        hasPendingPointerMove = false
        pendingPointerModifiers = []
        guard isPointerDragging else { return }
        isPointerDragging = false
        guard !isRemoteInputSuspended else { return }
        let pt = pointerPositionInDisplay
        authenticatedActiveChannel?.send(
            .inputEvent(
                .mouseUp(
                    button: activeDragButton,
                    x: Double(pt.x),
                    y: Double(pt.y),
                    modifierFlags: []
                )
            )
        )
    }

    @discardableResult
    public func presentViewOnlyTouchIgnoredNoticeIfAllowed(
        now: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) -> Bool {
        guard isViewOnlyModeEnabled else { return false }
        if let last = lastViewOnlyTouchNoticeUptime,
           now - last >= 0,
           now - last < Self.viewOnlyTouchNoticeMinimumIntervalSeconds {
            return false
        }
        lastViewOnlyTouchNoticeUptime = now
        windowActionNotice = WindowActionNotice(text: Self.viewOnlyTouchIgnoredNoticeText)
        return true
    }

    /// 只在单测中把假通道绑定到 USB 握手路径，不创建 NWListener 或真实网络连接。
    internal func startUSBHandshakeForTesting(
        on channel: ClientSessionTransportChannel,
        secretKey: Data
    ) {
        isUserInitiatedDisconnect = false
        localDisplaySourceDisconnectReason = nil
        activeConnectionWasUSB = true
        bindAndStartClientHandshake(
            on: channel,
            secretKey: secretKey,
            saveOnSuccess: nil,
            isAlreadyReady: true,
            isDirectOutbound: false,
            isTLS: false,
            isAutoReconnect: false,
            connectionPath: .usb
        )
    }

    internal var usbAutoSelectionNoticeForTesting: String? { usbAutoSelectionNoticeText }

    /// 设置页切换列表只读：当前 Mac 的凭据（不暴露可写状态）。
    internal var activeCredentialsForSwitcher: PairingCredentials? { activeCredentials }

    internal func setUSBAutoHelloProtocolVersionCeilingForTesting(_ version: UInt16?) {
        usbAutoHelloProtocolVersionCeiling = version
    }

    internal func usbKeySelectorStateForTesting() -> USBKeySelectorState {
        usbKeySelection.snapshotState()
    }

    internal func resetUSBKeySelectorForTesting() {
        usbKeySelection.reset()
    }

    internal func isUSBKeySelectionAbandonedForTesting() -> Bool {
        usbKeySelection.isAbandoned
    }

    internal func activeCredentialsHostIDForTesting() -> String? {
        activeCredentials.map { SavedHostStore.hostIdentifier(for: $0) }
    }

    internal func recordDisplaySourceCleanupStage(_ stage: String) {
        displaySourceCleanupRecorderForTesting?(stage)
    }

    internal func displaySourceFailureCountForTesting(
        secretKey: Data,
        displayIdentifier: UInt32
    ) -> Int {
        displaySourceMemoryStore.failureCount(
            secretKey: secretKey,
            displayIdentifier: displayIdentifier
        )
    }

    internal func latestDisplaySourceFailureReasonForTesting(
        secretKey: Data,
        displayIdentifier: UInt32
    ) -> String? {
        displaySourceMemoryStore.latestFailureReason(
            secretKey: secretKey,
            displayIdentifier: displayIdentifier
        )
    }

    // MARK: - Mac Status & Remote Unlock APIs

    public func dismissAccessibilityPermissionBanner() {
        isAccessibilityBannerDismissed = true
    }

    public func clearUnlockFeedback() {
        latestUnlockFeedback = nil
    }

    /// Encrypts the Mac login password with the session HKDF key (`AES-GCM`, message-type AAD) and sends
    /// `.unlockMacRequest`. The password is never logged or persisted.
    @discardableResult
    public func submitMacUnlockPassword(_ password: String) -> Bool {
        guard !isUnlockingMac else {
            latestUnlockFeedback = UnlockMacFeedback(
                status: .busy,
                message: String(localized: "正在处理上一次解锁请求，请稍候")
            )
            return false
        }
        guard !password.isEmpty else {
            latestUnlockFeedback = UnlockMacFeedback(
                status: .decryptionFailed,
                message: String(localized: "请输入 Mac 登录密码")
            )
            return false
        }
        if let status = macStatus, !status.isScreenLocked {
            latestUnlockFeedback = UnlockMacFeedback(
                status: .notLocked,
                message: String(localized: "Mac 当前未锁屏")
            )
            return false
        }
        guard isCurrentChannelAuthenticated,
              let channel = activeChannel,
              let secretKey = activeSessionSecretKey,
              serverNonce.count >= 16,
              clientNonce.count >= 16 else {
            latestUnlockFeedback = UnlockMacFeedback(
                status: .decryptionFailed,
                message: String(localized: "当前未处于已认证会话，无法发送解锁请求")
            )
            return false
        }

        let sealedBox: Data
        do {
            sealedBox = try PairingCrypto.encryptUnlockPassword(
                password,
                masterSecret: secretKey,
                serverNonce: serverNonce,
                clientNonce: clientNonce,
                messageType: .unlockMacRequest
            )
        } catch {
            latestUnlockFeedback = UnlockMacFeedback(
                status: .decryptionFailed,
                message: String(localized: "解锁请求加密失败，请重试")
            )
            return false
        }

        isUnlockingMac = true
        latestUnlockFeedback = nil
        channel.send(.unlockMacRequest(UnlockMacRequestPayload(sealedBoxData: sealedBox)))

        unlockResponseTimeoutTask?.cancel()
        unlockResponseTimeoutTask = Task { @MainActor [weak self, weak channel] in
            try? await Task.sleep(nanoseconds: 12_000_000_000)
            guard !Task.isCancelled,
                  let self = self,
                  let channel = channel,
                  self.activeChannel === channel,
                  self.isUnlockingMac else {
                return
            }
            self.isUnlockingMac = false
            self.latestUnlockFeedback = UnlockMacFeedback(
                status: .stillLocked,
                message: String(localized: "等待 Mac 解锁结果超时，请重试")
            )
        }
        return true
    }

    internal func applyMacStatusUpdate(_ status: MacStatusPayload) {
        macStatus = status
        if status.hasInputControlPermission {
            isAccessibilityBannerDismissed = false
        }
    }

    internal func applyUnlockMacResponse(_ response: UnlockMacResponsePayload) {
        unlockResponseTimeoutTask?.cancel()
        unlockResponseTimeoutTask = nil
        isUnlockingMac = false
        latestUnlockFeedback = UnlockMacFeedback(status: response.status, message: response.localizedMessage)
        switch response.status {
        case .succeeded, .notLocked:
            if var current = macStatus {
                current.isScreenLocked = false
                macStatus = current
            }
        case .missingPermission:
            isAccessibilityBannerDismissed = false
        default:
            break
        }
    }

    // MARK: - Viewport, Quality & Window/App Stack APIs

    public func updateViewport(_ viewport: ViewportConfigurationPayload) {
        pendingViewport = viewport
        displaySizeTier = viewport.displaySizeTier
        guard isCurrentChannelAuthenticated else { return }
        authenticatedActiveChannel?.send(.updateViewport(viewport))
    }

    public func setDisplaySizeTier(_ tier: DisplaySizeTier, currentViewportSize: CGSize, scale: CGFloat) {
        displaySizeTier = tier
        let orientation: ScreenOrientation = currentViewportSize.width > currentViewportSize.height ? .landscape : .portrait
        let maxHz = Double(UIScreen.main.maximumFramesPerSecond)
        let vp = ViewportConfigurationPayload(
            availableWidthPoints: Double(max(100, currentViewportSize.width)),
            availableHeightPoints: Double(max(100, currentViewportSize.height)),
            screenScale: Double(scale),
            orientation: orientation,
            displaySizeTier: tier,
            preferredRefreshRate: max(60.0, maxHz)
        )
        updateViewport(vp)
    }

    public func setQualityPreset(_ preset: VideoQualityPreset) {
        qualityPreset = preset
        authenticatedActiveChannel?.send(.updateQualityPreset(preset))
    }

    public func requestWindowList() {
        authenticatedActiveChannel?.send(.windowListRequest)
    }

    public func moveWindow(_ window: WindowInformation, to target: WindowMoveTarget = .toVirtualDisplay) {
        guard !isViewOnlyModeEnabled else {
            windowActionNotice = WindowActionNotice(text: Self.viewOnlyModeBlockedNoticeText)
            return
        }
        authenticatedActiveChannel?.send(
            .moveWindowRequest(
                MoveWindowRequestPayload(
                    windowIdentifier: window.windowIdentifier,
                    ownerProcessIdentifier: window.ownerProcessIdentifier,
                    target: target
                )
            )
        )
    }

    public func requestApplicationList() {
        authenticatedActiveChannel?.send(.applicationListRequest)
    }

    public func activateAndPullApplication(_ app: RunningApplicationInfo) {
        guard !isViewOnlyModeEnabled else {
            windowActionNotice = WindowActionNotice(text: Self.viewOnlyModeBlockedNoticeText)
            return
        }
        authenticatedActiveChannel?.send(
            .activateApplicationRequest(
                ActivateApplicationRequestPayload(
                    processIdentifier: app.processIdentifier,
                    bundleIdentifier: app.bundleIdentifier
                )
            )
        )
    }

    /// A failed move or activation always shows its reason; a successful one only when the display was widened.
    /// A Mac before protocol 9 sends no reason code; its widening texts contain "放宽".
    internal nonisolated func publishWindowActionNoticeIfNeeded(
        succeeded: Bool,
        message: String,
        reason: ProtocolReason? = nil
    ) {
        let isWideningNotice = reason?.code?.isWideningNotice ?? message.contains("放宽")
        guard !succeeded || isWideningNotice else { return }
        let text = reason?.localizedText ?? message
        Task { @MainActor [weak self] in
            self?.windowActionNotice = WindowActionNotice(text: text)
        }
    }

    // MARK: - Internal Helpers (Decoding, Frame-Coalesced DisplayLink, Auto-Reconnect)

    internal func replaceDecoderForTesting() {
        replaceDecoder()
    }

    internal func recordDecodeFailureForTesting(_ error: Error, generation: UInt64) {
        recordDecodeFailure(error, generation: generation)
    }

    /// 单测用：等作废队列上已排入的作废都执行完。主线程只是挂起等待，不阻塞在 utility 队列上，不构成优先级反转。
    internal func waitForDecoderInvalidationsForTesting() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            decoderInvalidationQueue.async {
                continuation.resume()
            }
        }
    }

    /// 先让新解码器、新代次和接收快照生效，最后才作废旧解码器。旧解码器上的在途帧一旦因作废而报错，
    /// 接收线程读到的快照已是新代次，`videoFrame` 的错误分支据此忽略这次失败：不计数，也不请求关键帧。
    /// 作废交给 `decoderInvalidationQueue` 异步执行，主线程不等在途帧。作废前后旧解码器交出的帧仍带旧代次，
    /// `setupDecoderCallback` 回到主线程时按代次丢弃，不会更新界面。
    /// 新解码器从「还没收到参数集」开始（`VideoParameterSetWait`）：参数集之前缺参数集的帧静默丢弃。
    internal func replaceDecoder() {
        let previousDecoder = decoder
        decoderGeneration &+= 1
        if decoderGeneration == 0 { decoderGeneration = 1 }
        decoder = makeVideoDecoder()
        statsLock.lock()
        decodeFailureCount = 0
        lastDecodeFailureLogUptimeNs = 0
        lastLoggedDecodeFailureCount = 0
        videoParameterSetWait = VideoParameterSetWait(generation: decoderGeneration)
        statsLock.unlock()
        setupDecoderCallback()
        updateReceiveGateSnapshot()
        let retired = RetiredSessionVideoDecoder(decoder: previousDecoder)
        decoderInvalidationQueue.async {
            retired.decoder.invalidate()
        }
    }

    private func setupDecoderCallback() {
        let generation = decoderGeneration
        decoder.onDecompressionSessionCreated = {
            Self.sessionLogger.notice(
                "decoderSessionCreated generation=\(generation, privacy: .public) status=\(0, privacy: .public)"
            )
        }
        decoder.onDecodedFrame = { [weak self] pixelBuffer, frame, decodeMicroseconds, _ in
            guard let self = self else { return }
            self.statsLock.lock()
            self.intervalReceivedFrames += 1
            self.intervalDecodeTimesUs.append(decodeMicroseconds)
            let diagnosticAttemptIdentifier = self.diagnosticFrameAttempts.removeValue(
                forKey: frame.frameSequenceNumber
            )
            self.statsLock.unlock()

            Task { @MainActor [weak self] in
                guard let self = self, self.decoderGeneration == generation else { return }
                self.lastInboundTrafficUptimeNs = DispatchTime.now().uptimeNanoseconds
                if !self.hasLoggedFirstDecodedFrameForSession {
                    self.hasLoggedFirstDecodedFrameForSession = true
                    Self.sessionLogger.notice(
                        "firstDecodedFrame generation=\(generation, privacy: .public) path=\(self.activeConnectionPath?.rawValue ?? "none", privacy: .public)"
                    )
                }
                if let diagnosticAttemptIdentifier {
                    self.markOperationalFromDecodedFrame(attemptIdentifier: diagnosticAttemptIdentifier)
                }
                self.setPictureInPictureDisplayableContent(true)
                self.surfaceView?.displayPixelBuffer(pixelBuffer)
            }
        }
    }

    internal func startSessionTimers() {
        hasLoggedFirstDecodedFrameForSession = false
        stopSessionTimers()
        startPointerDisplayLinkIfNeeded()
        Self.sessionLogger.notice(
            "timersStarted path=\(self.activeConnectionPath?.rawValue ?? "none", privacy: .public)"
        )

        // .common keeps the 1 Hz ping going while a sheet is being scrolled; the Mac ends the session
        // after 10 seconds without any message from the phone.
        let timer = Timer(timeInterval: 1.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.handleOneSecondTelemetryTick()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.telemetryTimer = timer
    }

    internal func stopSessionTimers() {
        if displayLink != nil || telemetryTimer != nil {
            Self.sessionLogger.notice("timersStopped")
        }
        displayLink?.invalidate()
        displayLink = nil
        telemetryTimer?.invalidate()
        telemetryTimer = nil
    }

    internal func startPointerDisplayLinkIfNeeded() {
        guard displayLink == nil, isCurrentChannelAuthenticated, !isViewOnlyModeEnabled else { return }
        let link = CADisplayLink(target: self, selector: #selector(handleDisplayLinkTick))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
        link.add(to: .main, forMode: .common)
        displayLink = link
    }

    @objc private func handleDisplayLinkTick() {
        flushPendingPointerMoveImmediately()
    }

    internal func flushPendingPointerMoveImmediately() {
        guard hasPendingPointerMove else { return }
        hasPendingPointerMove = false
        guard !isRemoteInputSuspended else {
            pendingPointerModifiers = []
            return
        }
        let pt = pointerPositionInDisplay
        if isPointerDragging {
            authenticatedActiveChannel?.send(
                .inputEvent(
                    .mouseDragged(
                        button: activeDragButton,
                        x: Double(pt.x),
                        y: Double(pt.y),
                        modifierFlags: pendingPointerModifiers
                    )
                )
            )
        } else {
            authenticatedActiveChannel?.send(
                .inputEvent(
                    .pointerMove(
                        x: Double(pt.x),
                        y: Double(pt.y),
                        modifierFlags: pendingPointerModifiers
                    )
                )
            )
        }
    }

    internal func sendImmediatePingSample() {
        guard isCurrentChannelAuthenticated, let channel = activeChannel else { return }
        pingSequence += 1
        pendingPingTimestampNs = DispatchTime.now().uptimeNanoseconds
        channel.send(
            .ping(
                PingPongPayload(
                    sequenceNumber: pingSequence,
                    clientTimestampNanoseconds: pendingPingTimestampNs
                )
            )
        )
    }

    internal func handleOneSecondTelemetryTick() {
        macAudioStatistics = audioPlaybackController.statistics
        guard connectionState.isConnected else {
            statsLock.lock()
            _ = receivedVideoBitrateMeter.consumeSample(elapsedSeconds: 1.0)
            statsLock.unlock()
            liveReceiveBitrateMbps = 0
            return
        }

        // 1. Send ping (kept active across USB / LAN / Relay for live RTT display & Mac AdaptiveBitrateController)
        sendImmediatePingSample()

        requestKeyframeIfParameterSetsOverdue()

        // 2. Send 1Hz ReceiverStatisticsPayload
        statsLock.lock()
        let count = intervalReceivedFrames
        let times = intervalDecodeTimesUs
        let bitrateMbps = receivedVideoBitrateMeter.consumeSample(elapsedSeconds: 1.0)
        intervalReceivedFrames = 0
        intervalDecodeTimesUs.removeAll(keepingCapacity: true)
        statsLock.unlock()

        liveFramesPerSecond = Int(count)
        liveReceiveBitrateMbps = bitrateMbps
        let avgUs: UInt32 = times.isEmpty ? 0 : UInt32(times.reduce(0, +) / UInt32(times.count))
        let sorted = times.sorted()
        let p95Us: UInt32 = sorted.isEmpty ? 0 : sorted[min(sorted.count - 1, Int(Double(sorted.count - 1) * 0.95))]

        authenticatedActiveChannel?.send(
            .receiverStatistics(
                ReceiverStatisticsPayload(
                    intervalMilliseconds: 1000,
                    receivedFrameCount: count,
                    droppedFrameCount: 0,
                    averageDecodeMicroseconds: avgUs,
                    p95DecodeMicroseconds: p95Us,
                    rttMilliseconds: latestRTTMilliseconds
                )
            )
        )
    }

    internal func buildHelloPayload(protocolVersion: UInt16) -> HelloPayload {
        let screenBounds = UIScreen.main.bounds
        let scale = Double(UIScreen.main.scale)
        let maxHz = Double(max(60, UIScreen.main.maximumFramesPerSecond))

        let windowScene = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .first
        let keyWindow = windowScene?.windows.first
        let insets = keyWindow?.safeAreaInsets ?? UIEdgeInsets(top: 59, left: 0, bottom: 34, right: 0)

        let safePayload = SafeAreaInsetsPayload(
            top: Double(insets.top),
            bottom: Double(insets.bottom),
            left: Double(insets.left),
            right: Double(insets.right)
        )
        let isLandscape = screenBounds.width > screenBounds.height
        let computedViewport = pendingViewport ?? ViewportConfigurationPayload(
            availableWidthPoints: isLandscape
                ? Double(max(100, screenBounds.width - insets.left - insets.right))
                : Double(screenBounds.width),
            availableHeightPoints: isLandscape
                ? Double(screenBounds.height)
                : Double(max(100, screenBounds.height - insets.top)),
            screenScale: scale,
            orientation: isLandscape ? .landscape : .portrait,
            displaySizeTier: displaySizeTier,
            preferredRefreshRate: maxHz
        )

        return HelloPayload(
            protocolVersion: protocolVersion,
            deviceModel: UIDevice.current.name,
            screenWidthPoints: Double(screenBounds.width),
            screenHeightPoints: Double(screenBounds.height),
            screenScale: scale,
            safeAreaInsets: safePayload,
            viewport: computedViewport,
            qualityPreset: qualityPreset,
            supportsHEVC: true
        )
    }

    internal var recentDirectConnectCredentials: PairingCredentials? {
        guard let rawCreds = activeCredentials ?? hostStore.mostRecentCredentials else {
            return nil
        }
        let creds = hydrateRelayConfigurationIfAvailable(for: rawCreds)
        if forceRelayMode {
            return creds.relayConfiguration != nil ? creds : nil
        }
        if !creds.isLoopbackHost,
           creds.resolveConnectionAction(isSimulator: isSimulatorEnvironment) == .directConnect {
            return creds
        }
        if creds.relayConfiguration != nil {
            return creds
        }
        return nil
    }

}
