import Foundation
import CryptoKit
import Darwin
import KoalaShared

final class MacFileTransferController {
    var onMessage: ((UUID, ProtocolMessage, ((Error?) -> Void)?) -> Void)?
    var onLog: ((String) -> Void)?

    private struct RegularFileMetadata {
        var size: UInt64
        var modificationTimestampNanoseconds: Int64
    }

    private final class IncomingTransfer {
        let identifier: UInt64
        let finalURL: URL
        let temporaryURL: URL
        let expectedSize: UInt64
        let fileHandle: FileHandle
        var hasher = SHA256()
        var receivedByteCount: UInt64 = 0
        let startedAt = Date()
        var digestPrefix = "--------"

        init(identifier: UInt64, finalURL: URL, temporaryURL: URL, expectedSize: UInt64, fileHandle: FileHandle) {
            self.identifier = identifier
            self.finalURL = finalURL
            self.temporaryURL = temporaryURL
            self.expectedSize = expectedSize
            self.fileHandle = fileHandle
        }
    }

    private final class OutgoingTransfer {
        let request: FileTransferDownloadRequestPayload
        let fileHandle: FileHandle
        var hasher = SHA256()
        var window = FileTransferSendWindow()
        let startedAt = Date()
        var endWasSent = false
        var digestPrefix = "--------"
        var finalDigest: Data?

        init(request: FileTransferDownloadRequestPayload, fileHandle: FileHandle) {
            self.request = request
            self.fileHandle = fileHandle
        }
    }

    private final class SessionState {
        var incoming: IncomingTransfer?
        var incomingQueue: [FileTransferStartPayload] = []
        var outgoing: OutgoingTransfer?
        var outgoingQueue: [FileTransferDownloadRequestPayload] = []
        var listSnapshot: [String: FileTransferListEntry] = [:]
    }

    private let queue = DispatchQueue(label: KoalaIdentifiers.queueLabel("files.mac"), qos: .utility)
    private let rootDirectory: URL
    private let isEnabled: Bool
    private let diskSpaceProvider: (URL) -> UInt64?
    private var states: [UUID: SessionState] = [:]

    init(
        rootDirectory: URL,
        isEnabled: Bool = true,
        diskSpaceProvider: ((URL) -> UInt64?)? = nil
    ) {
        self.rootDirectory = rootDirectory
        self.isEnabled = isEnabled
        self.diskSpaceProvider = diskSpaceProvider ?? { directory in
            let values = try? directory.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
            guard let capacity = values?.volumeAvailableCapacityForImportantUsage, capacity >= 0 else { return nil }
            return UInt64(capacity)
        }
        if isEnabled {
            queue.async { self.removeStaleIncomingPartFiles() }
        }
    }

    private func removeStaleIncomingPartFiles() {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: inboxDirectory.path, isDirectory: &isDirectory), isDirectory.boolValue,
              let files = try? FileManager.default.contentsOfDirectory(
                at: inboxDirectory,
                includingPropertiesForKeys: nil,
                options: []
              ) else { return }
        for file in files where file.lastPathComponent.hasSuffix(".koala-part") {
            guard regularFileMetadata(at: file) != nil else { continue }
            try? FileManager.default.removeItem(at: file)
        }
    }

    func handle(_ message: ProtocolMessage, for sessionIdentifier: UUID) {
        queue.async {
            switch message {
            case .fileTransferListRequest(let request):
                self.handleListRequest(request, session: sessionIdentifier)
            case .fileTransferDownloadRequest(let request):
                self.handleDownloadRequest(request, session: sessionIdentifier)
            case .fileTransferStart(let start):
                self.handleIncomingStart(start, session: sessionIdentifier)
            case .fileTransferData(let data):
                self.handleIncomingData(data, session: sessionIdentifier)
            case .fileTransferAcknowledgment(let acknowledgment):
                self.handleAcknowledgment(acknowledgment, session: sessionIdentifier)
            case .fileTransferEnd(let end):
                self.handleIncomingEnd(end, session: sessionIdentifier)
            case .fileTransferResult(let result):
                self.handleOutgoingResult(result, session: sessionIdentifier)
            case .fileTransferCancel(let cancel):
                self.handleCancel(cancel, session: sessionIdentifier)
            default:
                break
            }
        }
    }

    func removeSession(_ sessionIdentifier: UUID) {
        queue.async {
            if let state = self.states.removeValue(forKey: sessionIdentifier) {
                self.interruptActiveTransfersForSessionEnd(state)
            }
        }
    }

    func stopAll() {
        queue.sync {
            for state in states.values {
                interruptActiveTransfersForSessionEnd(state)
            }
            states.removeAll()
        }
    }

    func flushForTesting() {
        queue.sync {}
        queue.sync {}
    }

    private func state(for session: UUID) -> SessionState {
        if let state = states[session] { return state }
        let state = SessionState()
        states[session] = state
        return state
    }

    private var inboxDirectory: URL { rootDirectory.appendingPathComponent("收件箱", isDirectory: true) }
    private var outboxDirectory: URL { rootDirectory.appendingPathComponent("发到手机", isDirectory: true) }

    private func emit(_ session: UUID, _ message: ProtocolMessage, completion: ((Error?) -> Void)? = nil) {
        onMessage?(session, message, completion)
    }

    private func unavailable(_ session: UUID, requestID: UInt64? = nil, transferID: UInt64? = nil) {
        let reason = ProtocolReason(isEnabled ? .fileTransferUnavailable : .fileTransferTurnedOff)
        if let requestID {
            emit(session, .fileTransferListResult(.init(requestID: requestID, reason: reason)))
        }
        if let transferID {
            emit(session, .fileTransferResult(.init(transferID: transferID, reason: reason)))
        }
    }

    private func handleListRequest(_ request: FileTransferListRequestPayload, session: UUID) {
        guard isEnabled else {
            unavailable(session, requestID: request.requestID)
            return
        }
        do {
            try FileManager.default.createDirectory(at: outboxDirectory, withIntermediateDirectories: true)
            let urls = try FileManager.default.contentsOfDirectory(
                at: outboxDirectory,
                includingPropertiesForKeys: nil,
                options: [.skipsHiddenFiles]
            )
            var entries: [FileTransferListEntry] = []
            for url in urls {
                let name = url.lastPathComponent
                guard !name.hasPrefix("."), !name.hasSuffix(".koala-part"),
                      let sanitized = try? FileTransferNameSanitizer.sanitize(name), sanitized == name,
                      let metadata = regularFileMetadata(at: url) else { continue }
                entries.append(.init(
                    name: name,
                    size: metadata.size,
                    modificationTimestampNanoseconds: metadata.modificationTimestampNanoseconds
                ))
            }
            entries.sort {
                if $0.modificationTimestampNanoseconds == $1.modificationTimestampNanoseconds {
                    return $0.name < $1.name
                }
                return $0.modificationTimestampNanoseconds > $1.modificationTimestampNanoseconds
            }
            if entries.count > ProtocolConstants.maximumFileListEntryCount {
                entries = Array(entries.prefix(ProtocolConstants.maximumFileListEntryCount))
            }
            state(for: session).listSnapshot = Dictionary(uniqueKeysWithValues: entries.map { ($0.name, $0) })
            emit(session, .fileTransferListResult(.init(requestID: request.requestID, entries: entries)))
        } catch {
            emit(session, .fileTransferListResult(.init(requestID: request.requestID, reason: ProtocolReason(.outboxUnreadable))))
        }
    }

    private func handleIncomingStart(_ start: FileTransferStartPayload, session: UUID) {
        guard isEnabled else {
            unavailable(session, transferID: start.transferID)
            return
        }
        let state = state(for: session)
        state.incomingQueue.append(start)
        startNextIncomingIfNeeded(session: session, state: state)
    }

    private func startNextIncomingIfNeeded(session: UUID, state: SessionState) {
        guard state.incoming == nil, !state.incomingQueue.isEmpty else { return }
        let start = state.incomingQueue.removeFirst()
        do {
            guard start.size <= ProtocolConstants.maximumFileTransferByteCount else {
                throw FileControllerError.fileTooLarge
            }
            let cleanedName = try FileTransferNameSanitizer.sanitize(start.name)
            try FileManager.default.createDirectory(at: inboxDirectory, withIntermediateDirectories: true)
            if let available = diskSpaceProvider(inboxDirectory), available < start.size + 1_073_741_824 {
                throw FileControllerError.insufficientSpace
            }
            let finalURL = try uniqueDestination(for: cleanedName)
            let temporaryURL = finalURL.appendingPathExtension("koala-part")
            guard FileManager.default.createFile(atPath: temporaryURL.path, contents: nil) else {
                throw FileControllerError.cannotCreateTemporaryFile
            }
            let handle = try FileHandle(forWritingTo: temporaryURL)
            state.incoming = IncomingTransfer(
                identifier: start.transferID,
                finalURL: finalURL,
                temporaryURL: temporaryURL,
                expectedSize: start.size,
                fileHandle: handle
            )
            emit(session, .fileTransferAcknowledgment(.init(transferID: start.transferID, receivedByteCount: 0)))
        } catch {
            let reason: ProtocolReason
            if case FileControllerError.insufficientSpace = error {
                reason = ProtocolReason(.macDiskFull)
            } else if start.size > ProtocolConstants.maximumFileTransferByteCount {
                reason = ProtocolReason(.fileTooLarge)
            } else if error is FileTransferNameError {
                reason = ProtocolReason(.invalidFileName)
            } else {
                reason = ProtocolReason(.receivedFileCreateFailed)
            }
            emit(session, .fileTransferResult(.init(transferID: start.transferID, reason: reason)))
            startNextIncomingIfNeeded(session: session, state: state)
        }
    }

    private func handleIncomingData(_ data: FileTransferDataPayload, session: UUID) {
        guard let transfer = state(for: session).incoming,
              transfer.identifier == data.transferID else { return }
        guard data.offset == transfer.receivedByteCount,
              UInt64(data.data.count) <= transfer.expectedSize - transfer.receivedByteCount else {
            finishIncomingWithFailure(session: session, transfer: transfer, reason: ProtocolReason(.invalidDataOffset))
            return
        }
        do {
            try transfer.fileHandle.write(contentsOf: data.data)
            transfer.hasher.update(data: data.data)
            transfer.receivedByteCount += UInt64(data.data.count)
            emit(session, .fileTransferAcknowledgment(.init(
                transferID: transfer.identifier,
                receivedByteCount: transfer.receivedByteCount
            )))
        } catch {
            finishIncomingWithFailure(session: session, transfer: transfer, reason: ProtocolReason(.receivedFileWriteFailed))
        }
    }

    private func handleIncomingEnd(_ end: FileTransferEndPayload, session: UUID) {
        guard let transfer = state(for: session).incoming,
              transfer.identifier == end.transferID else { return }
        let receivedDigest = Data(transfer.hasher.finalize())
        transfer.digestPrefix = receivedDigest.hexadecimalPrefix
        guard transfer.receivedByteCount == transfer.expectedSize, receivedDigest == end.sha256 else {
            finishIncomingWithFailure(session: session, transfer: transfer, reason: ProtocolReason(.checksumMismatch))
            return
        }
        do {
            try transfer.fileHandle.close()
            try FileManager.default.moveItem(at: transfer.temporaryURL, to: transfer.finalURL)
            state(for: session).incoming = nil
            log(identifier: transfer.identifier, direction: "接收", bytes: transfer.receivedByteCount, digest: transfer.digestPrefix, result: "成功", startedAt: transfer.startedAt)
            emit(session, .fileTransferResult(.init(
                transferID: transfer.identifier,
                sha256: receivedDigest,
                finalFileName: transfer.finalURL.lastPathComponent
            )))
            startNextIncomingIfNeeded(session: session, state: state(for: session))
        } catch {
            finishIncomingWithFailure(session: session, transfer: transfer, reason: ProtocolReason(.receivedFileFinishFailed))
        }
    }

    private func finishIncomingWithFailure(session: UUID, transfer: IncomingTransfer, reason: ProtocolReason) {
        cleanup(transfer)
        state(for: session).incoming = nil
        log(identifier: transfer.identifier, direction: "接收", bytes: transfer.receivedByteCount, digest: transfer.digestPrefix, result: reason.chineseText, startedAt: transfer.startedAt)
        emit(session, .fileTransferResult(.init(transferID: transfer.identifier, reason: reason)))
        startNextIncomingIfNeeded(session: session, state: state(for: session))
    }

    private func handleDownloadRequest(_ request: FileTransferDownloadRequestPayload, session: UUID) {
        guard isEnabled else {
            unavailable(session, transferID: request.transferID)
            return
        }
        let state = state(for: session)
        state.outgoingQueue.append(request)
        startNextOutgoingIfNeeded(session: session, state: state)
    }

    private func startNextOutgoingIfNeeded(session: UUID, state: SessionState) {
        guard state.outgoing == nil, !state.outgoingQueue.isEmpty else { return }
        let request = state.outgoingQueue.removeFirst()
        do {
            guard request.expectedSize <= ProtocolConstants.maximumFileTransferByteCount else {
                throw FileControllerError.fileTooLarge
            }
            let cleaned = try FileTransferNameSanitizer.sanitize(request.name)
            guard cleaned == request.name else { throw FileControllerError.unsafeName }
            guard let listed = state.listSnapshot[request.name],
                  listed.size == request.expectedSize,
                  listed.modificationTimestampNanoseconds == request.expectedModificationTimestampNanoseconds else {
                throw FileControllerError.fileChanged
            }
            let url = outboxDirectory.appendingPathComponent(cleaned, isDirectory: false)
            guard let listedMetadata = regularFileMetadata(at: url),
                  listedMetadata.size == request.expectedSize,
                  listedMetadata.modificationTimestampNanoseconds == request.expectedModificationTimestampNanoseconds else {
                throw FileControllerError.fileChanged
            }
            let descriptor = url.path.withCString { Darwin.open($0, O_RDONLY | O_NOFOLLOW) }
            guard descriptor >= 0 else { throw FileControllerError.fileChanged }
            var information = stat()
            guard fstat(descriptor, &information) == 0,
                  (information.st_mode & S_IFMT) == S_IFREG else {
                Darwin.close(descriptor)
                throw FileControllerError.fileChanged
            }
            let openedMetadata = RegularFileMetadata(
                size: UInt64(max(0, information.st_size)),
                modificationTimestampNanoseconds: modificationNanoseconds(of: information)
            )
            guard openedMetadata.size == request.expectedSize,
                  openedMetadata.modificationTimestampNanoseconds == request.expectedModificationTimestampNanoseconds else {
                Darwin.close(descriptor)
                throw FileControllerError.fileChanged
            }
            let transfer = OutgoingTransfer(
                request: request,
                fileHandle: FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
            )
            state.outgoing = transfer
            emit(session, .fileTransferStart(.init(
                transferID: request.transferID,
                name: cleaned,
                size: request.expectedSize
            ))) { [weak self, transfer] error in
                self?.failOutgoingFromCallback(session: session, transfer: transfer, error: error)
            }
            if request.expectedSize == 0 {
                sendOutgoingEnd(session: session, transfer: transfer)
            } else {
                pumpOutgoing(session: session, transfer: transfer)
            }
        } catch {
            let reason: ProtocolReason
            if case FileControllerError.fileTooLarge = error {
                reason = ProtocolReason(.fileTooLarge)
            } else if case FileControllerError.unsafeName = error {
                reason = ProtocolReason(.invalidFileNameOrPath)
            } else {
                reason = ProtocolReason(.fileChanged)
            }
            emit(session, .fileTransferResult(.init(transferID: request.transferID, reason: reason)))
            startNextOutgoingIfNeeded(session: session, state: state)
        }
    }

    private func pumpOutgoing(session: UUID, transfer: OutgoingTransfer) {
        guard state(for: session).outgoing === transfer, !transfer.endWasSent else { return }
        do {
            while true {
                let length = transfer.window.nextChunkLength(fileSize: transfer.request.expectedSize)
                guard length > 0 else { break }
                guard let data = try transfer.fileHandle.read(upToCount: length), data.count == length else {
                    throw FileControllerError.readFailed
                }
                let offset = transfer.window.nextOffset
                transfer.hasher.update(data: data)
                transfer.window.markSent(byteCount: length)
                emit(session, .fileTransferData(.init(
                    transferID: transfer.request.transferID,
                    offset: offset,
                    data: data
                ))) { [weak self, transfer] error in
                    self?.failOutgoingFromCallback(session: session, transfer: transfer, error: error)
                }
            }
            if transfer.window.nextOffset == transfer.request.expectedSize,
               transfer.window.acknowledgedOffset == transfer.request.expectedSize {
                sendOutgoingEnd(session: session, transfer: transfer)
            }
        } catch {
            failOutgoing(session: session, reason: ProtocolReason(.fileReadFailed))
        }
    }

    private func handleAcknowledgment(_ acknowledgment: FileTransferAcknowledgmentPayload, session: UUID) {
        guard let transfer = state(for: session).outgoing,
              transfer.request.transferID == acknowledgment.transferID,
              transfer.window.acknowledge(acknowledgment.receivedByteCount) else { return }
        pumpOutgoing(session: session, transfer: transfer)
    }

    private func sendOutgoingEnd(session: UUID, transfer: OutgoingTransfer) {
        guard !transfer.endWasSent else { return }
        transfer.endWasSent = true
        let digest = Data(transfer.hasher.finalize())
        transfer.digestPrefix = digest.hexadecimalPrefix
        transfer.finalDigest = digest
        emit(session, .fileTransferEnd(.init(transferID: transfer.request.transferID, sha256: digest))) { [weak self, transfer] error in
            self?.failOutgoingFromCallback(session: session, transfer: transfer, error: error)
        }
    }

    private func handleOutgoingResult(_ result: FileTransferResultPayload, session: UUID) {
        guard let transfer = state(for: session).outgoing,
              transfer.request.transferID == result.transferID else { return }
        let succeeded = result.isSuccess && result.sha256 == transfer.finalDigest
        log(identifier: transfer.request.transferID, direction: "发送", bytes: transfer.window.nextOffset, digest: transfer.digestPrefix, result: succeeded ? "成功" : (result.failureReason ?? "接收方校验结果不一致"), startedAt: transfer.startedAt)
        cleanup(transfer)
        state(for: session).outgoing = nil
        startNextOutgoingIfNeeded(session: session, state: state(for: session))
    }

    private func failOutgoingFromCallback(session: UUID, transfer: OutgoingTransfer, error: Error?) {
        guard error != nil else { return }
        queue.async {
            guard let state = self.states[session],
                  let current = state.outgoing,
                  current === transfer,
                  current.request.transferID == transfer.request.transferID else { return }
            self.failOutgoing(session: session, reason: ProtocolReason(.connectionLost))
        }
    }

    private func failOutgoing(session: UUID, reason: ProtocolReason) {
        guard let state = states[session], let transfer = state.outgoing else { return }
        log(identifier: transfer.request.transferID, direction: "发送", bytes: transfer.window.nextOffset, digest: transfer.digestPrefix, result: reason.chineseText, startedAt: transfer.startedAt)
        cleanup(transfer)
        state.outgoing = nil
        emit(session, .fileTransferResult(.init(transferID: transfer.request.transferID, reason: reason)))
        startNextOutgoingIfNeeded(session: session, state: state)
    }

    private func handleCancel(_ cancel: FileTransferCancelPayload, session: UUID) {
        let state = state(for: session)
        if let incoming = state.incoming, incoming.identifier == cancel.transferID {
            finishIncomingWithFailure(session: session, transfer: incoming, reason: ProtocolReason(.cancelled))
        }
        state.incomingQueue.removeAll { $0.transferID == cancel.transferID }
        if let outgoing = state.outgoing, outgoing.request.transferID == cancel.transferID {
            log(identifier: outgoing.request.transferID, direction: "发送", bytes: outgoing.window.nextOffset, digest: outgoing.digestPrefix, result: "已取消", startedAt: outgoing.startedAt)
            cleanup(outgoing)
            state.outgoing = nil
            startNextOutgoingIfNeeded(session: session, state: state)
        }
        state.outgoingQueue.removeAll { $0.transferID == cancel.transferID }
    }

    private func cleanup(_ transfer: IncomingTransfer?) {
        guard let transfer else { return }
        try? transfer.fileHandle.close()
        try? FileManager.default.removeItem(at: transfer.temporaryURL)
    }

    private func interruptActiveTransfersForSessionEnd(_ state: SessionState) {
        if let incoming = state.incoming {
            log(identifier: incoming.identifier, direction: "接收", bytes: incoming.receivedByteCount, digest: incoming.digestPrefix, result: "会话结束，传输中断", startedAt: incoming.startedAt)
            cleanup(incoming)
        }
        if let outgoing = state.outgoing {
            log(identifier: outgoing.request.transferID, direction: "发送", bytes: outgoing.window.nextOffset, digest: outgoing.digestPrefix, result: "会话结束，传输中断", startedAt: outgoing.startedAt)
            cleanup(outgoing)
        }
    }

    private func cleanup(_ transfer: OutgoingTransfer?) {
        try? transfer?.fileHandle.close()
    }

    private func uniqueDestination(for cleanedName: String) throws -> URL {
        let pathExtension = (cleanedName as NSString).pathExtension
        let base = (cleanedName as NSString).deletingPathExtension
        for index in 1...10_000 {
            let candidate: String
            if index == 1 {
                candidate = cleanedName
            } else if pathExtension.isEmpty {
                candidate = "\(base) (\(index))"
            } else {
                candidate = "\(base) (\(index)).\(pathExtension)"
            }
            let finalURL = inboxDirectory.appendingPathComponent(candidate)
            let temporaryURL = finalURL.appendingPathExtension("koala-part")
            if !FileManager.default.fileExists(atPath: finalURL.path),
               !FileManager.default.fileExists(atPath: temporaryURL.path) {
                return finalURL
            }
        }
        throw FileControllerError.cannotCreateTemporaryFile
    }

    private func regularFileMetadata(at url: URL) -> RegularFileMetadata? {
        var information = stat()
        guard url.path.withCString({ Darwin.lstat($0, &information) }) == 0,
              (information.st_mode & S_IFMT) == S_IFREG else { return nil }
        return RegularFileMetadata(
            size: UInt64(max(0, information.st_size)),
            modificationTimestampNanoseconds: modificationNanoseconds(of: information)
        )
    }

    private func modificationNanoseconds(of information: stat) -> Int64 {
        Int64(information.st_mtimespec.tv_sec) * 1_000_000_000 + Int64(information.st_mtimespec.tv_nsec)
    }

    private func log(identifier: UInt64, direction: String, bytes: UInt64, digest: String, result: String, startedAt: Date) {
        let milliseconds = Int(Date().timeIntervalSince(startedAt) * 1000)
        onLog?("[File] id=\(identifier) direction=\(direction) bytes=\(bytes) sha256=\(digest) result=\(result) elapsedMs=\(milliseconds)")
    }
}

private enum FileControllerError: Error {
    case insufficientSpace
    case cannotCreateTemporaryFile
    case fileTooLarge
    case unsafeName
    case fileChanged
    case readFailed
}

private extension Data {
    var hexadecimalPrefix: String {
        prefix(4).map { String(format: "%02x", $0) }.joined()
    }
}
