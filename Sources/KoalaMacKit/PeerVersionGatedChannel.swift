import Foundation
import KoalaShared

/// The channel a Mac session sends through. Every message passes `ProtocolMessage.adapted(toPeerProtocolVersion:)`
/// with the version the phone announced in its `hello`, so a phone on protocol 8 or older never receives a
/// reason code it cannot decode, whichever part of the server produced the message.
final class PeerVersionGatedChannel: MessageTransportChannel {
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
        underlying.send(message.adapted(toPeerProtocolVersion: peerProtocolVersion()), completion: completion)
    }

    func close() {
        underlying.close()
    }
}
