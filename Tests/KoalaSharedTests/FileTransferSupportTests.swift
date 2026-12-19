import XCTest
import Network
@testable import KoalaShared

final class FileTransferSupportTests: XCTestCase {
    func testFileNameSanitizationAndLimits() throws {
        XCTAssertEqual(try FileTransferNameSanitizer.sanitize("../x"), "x")
        XCTAssertEqual(try FileTransferNameSanitizer.sanitize("a/b"), "b")
        XCTAssertEqual(try FileTransferNameSanitizer.sanitize("a\\b"), "b")
        XCTAssertEqual(try FileTransferNameSanitizer.sanitize("a:b"), "ab")
        XCTAssertEqual(try FileTransferNameSanitizer.sanitize("a\0b\n"), "ab")
        for invalid in ["", ".", "..", "/", "a/.."] {
            XCTAssertThrowsError(try FileTransferNameSanitizer.sanitize(invalid), "应拒绝 \(invalid)")
        }
        let long = String(repeating: "中", count: 100) + "." + String(repeating: "e", count: 20)
        let sanitized = try FileTransferNameSanitizer.sanitize(long)
        XCTAssertLessThanOrEqual(sanitized.utf8.count, 255)
        XCTAssertEqual((sanitized as NSString).pathExtension, String(repeating: "e", count: 20))
    }

    func testProtocolRejectsOversizedNameChunkAndList() throws {
        let longName = String(repeating: "a", count: 256)
        XCTAssertThrowsError(try ProtocolMessage.decodeSingleFrame(
            ProtocolMessage.fileTransferStart(.init(transferID: 1, name: longName, size: 1)).encodeFrame()
        ))
        XCTAssertThrowsError(try ProtocolMessage.decodeSingleFrame(
            ProtocolMessage.fileTransferData(.init(
                transferID: 1,
                offset: 0,
                data: Data(repeating: 1, count: 64 * 1024 + 1)
            )).encodeFrame()
        ))
        let entries = (0..<501).map {
            FileTransferListEntry(name: "\($0).txt", size: 1, modificationTimestampNanoseconds: 1)
        }
        XCTAssertThrowsError(try ProtocolMessage.decodeSingleFrame(
            ProtocolMessage.fileTransferListResult(.init(requestID: 1, entries: entries)).encodeFrame()
        ))
    }

    func testSendWindowNeverExceedsTwoHundredFiftySixKiB() {
        var window = FileTransferSendWindow()
        let fileSize = UInt64(5 * 1024 * 1024)
        for expectedOffset in stride(from: UInt64(0), to: 256 * 1024, by: 64 * 1024) {
            XCTAssertEqual(window.nextOffset, expectedOffset)
            XCTAssertEqual(window.nextChunkLength(fileSize: fileSize), 64 * 1024)
            window.markSent(byteCount: 64 * 1024)
            XCTAssertLessThanOrEqual(window.unacknowledgedByteCount, 256 * 1024)
        }
        XCTAssertEqual(window.nextChunkLength(fileSize: fileSize), 0)
        XCTAssertFalse(window.acknowledge(300 * 1024))
        XCTAssertTrue(window.acknowledge(64 * 1024))
        XCTAssertEqual(window.nextChunkLength(fileSize: fileSize), 64 * 1024)
    }

    func testInteractiveMessagesPassQueuedDataButFileEndStaysOrdered() {
        let raw = ControlledFileRawChannel()
        let fair = FairMessageTransportChannel(wrapping: raw)
        fair.send(.fileTransferStart(.init(transferID: 1, name: "x", size: 128 * 1024)))
        fair.send(.fileTransferData(.init(transferID: 1, offset: 0, data: Data(repeating: 1, count: 64 * 1024))))
        fair.send(.fileTransferData(.init(transferID: 1, offset: 64 * 1024, data: Data(repeating: 1, count: 64 * 1024))))
        fair.send(.fileTransferEnd(.init(transferID: 1, sha256: Data(repeating: 2, count: 32))))
        raw.waitForSendCount(1)
        XCTAssertEqual(raw.sentTypes, [.fileTransferStart])

        raw.completeNext()
        raw.waitForSendCount(2)
        XCTAssertEqual(raw.sentTypes, [.fileTransferStart, .fileTransferData])

        fair.send(.ping(.init(sequenceNumber: 1, clientTimestampNanoseconds: 1, serverTimestampNanoseconds: 0)))
        fair.send(.inputEvent(.pointerMove(x: 1, y: 2, modifierFlags: [])))
        fair.send(.pong(.init(sequenceNumber: 1, clientTimestampNanoseconds: 1, serverTimestampNanoseconds: 2)))
        fair.send(.fileTransferEnd(.init(transferID: 1, sha256: Data(repeating: 2, count: 32))))
        raw.waitForSendCount(5)
        XCTAssertEqual(Array(raw.sentTypes.suffix(3)), [.ping, .inputEvent, .pong])
        XCTAssertFalse(raw.sentTypes.contains(.fileTransferEnd))

        raw.completeNext()
        raw.waitForSendCount(6)
        XCTAssertEqual(raw.sentTypes.last, .fileTransferData)
        raw.completeNext()
        raw.waitForSendCount(7)
        XCTAssertEqual(raw.sentTypes.last, .fileTransferEnd)
        XCTAssertEqual(raw.sentTypes.filter { $0 == .fileTransferData }.count, 2)
    }

    func testCloseFailsQueuedBulkAndMatchesSynchronousOrAsynchronousDisconnect() {
        for synchronous in [false, true] {
            let direct = ControlledFileRawChannel(synchronousCloseCallback: synchronous)
            var directErrors: [String] = []
            direct.onDisconnect = { directErrors.append(String(describing: $0)) }
            direct.close()
            direct.finishCloseCallback()

            let raw = ControlledFileRawChannel(synchronousCloseCallback: synchronous)
            let fair = FairMessageTransportChannel(wrapping: raw)
            var wrappedErrors: [String] = []
            fair.onDisconnect = { wrappedErrors.append(String(describing: $0)) }
            var completionErrors: [String] = []
            fair.send(.fileTransferStart(.init(transferID: 1, name: "x", size: 1))) {
                if let error = $0 { completionErrors.append(String(describing: error)) }
            }
            fair.send(.fileTransferData(.init(transferID: 1, offset: 0, data: Data([1]))) ) {
                if let error = $0 { completionErrors.append(String(describing: error)) }
            }
            raw.waitForSendCount(1)
            fair.close()
            raw.waitForCloseCount(1)
            raw.finishCloseCallback()
            raw.waitForDisconnectCount(1)
            let notificationDeadline = Date().addingTimeInterval(1)
            while wrappedErrors.count < 1 && Date() < notificationDeadline {
                RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.005))
            }

            XCTAssertEqual(wrappedErrors, directErrors)
            XCTAssertEqual(completionErrors.count, 2)
            XCTAssertEqual(raw.disconnectCount, 1)
        }
    }
}

private final class ControlledFileRawChannel: MessageTransportChannel {
    let remoteDescription = "controlled-file-raw"
    var onMessage: ((ProtocolMessage) -> Void)?
    var onDisconnect: ((Error?) -> Void)?
    private let synchronousCloseCallback: Bool
    private let lock = NSLock()
    private(set) var sentTypes: [ProtocolMessageType] = []
    private var completions: [((Error?) -> Void)?] = []
    private var closeCallback: (() -> Void)?
    private(set) var disconnectCount = 0
    private(set) var closeCount = 0

    init(synchronousCloseCallback: Bool = false) {
        self.synchronousCloseCallback = synchronousCloseCallback
    }

    func start() {}

    func send(_ message: ProtocolMessage, completion: ((Error?) -> Void)?) {
        lock.lock()
        sentTypes.append(message.messageType)
        if let completion {
            completions.append(completion)
        }
        lock.unlock()
    }

    func close() {
        closeCount += 1
        if synchronousCloseCallback {
            disconnectCount += 1
            onDisconnect?(nil)
        } else {
            closeCallback = { [weak self] in
                guard let self else { return }
                self.disconnectCount += 1
                self.onDisconnect?(nil)
            }
        }
    }

    func completeNext() {
        lock.lock()
        let completion = completions.isEmpty ? nil : completions.removeFirst()
        lock.unlock()
        completion?(nil)
    }

    func finishCloseCallback() {
        closeCallback?()
        closeCallback = nil
    }

    func waitForSendCount(_ count: Int) {
        let deadline = Date().addingTimeInterval(1)
        while sentTypes.count < count && Date() < deadline {
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.005))
        }
        XCTAssertEqual(sentTypes.count, count)
    }

    func waitForDisconnectCount(_ count: Int) {
        let deadline = Date().addingTimeInterval(1)
        while disconnectCount < count && Date() < deadline {
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.005))
        }
        XCTAssertEqual(disconnectCount, count)
    }

    func waitForCloseCount(_ count: Int) {
        let deadline = Date().addingTimeInterval(1)
        while closeCount < count && Date() < deadline {
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.005))
        }
        XCTAssertEqual(closeCount, count)
    }
}
