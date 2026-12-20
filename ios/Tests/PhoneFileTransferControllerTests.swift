import XCTest
import Combine
import CryptoKit
@testable import Koala
@testable import KoalaShared

@MainActor
final class PhoneFileTransferControllerTests: XCTestCase {
    func testSharedFilesWaitOfflineThenUploadInSelectionOrderAndOldMacFails() async throws {
        let root = try temporaryDirectory()
        let firstURL = root.appendingPathComponent("first.txt")
        let secondURL = root.appendingPathComponent("second.txt")
        try Data("first".utf8).write(to: firstURL)
        try Data("second".utf8).write(to: secondURL)
        let controller = PhoneFileTransferController(
            uploadsDirectory: root.appendingPathComponent("uploads"),
            documentsDirectory: root.appendingPathComponent("documents")
        )
        let box = PhoneMessageBox()
        controller.messageSender = { message, _ in box.append(message) }

        controller.enqueueIncomingFiles([firstURL, secondURL])
        await drain(controller)
        XCTAssertTrue(box.messages.isEmpty)
        XCTAssertEqual(controller.items.map(\.state), [.waitingForConnection, .waitingForConnection])

        controller.updateConnection(isAuthenticated: true, supportsFiles: true, path: .usb)
        await drain(controller)
        let starts = box.messages.compactMap { message -> FileTransferStartPayload? in
            if case .fileTransferStart(let start) = message { return start }
            return nil
        }
        XCTAssertEqual(starts.map(\.name), ["first.txt"])
        let firstID = try XCTUnwrap(starts.first?.transferID)
        controller.handle(.fileTransferAcknowledgment(.init(transferID: firstID, receivedByteCount: 5)))
        await drain(controller)
        guard case .fileTransferEnd(let end)? = box.messages.first(where: { $0.messageType == .fileTransferEnd }) else {
            return XCTFail("首文件应已发送结束摘要")
        }
        controller.handle(.fileTransferResult(.init(transferID: firstID, sha256: end.sha256, finalFileName: "first.txt")))
        await drain(controller)
        let startsAfterCompletion = box.messages.compactMap { message -> FileTransferStartPayload? in
            if case .fileTransferStart(let start) = message { return start }
            return nil
        }
        XCTAssertEqual(startsAfterCompletion.map(\.name), ["first.txt", "second.txt"])

        let thirdURL = root.appendingPathComponent("third.txt")
        try Data("third".utf8).write(to: thirdURL)
        controller.updateConnection(isAuthenticated: false, supportsFiles: false, path: nil)
        controller.enqueueIncomingFiles([thirdURL])
        await drain(controller)
        controller.updateConnection(isAuthenticated: true, supportsFiles: false, path: .lan)
        await drain(controller)
        XCTAssertEqual(controller.items.last?.state, .failed("Mac 版本较旧不支持传文件"))
    }

    func testDownloadCompletesWithMatchingHashAndCancelledLateDataDoesNotRecreatePart() async throws {
        let root = try temporaryDirectory()
        let documents = root.appendingPathComponent("documents")
        let downloadsTemporaryDirectory = root.appendingPathComponent("download-parts")
        let controller = PhoneFileTransferController(
            uploadsDirectory: root.appendingPathComponent("uploads"),
            documentsDirectory: documents,
            downloadsTemporaryDirectory: downloadsTemporaryDirectory
        )
        let box = PhoneMessageBox()
        controller.messageSender = { message, _ in box.append(message) }
        controller.updateConnection(isAuthenticated: true, supportsFiles: true, path: .relay)
        let content = Data("download-content".utf8)
        controller.download(.init(name: "file.txt", size: UInt64(content.count), modificationTimestampNanoseconds: 1))
        await drain(controller)
        let identifier = try XCTUnwrap(box.messages.compactMap { message -> UInt64? in
            if case .fileTransferDownloadRequest(let request) = message { return request.transferID }
            return nil
        }.first)
        controller.handle(.fileTransferStart(.init(transferID: identifier, name: "file.txt", size: UInt64(content.count))))
        await drain(controller)
        XCTAssertTrue(partFiles(in: documents).isEmpty, "下载临时文件不能暴露在 Documents")
        XCTAssertEqual(partFiles(in: downloadsTemporaryDirectory).count, 1)
        controller.handle(.fileTransferData(.init(transferID: identifier, offset: 0, data: content)))
        controller.handle(.fileTransferEnd(.init(transferID: identifier, sha256: Data(SHA256.hash(data: content)))))
        await drain(controller)
        XCTAssertEqual(controller.items.first?.state, .completed)
        let finalURL = try XCTUnwrap(controller.items.first?.localFileURL)
        XCTAssertEqual(finalURL.deletingLastPathComponent().path, documents.path)
        XCTAssertEqual(try Data(contentsOf: finalURL), content)
        XCTAssertTrue(partFiles(in: documents).isEmpty)
        XCTAssertTrue(partFiles(in: downloadsTemporaryDirectory).isEmpty)

        controller.download(.init(name: "cancel.txt", size: 4, modificationTimestampNanoseconds: 2))
        await drain(controller)
        controller.handle(.fileTransferStart(.init(transferID: identifier + 1, name: "cancel.txt", size: 4)))
        controller.handle(.fileTransferData(.init(transferID: identifier + 1, offset: 0, data: Data([1, 2]))))
        await drain(controller)
        controller.cancel(identifier: identifier + 1)
        await drain(controller)
        controller.handle(.fileTransferData(.init(transferID: identifier + 1, offset: 2, data: Data([3, 4]))))
        controller.handle(.fileTransferEnd(.init(transferID: identifier + 1, sha256: Data(repeating: 0, count: 32))))
        await drain(controller)
        XCTAssertEqual(controller.items.last?.state, .cancelled)
        XCTAssertFalse(FileManager.default.fileExists(atPath: documents.appendingPathComponent("cancel.txt").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: documents.appendingPathComponent("cancel.txt.koala-part").path))
        XCTAssertTrue(partFiles(in: downloadsTemporaryDirectory).isEmpty)
    }

    func testOldMacFailsQueuedTransfersAndShowsListErrorInOneMainQueueUpdate() async throws {
        let root = try temporaryDirectory()
        let uploadURL = root.appendingPathComponent("queued.txt")
        try Data("queued".utf8).write(to: uploadURL)
        let controller = PhoneFileTransferController(
            uploadsDirectory: root.appendingPathComponent("uploads"),
            documentsDirectory: root.appendingPathComponent("documents"),
            downloadsTemporaryDirectory: root.appendingPathComponent("download-parts")
        )
        controller.enqueueIncomingFiles([uploadURL])
        controller.download(.init(name: "remote.txt", size: 1, modificationTimestampNanoseconds: 1))
        await drain(controller)
        XCTAssertEqual(controller.items.map(\.state), [.waitingForConnection, .waitingForConnection])

        // Record the list error every time a failed item is published. When items and the error are
        // published in separate main-queue blocks, the first failed items arrive with no error.
        let reason = "Mac 版本较旧不支持传文件"
        var listErrorsSeenWithFailedItems: [String?] = []
        let subscription = controller.$items.sink { items in
            if items.contains(where: { $0.state == .failed(reason) }) {
                listErrorsSeenWithFailedItems.append(controller.remoteListError)
            }
        }
        defer { subscription.cancel() }

        controller.updateConnection(isAuthenticated: true, supportsFiles: false, path: .lan)
        await drain(controller)

        XCTAssertEqual(controller.items.map(\.state), [.failed(reason), .failed(reason)])
        XCTAssertEqual(controller.remoteListError, reason)
        XCTAssertEqual(
            listErrorsSeenWithFailedItems,
            [reason],
            "两个条目的失败应在一次更新里发布，并且发布时列表错误已经是同一个原因"
        )
    }

    func testOwnedImportMovesOnceAndCancellationOrFailureRemovesTemporaryCopies() async throws {
        let root = try temporaryDirectory()
        let uploads = root.appendingPathComponent("uploads")
        let controller = PhoneFileTransferController(
            uploadsDirectory: uploads,
            documentsDirectory: root.appendingPathComponent("documents"),
            downloadsTemporaryDirectory: root.appendingPathComponent("download-parts")
        )
        let ownedDirectory = root.appendingPathComponent("imports").appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: ownedDirectory, withIntermediateDirectories: true)
        let ownedVideo = ownedDirectory.appendingPathComponent("large-video.mov")
        try Data("owned-video".utf8).write(to: ownedVideo)

        controller.enqueueIncomingFiles([ownedVideo], sourceFilesAreOwnedCopies: true)
        await drain(controller)
        XCTAssertFalse(FileManager.default.fileExists(atPath: ownedVideo.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: ownedDirectory.path))
        let stagedFiles = try FileManager.default.contentsOfDirectory(at: uploads, includingPropertiesForKeys: nil)
        XCTAssertEqual(stagedFiles.count, 1)
        XCTAssertEqual(try Data(contentsOf: try XCTUnwrap(stagedFiles.first)), Data("owned-video".utf8))

        let identifier = try XCTUnwrap(controller.items.first?.id)
        controller.cancel(identifier: identifier)
        await drain(controller)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(at: uploads, includingPropertiesForKeys: nil).isEmpty)

        let invalidOwnedDirectory = root.appendingPathComponent("imports").appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: invalidOwnedDirectory, withIntermediateDirectories: true)
        let invalidOwnedFile = invalidOwnedDirectory.appendingPathComponent(":")
        try Data("invalid-name".utf8).write(to: invalidOwnedFile)
        controller.enqueueIncomingFiles([invalidOwnedFile], sourceFilesAreOwnedCopies: true)
        await drain(controller)
        XCTAssertEqual(controller.items.last?.state, .failed("无法读取或拷贝待发送文件"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: invalidOwnedFile.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: invalidOwnedDirectory.path))
    }

    func testLaunchCleanupRemovesTemporaryStorageAndLegacyDocumentPartsWithoutCreatingDirectories() throws {
        let root = try temporaryDirectory()
        let temporaryRoot = root.appendingPathComponent("tmp")
        let documents = root.appendingPathComponent("documents")
        try FileManager.default.createDirectory(at: documents, withIntermediateDirectories: true)
        let temporaryFiles = [
            PhoneFileTransferStorage.externalImportsDirectory(in: temporaryRoot).appendingPathComponent("import/stale.mov"),
            PhoneFileTransferStorage.uploadsDirectory(in: temporaryRoot).appendingPathComponent("stale-upload"),
            PhoneFileTransferStorage.downloadsDirectory(in: temporaryRoot).appendingPathComponent("stale-download.koala-part")
        ]
        for file in temporaryFiles {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("stale".utf8).write(to: file)
        }
        let legacyPart = documents.appendingPathComponent("legacy.koala-part")
        let completedFile = documents.appendingPathComponent("completed.txt")
        try Data("legacy".utf8).write(to: legacyPart)
        try Data("completed".utf8).write(to: completedFile)

        PhoneFileTransferStorage.cleanUpAtLaunch(
            temporaryDirectory: temporaryRoot,
            documentsDirectory: documents
        )
        for file in temporaryFiles {
            XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: legacyPart.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: completedFile.path))

        let absentTemporaryRoot = root.appendingPathComponent("absent-tmp")
        let absentDocuments = root.appendingPathComponent("absent-documents")
        PhoneFileTransferStorage.cleanUpAtLaunch(
            temporaryDirectory: absentTemporaryRoot,
            documentsDirectory: absentDocuments
        )
        XCTAssertFalse(FileManager.default.fileExists(atPath: absentTemporaryRoot.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: absentDocuments.path))
    }

    func testStatusTextIncludesDirectionAndPreservesCompletedMessages() {
        func makeItem(
            direction: PhoneFileTransferDirection,
            state: PhoneFileTransferState
        ) -> PhoneFileTransferItem {
            PhoneFileTransferItem(
                id: 1,
                direction: direction,
                name: "same-name.bin",
                totalByteCount: 100,
                confirmedByteCount: 0,
                path: .usb,
                state: state,
                localFileURL: nil,
                startedAt: nil
            )
        }

        var upload = makeItem(direction: .upload, state: .waitingForConnection)
        XCTAssertEqual(FileTransferPresentation.statusText(upload), "发到 Mac · 等待连接")
        upload.state = .cancelled
        XCTAssertEqual(FileTransferPresentation.statusText(upload), "发到 Mac · 已取消")

        var download = makeItem(direction: .download, state: .queued)
        XCTAssertEqual(FileTransferPresentation.statusText(download), "从 Mac 下载 · 排队中")
        download.state = .failed("连接断开，传输中断")
        XCTAssertEqual(FileTransferPresentation.statusText(download), "从 Mac 下载 · 连接断开，传输中断")
        download.confirmedByteCount = 50
        download.state = .transferring
        XCTAssertTrue(FileTransferPresentation.statusText(download).hasPrefix("从 Mac 下载 · 50% · "))
        XCTAssertTrue(FileTransferPresentation.statusText(download).hasSuffix(" · USB"))
        download.state = .completed
        XCTAssertEqual(FileTransferPresentation.statusText(download), "已保存 · 校验一致")
        upload.state = .completed
        XCTAssertEqual(FileTransferPresentation.statusText(upload), "已发到 Mac · 校验一致")
    }

    func testChineseLocaleFormatsFileSizesAndDateInChinese() {
        let locale = Locale(identifier: "zh-Hans-CN")
        XCTAssertEqual(FileTransferPresentation.byteCount(0, locale: locale), "0字节")
        XCTAssertEqual(FileTransferPresentation.byteCount(40, locale: locale), "40字节")
        XCTAssertEqual(FileTransferPresentation.byteCount(200_000_000, locale: locale), "200 MB")
        let date = FileTransferPresentation.date(0, locale: locale)
        XCTAssertTrue(date.contains("年"))
        XCTAssertTrue(date.contains("月"))
        XCTAssertTrue(date.contains("日"))
        XCTAssertFalse(date.contains("January"))
    }

    private func drain(_ controller: PhoneFileTransferController) async {
        controller.flushForTesting()
        try? await Task.sleep(nanoseconds: 20_000_000)
        controller.flushForTesting()
        try? await Task.sleep(nanoseconds: 20_000_000)
    }

    private func partFiles(in directory: URL) -> [URL] {
        let files = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        return (files ?? []).filter { $0.lastPathComponent.hasSuffix(".koala-part") }
    }

    private func temporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("KoalaPhoneFileTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }
}

private final class PhoneMessageBox {
    private let lock = NSLock()
    private(set) var messages: [ProtocolMessage] = []
    func append(_ message: ProtocolMessage) {
        lock.lock()
        messages.append(message)
        lock.unlock()
    }
}
