import Network
import KoalaShared

/// Allows injecting deterministic transport channels in unit tests while keeping `NWConnectionTransportChannel` in production.
internal protocol ClientSessionTransportChannel: MessageTransportChannel {
    var onReady: (() -> Void)? { get set }
    var onWaiting: ((NWError) -> Void)? { get set }
}

extension NWConnectionTransportChannel: ClientSessionTransportChannel {}
extension FairMessageTransportChannel: ClientSessionTransportChannel {}
