import Foundation
import UIKit
import KoalaShared

/// 读一次剪贴板文字的结果。
public enum ClipboardTextReadResult: Equatable, Sendable {
    case text(String)
    /// 剪贴板里没有文字，或文字为空。
    case noText
    /// 剪贴板里有文字却读不到：用户在 iOS 的「允许粘贴」提示里选了不允许。
    case notAllowed
}

/// 一次剪贴板读取读完后做什么。
enum ClipboardReadPurpose {
    /// 回到前台时同步：只把文字写进 Mac 的剪贴板。`changeCountBeforeRead` 是发起前记下的计数，
    /// `changeCountAtRead` 是发起时读到的计数；读完发现会话已变时据此恢复，下次回到前台再同步。
    case sync(force: Bool, changeCountBeforeRead: Int, changeCountAtRead: Int)
    /// 外接键盘上带其他修饰键的 ⌘V（如 ⌘⇧V）：先把文字写进 Mac 的剪贴板，再发这个按键。
    case syncThenSendKey(character: String, modifiers: InputModifierFlags)
    /// 「粘贴手机剪贴板到 Mac」按钮、键盘条「粘贴」和外接键盘 ⌘V：写进 Mac 的剪贴板并粘贴。
    case paste
    /// 首页「粘贴」配对串：只把结果交给调用方，不发给 Mac。
    case pairing(@MainActor (ClipboardTextReadResult) -> Void)
}

/// 正在进行的那一次剪贴板读取。
struct PendingClipboardRead {
    let identifier: UInt64
    let purpose: ClipboardReadPurpose
    /// 发起时已认证的通道；配对读取没有。读完时已认证的通道不是它，结果就不发给 Mac。
    weak var channel: MessageTransportChannel?
    /// 用户在读取期间断开或打开了「只看不操作」：读完直接丢弃。
    var isDiscardedByUser = false
}

/// 把剪贴板带到读取队列上读取。生产环境是 `UIPasteboard.general`：它在 iOS SDK 里标为 `NS_SWIFT_SENDABLE`、
/// 没有标 `NS_SWIFT_UI_ACTOR`（`UIView`、`UIDevice` 标了），Apple 的文档页也列出它遵循 `Sendable`，可以在主线程以外读取。
/// 这里标 `@unchecked Sendable`，是因为 `SessionPasteboard` 协议本身不要求 `Sendable`：测试替身里有不加锁的简单类，
/// 而会在读取期间被主线程访问的测试替身自己加锁。这个盒子只把引用带到读取队列读一次，不保存状态，用不上 actor。
struct SessionPasteboardReadTransfer: @unchecked Sendable {
    let pasteboard: SessionPasteboard

    /// 只读 `hasStrings` 和 `string`。内容来自别的 App 时，iOS 弹出「允许粘贴」，读 `string` 会一直阻塞到用户作答；
    /// 用户不允许时 `string` 是 nil。
    func readText() -> ClipboardTextReadResult {
        guard pasteboard.hasStrings else { return .noText }
        guard let text = pasteboard.string else { return .notAllowed }
        return text.isEmpty ? .noText : .text(text)
    }
}

/// 读取手机剪贴板的所有入口：回到前台时的自动同步、粘贴到 Mac、外接键盘 ⌘ 组合键和首页「粘贴」配对串。
///
/// 读取剪贴板文字可能一直阻塞到用户回答 iOS 的「允许粘贴」（2026-12-22 真机上停了约 3 分钟）。在主线程上读，
/// 这段时间界面、视频、心跳和输入全部停住，Mac 10 秒收不到消息就结束会话。所以文字只在 `clipboardReadQueue` 上读，
/// 主线程只读不会弹提示的 `changeCount`，读完回到主 actor 处理结果。同一时间只读一次：上一次还没返回时，
/// 自动同步不发起，用户的粘贴操作给出提示。
///
/// 读完时的规则：
/// - 文字只发给发起读取时已认证、读完时仍是当前会话的那条通道。
/// - 读取期间会话断开或重连（通道变了），读到的文字明确丢弃：不发给新会话，界面提示没有发出或没有粘贴；
///   自动同步还恢复发起前的计数，下次回到前台再同步一次。
/// - 读取期间用户断开或打开「只看不操作」，读到的文字直接丢弃。
@MainActor
extension KoalaSessionClient {
    internal var isClipboardReadInFlightForTesting: Bool {
        pendingClipboardRead != nil
    }

    /// 协议 4 由 Mac 原子完成写入、核对和 ⌘V；旧 Mac 保留原顺序，但空剪贴板绝不发送按键。
    /// 没有已认证的会话时不读剪贴板。
    public func pasteClipboardToMac() {
        guard !isViewOnlyModeEnabled else {
            windowActionNotice = WindowActionNotice(text: Self.viewOnlyModeBlockedNoticeText)
            return
        }
        guard !isRemoteInputSuspended else {
            windowActionNotice = WindowActionNotice(text: String(localized: "正在切换显示内容"))
            return
        }
        guard let channel = authenticatedActiveChannel else {
            windowActionNotice = WindowActionNotice(text: String(localized: "尚未连接 Mac，未粘贴"))
            return
        }
        guard pendingClipboardRead == nil else {
            windowActionNotice = WindowActionNotice(text: String(localized: "正在读取手机剪贴板"))
            return
        }
        lastLocalPasteboardCount = pasteboard.changeCount
        beginClipboardRead(.paste, channel: channel)
    }

    public func syncLocalClipboardToMacIfNeeded(force: Bool = false) {
        guard !isViewOnlyModeEnabled else { return }
        // 没有已认证的会话时文字无处可发；此时读取剪贴板只会让 iOS 平白弹出「允许粘贴」提示。
        // 连计数也不记，连上 Mac 后下次回到前台照常同步。
        guard let channel = authenticatedActiveChannel else { return }
        // 上一次读取还在等用户回答「允许粘贴」：不发起第二次，也不记计数，下次回到前台照常同步。
        guard pendingClipboardRead == nil else { return }
        let changeCount = pasteboard.changeCount
        if !force && changeCount == lastLocalPasteboardCount {
            return
        }
        let changeCountBeforeRead = lastLocalPasteboardCount
        // 发起前就记下计数：用户点了「不允许粘贴」后，剪贴板没有再变化就不再读取，也就不再弹提示。
        lastLocalPasteboardCount = changeCount
        beginClipboardRead(
            .sync(force: force, changeCountBeforeRead: changeCountBeforeRead, changeCountAtRead: changeCount),
            channel: channel
        )
    }

    /// 外接键盘上带其他修饰键的 ⌘V（如 ⌘⇧V）：先把手机剪贴板的文字写进 Mac 的剪贴板，读完再发这个按键，
    /// Mac 粘贴的就是手机上的文字。没有读到文字（剪贴板里没有文字，或用户不允许粘贴）时照常发按键。
    public func syncLocalClipboardToMacThenSendModifiedCharacter(
        _ character: String,
        modifiers: InputModifierFlags
    ) {
        guard !isRemoteInputSuspended, !character.isEmpty,
              let channel = authenticatedActiveChannel else { return }
        guard pendingClipboardRead == nil else {
            windowActionNotice = WindowActionNotice(text: String(localized: "正在读取手机剪贴板"))
            return
        }
        lastLocalPasteboardCount = pasteboard.changeCount
        beginClipboardRead(.syncThenSendKey(character: character, modifiers: modifiers), channel: channel)
    }

    /// 首页「粘贴」：读取剪贴板里的配对串，读完在主 actor 上调用 `completion`。与发给 Mac 的读取一样在读取队列上读，
    /// 同一时间只读一次；不需要已认证的会话。另一次读取还没结束时不读，返回 false。
    @discardableResult
    public func readClipboardTextForPairing(
        completion: @escaping @MainActor (ClipboardTextReadResult) -> Void
    ) -> Bool {
        guard pendingClipboardRead == nil else { return false }
        beginClipboardRead(.pairing(completion), channel: nil)
        return true
    }

    /// 用户断开或打开「只看不操作」：正在进行的读取读完后直接丢弃。读取本身停不下来（iOS 可能仍在等用户作答），
    /// 所以仍算作进行中，直到它返回。配对读取不受影响。
    internal func discardPendingClipboardReadForUserAction() {
        guard var pending = pendingClipboardRead else { return }
        if case .pairing = pending.purpose { return }
        pending.isDiscardedByUser = true
        pendingClipboardRead = pending
    }

    private func beginClipboardRead(_ purpose: ClipboardReadPurpose, channel: MessageTransportChannel?) {
        clipboardReadSequence &+= 1
        let identifier = clipboardReadSequence
        pendingClipboardRead = PendingClipboardRead(identifier: identifier, purpose: purpose, channel: channel)
        let transfer = SessionPasteboardReadTransfer(pasteboard: pasteboard)
        clipboardReadQueue.async { [weak self] in
            let result = transfer.readText()
            Task { @MainActor [weak self] in
                self?.finishClipboardRead(identifier: identifier, result: result)
            }
        }
    }

    private func finishClipboardRead(identifier: UInt64, result: ClipboardTextReadResult) {
        guard let pending = pendingClipboardRead, pending.identifier == identifier else { return }
        pendingClipboardRead = nil
        if case .pairing(let completion) = pending.purpose {
            completion(result)
            return
        }
        guard !pending.isDiscardedByUser, !isViewOnlyModeEnabled else {
            Self.sessionLogger.notice("clipboardReadDiscarded reason=userAction")
            return
        }
        guard let channel = pending.channel, channel === authenticatedActiveChannel else {
            discardClipboardReadAfterSessionChange(pending.purpose, result: result)
            return
        }
        switch pending.purpose {
        case .sync(let force, _, _):
            guard case .text(let text) = result else { return }
            if !force && text == lastAppliedRemoteClipboardText {
                return
            }
            sendClipboardTextForSync(text, on: channel)
        case .syncThenSendKey(let character, let modifiers):
            if case .text(let text) = result {
                sendClipboardTextForSync(text, on: channel)
            }
            sendModifiedCharacter(character, modifiers: modifiers)
        case .paste:
            pasteClipboardReadResult(result, on: channel)
        case .pairing:
            break
        }
    }

    /// 读取期间会话断开或重连：读到的文字不发给读完时的会话。没读到文字时没有东西丢失，不提示。
    private func discardClipboardReadAfterSessionChange(
        _ purpose: ClipboardReadPurpose,
        result: ClipboardTextReadResult
    ) {
        guard case .text = result else { return }
        switch purpose {
        case .sync(_, let changeCountBeforeRead, let changeCountAtRead):
            Self.sessionLogger.notice("clipboardReadDiscarded reason=sessionChanged purpose=sync")
            // 文字没有发出：恢复发起前的计数，下次回到前台再同步。期间计数又被改过（例如 Mac 写入了剪贴板）就不动它。
            if lastLocalPasteboardCount == changeCountAtRead {
                lastLocalPasteboardCount = changeCountBeforeRead
            }
            windowActionNotice = WindowActionNotice(
                text: String(localized: "连接已变化，手机剪贴板的文字没有发给 Mac")
            )
        case .syncThenSendKey, .paste:
            Self.sessionLogger.notice("clipboardReadDiscarded reason=sessionChanged purpose=paste")
            windowActionNotice = WindowActionNotice(text: String(localized: "连接已变化，未粘贴"))
        case .pairing:
            break
        }
    }

    private func sendClipboardTextForSync(_ text: String, on channel: MessageTransportChannel) {
        guard text.utf8.count <= ProtocolConstants.maximumClipboardTextByteCount else {
            InputDebugLog.log("clipboard sync rejected: text exceeds 2 MB")
            return
        }
        outboundClipboardSeq += 1
        channel.send(.clipboardText(ClipboardTextPayload(text: text, changeCount: outboundClipboardSeq)))
    }

    private func pasteClipboardReadResult(_ result: ClipboardTextReadResult, on channel: MessageTransportChannel) {
        let text: String
        switch result {
        case .noText:
            windowActionNotice = WindowActionNotice(text: String(localized: "手机剪贴板里没有文字"))
            return
        case .notAllowed:
            windowActionNotice = WindowActionNotice(text: String(localized: "未允许读取手机剪贴板，未粘贴"))
            return
        case .text(let readText):
            text = readText
        }
        guard text.utf8.count <= ProtocolConstants.maximumClipboardTextByteCount else {
            InputDebugLog.log("clipboard paste rejected: text exceeds 2 MB")
            windowActionNotice = WindowActionNotice(text: String(localized: "剪贴板文字超过 2 MB，未粘贴"))
            return
        }
        guard !isRemoteInputSuspended else {
            windowActionNotice = WindowActionNotice(text: String(localized: "正在切换显示内容"))
            return
        }

        outboundClipboardSeq += 1
        let sequenceNumber = outboundClipboardSeq
        if activeSessionSupportsAtomicClipboardPaste {
            pendingClipboardPasteSequence = sequenceNumber
            clipboardPasteTimeoutTask?.cancel()
            channel.send(.clipboardPasteRequest(ClipboardPasteRequestPayload(
                text: text,
                sequenceNumber: sequenceNumber
            )))
            let timeoutNs = UInt64(clipboardPasteTimeoutSeconds * 1_000_000_000)
            clipboardPasteTimeoutTask = Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: timeoutNs)
                guard !Task.isCancelled,
                      let self,
                      self.pendingClipboardPasteSequence == sequenceNumber else { return }
                self.pendingClipboardPasteSequence = nil
                self.clipboardPasteTimeoutTask = nil
                self.windowActionNotice = WindowActionNotice(text: String(localized: "Mac 没有及时回应，未确认是否已粘贴"))
            }
        } else {
            channel.send(.clipboardText(ClipboardTextPayload(text: text, changeCount: sequenceNumber)))
            channel.send(.inputEvent(.modifiedCharacter(character: "v", modifierFlags: [.command])))
            windowActionNotice = WindowActionNotice(text: String(localized: "已同步剪贴板并发送 ⌘V"))
        }
    }
}
