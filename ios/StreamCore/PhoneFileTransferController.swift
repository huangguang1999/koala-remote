import Foundation
import CryptoKit
import KoalaShared

public enum PhoneFileTransferDirection: Equatable, Sendable {
    case upload
    case download
}

public enum PhoneFileTransferState: Equatable, Sendable {
    case waitingForConnection
    case queued
    case transferring
    case completed
    case failed(String)
    case cancelled
}

public struct PhoneFileTransferItem: Identifiable, Equatable, Sendable {
    public let id: UInt64
    public let direction: PhoneFileTransferDirection
    public var name: String
    public var totalByteCount: UInt64
    public var confirmedByteCount: UInt64
    public var path: SessionConnectionPath?
    public var state: PhoneFileTransferState
    public var localFileURL: URL?
    public var startedAt: Date?

    public var progress: Double {
        guard totalByteCount > 0 else { return state == .completed ? 1 : 0 }
        return min(1, Double(confirmedByteCount) / Double(totalByteCount))
    }

    public var bytesPerSecond: Double {
        guard let startedAt else { return 0 }
        let elapsed = Date().timeIntervalSince(startedAt)
        guard elapsed > 0 else { return 0 }
        return Double(confirmedByteCount) / elapsed
    }
}

public final class PhoneFileTransferController: ObservableObject {
    @Published public private(set) var items: [PhoneFileTransferItem] = []
    @Published public private(set) var remoteFiles: [FileTransferListEntry] = []
    @Published public private(set) var remoteListError: String?
    @Published public private(set) var importError: String?

    private final class UploadOperation {
        let identifier: UInt64
        var name: String
        let fileURL: URL
        let size: UInt64
        var fileHandle: FileHandle?
        var hasher = SHA256()
        var window = FileTransferSendWindow()
        var startedAt = Date()
        var digest: Data?
        var endWasSent = false

        init(identifier: UInt64, name: String, fileURL: URL, size: UInt64) {
            self.identifier = identifier
            self.name = name
            self.fileURL = fileURL
            self.size = size
        }
    }

    private final class DownloadOperation {
        let request: FileTransferDownloadRequestPayload
        var fileHandle: FileHandle?
        var temporaryURL: URL?
        var finalURL: URL?
        var hasher = SHA256()
        var receivedByteCount: UInt64 = 0
        let startedAt = Date()

        init(request: FileTransferDownloadRequestPayload) {
            self.request = request
        }
    }

    private let ioQueue = DispatchQueue(label: KoalaIdentifiers.queueLabel("files.phone"), qos: .utility)
    private let fileManager = FileManager.default
    private let uploadsDirectoryOverride: URL?
    private let documentsDirectoryOverride: URL?
    private let downloadsTemporaryDirectoryOverride: URL?
    private var nextIdentifier: UInt64 = 1
    private var nextListRequestID: UInt64 = 1
    private var pendingUploads: [UploadOperation] = []
    private var activeUpload: UploadOperation?
    private var pendingDownloads: [DownloadOperation] = []
    private var activeDownload: DownloadOperation?
    private var mainThreadIsAuthenticated = false
    private var mainThreadSupportsFiles = false
    private var mainThreadConnectionPath: SessionConnectionPath?
    private var isAuthenticated = false
    private var supportsFiles = false
    private var connectionPath: SessionConnectionPath?

    /// The session forwards this to its authenticated channel on the main actor.
    public var messageSender: ((ProtocolMessage, ((Error?) -> Void)?) -> Void)?

    public init(
        uploadsDirectory: URL? = nil,
        documentsDirectory: URL? = nil,
        downloadsTemporaryDirectory: URL? = nil
    ) {
        self.uploadsDirectoryOverride = uploadsDirectory
        self.documentsDirectoryOverride = documentsDirectory
        self.downloadsTemporaryDirectoryOverride = downloadsTemporaryDirectory
    }

    public func reportImportFailure(_ reason: String?) {
        importError = reason
    }

    public func enqueueIncomingFiles(_ urls: [URL], sourceFilesAreOwnedCopies: Bool = false) {
        for url in urls {
            let identifier = allocateIdentifier()
            appendItem(.init(
                id: identifier,
                direction: .upload,
                name: url.lastPathComponent,
                totalByteCount: 0,
                confirmedByteCount: 0,
                path: mainThreadConnectionPath,
                state: .waitingForConnection,
                localFileURL: nil,
                startedAt: nil
            ))
            ioQueue.async {
                self.prepareUpload(
                    identifier: identifier,
                    sourceURL: url,
                    sourceIsOwnedCopy: sourceFilesAreOwnedCopies
                )
            }
        }
    }

    public func updateConnection(
        isAuthenticated: Bool,
        supportsFiles: Bool,
        path: SessionConnectionPath?
    ) {
        mainThreadIsAuthenticated = isAuthenticated
        mainThreadSupportsFiles = supportsFiles
        mainThreadConnectionPath = path
        ioQueue.async {
            self.isAuthenticated = isAuthenticated
            self.supportsFiles = supportsFiles
            self.connectionPath = path
            if isAuthenticated, !supportsFiles {
                self.failAllWaitingAndShowListError(String(localized: "Mac 版本较旧不支持传文件"))
            } else if isAuthenticated {
                self.updateMain { self.remoteListError = nil }
                self.startNextUploadIfPossible()
                self.startNextDownloadIfPossible()
            }
        }
    }

    public func interruptActiveTransfers(reason: String) {
        ioQueue.async {
            self.isAuthenticated = false
            if let upload = self.activeUpload {
                self.failUpload(upload, reason: reason)
            }
            if let download = self.activeDownload {
                self.failDownload(download, reason: reason)
            }
            self.markPendingAsWaiting()
        }
    }

    public func refreshRemoteFiles() {
        ioQueue.async {
            guard self.isAuthenticated, self.supportsFiles else {
                let reason = self.supportsFiles ? String(localized: "连上 Mac 后再刷新") : String(localized: "Mac 版本较旧不支持传文件")
                self.updateMain { self.remoteListError = reason }
                return
            }
            let requestID = self.nextListRequestID
            self.nextListRequestID &+= 1
            self.send(.fileTransferListRequest(.init(requestID: requestID)))
        }
    }

    public func download(_ entry: FileTransferListEntry) {
        let identifier = allocateIdentifier()
        appendItem(.init(
            id: identifier,
            direction: .download,
            name: entry.name,
            totalByteCount: entry.size,
            confirmedByteCount: 0,
            path: mainThreadConnectionPath,
            state: mainThreadIsAuthenticated && mainThreadSupportsFiles ? .queued : .waitingForConnection,
            localFileURL: nil,
            startedAt: nil
        ))
        ioQueue.async {
            let request = FileTransferDownloadRequestPayload(
                transferID: identifier,
                name: entry.name,
                expectedSize: entry.size,
                expectedModificationTimestampNanoseconds: entry.modificationTimestampNanoseconds
            )
            self.pendingDownloads.append(DownloadOperation(request: request))
            self.startNextDownloadIfPossible()
        }
    }

    public func cancel(identifier: UInt64) {
        ioQueue.async {
            if let upload = self.activeUpload, upload.identifier == identifier {
                self.send(.fileTransferCancel(.init(transferID: identifier)))
                self.failUpload(upload, reason: String(localized: "已取消"), state: .cancelled)
                return
            }
            if let download = self.activeDownload, download.request.transferID == identifier {
                self.send(.fileTransferCancel(.init(transferID: identifier)))
                self.failDownload(download, reason: String(localized: "已取消"), state: .cancelled)
                return
            }
            if let index = self.pendingUploads.firstIndex(where: { $0.identifier == identifier }) {
                let upload = self.pendingUploads.remove(at: index)
                try? self.fileManager.removeItem(at: upload.fileURL)
                self.updateItem(identifier: identifier) { $0.state = .cancelled }
            }
            self.pendingDownloads.removeAll { $0.request.transferID == identifier }
            self.updateItem(identifier: identifier) { $0.state = .cancelled }
        }
    }

    public func handle(_ message: ProtocolMessage) {
        ioQueue.async {
            switch message {
            case .fileTransferListResult(let result):
                self.updateMain {
                    self.remoteListError = result.localizedUnavailableReason
                    if result.unavailableReason == nil { self.remoteFiles = result.entries }
                }
            case .fileTransferStart(let start):
                self.handleDownloadStart(start)
            case .fileTransferData(let data):
                self.handleDownloadData(data)
            case .fileTransferAcknowledgment(let acknowledgment):
                self.handleUploadAcknowledgment(acknowledgment)
            case .fileTransferEnd(let end):
                self.handleDownloadEnd(end)
            case .fileTransferResult(let result):
                self.handleResult(result)
            case .fileTransferCancel(let cancel):
                if let upload = self.activeUpload, upload.identifier == cancel.transferID {
                    self.failUpload(upload, reason: cancel.reason)
                }
                if let download = self.activeDownload, download.request.transferID == cancel.transferID {
                    self.failDownload(download, reason: cancel.reason)
                }
            default:
                break
            }
        }
    }

    /// Returns after every block queued on `ioQueue` before the call has run. `sync` lends the
    /// caller's priority to the utility queue, so a test on the main thread does not wait at a
    /// higher priority than the work it waits for, as it did with a semaphore. It cannot
    /// deadlock: `ioQueue` reaches the main thread only through `DispatchQueue.main.async`, in
    /// `updateMain` and in the session's `messageSender`.
    public func flushForTesting() {
        ioQueue.sync {}
    }

    private func allocateIdentifier() -> UInt64 {
        let identifier = nextIdentifier
        nextIdentifier &+= 1
        return identifier
    }

    private func appendItem(_ item: PhoneFileTransferItem) {
        items.append(item)
    }

    private func updateMain(_ update: @escaping () -> Void) {
        if Thread.isMainThread {
            update()
        } else {
            DispatchQueue.main.async(execute: update)
        }
    }

    private func updateItem(identifier: UInt64, update: @escaping (inout PhoneFileTransferItem) -> Void) {
        updateMain {
            guard let index = self.items.firstIndex(where: { $0.id == identifier }) else { return }
            update(&self.items[index])
        }
    }

    private func send(_ message: ProtocolMessage, completion: ((Error?) -> Void)? = nil) {
        messageSender?(message, completion)
    }

    private func prepareUpload(identifier: UInt64, sourceURL: URL, sourceIsOwnedCopy: Bool) {
        let accessing = sourceURL.startAccessingSecurityScopedResource()
        var didMoveOwnedSource = false
        defer {
            if accessing { sourceURL.stopAccessingSecurityScopedResource() }
            if sourceIsOwnedCopy && !didMoveOwnedSource {
                try? fileManager.removeItem(at: sourceURL)
                try? fileManager.removeItem(at: sourceURL.deletingLastPathComponent())
            }
        }
        do {
            let cleanedName = try FileTransferNameSanitizer.sanitize(sourceURL.lastPathComponent)
            let attributes = try fileManager.attributesOfItem(atPath: sourceURL.path)
            let size = (attributes[.size] as? NSNumber)?.uint64Value ?? 0
            guard size <= ProtocolConstants.maximumFileTransferByteCount else {
                throw PhoneFileError.fileTooLarge
            }
            let directory = uploadsDirectoryOverride ?? PhoneFileTransferStorage.uploadsDirectory()
            try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
            let destination = directory.appendingPathComponent("\(identifier)-\(UUID().uuidString)")
            if sourceIsOwnedCopy {
                try fileManager.moveItem(at: sourceURL, to: destination)
                didMoveOwnedSource = true
                try? fileManager.removeItem(at: sourceURL.deletingLastPathComponent())
            } else {
                try fileManager.copyItem(at: sourceURL, to: destination)
            }
            let upload = UploadOperation(identifier: identifier, name: cleanedName, fileURL: destination, size: size)
            pendingUploads.append(upload)
            let preparedState: PhoneFileTransferState = isAuthenticated && supportsFiles ? .queued : .waitingForConnection
            updateItem(identifier: identifier) {
                $0.name = cleanedName
                $0.totalByteCount = size
                $0.state = preparedState
            }
            if isAuthenticated, !supportsFiles {
                failUpload(upload, reason: String(localized: "Mac 版本较旧不支持传文件"))
                pendingUploads.removeAll { $0.identifier == identifier }
            } else {
                startNextUploadIfPossible()
            }
        } catch {
            updateItem(identifier: identifier) {
                $0.state = .failed((error as? PhoneFileError) == .fileTooLarge ? String(localized: "文件超过 2 GB") : String(localized: "无法读取或拷贝待发送文件"))
            }
        }
    }

    private func startNextUploadIfPossible() {
        guard activeUpload == nil, isAuthenticated, supportsFiles, !pendingUploads.isEmpty else { return }
        let upload = pendingUploads.removeFirst()
        do {
            upload.fileHandle = try FileHandle(forReadingFrom: upload.fileURL)
            activeUpload = upload
            let path = connectionPath
            updateItem(identifier: upload.identifier) {
                $0.state = .transferring
                $0.path = path
                $0.startedAt = Date()
            }
            send(.fileTransferStart(.init(transferID: upload.identifier, name: upload.name, size: upload.size))) { [weak self] error in
                if error != nil { self?.failUploadFromCallback(identifier: upload.identifier) }
            }
            if upload.size == 0 {
                sendUploadEnd(upload)
            } else {
                pumpUpload(upload)
            }
        } catch {
            failUpload(upload, reason: String(localized: "无法打开待发送文件"))
        }
    }

    private func pumpUpload(_ upload: UploadOperation) {
        guard activeUpload === upload, !upload.endWasSent else { return }
        do {
            while true {
                let length = upload.window.nextChunkLength(fileSize: upload.size)
                guard length > 0 else { break }
                guard let data = try upload.fileHandle?.read(upToCount: length), data.count == length else {
                    throw PhoneFileError.readFailed
                }
                let offset = upload.window.nextOffset
                upload.hasher.update(data: data)
                upload.window.markSent(byteCount: length)
                send(.fileTransferData(.init(transferID: upload.identifier, offset: offset, data: data))) { [weak self] error in
                    if error != nil { self?.failUploadFromCallback(identifier: upload.identifier) }
                }
            }
            if upload.window.nextOffset == upload.size,
               upload.window.acknowledgedOffset == upload.size {
                sendUploadEnd(upload)
            }
        } catch {
            failUpload(upload, reason: String(localized: "读取待发送文件失败"))
        }
    }

    private func handleUploadAcknowledgment(_ acknowledgment: FileTransferAcknowledgmentPayload) {
        guard let upload = activeUpload, upload.identifier == acknowledgment.transferID,
              upload.window.acknowledge(acknowledgment.receivedByteCount) else { return }
        updateItem(identifier: upload.identifier) { $0.confirmedByteCount = acknowledgment.receivedByteCount }
        pumpUpload(upload)
    }

    private func sendUploadEnd(_ upload: UploadOperation) {
        guard !upload.endWasSent else { return }
        upload.endWasSent = true
        let digest = Data(upload.hasher.finalize())
        upload.digest = digest
        send(.fileTransferEnd(.init(transferID: upload.identifier, sha256: digest))) { [weak self] error in
            if error != nil { self?.failUploadFromCallback(identifier: upload.identifier) }
        }
    }

    private func failUploadFromCallback(identifier: UInt64) {
        ioQueue.async {
            guard let upload = self.activeUpload, upload.identifier == identifier else { return }
            self.failUpload(upload, reason: String(localized: "连接断开，传输中断"))
        }
    }

    private func failUpload(_ upload: UploadOperation, reason: String, state: PhoneFileTransferState? = nil) {
        try? upload.fileHandle?.close()
        try? fileManager.removeItem(at: upload.fileURL)
        if activeUpload === upload { activeUpload = nil }
        pendingUploads.removeAll { $0.identifier == identifier(upload) }
        updateItem(identifier: upload.identifier) { $0.state = state ?? .failed(reason) }
        startNextUploadIfPossible()
    }

    private func identifier(_ upload: UploadOperation) -> UInt64 { upload.identifier }

    private func startNextDownloadIfPossible() {
        guard activeDownload == nil, isAuthenticated, supportsFiles, !pendingDownloads.isEmpty else { return }
        let download = pendingDownloads.removeFirst()
        activeDownload = download
        let path = connectionPath
        updateItem(identifier: download.request.transferID) {
            $0.state = .transferring
            $0.path = path
            $0.startedAt = Date()
        }
        send(.fileTransferDownloadRequest(download.request))
    }

    private func handleDownloadStart(_ start: FileTransferStartPayload) {
        guard let download = activeDownload, download.request.transferID == start.transferID else { return }
        do {
            let cleaned = try FileTransferNameSanitizer.sanitize(start.name)
            guard start.size == download.request.expectedSize else { throw PhoneFileError.changed }
            let documents: URL
            if let documentsDirectoryOverride {
                documents = documentsDirectoryOverride
                try fileManager.createDirectory(at: documents, withIntermediateDirectories: true)
            } else {
                documents = try fileManager.url(for: .documentDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
            }
            let finalURL = try uniqueDestination(in: documents, cleanedName: cleaned)
            let downloadsTemporaryDirectory = downloadsTemporaryDirectoryOverride
                ?? PhoneFileTransferStorage.downloadsDirectory()
            try fileManager.createDirectory(at: downloadsTemporaryDirectory, withIntermediateDirectories: true)
            let temporaryURL = downloadsTemporaryDirectory.appendingPathComponent(
                "\(download.request.transferID)-\(UUID().uuidString).koala-part"
            )
            guard fileManager.createFile(atPath: temporaryURL.path, contents: nil) else {
                throw PhoneFileError.writeFailed
            }
            download.fileHandle = try FileHandle(forWritingTo: temporaryURL)
            download.temporaryURL = temporaryURL
            download.finalURL = finalURL
        } catch {
            let reason = (error as? PhoneFileError) == .changed ? String(localized: "文件已变化，请刷新") : String(localized: "无法创建下载文件")
            failDownload(download, reason: reason)
        }
    }

    private func handleDownloadData(_ data: FileTransferDataPayload) {
        guard let download = activeDownload, download.request.transferID == data.transferID,
              download.fileHandle != nil else { return }
        guard data.offset == download.receivedByteCount,
              UInt64(data.data.count) <= download.request.expectedSize - download.receivedByteCount else {
            failDownload(download, reason: String(localized: "文件数据偏移无效"))
            return
        }
        do {
            try download.fileHandle?.write(contentsOf: data.data)
            download.hasher.update(data: data.data)
            download.receivedByteCount += UInt64(data.data.count)
            updateItem(identifier: download.request.transferID) { $0.confirmedByteCount = download.receivedByteCount }
            send(.fileTransferAcknowledgment(.init(
                transferID: download.request.transferID,
                receivedByteCount: download.receivedByteCount
            )))
        } catch {
            failDownload(download, reason: String(localized: "写入下载文件失败"))
        }
    }

    private func handleDownloadEnd(_ end: FileTransferEndPayload) {
        guard let download = activeDownload, download.request.transferID == end.transferID else { return }
        let digest = Data(download.hasher.finalize())
        guard download.receivedByteCount == download.request.expectedSize, digest == end.sha256 else {
            failDownload(download, reason: String(localized: "校验不一致已删除"))
            return
        }
        do {
            guard let temporaryURL = download.temporaryURL, let finalURL = download.finalURL else {
                throw PhoneFileError.writeFailed
            }
            try download.fileHandle?.close()
            try fileManager.moveItem(at: temporaryURL, to: finalURL)
            activeDownload = nil
            send(.fileTransferResult(.init(
                transferID: end.transferID,
                sha256: digest,
                finalFileName: finalURL.lastPathComponent
            )))
            updateItem(identifier: end.transferID) {
                $0.state = .completed
                $0.localFileURL = finalURL
                $0.name = finalURL.lastPathComponent
            }
            startNextDownloadIfPossible()
        } catch {
            failDownload(download, reason: String(localized: "无法完成下载文件"))
        }
    }

    private func handleResult(_ result: FileTransferResultPayload) {
        if let upload = activeUpload, upload.identifier == result.transferID {
            if result.isSuccess, result.sha256 == upload.digest {
                try? upload.fileHandle?.close()
                try? fileManager.removeItem(at: upload.fileURL)
                activeUpload = nil
                updateItem(identifier: upload.identifier) {
                    $0.state = .completed
                    $0.confirmedByteCount = upload.size
                    $0.name = result.finalFileName ?? upload.name
                }
                startNextUploadIfPossible()
            } else {
                failUpload(upload, reason: result.localizedFailureReason ?? String(localized: "接收方校验结果不一致"))
            }
            return
        }
        if let download = activeDownload, download.request.transferID == result.transferID, !result.isSuccess {
            failDownload(download, reason: result.localizedFailureReason ?? String(localized: "Mac 发送文件失败"))
        }
    }

    private func failDownload(_ download: DownloadOperation, reason: String, state: PhoneFileTransferState? = nil) {
        try? download.fileHandle?.close()
        if let temporaryURL = download.temporaryURL {
            try? fileManager.removeItem(at: temporaryURL)
        }
        if activeDownload === download { activeDownload = nil }
        pendingDownloads.removeAll { $0.request.transferID == download.request.transferID }
        send(.fileTransferResult(.init(transferID: download.request.transferID, failureReason: reason)))
        updateItem(identifier: download.request.transferID) { $0.state = state ?? .failed(reason) }
        startNextDownloadIfPossible()
    }

    /// Fails every queued upload and download with `reason` and shows the same reason above the
    /// Mac file list. Both are published in one main-queue block, so the panel never shows the
    /// failed items without the reason, or the reason while items still wait. The reason is stored
    /// before the items, so a subscriber to `items` that reads `remoteListError` already finds it.
    private func failAllWaitingAndShowListError(_ reason: String) {
        let uploads = pendingUploads
        pendingUploads.removeAll()
        for upload in uploads {
            try? fileManager.removeItem(at: upload.fileURL)
        }
        let failedIdentifiers = Set(
            uploads.map(\.identifier) + pendingDownloads.map { $0.request.transferID }
        )
        pendingDownloads.removeAll()
        updateMain {
            self.remoteListError = reason
            guard !failedIdentifiers.isEmpty else { return }
            var items = self.items
            for index in items.indices where failedIdentifiers.contains(items[index].id) {
                items[index].state = .failed(reason)
            }
            self.items = items
        }
    }

    private func markPendingAsWaiting() {
        for upload in pendingUploads {
            updateItem(identifier: upload.identifier) { $0.state = .waitingForConnection }
        }
        for download in pendingDownloads {
            updateItem(identifier: download.request.transferID) { $0.state = .waitingForConnection }
        }
    }

    private func uniqueDestination(in directory: URL, cleanedName: String) throws -> URL {
        let pathExtension = (cleanedName as NSString).pathExtension
        let base = (cleanedName as NSString).deletingPathExtension
        for index in 1...10_000 {
            let candidate = index == 1 ? cleanedName : (pathExtension.isEmpty ? "\(base) (\(index))" : "\(base) (\(index)).\(pathExtension)")
            let finalURL = directory.appendingPathComponent(candidate)
            let temporaryURL = finalURL.appendingPathExtension("koala-part")
            if !fileManager.fileExists(atPath: finalURL.path), !fileManager.fileExists(atPath: temporaryURL.path) {
                return finalURL
            }
        }
        throw PhoneFileError.writeFailed
    }
}

enum PhoneFileTransferStorage {
    static func externalImportsDirectory(
        in temporaryDirectory: URL = FileManager.default.temporaryDirectory
    ) -> URL {
        temporaryDirectory.appendingPathComponent("KoalaExternalImports", isDirectory: true)
    }

    static func uploadsDirectory(
        in temporaryDirectory: URL = FileManager.default.temporaryDirectory
    ) -> URL {
        temporaryDirectory.appendingPathComponent("KoalaFileUploads", isDirectory: true)
    }

    static func downloadsDirectory(
        in temporaryDirectory: URL = FileManager.default.temporaryDirectory
    ) -> URL {
        temporaryDirectory.appendingPathComponent("KoalaFileDownloads", isDirectory: true)
    }

    static func temporaryInboxDirectory(
        in temporaryDirectory: URL = FileManager.default.temporaryDirectory,
        bundleIdentifier: String? = Bundle.main.bundleIdentifier
    ) -> URL? {
        guard let trimmed = bundleIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else {
            return nil
        }
        return temporaryDirectory.appendingPathComponent("\(trimmed)-Inbox", isDirectory: true)
    }

    static func documentsInboxDirectory(
        in documentsDirectory: URL? = nil,
        fileManager: FileManager = .default
    ) -> URL? {
        guard let documents = resolvedDocumentsDirectory(
            override: documentsDirectory,
            fileManager: fileManager
        ) else {
            return nil
        }
        return documents.appendingPathComponent("Inbox", isDirectory: true)
    }

    static func canonicalFilePath(
        for url: URL,
        fileManager: FileManager = .default
    ) -> String {
        var current = url.standardizedFileURL
        var trailingComponents: [String] = []
        while current.path != "/" && !fileManager.fileExists(atPath: current.path) {
            let component = current.lastPathComponent
            let parent = current.deletingLastPathComponent()
            if parent.path == current.path {
                break
            }
            if !component.isEmpty {
                trailingComponents.append(component)
            }
            current = parent
        }
        var resolved = current.resolvingSymlinksInPath().standardizedFileURL
        for component in trailingComponents.reversed() {
            resolved.appendPathComponent(component, isDirectory: false)
        }
        return resolved.standardizedFileURL.path
    }

    static func matchingInboxDirectory(
        for fileURL: URL,
        temporaryDirectory: URL = FileManager.default.temporaryDirectory,
        documentsDirectory: URL? = nil,
        bundleIdentifier: String? = Bundle.main.bundleIdentifier,
        fileManager: FileManager = .default
    ) -> URL? {
        let candidateInboxes = managedInboxDirectories(
            temporaryDirectory: temporaryDirectory,
            documentsDirectory: documentsDirectory,
            bundleIdentifier: bundleIdentifier,
            fileManager: fileManager
        )
        guard !candidateInboxes.isEmpty else { return nil }

        let canonicalTarget = canonicalFilePath(for: fileURL, fileManager: fileManager)
        let parentURL = fileURL.standardizedFileURL.deletingLastPathComponent()
        let canonicalParent = canonicalFilePath(for: parentURL, fileManager: fileManager)

        for inbox in candidateInboxes {
            let canonicalInbox = canonicalFilePath(for: inbox, fileManager: fileManager)
            let targetInsideInbox = isStrictDescendant(
                filePath: canonicalTarget,
                ofDirectoryPath: canonicalInbox
            )
            let parentInsideOrEqualInbox = canonicalParent == canonicalInbox
                || isStrictDescendant(filePath: canonicalParent, ofDirectoryPath: canonicalInbox)
            if targetInsideInbox && parentInsideOrEqualInbox {
                return inbox
            }
        }
        return nil
    }

    static func isInboxFile(
        _ fileURL: URL,
        temporaryDirectory: URL = FileManager.default.temporaryDirectory,
        documentsDirectory: URL? = nil,
        bundleIdentifier: String? = Bundle.main.bundleIdentifier,
        fileManager: FileManager = .default
    ) -> Bool {
        matchingInboxDirectory(
            for: fileURL,
            temporaryDirectory: temporaryDirectory,
            documentsDirectory: documentsDirectory,
            bundleIdentifier: bundleIdentifier,
            fileManager: fileManager
        ) != nil
    }

    @discardableResult
    static func removeInboxFileIfOwned(
        _ fileURL: URL,
        temporaryDirectory: URL = FileManager.default.temporaryDirectory,
        documentsDirectory: URL? = nil,
        bundleIdentifier: String? = Bundle.main.bundleIdentifier,
        fileManager: FileManager = .default
    ) -> Bool {
        guard let inboxDirectory = matchingInboxDirectory(
            for: fileURL,
            temporaryDirectory: temporaryDirectory,
            documentsDirectory: documentsDirectory,
            bundleIdentifier: bundleIdentifier,
            fileManager: fileManager
        ) else {
            return false
        }
        let standardizedFileURL = fileURL.standardizedFileURL
        try? fileManager.removeItem(at: standardizedFileURL)
        let canonicalInbox = canonicalFilePath(for: inboxDirectory, fileManager: fileManager)
        var parent = standardizedFileURL.deletingLastPathComponent()
        while isStrictDescendant(
            filePath: canonicalFilePath(for: parent, fileManager: fileManager),
            ofDirectoryPath: canonicalInbox
        ) {
            guard let remaining = try? fileManager.contentsOfDirectory(
                at: parent,
                includingPropertiesForKeys: nil,
                options: []
            ), remaining.isEmpty else {
                break
            }
            try? fileManager.removeItem(at: parent)
            let nextParent = parent.deletingLastPathComponent()
            if nextParent.path == parent.path { break }
            parent = nextParent
        }
        return true
    }

    static let defaultInboxMinimumRetentionAge: TimeInterval = 10 * 60

    typealias InboxEntryDateLookup = (URL) -> (addedToDirectoryDate: Date?, creationDate: Date?)

    static func cleanUpInboxes(
        temporaryDirectory: URL = FileManager.default.temporaryDirectory,
        documentsDirectory: URL? = nil,
        bundleIdentifier: String? = Bundle.main.bundleIdentifier,
        preservingURLs: [URL] = [],
        now: Date = Date(),
        minimumRetentionAge: TimeInterval = defaultInboxMinimumRetentionAge,
        entryResourceDates: InboxEntryDateLookup? = nil,
        fileManager: FileManager = .default
    ) {
        let preservedCanonicalPaths = Set(
            preservingURLs.map { canonicalFilePath(for: $0, fileManager: fileManager) }
        )
        for inbox in managedInboxDirectories(
            temporaryDirectory: temporaryDirectory,
            documentsDirectory: documentsDirectory,
            bundleIdentifier: bundleIdentifier,
            fileManager: fileManager
        ) {
            sweepInboxDirectory(
                inbox,
                preservingCanonicalPaths: preservedCanonicalPaths,
                now: now,
                minimumRetentionAge: minimumRetentionAge,
                entryResourceDates: entryResourceDates,
                fileManager: fileManager
            )
        }
    }

    static func cleanUpAtLaunch(
        temporaryDirectory: URL = FileManager.default.temporaryDirectory,
        documentsDirectory: URL? = nil,
        bundleIdentifier: String? = Bundle.main.bundleIdentifier,
        preservingInboxURLs: [URL] = [],
        cleanInboxes: Bool = true,
        now: Date = Date(),
        minimumInboxRetentionAge: TimeInterval = defaultInboxMinimumRetentionAge,
        fileManager: FileManager = .default
    ) {
        for directory in [
            externalImportsDirectory(in: temporaryDirectory),
            uploadsDirectory(in: temporaryDirectory),
            downloadsDirectory(in: temporaryDirectory)
        ] {
            removeAllContents(of: directory, fileManager: fileManager)
        }

        if let documents = resolvedDocumentsDirectory(
            override: documentsDirectory,
            fileManager: fileManager
        ),
           let files = try? fileManager.contentsOfDirectory(
               at: documents,
               includingPropertiesForKeys: [.isRegularFileKey],
               options: []
           ) {
            for file in files where file.lastPathComponent.hasSuffix(".koala-part") {
                guard let values = try? file.resourceValues(forKeys: [.isRegularFileKey]),
                      values.isRegularFile == true else { continue }
                try? fileManager.removeItem(at: file)
            }
        }

        if cleanInboxes {
            cleanUpInboxes(
                temporaryDirectory: temporaryDirectory,
                documentsDirectory: documentsDirectory,
                bundleIdentifier: bundleIdentifier,
                preservingURLs: preservingInboxURLs,
                now: now,
                minimumRetentionAge: minimumInboxRetentionAge,
                fileManager: fileManager
            )
        }
    }

    private static func resolvedDocumentsDirectory(
        override: URL?,
        fileManager: FileManager
    ) -> URL? {
        if let override {
            return override
        }
        return try? fileManager.url(
            for: .documentDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: false
        )
    }

    private static func managedInboxDirectories(
        temporaryDirectory: URL,
        documentsDirectory: URL?,
        bundleIdentifier: String?,
        fileManager: FileManager
    ) -> [URL] {
        var directories: [URL] = []
        if let temporaryInbox = temporaryInboxDirectory(
            in: temporaryDirectory,
            bundleIdentifier: bundleIdentifier
        ) {
            directories.append(temporaryInbox)
        }
        if let documentsInbox = documentsInboxDirectory(
            in: documentsDirectory,
            fileManager: fileManager
        ) {
            directories.append(documentsInbox)
        }
        return directories
    }

    private static func isStrictDescendant(filePath: String, ofDirectoryPath directoryPath: String) -> Bool {
        guard !directoryPath.isEmpty, directoryPath != "/" else { return false }
        let normalizedDirectory = directoryPath.hasSuffix("/")
            ? String(directoryPath.dropLast())
            : directoryPath
        let requiredPrefix = normalizedDirectory + "/"
        return filePath.hasPrefix(requiredPrefix) && filePath.count > requiredPrefix.count
    }

    private static func removeAllContents(
        of directory: URL,
        fileManager: FileManager
    ) {
        guard let entries = try? fileManager.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: nil,
            options: []
        ) else { return }
        for entry in entries {
            try? fileManager.removeItem(at: entry)
        }
    }

    private static func inboxEntryAddedDate(
        for entry: URL,
        entryResourceDates: InboxEntryDateLookup?
    ) -> Date? {
        if let entryResourceDates {
            let dates = entryResourceDates(entry)
            return dates.addedToDirectoryDate ?? dates.creationDate
        }
        if let values = try? entry.resourceValues(forKeys: [.addedToDirectoryDateKey, .creationDateKey]) {
            return values.addedToDirectoryDate ?? values.creationDate
        }
        if let added = (try? entry.resourceValues(forKeys: [.addedToDirectoryDateKey]))?.addedToDirectoryDate {
            return added
        }
        return (try? entry.resourceValues(forKeys: [.creationDateKey]))?.creationDate
    }

    /// Keeps an entry added less than `minimumRetentionAge` ago, and an entry whose added date
    /// cannot be read: an unknown date may belong to a share that `onOpenURL` has not imported
    /// yet, so it is never treated as old.
    private static func shouldPreserveRecentInboxEntry(
        addedDate: Date?,
        now: Date,
        minimumRetentionAge: TimeInterval
    ) -> Bool {
        guard minimumRetentionAge > 0 else {
            return false
        }
        guard let addedDate else {
            return true
        }
        return now.timeIntervalSince(addedDate) < minimumRetentionAge
    }

    /// Sweeps one Inbox directory and returns true when it may still hold something: an entry
    /// was kept, or the directory could not be listed. A directory that cannot be listed is
    /// unknown, not empty, so the caller must not remove it with entries it could not see.
    @discardableResult
    private static func sweepInboxDirectory(
        _ directory: URL,
        preservingCanonicalPaths: Set<String>,
        now: Date,
        minimumRetentionAge: TimeInterval,
        entryResourceDates: InboxEntryDateLookup?,
        fileManager: FileManager
    ) -> Bool {
        guard let entries = try? fileManager.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.addedToDirectoryDateKey, .creationDateKey],
            options: []
        ) else {
            return true
        }

        var keptAnyEntry = false
        for entry in entries {
            let canonicalEntry: String?
            if !preservingCanonicalPaths.isEmpty {
                let resolved = canonicalFilePath(for: entry, fileManager: fileManager)
                if preservingCanonicalPaths.contains(resolved) {
                    keptAnyEntry = true
                    continue
                }
                canonicalEntry = resolved
            } else {
                canonicalEntry = nil
            }

            let addedDate = inboxEntryAddedDate(
                for: entry,
                entryResourceDates: entryResourceDates
            )
            if shouldPreserveRecentInboxEntry(
                addedDate: addedDate,
                now: now,
                minimumRetentionAge: minimumRetentionAge
            ) {
                keptAnyEntry = true
                continue
            }

            // attributesOfItem does not follow a symbolic link, so a link is never swept as the
            // directory it points to. When the type cannot be read the entry is kept: removing
            // it as a file could delete a directory of entries that were never checked.
            guard let entryType = (try? fileManager.attributesOfItem(atPath: entry.path))?[.type]
                as? FileAttributeType else {
                keptAnyEntry = true
                continue
            }

            if entryType == .typeDirectory {
                let childKept = sweepInboxDirectory(
                    entry,
                    preservingCanonicalPaths: preservingCanonicalPaths,
                    now: now,
                    minimumRetentionAge: minimumRetentionAge,
                    entryResourceDates: entryResourceDates,
                    fileManager: fileManager
                )
                if childKept {
                    keptAnyEntry = true
                    continue
                }
            } else if let canonicalEntry {
                let containsPreservedDescendant = preservingCanonicalPaths.contains { preserved in
                    isStrictDescendant(filePath: preserved, ofDirectoryPath: canonicalEntry)
                }
                if containsPreservedDescendant {
                    keptAnyEntry = true
                    continue
                }
            }

            if (try? fileManager.removeItem(at: entry)) == nil {
                if fileManager.fileExists(atPath: entry.path) {
                    keptAnyEntry = true
                }
            }
        }
        return keptAnyEntry
    }
}

@MainActor
final class LaunchInboxCleanupCoordinator {
    typealias DelayedMainScheduler = (@Sendable @escaping @MainActor () -> Void) -> Void

    static let shared = LaunchInboxCleanupCoordinator()

    private let temporaryDirectory: URL
    private let documentsDirectory: URL?
    private let bundleIdentifier: String?
    private let fileManager: FileManager
    private let minimumRetentionAge: TimeInterval
    private let nowProvider: () -> Date
    private let scheduleDelayed: DelayedMainScheduler

    private(set) var didPerformInitialCleanup = false
    private(set) var didScheduleInboxCleanup = false
    private(set) var didCleanInboxes = false
    private var activeImportURLs: [UUID: URL] = [:]

    init(
        temporaryDirectory: URL = FileManager.default.temporaryDirectory,
        documentsDirectory: URL? = nil,
        bundleIdentifier: String? = Bundle.main.bundleIdentifier,
        fileManager: FileManager = .default,
        delaySeconds: TimeInterval = 0.5,
        minimumRetentionAge: TimeInterval = PhoneFileTransferStorage.defaultInboxMinimumRetentionAge,
        nowProvider: @escaping () -> Date = { Date() },
        scheduleDelayed: DelayedMainScheduler? = nil
    ) {
        self.temporaryDirectory = temporaryDirectory
        self.documentsDirectory = documentsDirectory
        self.bundleIdentifier = bundleIdentifier
        self.fileManager = fileManager
        self.minimumRetentionAge = minimumRetentionAge
        self.nowProvider = nowProvider
        if let scheduleDelayed {
            self.scheduleDelayed = scheduleDelayed
        } else {
            self.scheduleDelayed = { action in
                DispatchQueue.main.asyncAfter(deadline: .now() + delaySeconds) {
                    MainActor.assumeIsolated {
                        action()
                    }
                }
            }
        }
    }

    func performInitialLaunchCleanup() {
        guard !didPerformInitialCleanup else { return }
        didPerformInitialCleanup = true
        PhoneFileTransferStorage.cleanUpAtLaunch(
            temporaryDirectory: temporaryDirectory,
            documentsDirectory: documentsDirectory,
            bundleIdentifier: bundleIdentifier,
            cleanInboxes: false,
            fileManager: fileManager
        )
    }

    @discardableResult
    func beginImporting(_ url: URL) -> UUID {
        let token = UUID()
        activeImportURLs[token] = url
        return token
    }

    func endImporting(_ token: UUID) {
        activeImportURLs.removeValue(forKey: token)
    }

    func scheduleInboxCleanupIfNeeded() {
        guard !didScheduleInboxCleanup, !didCleanInboxes else { return }
        didScheduleInboxCleanup = true
        scheduleDelayed { [weak self] in
            self?.cleanInboxesNowIfNeeded()
        }
    }

    func cleanInboxesNowIfNeeded(additionalPreservedURLs: [URL] = []) {
        guard !didCleanInboxes else { return }
        didCleanInboxes = true
        let preserved = Array(activeImportURLs.values) + additionalPreservedURLs
        PhoneFileTransferStorage.cleanUpInboxes(
            temporaryDirectory: temporaryDirectory,
            documentsDirectory: documentsDirectory,
            bundleIdentifier: bundleIdentifier,
            preservingURLs: preserved,
            now: nowProvider(),
            minimumRetentionAge: minimumRetentionAge,
            fileManager: fileManager
        )
    }
}

enum ExternalFileImporter {
    static func copyToOwnedTemporaryDirectory(
        _ sourceURL: URL,
        temporaryDirectory: URL = FileManager.default.temporaryDirectory,
        documentsDirectory: URL? = nil,
        bundleIdentifier: String? = Bundle.main.bundleIdentifier,
        fileManager: FileManager = .default,
        copyItem: ((URL, URL) throws -> Void)? = nil
    ) throws -> URL {
        let accessing = sourceURL.startAccessingSecurityScopedResource()
        defer {
            if accessing { sourceURL.stopAccessingSecurityScopedResource() }
            PhoneFileTransferStorage.removeInboxFileIfOwned(
                sourceURL,
                temporaryDirectory: temporaryDirectory,
                documentsDirectory: documentsDirectory,
                bundleIdentifier: bundleIdentifier,
                fileManager: fileManager
            )
        }
        let directory = PhoneFileTransferStorage.externalImportsDirectory(in: temporaryDirectory)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        let destination = directory.appendingPathComponent(sourceURL.lastPathComponent)
        do {
            if let copyItem {
                try copyItem(sourceURL, destination)
            } else {
                try fileManager.copyItem(at: sourceURL, to: destination)
            }
            return destination
        } catch {
            try? fileManager.removeItem(at: directory)
            throw error
        }
    }

    static func copyAllToOwnedTemporaryDirectory(
        _ sourceURLs: [URL],
        temporaryDirectory: URL = FileManager.default.temporaryDirectory,
        documentsDirectory: URL? = nil,
        bundleIdentifier: String? = Bundle.main.bundleIdentifier,
        fileManager: FileManager = .default,
        copyItem: ((URL, URL) throws -> Void)? = nil
    ) throws -> [URL] {
        var ownedURLs: [URL] = []
        ownedURLs.reserveCapacity(sourceURLs.count)
        for index in sourceURLs.indices {
            do {
                let owned = try copyToOwnedTemporaryDirectory(
                    sourceURLs[index],
                    temporaryDirectory: temporaryDirectory,
                    documentsDirectory: documentsDirectory,
                    bundleIdentifier: bundleIdentifier,
                    fileManager: fileManager,
                    copyItem: copyItem
                )
                ownedURLs.append(owned)
            } catch {
                for owned in ownedURLs {
                    try? fileManager.removeItem(at: owned)
                    try? fileManager.removeItem(at: owned.deletingLastPathComponent())
                }
                if index + 1 < sourceURLs.endIndex {
                    for remainingURL in sourceURLs[(index + 1)...] {
                        PhoneFileTransferStorage.removeInboxFileIfOwned(
                            remainingURL,
                            temporaryDirectory: temporaryDirectory,
                            documentsDirectory: documentsDirectory,
                            bundleIdentifier: bundleIdentifier,
                            fileManager: fileManager
                        )
                    }
                }
                throw error
            }
        }
        return ownedURLs
    }
}

private enum PhoneFileError: Error, Equatable {
    case fileTooLarge
    case readFailed
    case writeFailed
    case changed
}
