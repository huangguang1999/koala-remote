import Foundation

/// 手机上保存的一台 Mac 在选择握手密钥时所需的全部信息（不依赖网络或 UserDefaults）。
public struct MacKeyHintCandidate: Equatable, Sendable {
    public let id: String
    public let displayName: String
    public let credentials: PairingCredentials

    public init(id: String, displayName: String, credentials: PairingCredentials) {
        self.id = id
        self.displayName = displayName
        self.credentials = credentials
    }

    public var secretKey: Data { credentials.secretKey }
}

/// What the phone tells the user when it does not use the Mac on the USB cable. The iPhone app shows it in the
/// phone's language (`ios/StreamCore/SharedErrorText.swift`); `chineseText` is the Simplified Chinese text.
public enum USBSelectionNotice: Equatable, Sendable {
    /// The Mac on the cable has not been paired with this phone.
    case unpaired
    /// The Mac on the cable is a different paired Mac from the one the phone is connected to.
    case usbMacDiffers(displayName: String)

    public var chineseText: String {
        switch self {
        case .unpaired:
            return "插着的这台 Mac 还没和这台手机配对，请在那台 Mac 上打开配对二维码扫码"
        case .usbMacDiffers(let displayName):
            return "USB 上连着「\(displayName)」，要切换请在设置里选它"
        }
    }
}

/// USB 入站握手看到认证挑战后，手机对「用哪把密钥回应 / 放弃」的决定。
public enum USBKeySelection: Equatable, Sendable {
    /// 用该候选 Mac 的密钥继续握手。
    case use(candidateID: String)
    /// 当前已认证会话属于另一台 Mac：不打断它，放弃这次 USB 握手。`notice` 仅在需要提示时非空。
    case ignoreActiveSession(activeID: String, usbMacID: String, notice: USBSelectionNotice?)
    /// 无法确定是哪台 Mac（未配对、轮换全部失败或无法在保护已有会话的前提下判断）：放弃握手。`notice` 仅在需要提示时非空。
    case abandon(notice: USBSelectionNotice?)
}

/// USB 自动选 Mac 的状态：无 keyHint 时的轮换进度与提示去重。
public struct USBKeySelectorState: Equatable, Sendable {
    public var rotatedCandidateIDs: [String] = []
    public var rotationExhausted: Bool = false
    public var notifiedMismatchForMacID: String?
    public var notifiedUnpaired: Bool = false

    public init() {}

    /// 成功认证、重新插线或 App 回到前台时复位。
    public mutating func reset() {
        self = USBKeySelectorState()
    }

    /// App 回到前台：恢复轮换并允许再次提示「还没配对」，但保留「连着 A 时 USB 是 B」的提示去重，避免每次回前台都弹。
    public mutating func prepareForForeground() {
        rotatedCandidateIDs = []
        rotationExhausted = false
        notifiedUnpaired = false
    }
}

/// 不依赖网络和系统状态的纯逻辑选择器：根据认证挑战里的 `keyHint`（协议 8+）或轮换顺序（协议 7 旧 Mac）
/// 决定 USB 握手用哪台已配对 Mac 的密钥。规则与 DESIGN.md 中「手机在 USB 上选择 Mac」一致。
public struct USBKeySelector: Sendable {
    public init() {}

    /// 判断当前已认证会话是否会阻止这次 USB 握手：只用返回 `.use` 的候选继续，其他情况都放弃。
    /// - Parameters:
    ///   - keyHint: 认证挑战携带的 8 字节提示；协议 7 旧 Mac 为 nil。
    ///   - serverNonce: 本次挑战的 serverNonce。
    ///   - candidates: 已配对的 Mac，最近连接过的排在前面。
    ///   - activeAuthenticatedMacID: 当前已认证会话所属 Mac 的候选 id；没有已认证会话时为 nil。
    ///   - state: 跨多次握手的轮换与提示去重状态，会被原地更新。
    public func decide(
        keyHint: Data?,
        serverNonce: Data,
        candidates: [MacKeyHintCandidate],
        activeAuthenticatedMacID: String?,
        state: inout USBKeySelectorState
    ) -> USBKeySelection {
        if let keyHint, !keyHint.isEmpty {
            let matched = candidates.first { candidate in
                (try? PairingCrypto.computeKeyHint(
                    masterSecret: candidate.secretKey,
                    serverNonce: serverNonce
                )) == keyHint
            }
            guard let matched else {
                return .abandon(notice: unpairedNoticeIfNeeded(state: &state))
            }
            if let activeID = activeAuthenticatedMacID, activeID != matched.id {
                let notice: USBSelectionNotice?
                if state.notifiedMismatchForMacID != matched.id {
                    state.notifiedMismatchForMacID = matched.id
                    notice = .usbMacDiffers(displayName: matched.displayName)
                } else {
                    notice = nil
                }
                return .ignoreActiveSession(activeID: activeID, usbMacID: matched.id, notice: notice)
            }
            return .use(candidateID: matched.id)
        }

        // 协议 7 旧 Mac：挑战不带 keyHint，只能按顺序轮换。
        if let activeID = activeAuthenticatedMacID {
            // 只保存了一台 Mac 时行为与以前一致（继续用它的密钥）；有多台时无法判断插着的是哪台，保护当前会话不打断。
            guard candidates.count <= 1, let only = candidates.first else {
                return .abandon(notice: nil)
            }
            return activeID == only.id ? .use(candidateID: only.id) : .abandon(notice: nil)
        }
        if state.rotationExhausted {
            return .abandon(notice: unpairedNoticeIfNeeded(state: &state))
        }
        if let next = candidates.first(where: { !state.rotatedCandidateIDs.contains($0.id) }) {
            state.rotatedCandidateIDs.append(next.id)
            return .use(candidateID: next.id)
        }
        state.rotationExhausted = true
        return .abandon(notice: unpairedNoticeIfNeeded(state: &state))
    }

    /// 无 keyHint 轮换时，当前这一把密钥认证失败后是否还有下一台可试。
    public func hasRemainingRotationCandidates(
        candidates: [MacKeyHintCandidate],
        state: USBKeySelectorState
    ) -> Bool {
        candidates.contains { !state.rotatedCandidateIDs.contains($0.id) }
    }

    private func unpairedNoticeIfNeeded(state: inout USBKeySelectorState) -> USBSelectionNotice? {
        guard !state.notifiedUnpaired else { return nil }
        state.notifiedUnpaired = true
        return .unpaired
    }
}
