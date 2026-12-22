import Foundation
import KoalaShared

/// How the Mac ends a session that a newly authenticated session replaces.
enum SessionTakeoverAction: Equatable {
    /// Close the replaced channel at once, as before protocol 11: the replaced phone cannot decode
    /// `sessionTakenOver`, it did not identify its installation, or it is the same installation connecting again
    /// or over another path.
    case closeWithoutNotice
    /// Another device took over a phone on protocol 11 or later: send `sessionTakenOver`, then close.
    case notifyThenClose
}

enum SessionTakeoverPolicy {
    /// How long the Mac waits for the notice to be handed to the transport before it closes the replaced
    /// channel anyway. Only a background queue waits; see `notifyThenClose`.
    static let noticeDeadlineSeconds: TimeInterval = 1.0

    /// The installation identifiers come from the authentication responses (protocol 11). The same phone
    /// sends the same identifier on USB, the LAN and the relay and on every reconnect, so only a different
    /// identifier, or none from the replacement (an older phone or another client), means another device.
    static func action(
        replacedPeerProtocolVersion: UInt16?,
        replacedInstallationIdentifier: Data?,
        replacementInstallationIdentifier: Data?
    ) -> SessionTakeoverAction {
        guard let version = replacedPeerProtocolVersion,
              version >= ProtocolConstants.sessionTakeoverMinimumProtocolVersion,
              let replacedIdentifier = replacedInstallationIdentifier else {
            return .closeWithoutNotice
        }
        return replacedIdentifier == replacementInstallationIdentifier ? .closeWithoutNotice : .notifyThenClose
    }

    /// Sends `sessionTakenOver` on `channel` and closes it when the send has completed or `deadlineSeconds`
    /// have passed, whichever comes first, so a stalled link cannot keep the replaced channel open. The caller
    /// runs on the new session's receive queue; the wait runs on `waitQueue`, never on the main queue, a
    /// serial queue of the server or under `sessionLock`. `onClosed` gets whether the send completed in time.
    static func notifyThenClose(
        _ channel: MessageTransportChannel,
        deadlineSeconds: TimeInterval = noticeDeadlineSeconds,
        waitQueue: DispatchQueue = .global(qos: .utility),
        onClosed: ((Bool) -> Void)? = nil
    ) {
        let sent = DispatchGroup()
        sent.enter()
        channel.send(.sessionTakenOver) { _ in
            sent.leave()
        }
        waitQueue.async {
            let result = sent.wait(timeout: .now() + deadlineSeconds)
            channel.close()
            onClosed?(result == .success)
        }
    }

    /// The first 8 hexadecimal digits of an installation identifier for a log line, or "-" without one. The
    /// identifier is not a secret, but the log needs no more than this to tell two phones apart.
    static func logPrefix(_ identifier: Data?) -> String {
        guard let identifier, !identifier.isEmpty else { return "-" }
        return identifier.prefix(4).map { String(format: "%02x", $0) }.joined()
    }
}

extension MacStreamServer {
    /// Ends the session `replacement` replaced. A phone on protocol 11 that another device took over is told
    /// so before its channel closes, and then stops reconnecting on its own; in every other case the channel
    /// closes at once as before. The replaced session is no longer active, so `handleAuthenticatedMessage`
    /// ignores what it still sends until the channel is closed.
    func endReplacedSession(_ replaced: ClientSessionContext, replacement: ClientSessionContext) {
        let replacedIdentifier = replaced.securityGate.authenticatedInstallationIdentifier
        let replacementIdentifier = replacement.securityGate.authenticatedInstallationIdentifier
        let action = SessionTakeoverPolicy.action(
            replacedPeerProtocolVersion: replaced.securityGate.authenticatedHello?.protocolVersion,
            replacedInstallationIdentifier: replacedIdentifier,
            replacementInstallationIdentifier: replacementIdentifier
        )
        switch action {
        case .closeWithoutNotice:
            replaced.channel.close()
        case .notifyThenClose:
            print("[Session][\(replacement.connectionPath.displayTitle)] 另一台设备（\(SessionTakeoverPolicy.logPrefix(replacementIdentifier))）接管了会话，通知原来的手机（\(SessionTakeoverPolicy.logPrefix(replacedIdentifier))，\(replaced.connectionPath.displayTitle)）后断开它")
            fflush(stdout)
            SessionTakeoverPolicy.notifyThenClose(replaced.channel)
        }
    }
}
