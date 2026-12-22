import Foundation
import KoalaShared

/// The channel a Mac session sends through, gated by the version the phone announced in its `hello`, so a
/// phone never receives bytes it cannot decode, whichever part of the server produced the message:
///
/// - A message whose type the phone's version does not know (`ProtocolMessageType.minimumPeerProtocolVersion`)
///   is not sent; its completion gets `MessageNotSentToOlderPeer`. Before a `hello` only types every version
///   knows are sent.
/// - Every other message passes `ProtocolMessage.adapted(toPeerProtocolVersion:)`, so a phone on protocol 8 or
///   older never receives a reason code.
final class PeerVersionGatedChannel: MessageTransportChannel {
    /// The completion error for a message the channel did not send because the phone's protocol version
    /// cannot decode its type.
    struct MessageNotSentToOlderPeer: Error, Equatable {
        let messageType: ProtocolMessageType
        let peerProtocolVersion: UInt16?
    }

    private let underlying: MessageTransportChannel
    private let peerProtocolVersion: () -> UInt16?

    init(_ underlying: MessageTransportChannel, peerProtocolVersion: @escaping () -> UInt16?) {
        self.underlying = underlying
        self.peerProtocolVersion = peerProtocolVersion
    }

    var remoteDescription: String { underlying.remoteDescription }

    var onMessage: ((ProtocolMessage) -> Void)? {
        get { underlying.onMessage }
        set { underlying.onMessage = newValue }
    }

    var onDisconnect: ((Error?) -> Void)? {
        get { underlying.onDisconnect }
        set { underlying.onDisconnect = newValue }
    }

    func start() {
        underlying.start()
    }

    func send(_ message: ProtocolMessage, completion: ((Error?) -> Void)?) {
        let peerVersion = peerProtocolVersion()
        guard message.messageType.isDecodable(byPeerProtocolVersion: peerVersion) else {
            completion?(MessageNotSentToOlderPeer(messageType: message.messageType, peerProtocolVersion: peerVersion))
            return
        }
        underlying.send(message.adapted(toPeerProtocolVersion: peerVersion), completion: completion)
    }

    func close() {
        underlying.close()
    }
}
