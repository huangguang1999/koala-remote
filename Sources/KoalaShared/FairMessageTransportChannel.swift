import Foundation
import Network

/// Gives interactive messages a way around queued file traffic without serializing video/audio sends.
/// Start/data/end share one ordered lane; only one such message is submitted to the underlying channel.
public final class FairMessageTransportChannel: MessageTransportChannel {
    private struct BulkEntry {
        var identifier: UInt64
        var message: ProtocolMessage
        var completion: ((Error?) -> Void)?
    }

    public let underlyingChannel: MessageTransportChannel
    public var remoteDescription: String { underlyingChannel.remoteDescription }
    public var onMessage: ((ProtocolMessage) -> Void)?
    public var onDisconnect: ((Error?) -> Void)?
    public var onReady: (() -> Void)?
    public var onWaiting: ((NWError) -> Void)?

    private let queue = DispatchQueue(label: KoalaIdentifiers.queueLabel("fair-transport"), qos: .userInteractive)
    private var bulkQueue: [BulkEntry] = []
    private var activeBulkEntry: BulkEntry?
    private var nextBulkIdentifier: UInt64 = 1
    private var isClosed = false
    private var hasNotifiedDisconnect = false

    public init(wrapping underlyingChannel: MessageTransportChannel) {
        self.underlyingChannel = underlyingChannel
        let existingMessageHandler = underlyingChannel.onMessage
        underlyingChannel.onMessage = { [weak self] message in
            existingMessageHandler?(message)
            self?.onMessage?(message)
        }
        let existingDisconnectHandler = underlyingChannel.onDisconnect
        underlyingChannel.onDisconnect = { [weak self] error in
            existingDisconnectHandler?(error)
            self?.handleUnderlyingDisconnect(error)
        }
        if let networkChannel = underlyingChannel as? NWConnectionTransportChannel {
            let existingReadyHandler = networkChannel.onReady
            let existingWaitingHandler = networkChannel.onWaiting
            networkChannel.onReady = { [weak self] in
                existingReadyHandler?()
                self?.onReady?()
            }
            networkChannel.onWaiting = { [weak self] error in
                existingWaitingHandler?(error)
                self?.onWaiting?(error)
            }
        }
    }

    public func start() {
        underlyingChannel.start()
    }

    public func send(_ message: ProtocolMessage, completion: ((Error?) -> Void)? = nil) {
        queue.async {
            guard !self.isClosed else {
                completion?(TransportError.connectionClosed)
                return
            }
            if Self.isOrderedFileMessage(message) {
                let entry = BulkEntry(identifier: self.nextBulkIdentifier, message: message, completion: completion)
                self.nextBulkIdentifier &+= 1
                self.bulkQueue.append(entry)
                self.submitNextBulkIfNeeded()
            } else {
                // Non-file messages preserve their original relative order on this serial queue.
                // They may pass queued file messages, but never more than the one already submitted.
                self.underlyingChannel.send(message, completion: completion)
            }
        }
    }

    public func close() {
        queue.async {
            self.failPendingOnClose()
            self.underlyingChannel.close()
        }
    }

    private static func isOrderedFileMessage(_ message: ProtocolMessage) -> Bool {
        switch message {
        case .fileTransferStart, .fileTransferData, .fileTransferEnd:
            return true
        default:
            return false
        }
    }

    private func submitNextBulkIfNeeded() {
        guard activeBulkEntry == nil, !bulkQueue.isEmpty, !isClosed else { return }
        let entry = bulkQueue.removeFirst()
        activeBulkEntry = entry
        underlyingChannel.send(entry.message) { [weak self] error in
            guard let self else { return }
            self.queue.async {
                guard self.activeBulkEntry?.identifier == entry.identifier else { return }
                self.activeBulkEntry = nil
                entry.completion?(error)
                self.submitNextBulkIfNeeded()
            }
        }
    }

    private func handleUnderlyingDisconnect(_ error: Error?) {
        queue.async {
            self.failPendingOnClose(with: error ?? TransportError.connectionClosed)
            guard !self.hasNotifiedDisconnect else { return }
            self.hasNotifiedDisconnect = true
            self.onDisconnect?(error)
        }
    }

    private func failPendingOnClose(with error: Error = TransportError.connectionClosed) {
        guard !isClosed else { return }
        isClosed = true
        let entries = [activeBulkEntry].compactMap { $0 } + bulkQueue
        activeBulkEntry = nil
        bulkQueue.removeAll()
        for entry in entries {
            entry.completion?(error)
        }
    }
}
