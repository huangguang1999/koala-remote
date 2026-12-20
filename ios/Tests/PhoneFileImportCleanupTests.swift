import XCTest
import CryptoKit
@testable import Koala
@testable import KoalaShared

/// Fails the chosen reads so the launch Inbox sweep can be tested against a directory it
/// cannot list and an entry whose type it cannot read. Every other call goes to FileManager.
private final class InboxReadFailingFileManager: FileManager {
    private let unlistableDirectoryPaths: Set<String>
    private let unidentifiableEntryPaths: Set<String>

    init(unlistableDirectories: [URL], unidentifiableEntries: [URL]) {
        unlistableDirectoryPaths = Set(unlistableDirectories.map(Self.canonicalPath))
        unidentifiableEntryPaths = Set(unidentifiableEntries.map(Self.canonicalPath))
        super.init()
    }

    private static func canonicalPath(_ url: URL) -> String {
        PhoneFileTransferStorage.canonicalFilePath(for: url, fileManager: .default)
    }

    override func contentsOfDirectory(
        at url: URL,
        includingPropertiesForKeys keys: [URLResourceKey]?,
        options mask: FileManager.DirectoryEnumerationOptions = []
    ) throws -> [URL] {
        if unlistableDirectoryPaths.contains(Self.canonicalPath(url)) {
            throw CocoaError(.fileReadNoPermission)
        }
        return try super.contentsOfDirectory(at: url, includingPropertiesForKeys: keys, options: mask)
    }

    override func attributesOfItem(atPath path: String) throws -> [FileAttributeKey: Any] {
        if unidentifiableEntryPaths.contains(Self.canonicalPath(URL(fileURLWithPath: path))) {
            throw CocoaError(.fileReadNoPermission)
        }
        return try super.attributesOfItem(atPath: path)
    }
}

@MainActor
final class PhoneFileImportCleanupTests: XCTestCase {
    private let testBundleID = "com.example.koala"

    private struct SimulatedSandbox {
        let root: URL
        let privateVarContainer: URL
        let symlinkVarContainer: URL

        var realTmp: URL { privateVarContainer.appendingPathComponent("tmp", isDirectory: true) }
        var symlinkTmp: URL { symlinkVarContainer.appendingPathComponent("tmp", isDirectory: true) }
        var realDocuments: URL { privateVarContainer.appendingPathComponent("Documents", isDirectory: true) }
        var symlinkDocuments: URL { symlinkVarContainer.appendingPathComponent("Documents", isDirectory: true) }
        var externalProvider: URL { root.appendingPathComponent("ExternalProvider", isDirectory: true) }
    }

    func testImportingFromInboxDeletesOriginalAfterCreatingOwnedCopy() async throws {
        let sandbox = try makeSimulatedSandbox()
        let fm = FileManager.default

        let tmpInbox = try XCTUnwrap(
            PhoneFileTransferStorage.temporaryInboxDirectory(
                in: sandbox.realTmp,
                bundleIdentifier: testBundleID
            )
        )
        let nestedTmpInbox = tmpInbox.appendingPathComponent("nested", isDirectory: true)
        let docsInbox = try XCTUnwrap(
            PhoneFileTransferStorage.documentsInboxDirectory(
                in: sandbox.realDocuments,
                fileManager: fm
            )
        )
        try fm.createDirectory(at: nestedTmpInbox, withIntermediateDirectories: true)
        try fm.createDirectory(at: docsInbox, withIntermediateDirectories: true)

        let pickerFile = tmpInbox.appendingPathComponent("koala-200mb-sample.bin")
        let nestedPickerFile = nestedTmpInbox.appendingPathComponent("deck.key")
        let sharedFile = docsInbox.appendingPathComponent("shared-from-other-app.pdf")
        try Data("picker-payload".utf8).write(to: pickerFile)
        try Data("nested-payload".utf8).write(to: nestedPickerFile)
        try Data("shared-payload".utf8).write(to: sharedFile)

        let ownedPicker = try ExternalFileImporter.copyToOwnedTemporaryDirectory(
            pickerFile,
            temporaryDirectory: sandbox.realTmp,
            documentsDirectory: sandbox.realDocuments,
            bundleIdentifier: testBundleID,
            fileManager: fm
        )
        let ownedNested = try ExternalFileImporter.copyToOwnedTemporaryDirectory(
            nestedPickerFile,
            temporaryDirectory: sandbox.realTmp,
            documentsDirectory: sandbox.realDocuments,
            bundleIdentifier: testBundleID,
            fileManager: fm
        )
        let ownedShared = try ExternalFileImporter.copyToOwnedTemporaryDirectory(
            sharedFile,
            temporaryDirectory: sandbox.realTmp,
            documentsDirectory: sandbox.realDocuments,
            bundleIdentifier: testBundleID,
            fileManager: fm
        )

        XCTAssertFalse(fm.fileExists(atPath: pickerFile.path), "导入后应删除 tmp/<bundleID>-Inbox 中的原件")
        XCTAssertFalse(fm.fileExists(atPath: nestedPickerFile.path), "导入后应删除 Inbox 子目录中的原件")
        XCTAssertFalse(fm.fileExists(atPath: nestedTmpInbox.path), "变空的 Inbox 中间子目录应一并移除")
        XCTAssertTrue(fm.fileExists(atPath: tmpInbox.path), "Inbox 根目录本身不应被删除")
        XCTAssertFalse(fm.fileExists(atPath: sharedFile.path), "导入后应删除 Documents/Inbox 中的分享原件")
        XCTAssertTrue(fm.fileExists(atPath: docsInbox.path), "Documents/Inbox 根目录本身不应被删除")

        XCTAssertEqual(try Data(contentsOf: ownedPicker), Data("picker-payload".utf8))
        XCTAssertEqual(try Data(contentsOf: ownedNested), Data("nested-payload".utf8))
        XCTAssertEqual(try Data(contentsOf: ownedShared), Data("shared-payload".utf8))

        // 验证进入上传控制器并发送完成后，自有暂存目录也无残留副本。
        let uploadsDir = PhoneFileTransferStorage.uploadsDirectory(in: sandbox.realTmp)
        let downloadsTmpDir = PhoneFileTransferStorage.downloadsDirectory(in: sandbox.realTmp)
        let controller = PhoneFileTransferController(
            uploadsDirectory: uploadsDir,
            documentsDirectory: sandbox.realDocuments,
            downloadsTemporaryDirectory: downloadsTmpDir
        )
        var sentMessages: [ProtocolMessage] = []
        controller.messageSender = { message, _ in sentMessages.append(message) }
        controller.updateConnection(isAuthenticated: true, supportsFiles: true, path: .usb)
        controller.enqueueIncomingFiles([ownedPicker], sourceFilesAreOwnedCopies: true)
        await drain(controller)

        XCTAssertFalse(fm.fileExists(atPath: ownedPicker.path))
        let start = try XCTUnwrap(sentMessages.compactMap { msg -> FileTransferStartPayload? in
            if case .fileTransferStart(let payload) = msg { return payload }
            return nil
        }.first)
        controller.handle(.fileTransferAcknowledgment(.init(transferID: start.transferID, receivedByteCount: start.size)))
        await drain(controller)
        let end = try XCTUnwrap(sentMessages.compactMap { msg -> FileTransferEndPayload? in
            if case .fileTransferEnd(let payload) = msg { return payload }
            return nil
        }.first)
        controller.handle(.fileTransferResult(.init(
            transferID: start.transferID,
            sha256: end.sha256,
            finalFileName: start.name
        )))
        await drain(controller)

        XCTAssertEqual(controller.items.first?.state, .completed)
        XCTAssertTrue(
            (try? fm.contentsOfDirectory(at: uploadsDir, includingPropertiesForKeys: nil))?.isEmpty ?? true
        )
    }

    func testImportingFromOutsideInboxNeverDeletesSourceFile() throws {
        let sandbox = try makeSimulatedSandbox()
        let fm = FileManager.default

        let providerDir = sandbox.externalProvider
        let userSubfolder = sandbox.realDocuments.appendingPathComponent("MyNotes", isDirectory: true)
        let photoProviderTmp = sandbox.realTmp.appendingPathComponent("NSItemProvider-ABC", isDirectory: true)
        let otherBundleInbox = sandbox.realTmp.appendingPathComponent("com.other.app-Inbox", isDirectory: true)
        let similarPrefixDir = sandbox.realTmp.appendingPathComponent("\(testBundleID)-InboxBackup", isDirectory: true)
        let ownTmpInbox = try XCTUnwrap(
            PhoneFileTransferStorage.temporaryInboxDirectory(
                in: sandbox.realTmp,
                bundleIdentifier: testBundleID
            )
        )

        for directory in [
            providerDir,
            sandbox.realDocuments,
            userSubfolder,
            photoProviderTmp,
            otherBundleInbox,
            similarPrefixDir,
            ownTmpInbox
        ] {
            try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        }

        let externalOriginal = providerDir.appendingPathComponent("provider-doc.txt")
        let documentsRootFile = sandbox.realDocuments.appendingPathComponent("saved-in-koala.txt")
        let documentsNestedFile = userSubfolder.appendingPathComponent("note.txt")
        let photoTempFile = photoProviderTmp.appendingPathComponent("IMG_0001.JPG")
        let otherAppInboxFile = otherBundleInbox.appendingPathComponent("foreign.txt")
        let prefixCollisionFile = similarPrefixDir.appendingPathComponent("collision.txt")

        let nonInboxSources = [
            externalOriginal,
            documentsRootFile,
            documentsNestedFile,
            photoTempFile,
            otherAppInboxFile,
            prefixCollisionFile
        ]
        for (index, url) in nonInboxSources.enumerated() {
            try Data("source-\(index)".utf8).write(to: url)
        }

        for (index, sourceURL) in nonInboxSources.enumerated() {
            let owned = try ExternalFileImporter.copyToOwnedTemporaryDirectory(
                sourceURL,
                temporaryDirectory: sandbox.realTmp,
                documentsDirectory: sandbox.realDocuments,
                bundleIdentifier: testBundleID,
                fileManager: fm
            )
            XCTAssertTrue(
                fm.fileExists(atPath: sourceURL.path),
                "非本 App Inbox 源文件绝不能被删除: \(sourceURL.path)"
            )
            XCTAssertEqual(try Data(contentsOf: sourceURL), Data("source-\(index)".utf8))
            XCTAssertEqual(try Data(contentsOf: owned), Data("source-\(index)".utf8))
        }

        // 安全边界：Inbox 内指向外部真实文件的符号链接，不能删除外部原文件。
        let symlinkInsideInboxToExternal = ownTmpInbox.appendingPathComponent("link-to-external.txt")
        try fm.createSymbolicLink(at: symlinkInsideInboxToExternal, withDestinationURL: externalOriginal)
        _ = try ExternalFileImporter.copyToOwnedTemporaryDirectory(
            symlinkInsideInboxToExternal,
            temporaryDirectory: sandbox.realTmp,
            documentsDirectory: sandbox.realDocuments,
            bundleIdentifier: testBundleID,
            fileManager: fm
        )
        XCTAssertTrue(fm.fileExists(atPath: externalOriginal.path), "外部真实文件不能因符号链接被误删")

        // 反向边界：外部指向 Inbox 内文件的符号链接，传入外部 URL 时不应删除外部符号链接。
        let realInsideInbox = ownTmpInbox.appendingPathComponent("real-inside.txt")
        try Data("inside".utf8).write(to: realInsideInbox)
        let externalShortcut = providerDir.appendingPathComponent("shortcut-to-inbox.txt")
        try fm.createSymbolicLink(at: externalShortcut, withDestinationURL: realInsideInbox)
        _ = try ExternalFileImporter.copyToOwnedTemporaryDirectory(
            externalShortcut,
            temporaryDirectory: sandbox.realTmp,
            documentsDirectory: sandbox.realDocuments,
            bundleIdentifier: testBundleID,
            fileManager: fm
        )
        XCTAssertTrue(fm.fileExists(atPath: externalShortcut.path), "外部目录中的符号链接不应被删除")
    }

    func testSymlinkedVarAndPrivateVarPathsAreRecognizedEquivalently() throws {
        let sandbox = try makeSimulatedSandbox()
        let fm = FileManager.default

        let realTmpInbox = try XCTUnwrap(
            PhoneFileTransferStorage.temporaryInboxDirectory(
                in: sandbox.realTmp,
                bundleIdentifier: testBundleID
            )
        )
        let symlinkTmpInbox = try XCTUnwrap(
            PhoneFileTransferStorage.temporaryInboxDirectory(
                in: sandbox.symlinkTmp,
                bundleIdentifier: testBundleID
            )
        )
        let realDocsInbox = try XCTUnwrap(
            PhoneFileTransferStorage.documentsInboxDirectory(
                in: sandbox.realDocuments,
                fileManager: fm
            )
        )
        let symlinkDocsInbox = try XCTUnwrap(
            PhoneFileTransferStorage.documentsInboxDirectory(
                in: sandbox.symlinkDocuments,
                fileManager: fm
            )
        )
        try fm.createDirectory(at: realTmpInbox, withIntermediateDirectories: true)
        try fm.createDirectory(at: realDocsInbox, withIntermediateDirectories: true)

        // 1. temporaryDirectory 用符号链接 /var/...，sourceURL 用真实路径 /private/var/...
        let fileViaPrivate = realTmpInbox.appendingPathComponent("via-private-var.bin")
        try Data("private-var".utf8).write(to: fileViaPrivate)
        let copy1 = try ExternalFileImporter.copyToOwnedTemporaryDirectory(
            fileViaPrivate,
            temporaryDirectory: sandbox.symlinkTmp,
            documentsDirectory: sandbox.symlinkDocuments,
            bundleIdentifier: testBundleID,
            fileManager: fm
        )
        XCTAssertFalse(fm.fileExists(atPath: fileViaPrivate.path))
        XCTAssertEqual(try Data(contentsOf: copy1), Data("private-var".utf8))

        // 2. temporaryDirectory 用真实路径 /private/var/...，sourceURL 用符号链接 /var/... 且带 .. 组件
        let fileReal = realTmpInbox.appendingPathComponent("via-var-symlink.bin")
        try Data("var-symlink".utf8).write(to: fileReal)
        let unstandardizedSymlinkURL = sandbox.symlinkTmp
            .appendingPathComponent("../tmp", isDirectory: true)
            .appendingPathComponent("\(testBundleID)-Inbox", isDirectory: true)
            .appendingPathComponent("via-var-symlink.bin")
        let copy2 = try ExternalFileImporter.copyToOwnedTemporaryDirectory(
            unstandardizedSymlinkURL,
            temporaryDirectory: sandbox.realTmp,
            documentsDirectory: sandbox.realDocuments,
            bundleIdentifier: testBundleID,
            fileManager: fm
        )
        XCTAssertFalse(fm.fileExists(atPath: fileReal.path))
        XCTAssertFalse(fm.fileExists(atPath: symlinkTmpInbox.appendingPathComponent("via-var-symlink.bin").path))
        XCTAssertEqual(try Data(contentsOf: copy2), Data("var-symlink".utf8))

        // 3. Documents/Inbox 同样支持 /private/var 与 /var 交叉匹配
        let docsFileReal = realDocsInbox.appendingPathComponent("open-in-place-false.pdf")
        try Data("docs-inbox".utf8).write(to: docsFileReal)
        let docsFileViaSymlink = symlinkDocsInbox.appendingPathComponent("open-in-place-false.pdf")
        let copy3 = try ExternalFileImporter.copyToOwnedTemporaryDirectory(
            docsFileViaSymlink,
            temporaryDirectory: sandbox.realTmp,
            documentsDirectory: sandbox.realDocuments,
            bundleIdentifier: testBundleID,
            fileManager: fm
        )
        XCTAssertFalse(fm.fileExists(atPath: docsFileReal.path))
        XCTAssertEqual(try Data(contentsOf: copy3), Data("docs-inbox".utf8))

        // 4. 经过 /var 符号链接访问的 Documents 普通用户文件（非 Inbox）不能被删
        let userDocReal = sandbox.realDocuments.appendingPathComponent("user-keep.pdf")
        try Data("keep".utf8).write(to: userDocReal)
        let userDocViaSymlink = sandbox.symlinkDocuments.appendingPathComponent("user-keep.pdf")
        _ = try ExternalFileImporter.copyToOwnedTemporaryDirectory(
            userDocViaSymlink,
            temporaryDirectory: sandbox.realTmp,
            documentsDirectory: sandbox.realDocuments,
            bundleIdentifier: testBundleID,
            fileManager: fm
        )
        XCTAssertTrue(fm.fileExists(atPath: userDocReal.path))
    }

    func testCopyFailureStillDeletesInboxOriginalWithoutTouchingExternalSource() throws {
        let sandbox = try makeSimulatedSandbox()
        let fm = FileManager.default

        let tmpInbox = try XCTUnwrap(
            PhoneFileTransferStorage.temporaryInboxDirectory(
                in: sandbox.realTmp,
                bundleIdentifier: testBundleID
            )
        )
        let docsInbox = try XCTUnwrap(
            PhoneFileTransferStorage.documentsInboxDirectory(
                in: sandbox.realDocuments,
                fileManager: fm
            )
        )
        try fm.createDirectory(at: tmpInbox, withIntermediateDirectories: true)
        try fm.createDirectory(at: docsInbox, withIntermediateDirectories: true)
        try fm.createDirectory(at: sandbox.externalProvider, withIntermediateDirectories: true)

        // 1. 单文件拷贝失败：Inbox 中的真实原件被清掉，且 KoalaExternalImports 不留空 UUID 目录
        let failingTmpInboxFile = tmpInbox.appendingPathComponent("fail-200mb.bin")
        try Data("inbox-bytes".utf8).write(to: failingTmpInboxFile)

        XCTAssertThrowsError(
            try ExternalFileImporter.copyToOwnedTemporaryDirectory(
                failingTmpInboxFile,
                temporaryDirectory: sandbox.symlinkTmp,
                documentsDirectory: sandbox.symlinkDocuments,
                bundleIdentifier: testBundleID,
                fileManager: fm,
                copyItem: { _, _ in throw POSIXError(.ENOSPC) }
            )
        )
        XCTAssertFalse(fm.fileExists(atPath: failingTmpInboxFile.path), "拷贝失败时也必须清掉 Inbox 原件")
        let importsDir = PhoneFileTransferStorage.externalImportsDirectory(in: sandbox.realTmp)
        let leftoverImportSubdirs = (try? fm.contentsOfDirectory(at: importsDir, includingPropertiesForKeys: nil)) ?? []
        XCTAssertTrue(leftoverImportSubdirs.isEmpty, "拷贝失败时不应在 KoalaExternalImports 下残留空目录")

        // 2. Documents/Inbox 在创建导入目录阶段失败（用普通文件堵住 KoalaExternalImports）同样清掉原件
        let failingDocsInboxFile = docsInbox.appendingPathComponent("share-fail.bin")
        try Data("share-bytes".utf8).write(to: failingDocsInboxFile)
        let blockedTmp = sandbox.root.appendingPathComponent("blocked-tmp", isDirectory: true)
        try fm.createDirectory(at: blockedTmp, withIntermediateDirectories: true)
        try Data("blocker".utf8).write(
            to: PhoneFileTransferStorage.externalImportsDirectory(in: blockedTmp)
        )
        XCTAssertThrowsError(
            try ExternalFileImporter.copyToOwnedTemporaryDirectory(
                failingDocsInboxFile,
                temporaryDirectory: blockedTmp,
                documentsDirectory: sandbox.realDocuments,
                bundleIdentifier: testBundleID,
                fileManager: fm
            )
        )
        XCTAssertFalse(fm.fileExists(atPath: failingDocsInboxFile.path), "创建目标目录失败时也要清掉 Inbox 原件")

        // 3. 外部非 Inbox 文件拷贝失败时，外部原文件绝不能被删
        let externalFile = sandbox.externalProvider.appendingPathComponent("important.bin")
        try Data("external-important".utf8).write(to: externalFile)
        XCTAssertThrowsError(
            try ExternalFileImporter.copyToOwnedTemporaryDirectory(
                externalFile,
                temporaryDirectory: sandbox.realTmp,
                documentsDirectory: sandbox.realDocuments,
                bundleIdentifier: testBundleID,
                fileManager: fm,
                copyItem: { _, _ in throw POSIXError(.EIO) }
            )
        )
        XCTAssertTrue(fm.fileExists(atPath: externalFile.path), "非 Inbox 源文件在拷贝失败时也不能被删")

        // 4. 多选批量导入在第 2 个文件失败时：全部 Inbox 原件（含未遍历到的第 3 个）及第 1 个已生成副本均清理，外部文件保留
        let batch1 = tmpInbox.appendingPathComponent("batch-1.txt")
        let batch2 = tmpInbox.appendingPathComponent("batch-2.txt")
        let batch3 = tmpInbox.appendingPathComponent("batch-3.txt")
        try Data("1".utf8).write(to: batch1)
        try Data("2".utf8).write(to: batch2)
        try Data("3".utf8).write(to: batch3)

        var attemptCount = 0
        XCTAssertThrowsError(
            try ExternalFileImporter.copyAllToOwnedTemporaryDirectory(
                [batch1, batch2, batch3, externalFile],
                temporaryDirectory: sandbox.realTmp,
                documentsDirectory: sandbox.realDocuments,
                bundleIdentifier: testBundleID,
                fileManager: fm,
                copyItem: { src, dst in
                    attemptCount += 1
                    if attemptCount == 2 {
                        throw POSIXError(.ENOSPC)
                    }
                    try fm.copyItem(at: src, to: dst)
                }
            )
        )
        XCTAssertFalse(fm.fileExists(atPath: batch1.path))
        XCTAssertFalse(fm.fileExists(atPath: batch2.path))
        XCTAssertFalse(fm.fileExists(atPath: batch3.path))
        XCTAssertTrue(fm.fileExists(atPath: externalFile.path))
        let batchLeftovers = (try? fm.contentsOfDirectory(at: importsDir, includingPropertiesForKeys: nil)) ?? []
        XCTAssertTrue(batchLeftovers.isEmpty, "多选导入失败后不应残留前半批已拷贝的孤儿文件")
    }

    func testLaunchCleanupRemovesStaleInboxFilesAndPreservesPendingLaunchFiles() throws {
        let sandbox = try makeSimulatedSandbox()
        let fm = FileManager.default

        let tmpInbox = try XCTUnwrap(
            PhoneFileTransferStorage.temporaryInboxDirectory(
                in: sandbox.realTmp,
                bundleIdentifier: testBundleID
            )
        )
        let docsInbox = try XCTUnwrap(
            PhoneFileTransferStorage.documentsInboxDirectory(
                in: sandbox.realDocuments,
                fileManager: fm
            )
        )
        let symlinkDocsInbox = try XCTUnwrap(
            PhoneFileTransferStorage.documentsInboxDirectory(
                in: sandbox.symlinkDocuments,
                fileManager: fm
            )
        )
        let nestedBatchDir = tmpInbox.appendingPathComponent("batch", isDirectory: true)
        try fm.createDirectory(at: nestedBatchDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: docsInbox, withIntermediateDirectories: true)

        // 放入旧残留
        let staleTmpFile = tmpInbox.appendingPathComponent("koala-200mb-stale.bin")
        let staleNestedSibling = nestedBatchDir.appendingPathComponent("stale-sibling.bin")
        let staleDocsInboxFile = docsInbox.appendingPathComponent("old-shared.pdf")
        let staleExternalImport = PhoneFileTransferStorage.externalImportsDirectory(in: sandbox.realTmp)
            .appendingPathComponent("old-uuid/stale.mov")
        let staleUpload = PhoneFileTransferStorage.uploadsDirectory(in: sandbox.realTmp)
            .appendingPathComponent("1-old")
        let staleDownloadPart = PhoneFileTransferStorage.downloadsDirectory(in: sandbox.realTmp)
            .appendingPathComponent("2-old.koala-part")
        let legacyDocPart = sandbox.realDocuments.appendingPathComponent("unfinished.koala-part")

        for stale in [
            staleTmpFile,
            staleNestedSibling,
            staleDocsInboxFile,
            staleExternalImport,
            staleUpload,
            staleDownloadPart,
            legacyDocPart
        ] {
            try fm.createDirectory(at: stale.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("stale".utf8).write(to: stale)
        }

        // 放入本次启动待处理的文件与用户正式下载文件
        let pendingNestedTmpFile = nestedBatchDir.appendingPathComponent("pending-launch.txt")
        let pendingDocsShareReal = docsInbox.appendingPathComponent("incoming-cold-launch.pdf")
        let pendingDocsShareViaSymlink = symlinkDocsInbox.appendingPathComponent("incoming-cold-launch.pdf")
        let userSavedDocument = sandbox.realDocuments.appendingPathComponent("completed-report.pdf")
        try Data("pending-tmp".utf8).write(to: pendingNestedTmpFile)
        try Data("pending-docs".utf8).write(to: pendingDocsShareReal)
        try Data("user-doc".utf8).write(to: userSavedDocument)

        // 故意使用符号链接路径 /var/... 传入待保留 URL，而清理目录用 /private/var/...
        // 注入 15 分钟后的当前时间，模拟上一次启动遗留超过 10 分钟的旧残留。
        PhoneFileTransferStorage.cleanUpAtLaunch(
            temporaryDirectory: sandbox.realTmp,
            documentsDirectory: sandbox.realDocuments,
            bundleIdentifier: testBundleID,
            preservingInboxURLs: [pendingNestedTmpFile, pendingDocsShareViaSymlink],
            now: Date().addingTimeInterval(15 * 60),
            fileManager: fm
        )

        for stale in [
            staleTmpFile,
            staleNestedSibling,
            staleDocsInboxFile,
            staleExternalImport,
            staleUpload,
            staleDownloadPart,
            legacyDocPart
        ] {
            XCTAssertFalse(fm.fileExists(atPath: stale.path), "启动清理应删除旧残留: \(stale.lastPathComponent)")
        }

        XCTAssertTrue(fm.fileExists(atPath: pendingNestedTmpFile.path), "本次启动待处理的 Inbox 文件应保留")
        XCTAssertTrue(fm.fileExists(atPath: pendingDocsShareReal.path), "符号链接路径匹配的待处理分享文件应保留")
        XCTAssertTrue(fm.fileExists(atPath: userSavedDocument.path), "Documents 下的用户正式文件必须保留")

        // 验证 LaunchInboxCleanupCoordinator 的两阶段冷启动清理时序
        let staleAfterSecondLaunch = docsInbox.appendingPathComponent("another-stale.bin")
        let coldLaunchIncoming = docsInbox.appendingPathComponent("cold-launch-openurl.pdf")
        let inFlightIncoming = tmpInbox.appendingPathComponent("in-flight-openurl.pdf")
        let staleStaging = PhoneFileTransferStorage.uploadsDirectory(in: sandbox.realTmp)
            .appendingPathComponent("stale-staging")
        try fm.createDirectory(at: staleStaging.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("stale2".utf8).write(to: staleAfterSecondLaunch)
        try Data("cold-openurl".utf8).write(to: coldLaunchIncoming)
        try Data("in-flight".utf8).write(to: inFlightIncoming)
        try Data("staging".utf8).write(to: staleStaging)

        var scheduledAction: (@Sendable @MainActor () -> Void)?
        let coordinator = LaunchInboxCleanupCoordinator(
            temporaryDirectory: sandbox.realTmp,
            documentsDirectory: sandbox.realDocuments,
            bundleIdentifier: testBundleID,
            fileManager: fm,
            nowProvider: { Date().addingTimeInterval(15 * 60) },
            scheduleDelayed: { action in
                scheduledAction = action
            }
        )

        // 阶段 1：App.init() 执行非 Inbox 清理，不能误删冷启动待导入的 Inbox 文件
        coordinator.performInitialLaunchCleanup()
        XCTAssertFalse(fm.fileExists(atPath: staleStaging.path))
        XCTAssertTrue(fm.fileExists(atPath: coldLaunchIncoming.path), "init 阶段不能误删尚未触发 onOpenURL 的冷启动文件")
        XCTAssertTrue(fm.fileExists(atPath: staleAfterSecondLaunch.path))

        // 阶段 2：Scene 激活并排入延迟清理；在此期间 onOpenURL 完成 coldLaunchIncoming 导入，且 inFlightIncoming 正在导入
        coordinator.scheduleInboxCleanupIfNeeded()
        XCTAssertNotNil(scheduledAction)

        let ownedColdLaunch = try ExternalFileImporter.copyToOwnedTemporaryDirectory(
            coldLaunchIncoming,
            temporaryDirectory: sandbox.realTmp,
            documentsDirectory: sandbox.realDocuments,
            bundleIdentifier: testBundleID,
            fileManager: fm
        )
        XCTAssertFalse(fm.fileExists(atPath: coldLaunchIncoming.path))
        XCTAssertEqual(try Data(contentsOf: ownedColdLaunch), Data("cold-openurl".utf8))

        let inFlightToken = coordinator.beginImporting(inFlightIncoming)

        // 阶段 3：延迟 Inbox 清理触发，删除历史残留但保留仍在导入中的文件，且不会碰已拷进 KoalaExternalImports 的新文件
        scheduledAction?()
        XCTAssertFalse(fm.fileExists(atPath: staleAfterSecondLaunch.path), "延迟启动清理应删掉 Inbox 旧残留")
        XCTAssertFalse(fm.fileExists(atPath: pendingNestedTmpFile.path), "上一轮已不再标记待处理的文件在下次启动清理时应被清掉")
        XCTAssertTrue(fm.fileExists(atPath: inFlightIncoming.path), "正在导入中的 Inbox 文件不能被误删")
        XCTAssertTrue(fm.fileExists(atPath: ownedColdLaunch.path), "本次启动新导入到 KoalaExternalImports 的副本不能被清理")

        coordinator.endImporting(inFlightToken)

        // 后续再次激活 Scene 不会重复执行启动 Inbox 清理
        let laterPickerFile = tmpInbox.appendingPathComponent("picked-during-session.pdf")
        try Data("later".utf8).write(to: laterPickerFile)
        coordinator.scheduleInboxCleanupIfNeeded()
        coordinator.cleanInboxesNowIfNeeded()
        XCTAssertTrue(fm.fileExists(atPath: laterPickerFile.path), "运行期间后续激活不能再次清扫 Inbox")

        // 不存在的目录调用启动清理时不应创建任何目录
        let absentTmp = sandbox.root.appendingPathComponent("absent-tmp", isDirectory: true)
        let absentDocs = sandbox.root.appendingPathComponent("absent-docs", isDirectory: true)
        PhoneFileTransferStorage.cleanUpAtLaunch(
            temporaryDirectory: absentTmp,
            documentsDirectory: absentDocs,
            bundleIdentifier: testBundleID,
            fileManager: fm
        )
        XCTAssertFalse(fm.fileExists(atPath: absentTmp.path))
        XCTAssertFalse(fm.fileExists(atPath: absentDocs.path))
    }

    func testLaunchInboxCleanupPreservesRecentUnregisteredEntriesUntilRetentionAgeExpires() throws {
        let sandbox = try makeSimulatedSandbox()
        let fm = FileManager.default

        let tmpInbox = try XCTUnwrap(
            PhoneFileTransferStorage.temporaryInboxDirectory(
                in: sandbox.realTmp,
                bundleIdentifier: testBundleID
            )
        )
        let docsInbox = try XCTUnwrap(
            PhoneFileTransferStorage.documentsInboxDirectory(
                in: sandbox.realDocuments,
                fileManager: fm
            )
        )
        try fm.createDirectory(at: tmpInbox, withIntermediateDirectories: true)
        try fm.createDirectory(at: docsInbox, withIntermediateDirectories: true)

        // 模拟冷启动较慢：文件与目录刚被系统放进 Inbox，尚未触发 onOpenURL（未登记为正在导入）
        let recentTmpFile = tmpInbox.appendingPathComponent("slow-cold-launch.pdf")
        let recentDocsFile = docsInbox.appendingPathComponent("slow-share.png")
        let recentTmpPackageDir = tmpInbox.appendingPathComponent("RecentDeck.key", isDirectory: true)
        let recentTmpPackageInner = recentTmpPackageDir.appendingPathComponent("Index/Document.iwa")
        let recentDocsDir = docsInbox.appendingPathComponent("SharedFolder", isDirectory: true)
        let recentDocsDirInner = recentDocsDir.appendingPathComponent("note.txt")

        try Data("recent-tmp-file".utf8).write(to: recentTmpFile)
        try Data("recent-docs-file".utf8).write(to: recentDocsFile)
        try fm.createDirectory(at: recentTmpPackageInner.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("package-body".utf8).write(to: recentTmpPackageInner)
        try fm.createDirectory(at: recentDocsDir, withIntermediateDirectories: true)
        try Data("folder-note".utf8).write(to: recentDocsDirInner)

        let placedAt = Date()

        // 1. 慢冷启动：0.5 秒延迟清扫先于 onOpenURL 触发，放入不到 10 分钟的文件与目录都必须保留
        var scheduledAction: (@Sendable @MainActor () -> Void)?
        let slowLaunchCoordinator = LaunchInboxCleanupCoordinator(
            temporaryDirectory: sandbox.realTmp,
            documentsDirectory: sandbox.realDocuments,
            bundleIdentifier: testBundleID,
            fileManager: fm,
            nowProvider: { placedAt.addingTimeInterval(2) },
            scheduleDelayed: { action in
                scheduledAction = action
            }
        )
        slowLaunchCoordinator.performInitialLaunchCleanup()
        slowLaunchCoordinator.scheduleInboxCleanupIfNeeded()
        scheduledAction?()

        XCTAssertTrue(fm.fileExists(atPath: recentTmpFile.path), "刚放入 tmp Inbox 且未登记导入的文件在清扫后仍应保留")
        XCTAssertTrue(fm.fileExists(atPath: recentDocsFile.path), "刚放入 Documents/Inbox 且未登记导入的文件在清扫后仍应保留")
        XCTAssertTrue(fm.fileExists(atPath: recentTmpPackageDir.path), "刚放入 tmp Inbox 的目录条目在清扫后仍应保留")
        XCTAssertTrue(fm.fileExists(atPath: recentTmpPackageInner.path), "保留的近期目录内部文件不应被破坏")
        XCTAssertTrue(fm.fileExists(atPath: recentDocsDir.path), "刚放入 Documents/Inbox 的目录条目在清扫后仍应保留")
        XCTAssertTrue(fm.fileExists(atPath: recentDocsDirInner.path))

        // 接近 10 分钟边界（例如 9 分 50 秒）时仍不到 10 分钟，继续保留
        PhoneFileTransferStorage.cleanUpInboxes(
            temporaryDirectory: sandbox.realTmp,
            documentsDirectory: sandbox.realDocuments,
            bundleIdentifier: testBundleID,
            now: placedAt.addingTimeInterval(9 * 60 + 50),
            minimumRetentionAge: 10 * 60,
            fileManager: fm
        )
        XCTAssertTrue(fm.fileExists(atPath: recentTmpFile.path))
        XCTAssertTrue(fm.fileExists(atPath: recentDocsFile.path))
        XCTAssertTrue(fm.fileExists(atPath: recentTmpPackageDir.path))
        XCTAssertTrue(fm.fileExists(atPath: recentDocsDir.path))

        // 2. 验证该时间保护仅作用于启动清扫：刚放入 Inbox 的文件在完成导入后仍会立即删除原件
        let immediateImportFile = docsInbox.appendingPathComponent("late-arrived-openurl.pdf")
        try Data("late-openurl-payload".utf8).write(to: immediateImportFile)
        let ownedCopy = try ExternalFileImporter.copyToOwnedTemporaryDirectory(
            immediateImportFile,
            temporaryDirectory: sandbox.realTmp,
            documentsDirectory: sandbox.realDocuments,
            bundleIdentifier: testBundleID,
            fileManager: fm
        )
        XCTAssertFalse(fm.fileExists(atPath: immediateImportFile.path), "导入完成后应无视 10 分钟保护立即删掉 Inbox 原件")
        XCTAssertEqual(try Data(contentsOf: ownedCopy), Data("late-openurl-payload".utf8))

        // 3. 把注入的当前时间调到 10 分钟以后，同一批文件与目录条目全部被清掉
        PhoneFileTransferStorage.cleanUpInboxes(
            temporaryDirectory: sandbox.realTmp,
            documentsDirectory: sandbox.realDocuments,
            bundleIdentifier: testBundleID,
            now: placedAt.addingTimeInterval(10 * 60 + 1),
            minimumRetentionAge: 10 * 60,
            fileManager: fm
        )
        XCTAssertFalse(fm.fileExists(atPath: recentTmpFile.path), "超过 10 分钟后文件应被清扫删除")
        XCTAssertFalse(fm.fileExists(atPath: recentDocsFile.path), "超过 10 分钟后分享文件应被清扫删除")
        XCTAssertFalse(fm.fileExists(atPath: recentTmpPackageDir.path), "超过 10 分钟后目录条目应被清扫删除")
        XCTAssertFalse(fm.fileExists(atPath: recentDocsDir.path), "超过 10 分钟后分享目录条目应被清扫删除")
        XCTAssertTrue(fm.fileExists(atPath: tmpInbox.path), "Inbox 根目录本身仍保留")
        XCTAssertTrue(fm.fileExists(atPath: docsInbox.path), "Documents/Inbox 根目录本身仍保留")

        // 4. 验证自定义注入的最短保留时长（例如 45 秒）对文件与目录同样生效
        let customShortFile = tmpInbox.appendingPathComponent("custom-retention.bin")
        let customShortDir = tmpInbox.appendingPathComponent("CustomDir", isDirectory: true)
        try Data("short".utf8).write(to: customShortFile)
        try fm.createDirectory(at: customShortDir, withIntermediateDirectories: true)
        let customPlacedAt = Date()

        PhoneFileTransferStorage.cleanUpInboxes(
            temporaryDirectory: sandbox.realTmp,
            documentsDirectory: sandbox.realDocuments,
            bundleIdentifier: testBundleID,
            now: customPlacedAt.addingTimeInterval(30),
            minimumRetentionAge: 45,
            fileManager: fm
        )
        XCTAssertTrue(fm.fileExists(atPath: customShortFile.path))
        XCTAssertTrue(fm.fileExists(atPath: customShortDir.path))

        PhoneFileTransferStorage.cleanUpInboxes(
            temporaryDirectory: sandbox.realTmp,
            documentsDirectory: sandbox.realDocuments,
            bundleIdentifier: testBundleID,
            now: customPlacedAt.addingTimeInterval(46),
            minimumRetentionAge: 45,
            fileManager: fm
        )
        XCTAssertFalse(fm.fileExists(atPath: customShortFile.path))
        XCTAssertFalse(fm.fileExists(atPath: customShortDir.path))
    }

    func testLaunchInboxCleanupUsesAddedDateWithCreationFallbackAndKeepsEntriesWithUnknownDates() throws {
        let sandbox = try makeSimulatedSandbox()
        let fm = FileManager.default

        let tmpInbox = try XCTUnwrap(
            PhoneFileTransferStorage.temporaryInboxDirectory(
                in: sandbox.realTmp,
                bundleIdentifier: testBundleID
            )
        )
        try fm.createDirectory(at: tmpInbox, withIntermediateDirectories: true)

        let baseNow = Date(timeIntervalSince1970: 1_800_000_000)

        // 1) 创建时间很早（3 天前拍的照片），但 2 分钟前才放入 Inbox：优先按 addedToDirectoryDateKey 判定为新文件保留
        let oldCreatedRecentlyAddedFile = tmpInbox.appendingPathComponent("photo-taken-3days-ago.jpg")
        // 2) addedToDirectoryDateKey 缺失，退回 creationDateKey（3 分钟前）：保留
        let fallbackCreationRecentFile = tmpInbox.appendingPathComponent("fallback-creation-recent.pdf")
        let fallbackCreationRecentDir = tmpInbox.appendingPathComponent("FallbackRecentDir", isDirectory: true)
        // 3) addedToDirectoryDateKey 缺失，退回 creationDateKey（15 分钟前）：删除
        let fallbackCreationOldFile = tmpInbox.appendingPathComponent("fallback-creation-old.pdf")
        // 4) 两个时间都取不到：放入时间未知，可能是还没导入的分享，文件与目录都保留
        let missingDatesFile = tmpInbox.appendingPathComponent("missing-dates.bin")
        let missingDatesDir = tmpInbox.appendingPathComponent("MissingDatesDir", isDirectory: true)
        let missingDatesDirChild = missingDatesDir.appendingPathComponent("inside.bin")
        // 5) 旧子目录（2 小时前创建）内同时有旧文件和 1 分钟前刚放入的新文件：删旧留新，目录暂留
        let oldParentDir = tmpInbox.appendingPathComponent("OldSubfolder", isDirectory: true)
        let oldChildInOldParent = oldParentDir.appendingPathComponent("old-child.txt")
        let recentChildInOldParent = oldParentDir.appendingPathComponent("recent-child.txt")

        try Data("1".utf8).write(to: oldCreatedRecentlyAddedFile)
        try Data("2".utf8).write(to: fallbackCreationRecentFile)
        try fm.createDirectory(at: fallbackCreationRecentDir, withIntermediateDirectories: true)
        try Data("3".utf8).write(to: fallbackCreationOldFile)
        try Data("4".utf8).write(to: missingDatesFile)
        try fm.createDirectory(at: missingDatesDir, withIntermediateDirectories: true)
        try Data("4c".utf8).write(to: missingDatesDirChild)
        try fm.createDirectory(at: oldParentDir, withIntermediateDirectories: true)
        try Data("5o".utf8).write(to: oldChildInOldParent)
        try Data("5r".utf8).write(to: recentChildInOldParent)

        func canonical(_ url: URL) -> String {
            PhoneFileTransferStorage.canonicalFilePath(for: url, fileManager: fm)
        }

        let syntheticDates: [String: (addedToDirectoryDate: Date?, creationDate: Date?)] = [
            canonical(oldCreatedRecentlyAddedFile): (
                addedToDirectoryDate: baseNow.addingTimeInterval(-2 * 60),
                creationDate: baseNow.addingTimeInterval(-3 * 24 * 3600)
            ),
            canonical(fallbackCreationRecentFile): (
                addedToDirectoryDate: nil,
                creationDate: baseNow.addingTimeInterval(-3 * 60)
            ),
            canonical(fallbackCreationRecentDir): (
                addedToDirectoryDate: nil,
                creationDate: baseNow.addingTimeInterval(-4 * 60)
            ),
            canonical(fallbackCreationOldFile): (
                addedToDirectoryDate: nil,
                creationDate: baseNow.addingTimeInterval(-15 * 60)
            ),
            canonical(missingDatesFile): (addedToDirectoryDate: nil, creationDate: nil),
            canonical(missingDatesDir): (addedToDirectoryDate: nil, creationDate: nil),
            canonical(missingDatesDirChild): (addedToDirectoryDate: nil, creationDate: nil),
            canonical(oldParentDir): (
                addedToDirectoryDate: baseNow.addingTimeInterval(-2 * 3600),
                creationDate: baseNow.addingTimeInterval(-2 * 3600)
            ),
            canonical(oldChildInOldParent): (
                addedToDirectoryDate: baseNow.addingTimeInterval(-2 * 3600),
                creationDate: baseNow.addingTimeInterval(-2 * 3600)
            ),
            canonical(recentChildInOldParent): (
                addedToDirectoryDate: baseNow.addingTimeInterval(-60),
                creationDate: baseNow.addingTimeInterval(-60)
            )
        ]

        PhoneFileTransferStorage.cleanUpInboxes(
            temporaryDirectory: sandbox.realTmp,
            documentsDirectory: sandbox.realDocuments,
            bundleIdentifier: testBundleID,
            now: baseNow,
            minimumRetentionAge: 10 * 60,
            entryResourceDates: { url in
                syntheticDates[canonical(url)] ?? (nil, nil)
            },
            fileManager: fm
        )

        XCTAssertTrue(fm.fileExists(atPath: oldCreatedRecentlyAddedFile.path), "应优先采用 addedToDirectoryDateKey 而非较早的 creationDateKey")
        XCTAssertTrue(fm.fileExists(atPath: fallbackCreationRecentFile.path), "addedToDirectoryDateKey 缺失时应退回使用 creationDateKey 保留近期文件")
        XCTAssertTrue(fm.fileExists(atPath: fallbackCreationRecentDir.path), "addedToDirectoryDateKey 缺失时目录条目也应退回使用 creationDateKey 保留")
        XCTAssertFalse(fm.fileExists(atPath: fallbackCreationOldFile.path), "退回 creationDateKey 后已满 10 分钟的文件应被清理")
        XCTAssertTrue(fm.fileExists(atPath: missingDatesFile.path), "两个时间都取不到的文件放入时间未知，不能当旧文件删除")
        XCTAssertTrue(fm.fileExists(atPath: missingDatesDir.path), "两个时间都取不到的目录放入时间未知，不能当旧目录删除")
        XCTAssertTrue(fm.fileExists(atPath: missingDatesDirChild.path), "放入时间未知的目录要整体保留，里面的文件也不能删")
        XCTAssertFalse(fm.fileExists(atPath: oldChildInOldParent.path), "旧子目录中的旧文件应被清理")
        XCTAssertTrue(fm.fileExists(atPath: recentChildInOldParent.path), "旧子目录中刚放入的新文件应保留")
        XCTAssertTrue(fm.fileExists(atPath: oldParentDir.path))

        // 时间推进 11 分钟后再次清扫，此前因放入时间较近而保留的条目也超过 10 分钟并被清空；
        // 放入时间仍然读不到的条目继续保留。
        PhoneFileTransferStorage.cleanUpInboxes(
            temporaryDirectory: sandbox.realTmp,
            documentsDirectory: sandbox.realDocuments,
            bundleIdentifier: testBundleID,
            now: baseNow.addingTimeInterval(11 * 60),
            minimumRetentionAge: 10 * 60,
            entryResourceDates: { url in
                syntheticDates[canonical(url)] ?? (nil, nil)
            },
            fileManager: fm
        )

        XCTAssertFalse(fm.fileExists(atPath: oldCreatedRecentlyAddedFile.path))
        XCTAssertFalse(fm.fileExists(atPath: fallbackCreationRecentFile.path))
        XCTAssertFalse(fm.fileExists(atPath: fallbackCreationRecentDir.path))
        XCTAssertFalse(fm.fileExists(atPath: recentChildInOldParent.path))
        XCTAssertFalse(fm.fileExists(atPath: oldParentDir.path))
        XCTAssertTrue(fm.fileExists(atPath: missingDatesFile.path))
        XCTAssertTrue(fm.fileExists(atPath: missingDatesDirChild.path))
    }

    func testLaunchInboxCleanupKeepsDirectoriesItCannotListOrIdentify() throws {
        let sandbox = try makeSimulatedSandbox()
        let fm = FileManager.default

        let tmpInbox = try XCTUnwrap(
            PhoneFileTransferStorage.temporaryInboxDirectory(
                in: sandbox.realTmp,
                bundleIdentifier: testBundleID
            )
        )
        try fm.createDirectory(at: tmpInbox, withIntermediateDirectories: true)

        // 1) 2 小时前放入的子目录，里面有 1 分钟前刚放入的文件，但这次列不出子目录的内容
        let unlistableDir = tmpInbox.appendingPathComponent("UnlistableFolder", isDirectory: true)
        let unlistableChild = unlistableDir.appendingPathComponent("recent-share.pdf")
        // 2) 2 小时前放入的子目录，里面有刚放入的文件，但读不到它是文件还是目录
        let unidentifiableDir = tmpInbox.appendingPathComponent("UnidentifiableFolder", isDirectory: true)
        let unidentifiableChild = unidentifiableDir.appendingPathComponent("recent-photo.heic")
        // 3) 对照：日期和类型都读得到的旧文件照常删除
        let oldReadableFile = tmpInbox.appendingPathComponent("old-readable.bin")
        // 4) 旧的符号链接指向 Inbox 外的目录：只删链接本身，不进入链接，也不碰它指向的内容
        let outsideDir = sandbox.root.appendingPathComponent("OutsideInbox", isDirectory: true)
        let outsideFile = outsideDir.appendingPathComponent("keep.txt")
        let oldLink = tmpInbox.appendingPathComponent("old-link")

        try fm.createDirectory(at: unlistableDir, withIntermediateDirectories: true)
        try Data("unlistable".utf8).write(to: unlistableChild)
        try fm.createDirectory(at: unidentifiableDir, withIntermediateDirectories: true)
        try Data("unidentifiable".utf8).write(to: unidentifiableChild)
        try Data("old".utf8).write(to: oldReadableFile)
        try fm.createDirectory(at: outsideDir, withIntermediateDirectories: true)
        try Data("outside".utf8).write(to: outsideFile)
        try fm.createSymbolicLink(at: oldLink, withDestinationURL: outsideDir)

        func canonical(_ url: URL) -> String {
            PhoneFileTransferStorage.canonicalFilePath(for: url, fileManager: fm)
        }

        let baseNow = Date(timeIntervalSince1970: 1_800_000_000)
        let recentPaths: Set<String> = [canonical(unlistableChild), canonical(unidentifiableChild)]
        let failingFileManager = InboxReadFailingFileManager(
            unlistableDirectories: [unlistableDir],
            unidentifiableEntries: [unidentifiableDir]
        )

        PhoneFileTransferStorage.cleanUpInboxes(
            temporaryDirectory: sandbox.realTmp,
            documentsDirectory: sandbox.realDocuments,
            bundleIdentifier: testBundleID,
            now: baseNow,
            minimumRetentionAge: 10 * 60,
            entryResourceDates: { url in
                let added = recentPaths.contains(canonical(url))
                    ? baseNow.addingTimeInterval(-60)
                    : baseNow.addingTimeInterval(-2 * 3600)
                return (addedToDirectoryDate: added, creationDate: added)
            },
            fileManager: failingFileManager
        )

        XCTAssertTrue(fm.fileExists(atPath: unlistableDir.path), "列不出内容的目录不能当空目录删除")
        XCTAssertTrue(fm.fileExists(atPath: unlistableChild.path), "列不出内容的目录里刚放入的文件必须保留")
        XCTAssertTrue(fm.fileExists(atPath: unidentifiableDir.path), "读不到类型的条目不能当普通文件删除")
        XCTAssertTrue(fm.fileExists(atPath: unidentifiableChild.path), "读不到类型的目录里刚放入的文件必须保留")
        XCTAssertFalse(fm.fileExists(atPath: oldReadableFile.path), "日期和类型都读得到的旧文件应照常清理")
        XCTAssertNil(try? fm.destinationOfSymbolicLink(atPath: oldLink.path), "旧的符号链接本身应被清理")
        XCTAssertTrue(fm.fileExists(atPath: outsideFile.path), "清理不能经符号链接删除 Inbox 外的文件")
        XCTAssertTrue(fm.fileExists(atPath: tmpInbox.path), "Inbox 根目录本身仍保留")
    }

    private func makeSimulatedSandbox() throws -> SimulatedSandbox {
        let fm = FileManager.default
        let cachesBase = try fm.url(
            for: .cachesDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true
        )
        let root = cachesBase.appendingPathComponent(
            "KoalaImportCleanupTests-\(UUID().uuidString)",
            isDirectory: true
        )
        let realVar = root.appendingPathComponent("private/var", isDirectory: true)
        let symlinkVar = root.appendingPathComponent("var")
        let containerSubpath = "mobile/Containers/Data/Application/SimulatedApp"
        let privateVarContainer = realVar.appendingPathComponent(containerSubpath, isDirectory: true)
        let symlinkVarContainer = symlinkVar.appendingPathComponent(containerSubpath, isDirectory: true)

        try fm.createDirectory(at: privateVarContainer, withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: symlinkVar, withDestinationURL: realVar)

        addTeardownBlock {
            try? fm.removeItem(at: root)
        }
        return SimulatedSandbox(
            root: root,
            privateVarContainer: privateVarContainer,
            symlinkVarContainer: symlinkVarContainer
        )
    }

    private func drain(_ controller: PhoneFileTransferController) async {
        await Task.detached(priority: .utility) {
            controller.flushForTesting()
        }.value
        try? await Task.sleep(nanoseconds: 20_000_000)
        await Task.detached(priority: .utility) {
            controller.flushForTesting()
        }.value
        try? await Task.sleep(nanoseconds: 20_000_000)
    }
}
