import Foundation
import Network
import KoalaShared

/// Allows injecting deterministic transport channels in unit tests while keeping `NWConnectionTransportChannel` in production.
internal protocol ClientSessionTransportChannel: MessageTransportChannel {
    var onReady: (() -> Void)? { get set }
    var onWaiting: ((NWError) -> Void)? { get set }
    /// The serial queue that calls `onMessage`, where live video frames are decoded.
    /// After authentication the session hands held messages to this queue so they are decoded where live frames are.
    /// `nil` when the channel cannot name it; the session then uses its own serial queue.
    var messageDeliveryQueue: DispatchQueue? { get }
}

extension ClientSessionTransportChannel {
    var messageDeliveryQueue: DispatchQueue? { nil }
}

extension NWConnectionTransportChannel: ClientSessionTransportChannel {
    /// `NWConnection` calls receive completions, and therefore `onMessage`, on the queue passed to `start(queue:)`.
    var messageDeliveryQueue: DispatchQueue? { connection.queue }
}

extension FairMessageTransportChannel: ClientSessionTransportChannel {
    /// Incoming messages are forwarded synchronously from the wrapped channel's callback, on that channel's queue.
    var messageDeliveryQueue: DispatchQueue? {
        (underlyingChannel as? ClientSessionTransportChannel)?.messageDeliveryQueue
    }
}
