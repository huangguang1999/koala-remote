import XCTest
import CryptoKit
import Darwin
@testable import KoalaMacKit
@testable import KoalaShared

final class MacFileTransferControllerTests: XCTestCase {
    func testReceiveSuccessUsesConflictNameAndMismatchCancelDisconnectDeleteParts() throws {
        let root = try temporaryDirectory()
        let inbox = root.appendingPathComponent("收件箱")
        try FileManager.default.createDirectory(at: inbox, withIntermediateDirectories: true)
        try Data("old".utf8).write(to: inbox.appendingPathComponent("report.txt"))
        let fixture = makeController(root: root)
        let content = Data("new-content".utf8)

        fixture.controller.handle(.fileTransferStart(.init(transferID: 1, name: "../report.txt", size: UInt64(content.count))), for: fixture.session)
        fixture.controller.handle(.fileTransferData(.init(transferID: 1, offset: 0, data: content)), for: fixture.session)
        fixture.controller.handle(.fileTransferEnd(.init(transferID: 1, sha256: Data(SHA256.hash(data: content)))), for: fixture.session)
        fixture.controller.flushForTesting()
        XCTAssertEqual(fixture.results.last?.finalFileName, "report (2).txt")
        XCTAssertEqual(try Data(contentsOf: inbox.appendingPathComponent("report (2).txt")), content)
        XCTAssertTrue(partFiles(root: root).isEmpty)

        fixture.controller.handle(.fileTransferStart(.init(transferID: 2, name: "bad.txt", size: UInt64(content.count))), for: fixture.session)
        fixture.controller.handle(.fileTransferData(.init(transferID: 2, offset: 0, data: content)), for: fixture.session)
        fixture.controller.handle(.fileTransferEnd(.init(transferID: 2, sha256: Data(repeating: 0, count: 32))), for: fixture.session)
        fixture.controller.flushForTesting()
        XCTAssertEqual(fixture.results.last?.failureReason, "校验不一致已删除")
        XCTAssertTrue(partFiles(root: root).isEmpty)

        fixture.controller.handle(.fileTransferStart(.init(transferID: 3, name: "cancel.txt", size: 8)), for: fixture.session)
        fixture.controller.handle(.fileTransferData(.init(transferID: 3, offset: 0, data: Data([1, 2]))), for: fixture.session)
        fixture.controller.handle(.fileTransferCancel(.init(transferID: 3)), for: fixture.session)
        fixture.controller.flushForTesting()
        fixture.controller.handle(.fileTransferData(.init(transferID: 3, offset: 2, data: Data([3, 4]))), for: fixture.session)
        fixture.controller.handle(.fileTransferEnd(.init(transferID: 3, sha256: Data(repeating: 1, count: 32))), for: fixture.session)
        fixture.controller.flushForTesting()
        XCTAssertFalse(FileManager.default.fileExists(atPath: inbox.appendingPathComponent("cancel.txt").path))
        XCTAssertTrue(partFiles(root: root).isEmpty)

        fixture.controller.handle(.fileTransferStart(.init(transferID: 4, name: "disconnect.txt", size: 8)), for: fixture.session)
        fixture.controller.handle(.fileTransferData(.init(transferID: 4, offset: 0, data: Data([1]))), for: fixture.session)
        fixture.controller.removeSession(fixture.session)
        fixture.controller.flushForTesting()
        XCTAssertTrue(partFiles(root: root).isEmpty)
    }

    func testInsufficientSpaceIsRejectedBeforeWriting() throws {
        let root = try temporaryDirectory()
        let fixture = makeController(root: root, availableSpace: 0)
        fixture.controller.handle(.fileTransferStart(.init(transferID: 1, name: "x", size: 10)), for: fixture.session)
        fixture.controller.flushForTesting()
        XCTAssertEqual(fixture.results.last?.failureReason, "Mac 磁盘空间不足")
        XCTAssertTrue(partFiles(root: root).isEmpty)
        XCTAssertFalse(fixture.messages.contains { $0.messageType == .fileTransferData })

        let oversized = MacFileTransferController(rootDirectory: root, diskSpaceProvider: { _ in 100_000_000_000 })
        var failure: FileTransferResultPayload?
        oversized.onMessage = { _, message, _ in
            if case .fileTransferResult(let result) = message { failure = result }
        }
        oversized.handle(.fileTransferStart(.init(
            transferID: 2,
            name: "too-large",
            size: ProtocolConstants.maximumFileTransferByteCount + 1
        )), for: fixture.session)
        oversized.flushForTesting()
        XCTAssertEqual(failure?.failureReason, "文件超过 2 GB")
    }

    func testListFiltersAndDownloadRejectsSymlinkChangesAndOutsideNames() throws {
        let root = try temporaryDirectory()
        let outbox = root.appendingPathComponent("发到手机")
        try FileManager.default.createDirectory(at: outbox, withIntermediateDirectories: true)
        let regular = outbox.appendingPathComponent("regular.txt")
        try Data("abc".utf8).write(to: regular)
        try Data("hidden".utf8).write(to: outbox.appendingPathComponent(".hidden"))
        try Data("part".utf8).write(to: outbox.appendingPathComponent("pending.koala-part"))
        try FileManager.default.createDirectory(at: outbox.appendingPathComponent("directory"), withIntermediateDirectories: false)
        let outside = root.appendingPathComponent("outside.txt")
        try Data("outside".utf8).write(to: outside)
        try FileManager.default.createSymbolicLink(at: outbox.appendingPathComponent("link.txt"), withDestinationURL: outside)
        let fixture = makeController(root: root)
        fixture.controller.handle(.fileTransferListRequest(.init(requestID: 1)), for: fixture.session)
        fixture.controller.flushForTesting()
        guard case .fileTransferListResult(let list)? = fixture.messages.first(where: { $0.messageType == .fileTransferListResult }) else {
            return XCTFail("缺少目录结果")
        }
        XCTAssertEqual(list.entries.map(\.name), ["regular.txt"])
        let entry = try XCTUnwrap(list.entries.first)

        try FileManager.default.removeItem(at: regular)
        try FileManager.default.createSymbolicLink(at: regular, withDestinationURL: outside)
        fixture.controller.handle(.fileTransferDownloadRequest(.init(
            transferID: 2,
            name: entry.name,
            expectedSize: entry.size,
            expectedModificationTimestampNanoseconds: entry.modificationTimestampNanoseconds
        )), for: fixture.session)
        fixture.controller.flushForTesting()
        XCTAssertEqual(fixture.results.last?.failureReason, "文件已变化，请刷新")

        try FileManager.default.removeItem(at: regular)
        try Data("abcd".utf8).write(to: regular)
        fixture.controller.handle(.fileTransferDownloadRequest(.init(
            transferID: 4,
            name: entry.name,
            expectedSize: entry.size,
            expectedModificationTimestampNanoseconds: entry.modificationTimestampNanoseconds
        )), for: fixture.session)
        fixture.controller.flushForTesting()
        XCTAssertEqual(fixture.results.last?.failureReason, "文件已变化，请刷新", "大小变化必须拒绝")

        try Data("abc".utf8).write(to: regular)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 123)], ofItemAtPath: regular.path)
        fixture.controller.handle(.fileTransferDownloadRequest(.init(
            transferID: 5,
            name: entry.name,
            expectedSize: entry.size,
            expectedModificationTimestampNanoseconds: entry.modificationTimestampNanoseconds
        )), for: fixture.session)
        fixture.controller.flushForTesting()
        XCTAssertEqual(fixture.results.last?.failureReason, "文件已变化，请刷新", "修改时间变化必须拒绝")

        fixture.controller.handle(.fileTransferDownloadRequest(.init(
            transferID: 3,
            name: "../outside.txt",
            expectedSize: entry.size,
            expectedModificationTimestampNanoseconds: entry.modificationTimestampNanoseconds
        )), for: fixture.session)
        fixture.controller.flushForTesting()
        XCTAssertEqual(fixture.results.last?.failureReason, "文件名或路径无效")
    }

    func testBothDirectionsFiveMegabytesAndEmptyFilesHaveMatchingSHA256() throws {
        for size in [5 * 1024 * 1024, 0] {
            let root = try temporaryDirectory()
            let fixture = makeController(root: root)
            let uploadID = UInt64(size + 1)
            let content = size == 0 ? Data() : try PairingCrypto.generateRandomBytes(count: size)
            fixture.controller.handle(.fileTransferStart(.init(transferID: uploadID, name: "upload.bin", size: UInt64(size))), for: fixture.session)
            for offset in stride(from: 0, to: size, by: 64 * 1024) {
                let length = min(64 * 1024, size - offset)
                fixture.controller.handle(.fileTransferData(.init(
                    transferID: uploadID,
                    offset: UInt64(offset),
                    data: content.subdata(in: offset..<(offset + length))
                )), for: fixture.session)
            }
            fixture.controller.handle(.fileTransferEnd(.init(transferID: uploadID, sha256: Data(SHA256.hash(data: content)))), for: fixture.session)
            fixture.controller.flushForTesting()
            XCTAssertEqual(fixture.results.last?.sha256, Data(SHA256.hash(data: content)))
            let received = try Data(contentsOf: root.appendingPathComponent("收件箱/upload.bin"))
            XCTAssertEqual(Data(SHA256.hash(data: received)), Data(SHA256.hash(data: content)))

            let outbox = root.appendingPathComponent("发到手机")
            try FileManager.default.createDirectory(at: outbox, withIntermediateDirectories: true)
            try content.write(to: outbox.appendingPathComponent("download.bin"))
            var downloaded = Data()
            fixture.controller.onMessage = { _, message, _ in
                switch message {
                case .fileTransferData(let data):
                    downloaded.append(data.data)
                    fixture.controller.handle(.fileTransferAcknowledgment(.init(
                        transferID: data.transferID,
                        receivedByteCount: data.offset + UInt64(data.data.count)
                    )), for: fixture.session)
                case .fileTransferEnd(let end):
                    XCTAssertEqual(Data(SHA256.hash(data: downloaded)), end.sha256)
                    fixture.controller.handle(.fileTransferResult(.init(
                        transferID: end.transferID,
                        sha256: Data(SHA256.hash(data: downloaded)),
                        finalFileName: "download.bin"
                    )), for: fixture.session)
                default:
                    break
                }
            }
            fixture.controller.handle(.fileTransferListRequest(.init(requestID: 9)), for: fixture.session)
            fixture.controller.flushForTesting()
            fixture.controller.handle(.fileTransferDownloadRequest(.init(
                transferID: uploadID + 1,
                name: "download.bin",
                expectedSize: UInt64(size),
                expectedModificationTimestampNanoseconds: modificationTime(of: outbox.appendingPathComponent("download.bin"))
            )), for: fixture.session)
            for _ in 0..<100 { fixture.controller.flushForTesting() }
            XCTAssertEqual(downloaded, content)
        }
    }

    func testRemoveSessionAndStopAllLogBothActiveTransferDirectionsWithoutNames() throws {
        for useStopAll in [false, true] {
            let root = try temporaryDirectory()
            let outbox = root.appendingPathComponent("发到手机")
            try FileManager.default.createDirectory(at: outbox, withIntermediateDirectories: true)
            let outgoingFile = outbox.appendingPathComponent("private-download.bin")
            try Data("abc".utf8).write(to: outgoingFile)
            let controller = MacFileTransferController(rootDirectory: root)
            let session = UUID()
            var logs: [String] = []
            controller.onLog = { logs.append($0) }
            controller.onMessage = { _, _, _ in }

            controller.handle(.fileTransferStart(.init(
                transferID: 1,
                name: "private-upload.bin",
                size: 8
            )), for: session)
            controller.handle(.fileTransferData(.init(
                transferID: 1,
                offset: 0,
                data: Data([1, 2])
            )), for: session)
            controller.handle(.fileTransferListRequest(.init(requestID: 1)), for: session)
            controller.handle(.fileTransferDownloadRequest(.init(
                transferID: 2,
                name: outgoingFile.lastPathComponent,
                expectedSize: 3,
                expectedModificationTimestampNanoseconds: modificationTime(of: outgoingFile)
            )), for: session)
            controller.flushForTesting()
            logs.removeAll()

            if useStopAll {
                controller.stopAll()
            } else {
                controller.removeSession(session)
            }
            controller.flushForTesting()

            XCTAssertEqual(logs.count, 2)
            XCTAssertTrue(logs.contains {
                $0.hasPrefix("[File] id=1 direction=接收 bytes=2 ") &&
                    $0.contains(" result=会话结束，传输中断 elapsedMs=")
            })
            XCTAssertTrue(logs.contains {
                $0.hasPrefix("[File] id=2 direction=发送 bytes=3 ") &&
                    $0.contains(" result=会话结束，传输中断 elapsedMs=")
            })
            XCTAssertFalse(logs.joined().contains("private-upload"))
            XCTAssertFalse(logs.joined().contains("private-download"))
            XCTAssertTrue(partFiles(root: root).isEmpty)
        }
    }

    func testStartupRemovesOnlyExistingRegularIncomingPartFiles() throws {
        let root = try temporaryDirectory()
        let inbox = root.appendingPathComponent("收件箱")
        try FileManager.default.createDirectory(at: inbox, withIntermediateDirectories: true)
        let stale = inbox.appendingPathComponent("old.txt.koala-part")
        let regular = inbox.appendingPathComponent("keep.txt")
        let directory = inbox.appendingPathComponent("directory.koala-part")
        try Data("stale".utf8).write(to: stale)
        try Data("keep".utf8).write(to: regular)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)

        let enabled = MacFileTransferController(rootDirectory: root)
        enabled.flushForTesting()
        XCTAssertFalse(FileManager.default.fileExists(atPath: stale.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: regular.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: directory.path))

        let disabledStale = inbox.appendingPathComponent("disabled.koala-part")
        try Data("disabled".utf8).write(to: disabledStale)
        let disabled = MacFileTransferController(rootDirectory: root, isEnabled: false)
        disabled.flushForTesting()
        XCTAssertTrue(FileManager.default.fileExists(atPath: disabledStale.path))

        let absentRoot = root.appendingPathComponent("must-not-be-created")
        let absent = MacFileTransferController(rootDirectory: absentRoot)
        absent.flushForTesting()
        XCTAssertFalse(FileManager.default.fileExists(atPath: absentRoot.path))
    }

    func testAsynchronousSendFailureRacingRemoveSessionDoesNotRecreateSession() throws {
        for _ in 0..<50 {
            let active = try makeActiveOutgoingTransferWithAsynchronousSender()
            let group = DispatchGroup()
            DispatchQueue.global().async(group: group) {
                active.controller.removeSession(active.session)
            }
            DispatchQueue.global().async(group: group) {
                active.sender.failAllPendingSends()
            }
            XCTAssertEqual(group.wait(timeout: .now() + 2), .success)
            active.controller.flushForTesting()
            XCTAssertFalse(controllerContainsSession(active.controller, contains: active.session))
        }

        // Make the late-error ordering deterministic: removal has finished before the transport reports failure.
        let active = try makeActiveOutgoingTransferWithAsynchronousSender()
        active.controller.removeSession(active.session)
        active.controller.flushForTesting()
        XCTAssertFalse(controllerContainsSession(active.controller, contains: active.session))
        let resultCountBeforeFailure = active.sender.resultCount
        active.sender.failAllPendingSends()
        active.controller.flushForTesting()
        XCTAssertFalse(controllerContainsSession(active.controller, contains: active.session))
        XCTAssertEqual(active.sender.resultCount, resultCountBeforeFailure, "已移除会话的迟到错误不能再发结果或重建状态")
    }

    private func makeActiveOutgoingTransferWithAsynchronousSender() throws -> (
        controller: MacFileTransferController,
        session: UUID,
        sender: AsynchronousFileSender
    ) {
        let root = try temporaryDirectory()
        let outbox = root.appendingPathComponent("发到手机")
        try FileManager.default.createDirectory(at: outbox, withIntermediateDirectories: true)
        let file = outbox.appendingPathComponent("active.bin")
        try Data("active-download".utf8).write(to: file)
        let controller = MacFileTransferController(rootDirectory: root)
        let session = UUID()
        let sender = AsynchronousFileSender()
        controller.onMessage = { _, message, completion in
            sender.receive(message, completion: completion)
        }
        controller.handle(.fileTransferListRequest(.init(requestID: 1)), for: session)
        controller.handle(.fileTransferDownloadRequest(.init(
            transferID: 1,
            name: file.lastPathComponent,
            expectedSize: 15,
            expectedModificationTimestampNanoseconds: modificationTime(of: file)
        )), for: session)
        controller.flushForTesting()
        XCTAssertTrue(controllerContainsSession(controller, contains: session))
        XCTAssertGreaterThan(sender.pendingSendCount, 0)
        return (controller, session, sender)
    }

    private func controllerContainsSession(_ controller: MacFileTransferController, contains session: UUID) -> Bool {
        guard let states = Mirror(reflecting: controller).children.first(where: { $0.label == "states" })?.value else {
            XCTFail("找不到文件控制器会话表")
            return false
        }
        for entry in Mirror(reflecting: states).children {
            let pair = Mirror(reflecting: entry.value)
            if let key = pair.children.first(where: { $0.label == "key" })?.value as? UUID, key == session {
                return true
            }
        }
        return false
    }

    func testServeFileOptionsParseWithoutStartingServe() throws {
        let result = try MacServerOptions.parseServeArguments(["--files-dir", "/tmp/example-koala", "--no-files"])
        guard case .options(let options) = result else { return XCTFail("应解析为 serve 选项") }
        XCTAssertEqual(options.filesDirectoryPath, "/tmp/example-koala")
        XCTAssertFalse(options.enableFiles)
        XCTAssertTrue(MacServerOptions().enableFiles)
        XCTAssertNil(MacServerOptions().filesDirectoryPath)
    }

    func testMacServerProtocolFiveNeverReceivesOrSendsFileMessages() async throws {
        for version: UInt16 in [5, 6] {
            let root = try temporaryDirectory()
            let files = MacFileTransferController(rootDirectory: root)
            let server = MacStreamServer(
                options: MacServerOptions(enableTestWindow: true),
                systemLifecycleMonitor: FakeFileLifecycleMonitor(),
                terminationSignalSource: FakeFileTerminationSignals(),
                screenCaptureAccessProvider: { true },
                processTerminationHandler: {},
                fileTransferController: files
            )
            server.displayStreamRebuildHookForTesting = { _, _, _ in }
            let channel = MacFileServerTestChannel()
            let secret = Data(repeating: 0x32, count: 32)
            server.attachTestChannel(channel, masterSecret: secret)
            channel.onMessage?(.hello(HelloPayload(
                protocolVersion: version,
                deviceModel: "iPhone-File-Test",
                screenWidthPoints: 440,
                screenHeightPoints: 956,
                screenScale: 3,
                safeAreaInsets: SafeAreaInsetsPayload(top: 0, bottom: 0)
            )))
            guard case .authenticationChallenge(let challenge)? = channel.sentMessages.first(where: {
                $0.messageType == .authenticationChallenge
            }) else { return XCTFail("预期认证挑战") }
            let nonce = try PairingCrypto.generateRandomBytes(count: 32)
            let response = try PairingCrypto.makeClientAuthenticationResponse(
                masterSecret: secret,
                protocolVersion: version,
                serverNonce: challenge.serverNonce,
                clientNonce: nonce
            )
            channel.onMessage?(response)
            channel.onMessage?(.fileTransferListRequest(.init(requestID: 1)))
            files.flushForTesting()
            let fileMessages = channel.sentMessages.filter { (0x90...0x98).contains($0.messageType.rawValue) }
            if version == 5 {
                XCTAssertTrue(fileMessages.isEmpty)
                XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
            } else {
                XCTAssertEqual(fileMessages.first?.messageType, .fileTransferListResult)
            }
            await stopAndWait(server)
        }
    }

    private func stopAndWait(_ server: MacStreamServer) async {
        await withCheckedContinuation { continuation in
            server.stopAndCleanup {
                continuation.resume()
            }
        }
    }

    private struct Fixture {
        let session = UUID()
        let controller: MacFileTransferController
        var messages: [ProtocolMessage] {
            get { box.messages }
            nonmutating set { box.messages = newValue }
        }
        let box = MessageBox()
        var results: [FileTransferResultPayload] {
            messages.compactMap {
                if case .fileTransferResult(let result) = $0 { return result }
                return nil
            }
        }
    }

    private final class MessageBox { var messages: [ProtocolMessage] = [] }

    private func makeController(root: URL, availableSpace: UInt64 = 100_000_000_000) -> Fixture {
        let controller = MacFileTransferController(rootDirectory: root, diskSpaceProvider: { _ in availableSpace })
        let fixture = Fixture(controller: controller)
        controller.onMessage = { _, message, _ in fixture.box.messages.append(message) }
        return fixture
    }

    private func temporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("KoalaFileTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    private func partFiles(root: URL) -> [URL] {
        let enumerator = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil)
        return enumerator?.compactMap { ($0 as? URL) }.filter { $0.lastPathComponent.contains("koala-part") } ?? []
    }

    private func modificationTime(of url: URL) -> Int64 {
        var information = stat()
        guard url.path.withCString({ Darwin.lstat($0, &information) }) == 0 else { return 0 }
        return Int64(information.st_mtimespec.tv_sec) * 1_000_000_000 + Int64(information.st_mtimespec.tv_nsec)
    }
}

private final class AsynchronousFileSender {
    private let lock = NSLock()
    private let callbackQueue = DispatchQueue(label: KoalaIdentifiers.queueLabel("tests.file-send-error"))
    private var completions: [((Error?) -> Void)] = []
    private(set) var resultCount = 0

    var pendingSendCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return completions.count
    }

    func receive(_ message: ProtocolMessage, completion: ((Error?) -> Void)?) {
        lock.lock()
        if case .fileTransferResult = message { resultCount += 1 }
        if let completion { completions.append(completion) }
        lock.unlock()
    }

    func failAllPendingSends() {
        lock.lock()
        let pending = completions
        completions.removeAll()
        lock.unlock()
        for completion in pending {
            callbackQueue.async {
                completion(TransportError.connectionClosed)
            }
        }
        callbackQueue.sync {}
    }
}

private final class MacFileServerTestChannel: MessageTransportChannel {
    let remoteDescription = "mac-file-test"
    var onMessage: ((ProtocolMessage) -> Void)?
    var onDisconnect: ((Error?) -> Void)?
    private(set) var sentMessages: [ProtocolMessage] = []
    func start() {}
    func send(_ message: ProtocolMessage, completion: ((Error?) -> Void)?) {
        sentMessages.append(message)
        completion?(nil)
    }
    func close() {}
}

private final class FakeFileLifecycleMonitor: MacSystemLifecycleMonitoring {
    var onWillSleep: (() -> Void)?
    var onWillPowerOff: (() -> Void)?
    var onDidWake: (() -> Void)?
    func start() {}
    func stop() {}
}

private final class FakeFileTerminationSignals: MacTerminationSignalSource {
    var onSignal: ((MacTerminationSignal) -> Void)?
    func start() {}
    func stop() {}
}
