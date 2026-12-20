import Foundation
import KoalaShared

// The texts the phone shows for the reasons a Mac reports (`ProtocolReason`, protocol 9 and later). Each key
// is the Mac's Simplified Chinese text (`ProtocolReason.chineseText`) with its arguments as `%@`, so a phone
// set to Simplified Chinese shows exactly what the Mac wrote. A Mac before protocol 9 sends no code; then
// the phone shows the Mac's own text, as it did before.

extension ProtocolReason {
    /// The reason in the phone's language, or a general message for a code this version does not know.
    public var localizedText: String {
        guard let code else {
            return String(localized: "Mac 返回了这个版本不认识的原因（代码 \(String(rawCode))），请把 App 更新到最新版本")
        }
        let a = arguments
        switch code {
        case .protocolVersionMismatch: return String(localized: "协议版本不匹配：客户端 v\(a[0])，服务端 v\(a[1])")
        case .authenticationFailed: return String(localized: "HMAC 校验失败")
        case .unexpectedMessage: return String(localized: "拒绝未认证连接发送的消息（type=0x\(a[0])）")

        case .windowPullNotNeededOnPhysicalDisplay: return String(localized: "物理屏模式下不需要拉窗口，切回手机比例虚拟屏后再拉")
        case .virtualDisplayNotReady: return String(localized: "虚拟显示器未就绪")
        case .testModeWindowMoveBlocked: return String(localized: "测试模式安全限制：禁止移动非本进程窗口")
        case .ownWindowMoved: return String(localized: "已移动本进程窗口")
        case .ownWindowMoveFailed: return String(localized: "移动本进程窗口失败")
        case .windowNotFound: return String(localized: "未找到目标 AXUIElement 窗口")
        case .windowMoved: return String(localized: "窗口移动完成")
        case .windowPositionFailed: return String(localized: "AX 设置窗口位置失败")
        case .windowPullFailed: return String(localized: "\(Self.localizedApplicationName(a[0])) 的窗口没能移到手机屏")
        case .fullScreenExitFailed:
            return String(localized: "\(Self.localizedApplicationName(a[0])) 正在全屏显示，没能退出全屏。请先在 Mac 上退出全屏再试")
        case .testModeActivationBlocked: return String(localized: "测试模式安全限制：禁止激活非本进程应用")
        case .testModeActivationAndMoveBlocked: return String(localized: "测试模式安全限制：禁止激活或移动非本进程应用")
        case .applicationNotRunning: return String(localized: "目标应用未运行")
        case .applicationActivated: return String(localized: "已激活应用")
        case .applicationActivatedAndFilled: return String(localized: "已激活并铺满手机屏")
        case .applicationHasNoMovableWindow: return String(localized: "应用已激活，但当前无可移动窗口")
        case .applicationWindowPositionFailed: return String(localized: "应用窗口设置位置失败")
        case .applicationWindowNotInAccessibility:
            return String(localized: "\(Self.localizedApplicationName(a[0])) 已激活，但辅助功能里找不到它的窗口，暂时没法移到手机屏")
        case .displayWidenedForWindow:
            return String(localized: "这个窗口最窄 \(a[0]) pt，手机屏已放宽到 \(a[1]) pt 以完整显示")
        case .displayWidenedToLimitForWindow:
            return String(localized: "这个窗口最窄 \(a[0]) pt，手机屏已放宽到上限 \(a[1]) pt，右侧仍超出约 \(a[2]) pt")
        case .displayAtLimitForWindow:
            return String(localized: "这个窗口最窄 \(a[0]) pt，手机屏已达上限 \(a[1]) pt，右侧仍超出约 \(a[2]) pt")
        case .displayWidenedForPanel:
            return String(localized: "弹出的面板宽 \(a[0]) pt，手机屏已临时放宽到 \(a[1]) pt，面板关闭后恢复")
        case .panelWiderThanDisplayLimit:
            return String(localized: "弹出的面板宽 \(a[0]) pt，超过手机屏上限，右侧仍有部分超出")

        case .pasteDisplaySourceSwitching: return String(localized: "正在切换显示内容")
        case .pasteSessionEnded: return String(localized: "连接已结束，未粘贴")
        case .pasteTimedOut: return String(localized: "Mac 处理超时，未粘贴")
        case .pasteTextTooLarge: return String(localized: "剪贴板文字超过 2 MB，未粘贴")
        case .pasteClipboardWriteFailed: return String(localized: "Mac 剪贴板写入失败，未粘贴")
        case .pasteClipboardCheckFailed: return String(localized: "Mac 剪贴板读回核对失败，未粘贴")
        case .pasteKeystrokeFailed: return String(localized: "Mac 无法发送 ⌘V，请检查辅助功能权限")

        case .unlockInProgress: return String(localized: "正在处理上一次解锁请求，请稍候")
        case .unlockRateLimited: return String(localized: "解锁请求过于频繁，请 3 秒后再试")
        case .unlockMissingPermission: return String(localized: "Mac 缺少辅助功能或事件发送权限，无法远程解锁")
        case .unlockNotLocked: return String(localized: "Mac 当前未锁屏")
        case .unlockRequestInvalid: return String(localized: "解锁请求校验失败，请重试")
        case .unlockPasswordEmpty: return String(localized: "解锁密码为空")
        case .unlockUntypableCharacter: return String(localized: "密码包含无法键入的字符")
        case .unlockKeyEventsFailed: return String(localized: "无法向系统发送键盘事件，请检查 Mac 辅助功能权限")
        case .unlockSucceeded: return String(localized: "Mac 已解锁")
        case .unlockStillLocked: return String(localized: "Mac 仍处于锁屏状态，可能密码错误，请重试")
        case .unlockSessionNonceMissing: return String(localized: "当前会话缺少安全随机数，请重新连接后再试")

        case .displaySourceSwitchInProgress: return String(localized: "正在切换显示内容，请稍候")
        case .physicalCaptureFailed: return String(localized: "物理屏采集失败，已切回手机比例虚拟屏")
        case .selectedPhysicalDisplayDisconnected: return String(localized: "所选物理屏已断开，已切回手机比例虚拟屏")
        case .displaySourceReadyTimedOut: return String(localized: "等待手机确认显示内容超时")
        case .physicalDisplayDisconnected: return String(localized: "那块屏幕已断开，已切回手机比例虚拟屏")

        case .fileTransferUnavailable: return String(localized: "文件传输不可用")
        case .fileTransferTurnedOff: return String(localized: "Mac 关闭了文件传输")
        case .outboxUnreadable: return String(localized: "无法读取 Mac 发到手机目录")
        case .macDiskFull: return String(localized: "Mac 磁盘空间不足")
        case .fileTooLarge: return String(localized: "文件超过 2 GB")
        case .invalidFileName: return String(localized: "文件名无效")
        case .receivedFileCreateFailed: return String(localized: "Mac 无法创建接收文件")
        case .invalidDataOffset: return String(localized: "文件数据偏移无效")
        case .receivedFileWriteFailed: return String(localized: "Mac 写入接收文件失败")
        case .checksumMismatch: return String(localized: "校验不一致已删除")
        case .receivedFileFinishFailed: return String(localized: "Mac 无法完成接收文件")
        case .invalidFileNameOrPath: return String(localized: "文件名或路径无效")
        case .fileChanged: return String(localized: "文件已变化，请刷新")
        case .fileReadFailed: return String(localized: "Mac 读取文件失败")
        case .connectionLost: return String(localized: "连接断开，传输中断")
        case .cancelled: return String(localized: "已取消")
        }
    }

    /// The Mac sends an empty name for an application it cannot name (`ProtocolReason.applicationNameArgument`).
    private static func localizedApplicationName(_ argument: String) -> String {
        argument.isEmpty ? String(localized: "该应用") : argument
    }
}

extension AuthenticationResultPayload {
    /// What the phone shows when the Mac rejects the connection: the version mismatch, or for any other
    /// rejection the hint that the pairing key does not match.
    var localizedRejectionText: String {
        if let reason {
            switch reason.code {
            case .protocolVersionMismatch?, nil:
                return String(localized: "连接失败：\(reason.localizedText)")
            default:
                return String(localized: "TLS 或认证失败：配对密钥不匹配，请重新扫码")
            }
        }
        let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
        if ConnectionErrorFormatter.isProtocolVersionRejection(serverMessage: trimmed) {
            return String(localized: "连接失败：\(trimmed)")
        }
        return String(localized: "TLS 或认证失败：配对密钥不匹配，请重新扫码")
    }
}

extension ClipboardPasteResultPayload {
    /// The paste result in the phone's language, or the Mac's own text from a Mac before protocol 9.
    var localizedMessage: String { reason?.localizedText ?? message }
}

extension UnlockMacResponsePayload {
    /// The unlock result in the phone's language, or the Mac's own text from a Mac before protocol 9.
    var localizedMessage: String { reason?.localizedText ?? message }
}

extension DisplaySourceSelectionResultPayload {
    /// The switch result in the phone's language, or the Mac's own text from a Mac before protocol 9.
    var localizedMessage: String { reason?.localizedText ?? message }
}

extension FileTransferResultPayload {
    /// Why the transfer failed in the phone's language, or the Mac's own text from a Mac before protocol 9.
    var localizedFailureReason: String? { reason?.localizedText ?? failureReason }
}

extension FileTransferListResultPayload {
    /// Why the list is unavailable in the phone's language, or the Mac's own text from a Mac before protocol 9.
    var localizedUnavailableReason: String? { reason?.localizedText ?? unavailableReason }
}
