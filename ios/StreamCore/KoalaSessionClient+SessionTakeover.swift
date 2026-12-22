import Foundation
import KoalaShared

/// From protocol 11: the Mac reported that another device connected and took over this phone's session.
public struct SessionTakeoverNotice {
    /// The Mac's name as the phone lists it, or nil when the phone knows none.
    public let macName: String?
    /// What `reconnectAfterSessionTakeover()` connects to.
    internal let reconnectTarget: KoalaSessionClient.RetryTarget?
}

/// When another device takes over the Mac, the Mac sends `sessionTakenOver` to the phone it replaces and then
/// closes that phone's connection. Before protocol 11 the phone took that for a dropped connection and
/// reconnected, which took the session back and made the Mac close the other phone, which reconnected in turn.
///
/// Now the phone ends the session as if the user had disconnected (`disconnect()`, which stops the USB
/// listener and makes every automatic reconnect path stop) and keeps `sessionTakeover` set until the user acts:
/// the reconnect button, a pairing string, choosing a Mac, a Bonjour Mac, the retry button or starting USB
/// listening by hand. Until then `connectDirect`, `scheduleRelayAfterUSBGrace` and `startUSBAutoListener`
/// return at once, and a USB connection the Mac opens is closed without a handshake
/// (`startUSBAutoHandshake`), so neither a timer, the network monitor, the return to the foreground nor the
/// Mac's USB connector can take the session back.
@MainActor
extension KoalaSessionClient {
    /// The reason recorded in the diagnostics when the session is taken over.
    static var sessionTakeoverDiagnosticReason: String { String(localized: "已被另一台设备接管") }

    /// Applies `sessionTakenOver` received on `channel`. The receive queue queues one main-actor task for the
    /// notice and another for the disconnect that follows; whichever runs first calls this (the disconnect
    /// handler reads `ChannelAttemptState.sessionTakenOverReceived`), and the other then finds the channel gone.
    /// Only the channel of the current authenticated session counts: a channel the phone already replaced, a
    /// race leg that lost, or a handshake in progress is not this phone's session on the Mac.
    internal func applySessionTakenOver(on channel: MessageTransportChannel) {
        guard activeChannel === channel, isCurrentChannelAuthenticated else { return }
        let path = activeConnectionPath
        let notice = SessionTakeoverNotice(
            macName: macNameForSessionTakeover(),
            reconnectTarget: sessionTakeoverReconnectTarget()
        )
        Self.sessionLogger.notice("sessionTakenOver path=\(path?.rawValue ?? "none", privacy: .public)")
        if let path {
            recordDiagnosticFailure(path: path, reason: Self.sessionTakeoverDiagnosticReason)
        }
        disconnect()
        // Set in the same main-actor turn as the disconnect, so no observer sees the state without the reason.
        sessionTakeover = notice
    }

    /// The reconnect button: connects to the same Mac the way the user would, which takes the session back;
    /// the other phone, on protocol 11, is then told the same way.
    public func reconnectAfterSessionTakeover() {
        guard let notice = sessionTakeover else { return }
        sessionTakeover = nil
        switch notice.reconnectTarget {
        case .credentials(let credentials):
            applyPairingCredentials(credentials)
        case .bonjour(let endpoint, let serviceName, let secretKey, let useTLS):
            connectToBonjourEndpoint(endpoint, serviceName: serviceName, secretKey: secretKey, useTLS: useTLS)
        case nil:
            startUSBAutoListener()
        }
    }

    /// Called before a user action that is not itself a connection entry point (starting USB listening from
    /// the home screen), so that it is not blocked by a takeover the user has seen.
    public func clearSessionTakeover() {
        sessionTakeover = nil
    }

    private func sessionTakeoverReconnectTarget() -> RetryTarget? {
        // A USB session has no retry target of its own; its Mac is the one the handshake chose.
        if activeConnectionPath != .usb, let target = lastRetryTarget {
            return target
        }
        if let credentials = activeCredentials {
            return .credentials(credentials)
        }
        return lastRetryTarget
    }

    private func macNameForSessionTakeover() -> String? {
        guard let credentials = activeCredentials else { return nil }
        if let saved = hostStore.savedHosts.first(where: {
            $0.secretKeyHex.caseInsensitiveCompare(credentials.secretKeyHex) == .orderedSame
        }) {
            return SavedHostStore.displayName(for: saved, among: hostStore.savedHosts)
        }
        let name = credentials.serverName.trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? nil : name
    }

    /// The text of the home screen card while `sessionTakeover` is set.
    public var sessionTakeoverMessage: String? {
        guard let notice = sessionTakeover else { return nil }
        if let name = notice.macName {
            return String(localized: "另一台设备连接了「\(name)」，这台手机已断开，不会自动重连。点「重新连接」可以把连接切回这台手机。")
        }
        return String(localized: "另一台设备连接了这台 Mac，这台手机已断开，不会自动重连。点「重新连接」可以把连接切回这台手机。")
    }
}
