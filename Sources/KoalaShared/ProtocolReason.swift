import Foundation

/// A reason the Mac reports in the free-text field of a protocol message, as a code the phone can show in
/// its own language.
///
/// Eight Mac → iPhone payloads have such a field (`authenticationResult`, `moveWindowResponse`,
/// `activateApplicationResponse`, `clipboardPasteResult`, `unlockMacResponse`,
/// `displaySourceSelectionResult`, `fileTransferResult`, `fileTransferListResult`). Up to protocol 8 the
/// field holds Simplified Chinese text. From protocol 9 (`ProtocolConstants.reasonCodeMinimumProtocolVersion`)
/// the payload also ends with a `ProtocolReason`; the text field still holds `chineseText`, the same text as
/// before, so a phone on an older protocol shows what it showed before.
///
/// Wire format, appended after the payload's existing fields: `UInt16` code, then the arguments as an array
/// of strings (`UInt32` count, then each string). A payload without these bytes has no reason.
public struct ProtocolReason: Equatable, Sendable {
    public static let maximumArgumentCount = 8
    public static let maximumArgumentUTF8ByteCount = 1024

    /// The name `resolveApplicationDisplayName` uses for an application it cannot name. It is sent as an
    /// empty argument, so the phone can put its own word for it in the text.
    public static let unnamedApplicationChineseName = "该应用"

    public let rawCode: UInt16
    public let arguments: [String]

    public init(_ code: ProtocolReasonCode, _ arguments: String...) {
        assert(arguments.count == code.argumentCount, "\(code) takes \(code.argumentCount) arguments")
        self.rawCode = code.rawValue
        self.arguments = arguments
    }

    public init(rawCode: UInt16, arguments: [String] = []) {
        self.rawCode = rawCode
        self.arguments = arguments
    }

    /// The application name as an argument: empty for `unnamedApplicationChineseName`.
    public static func applicationNameArgument(_ applicationName: String) -> String {
        applicationName == unnamedApplicationChineseName ? "" : applicationName
    }

    /// The code, when this version knows it and the reason has as many arguments as its text takes;
    /// otherwise nil, and the phone shows a general message instead.
    public var code: ProtocolReasonCode? {
        guard let code = ProtocolReasonCode(rawValue: rawCode), code.argumentCount == arguments.count else {
            return nil
        }
        return code
    }

    /// The Simplified Chinese text the Mac writes into the message field and its logs. It is the text the
    /// Mac sent before reason codes existed. Empty for a reason `code` does not know.
    public var chineseText: String {
        guard let code else { return "" }
        let a = arguments
        switch code {
        case .protocolVersionMismatch: return "协议版本不匹配：客户端 v\(a[0])，服务端 v\(a[1])"
        case .authenticationFailed: return "HMAC 校验失败"
        case .unexpectedMessage: return "拒绝未认证连接发送的消息（type=0x\(a[0])）"

        case .windowPullNotNeededOnPhysicalDisplay: return "物理屏模式下不需要拉窗口，切回手机比例虚拟屏后再拉"
        case .virtualDisplayNotReady: return "虚拟显示器未就绪"
        case .testModeWindowMoveBlocked: return "测试模式安全限制：禁止移动非本进程窗口"
        case .ownWindowMoved: return "已移动本进程窗口"
        case .ownWindowMoveFailed: return "移动本进程窗口失败"
        case .windowNotFound: return "未找到目标 AXUIElement 窗口"
        case .windowMoved: return "窗口移动完成"
        case .windowPositionFailed: return "AX 设置窗口位置失败"
        case .windowPullFailed: return "\(Self.chineseApplicationName(a[0])) 的窗口没能移到手机屏"
        case .fullScreenExitFailed:
            return "\(Self.chineseApplicationName(a[0])) 正在全屏显示，没能退出全屏。请先在 Mac 上退出全屏再试"
        case .testModeActivationBlocked: return "测试模式安全限制：禁止激活非本进程应用"
        case .testModeActivationAndMoveBlocked: return "测试模式安全限制：禁止激活或移动非本进程应用"
        case .applicationNotRunning: return "目标应用未运行"
        case .applicationActivated: return "已激活应用"
        case .applicationActivatedAndFilled: return "已激活并铺满手机屏"
        case .applicationHasNoMovableWindow: return "应用已激活，但当前无可移动窗口"
        case .applicationWindowPositionFailed: return "应用窗口设置位置失败"
        case .applicationWindowNotInAccessibility:
            return "\(Self.chineseApplicationName(a[0])) 已激活，但辅助功能里找不到它的窗口，暂时没法移到手机屏"
        case .displayWidenedForWindow: return "这个窗口最窄 \(a[0]) pt，手机屏已放宽到 \(a[1]) pt 以完整显示"
        case .displayWidenedToLimitForWindow:
            return "这个窗口最窄 \(a[0]) pt，手机屏已放宽到上限 \(a[1]) pt，右侧仍超出约 \(a[2]) pt"
        case .displayAtLimitForWindow: return "这个窗口最窄 \(a[0]) pt，手机屏已达上限 \(a[1]) pt，右侧仍超出约 \(a[2]) pt"
        case .displayWidenedForPanel: return "弹出的面板宽 \(a[0]) pt，手机屏已临时放宽到 \(a[1]) pt，面板关闭后恢复"
        case .panelWiderThanDisplayLimit: return "弹出的面板宽 \(a[0]) pt，超过手机屏上限，右侧仍有部分超出"

        case .pasteDisplaySourceSwitching: return "正在切换显示内容"
        case .pasteSessionEnded: return "连接已结束，未粘贴"
        case .pasteTimedOut: return "Mac 处理超时，未粘贴"
        case .pasteTextTooLarge: return "剪贴板文字超过 2 MB，未粘贴"
        case .pasteClipboardWriteFailed: return "Mac 剪贴板写入失败，未粘贴"
        case .pasteClipboardCheckFailed: return "Mac 剪贴板读回核对失败，未粘贴"
        case .pasteKeystrokeFailed: return "Mac 无法发送 ⌘V，请检查辅助功能权限"

        case .unlockInProgress: return "正在处理上一次解锁请求，请稍候"
        case .unlockRateLimited: return "解锁请求过于频繁，请 3 秒后再试"
        case .unlockMissingPermission: return "Mac 缺少辅助功能或事件发送权限，无法远程解锁"
        case .unlockNotLocked: return "Mac 当前未锁屏"
        case .unlockRequestInvalid: return "解锁请求校验失败，请重试"
        case .unlockPasswordEmpty: return "解锁密码为空"
        case .unlockUntypableCharacter: return "密码包含无法键入的字符"
        case .unlockKeyEventsFailed: return "无法向系统发送键盘事件，请检查 Mac 辅助功能权限"
        case .unlockSucceeded: return "Mac 已解锁"
        case .unlockStillLocked: return "Mac 仍处于锁屏状态，可能密码错误，请重试"
        case .unlockSessionNonceMissing: return "当前会话缺少安全随机数，请重新连接后再试"

        case .displaySourceSwitchInProgress: return "正在切换显示内容，请稍候"
        case .physicalCaptureFailed: return "物理屏采集失败，已切回手机比例虚拟屏"
        case .selectedPhysicalDisplayDisconnected: return "所选物理屏已断开，已切回手机比例虚拟屏"
        case .displaySourceReadyTimedOut: return "等待手机确认显示内容超时"
        case .physicalDisplayDisconnected: return "那块屏幕已断开，已切回手机比例虚拟屏"

        case .fileTransferUnavailable: return "文件传输不可用"
        case .fileTransferTurnedOff: return "Mac 关闭了文件传输"
        case .outboxUnreadable: return "无法读取 Mac 发到手机目录"
        case .macDiskFull: return "Mac 磁盘空间不足"
        case .fileTooLarge: return "文件超过 2 GB"
        case .invalidFileName: return "文件名无效"
        case .receivedFileCreateFailed: return "Mac 无法创建接收文件"
        case .invalidDataOffset: return "文件数据偏移无效"
        case .receivedFileWriteFailed: return "Mac 写入接收文件失败"
        case .checksumMismatch: return "校验不一致已删除"
        case .receivedFileFinishFailed: return "Mac 无法完成接收文件"
        case .invalidFileNameOrPath: return "文件名或路径无效"
        case .fileChanged: return "文件已变化，请刷新"
        case .fileReadFailed: return "Mac 读取文件失败"
        case .connectionLost: return "连接断开，传输中断"
        case .cancelled: return "已取消"
        }
    }

    private static func chineseApplicationName(_ argument: String) -> String {
        argument.isEmpty ? unnamedApplicationChineseName : argument
    }

    func encode(into encoder: inout BinaryEncoder) {
        encoder.writeUInt16(rawCode)
        encoder.writeArray(arguments) { $0.writeString($1) }
    }

    static func decode(from decoder: inout BinaryDecoder) throws -> ProtocolReason {
        let rawCode = try decoder.readUInt16()
        let arguments = try decoder.readArray(maximumCount: maximumArgumentCount) {
            try $0.readString(maximumBytes: maximumArgumentUTF8ByteCount)
        }
        return ProtocolReason(rawCode: rawCode, arguments: arguments)
    }

    /// Reads the reason at the end of a payload, or nil when no bytes are left (a Mac before protocol 9).
    static func decodeIfPresent(from decoder: inout BinaryDecoder) throws -> ProtocolReason? {
        decoder.remainingByteCount > 0 ? try decode(from: &decoder) : nil
    }
}

/// The reasons the Mac reports. A value never changes meaning once released; new reasons get new values.
/// Ranges: 1 authentication, 100 windows and applications, 200 clipboard paste, 300 unlock, 400 display
/// source, 500 file transfer. The arguments are listed in the order the text uses them.
public enum ProtocolReasonCode: UInt16, CaseIterable, Sendable {
    /// Arguments: the phone's version, the Mac's version.
    case protocolVersionMismatch = 1
    case authenticationFailed = 2
    /// Argument: the message type as two hexadecimal digits.
    case unexpectedMessage = 3

    case windowPullNotNeededOnPhysicalDisplay = 100
    case virtualDisplayNotReady = 101
    case testModeWindowMoveBlocked = 102
    case ownWindowMoved = 103
    case ownWindowMoveFailed = 104
    case windowNotFound = 105
    case windowMoved = 106
    case windowPositionFailed = 107
    /// Argument: the application name, empty when the Mac cannot name it.
    case windowPullFailed = 108
    /// Argument: the application name, empty when the Mac cannot name it.
    case fullScreenExitFailed = 109
    case testModeActivationBlocked = 110
    case testModeActivationAndMoveBlocked = 111
    case applicationNotRunning = 112
    case applicationActivated = 113
    case applicationActivatedAndFilled = 114
    case applicationHasNoMovableWindow = 115
    case applicationWindowPositionFailed = 116
    /// Argument: the application name, empty when the Mac cannot name it.
    case applicationWindowNotInAccessibility = 117
    /// Arguments: the window's minimum width, the new display width (points).
    case displayWidenedForWindow = 118
    /// Arguments: the window's minimum width, the display's width limit, the width still clipped (points).
    case displayWidenedToLimitForWindow = 119
    /// Arguments: the window's minimum width, the display's width limit, the width still clipped (points).
    case displayAtLimitForWindow = 120
    /// Arguments: the panel width, the temporary display width (points).
    case displayWidenedForPanel = 121
    /// Argument: the panel width (points).
    case panelWiderThanDisplayLimit = 122

    case pasteDisplaySourceSwitching = 200
    case pasteSessionEnded = 201
    case pasteTimedOut = 202
    case pasteTextTooLarge = 203
    case pasteClipboardWriteFailed = 204
    case pasteClipboardCheckFailed = 205
    case pasteKeystrokeFailed = 206

    case unlockInProgress = 300
    case unlockRateLimited = 301
    case unlockMissingPermission = 302
    case unlockNotLocked = 303
    case unlockRequestInvalid = 304
    case unlockPasswordEmpty = 305
    case unlockUntypableCharacter = 306
    case unlockKeyEventsFailed = 307
    case unlockSucceeded = 308
    case unlockStillLocked = 309
    case unlockSessionNonceMissing = 310

    case displaySourceSwitchInProgress = 400
    case physicalCaptureFailed = 401
    case selectedPhysicalDisplayDisconnected = 402
    case displaySourceReadyTimedOut = 403
    case physicalDisplayDisconnected = 404

    case fileTransferUnavailable = 500
    case fileTransferTurnedOff = 501
    case outboxUnreadable = 502
    case macDiskFull = 503
    case fileTooLarge = 504
    case invalidFileName = 505
    case receivedFileCreateFailed = 506
    case invalidDataOffset = 507
    case receivedFileWriteFailed = 508
    case checksumMismatch = 509
    case receivedFileFinishFailed = 510
    case invalidFileNameOrPath = 511
    case fileChanged = 512
    case fileReadFailed = 513
    case connectionLost = 514
    case cancelled = 515

    /// How many arguments the text of this code takes.
    public var argumentCount: Int {
        switch self {
        case .protocolVersionMismatch, .displayWidenedForWindow, .displayWidenedForPanel:
            return 2
        case .displayWidenedToLimitForWindow, .displayAtLimitForWindow:
            return 3
        case .unexpectedMessage, .windowPullFailed, .fullScreenExitFailed, .applicationWindowNotInAccessibility,
             .panelWiderThanDisplayLimit:
            return 1
        default:
            return 0
        }
    }

    /// Whether a successful window move or application activation with this reason still tells the user
    /// something: the display was widened. The phone shows only these on success, as it showed only
    /// texts containing "放宽" before codes existed.
    public var isWideningNotice: Bool {
        switch self {
        case .displayWidenedForWindow, .displayWidenedToLimitForWindow, .displayWidenedForPanel:
            return true
        default:
            return false
        }
    }
}

extension ProtocolMessage {
    /// The message as a peer that announced `peerProtocolVersion` in its `hello` can decode it. Below
    /// `ProtocolConstants.reasonCodeMinimumProtocolVersion`, or when no `hello` has arrived, the reason is
    /// removed: the payload is then byte for byte the protocol 8 payload, with the Chinese text in its
    /// message field. A peer on protocol 8 or older rejects a payload with bytes it does not expect.
    public func adapted(toPeerProtocolVersion peerProtocolVersion: UInt16?) -> ProtocolMessage {
        guard (peerProtocolVersion ?? 0) < ProtocolConstants.reasonCodeMinimumProtocolVersion else { return self }
        switch self {
        case .authenticationResult(var payload) where payload.reason != nil:
            payload.reason = nil
            return .authenticationResult(payload)
        case .moveWindowResponse(var payload) where payload.reason != nil:
            payload.reason = nil
            return .moveWindowResponse(payload)
        case .activateApplicationResponse(var payload) where payload.reason != nil:
            payload.reason = nil
            return .activateApplicationResponse(payload)
        case .clipboardPasteResult(var payload) where payload.reason != nil:
            payload.reason = nil
            return .clipboardPasteResult(payload)
        case .unlockMacResponse(var payload) where payload.reason != nil:
            payload.reason = nil
            return .unlockMacResponse(payload)
        case .displaySourceSelectionResult(var payload) where payload.reason != nil:
            payload.reason = nil
            return .displaySourceSelectionResult(payload)
        case .fileTransferResult(var payload) where payload.reason != nil:
            payload.reason = nil
            return .fileTransferResult(payload)
        case .fileTransferListResult(var payload) where payload.reason != nil:
            payload.reason = nil
            return .fileTransferListResult(payload)
        default:
            return self
        }
    }
}
