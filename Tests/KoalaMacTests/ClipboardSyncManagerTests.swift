import XCTest
import AppKit
import KoalaShared
@testable import KoalaMacKit

private final class ClipboardTestClock {
    private let lock = NSLock()
    private var currentNanoseconds: UInt64 = 0

    func now() -> UInt64 {
        lock.lock()
        defer { lock.unlock() }
        return currentNanoseconds
    }

    func advance(nanoseconds: UInt64) {
        lock.lock()
        currentNanoseconds += nanoseconds
        lock.unlock()
    }
}

final class ClipboardSyncManagerTests: XCTestCase {
    private func makePrivatePasteboard(_ testName: String) -> NSPasteboard {
        NSPasteboard(name: NSPasteboard.Name(KoalaIdentifiers.queueLabel("tests.\(testName).\(UUID().uuidString)")))
    }

    func testAtomicPasteWritesReadsBackThenInjects100Times() {
        let pasteboard = makePrivatePasteboard("atomic-100")
        let manager = ClipboardSyncManager(pasteboard: pasteboard)
        let completed = XCTestExpectation(description: "100 atomic paste results")
        completed.expectedFulfillmentCount = 100
        var events: [String] = []

        for index in 0..<100 {
            let text = "第 \(index) 次 中文 👨‍👩‍👧‍👦 👍🏽 🇨🇳\n第二行\r\n\t 首尾空白 "
            manager.pasteRemoteClipboard(
                ClipboardPasteRequestPayload(text: text, sequenceNumber: UInt64(index + 1)),
                injectPasteCommand: {
                    XCTAssertEqual(pasteboard.string(forType: .string), text)
                    events.append("inject-\(index)")
                    return true
                },
                completion: { result in
                    XCTAssertEqual(result.sequenceNumber, UInt64(index + 1))
                    XCTAssertTrue(result.succeeded)
                    events.append("result-\(index)")
                    completed.fulfill()
                }
            )
        }

        wait(for: [completed], timeout: 10)
        XCTAssertEqual(events.count, 200)
        for index in 0..<100 {
            XCTAssertEqual(events[index * 2], "inject-\(index)")
            XCTAssertEqual(events[index * 2 + 1], "result-\(index)")
        }
        _ = pasteboard.clearContents()
    }

    func testWriteFailureAndReadbackMismatchNeverInjectAndReturnReasons() {
        let pasteboard = makePrivatePasteboard("write-failures")
        let manager = ClipboardSyncManager(
            pasteboard: pasteboard,
            writeTextHandler: { pasteboard, text in
                if text == "write-fails" { return false }
                pasteboard.clearContents()
                return pasteboard.setString("not-the-requested-text", forType: .string)
            }
        )
        let completed = XCTestExpectation(description: "write and verification failures")
        completed.expectedFulfillmentCount = 2
        var injectionCount = 0
        var results: [ClipboardPasteResultPayload] = []

        for (index, text) in ["write-fails", "readback-mismatch"].enumerated() {
            manager.pasteRemoteClipboard(
                ClipboardPasteRequestPayload(text: text, sequenceNumber: UInt64(index + 1)),
                injectPasteCommand: {
                    injectionCount += 1
                    return true
                },
                completion: { result in
                    results.append(result)
                    completed.fulfill()
                }
            )
        }

        wait(for: [completed], timeout: 3)
        XCTAssertEqual(injectionCount, 0)
        XCTAssertEqual(results.count, 2)
        XCTAssertFalse(results[0].succeeded)
        XCTAssertEqual(results[0].message, "Mac 剪贴板写入失败，未粘贴")
        XCTAssertFalse(results[1].succeeded)
        XCTAssertEqual(results[1].message, "Mac 剪贴板读回核对失败，未粘贴")
        _ = pasteboard.clearContents()
    }

    func testPasteInjectionFailureReturnsFailureAfterVerifiedWrite() {
        let pasteboard = makePrivatePasteboard("injection-failure")
        let manager = ClipboardSyncManager(pasteboard: pasteboard)
        let completed = XCTestExpectation(description: "injection failure result")
        let text = "已写入但不能注入"
        var injectionObservedVerifiedText = false

        manager.pasteRemoteClipboard(
            ClipboardPasteRequestPayload(text: text, sequenceNumber: 9),
            injectPasteCommand: {
                injectionObservedVerifiedText = pasteboard.string(forType: .string) == text
                return false
            },
            completion: { result in
                XCTAssertFalse(result.succeeded)
                XCTAssertEqual(result.message, "Mac 无法发送 ⌘V，请检查辅助功能权限")
                completed.fulfill()
            }
        )

        wait(for: [completed], timeout: 3)
        XCTAssertTrue(injectionObservedVerifiedText)
        XCTAssertEqual(pasteboard.string(forType: .string), text)
        _ = pasteboard.clearContents()
    }

    func testProcessingBudgetAllowsFastPasteButPreventsLateInjection() {
        let pasteboard = makePrivatePasteboard("processing-budget")
        let clock = ClipboardTestClock()
        let manager = ClipboardSyncManager(
            pasteboard: pasteboard,
            writeTextHandler: { pasteboard, text in
                if text == "slow" {
                    clock.advance(nanoseconds: 1_000_000_001)
                }
                pasteboard.clearContents()
                return pasteboard.setString(text, forType: .string)
            },
            nowProvider: clock.now,
            pasteProcessingBudgetSeconds: 1.0
        )
        let completed = XCTestExpectation(description: "fast and over-budget results")
        completed.expectedFulfillmentCount = 2
        var injectedTexts: [String] = []
        var results: [ClipboardPasteResultPayload] = []

        for (index, text) in ["fast", "slow"].enumerated() {
            manager.pasteRemoteClipboard(
                ClipboardPasteRequestPayload(text: text, sequenceNumber: UInt64(index + 1)),
                injectPasteCommand: {
                    injectedTexts.append(text)
                    return true
                },
                completion: { result in
                    results.append(result)
                    completed.fulfill()
                }
            )
        }

        wait(for: [completed], timeout: 3)
        XCTAssertEqual(injectedTexts, ["fast"])
        XCTAssertEqual(results.count, 2)
        XCTAssertTrue(results[0].succeeded)
        XCTAssertFalse(results[1].succeeded)
        XCTAssertEqual(results[1].message, "Mac 处理超时，未粘贴")
        XCTAssertEqual(pasteboard.string(forType: .string), "slow")
        _ = pasteboard.clearContents()
    }

    func testAtomicPastePreflightRechecksSwitchStateAtExecution() {
        let pasteboard = makePrivatePasteboard("preflight-switch-race")
        let firstWriteStarted = XCTestExpectation(description: "first paste blocks clipboard queue")
        let releaseFirstWrite = DispatchSemaphore(value: 0)
        let completed = XCTestExpectation(description: "both paste results")
        completed.expectedFulfillmentCount = 2
        var isSwitching = false
        var results: [ClipboardPasteResultPayload] = []
        var injectedSequences: [UInt64] = []
        let manager = ClipboardSyncManager(
            pasteboard: pasteboard,
            writeTextHandler: { pasteboard, text in
                if text == "first" {
                    firstWriteStarted.fulfill()
                    _ = releaseFirstWrite.wait(timeout: .now() + 3)
                }
                pasteboard.clearContents()
                return pasteboard.setString(text, forType: .string)
            }
        )
        func paste(text: String, sequenceNumber: UInt64) {
            manager.pasteRemoteClipboard(
                ClipboardPasteRequestPayload(text: text, sequenceNumber: sequenceNumber),
                preflight: { isSwitching ? ProtocolReason(.pasteDisplaySourceSwitching) : nil },
                injectPasteCommand: {
                    injectedSequences.append(sequenceNumber)
                    return true
                },
                completion: { result in
                    results.append(result)
                    completed.fulfill()
                }
            )
        }

        paste(text: "first", sequenceNumber: 1)
        wait(for: [firstWriteStarted], timeout: 3)
        paste(text: "must-not-write", sequenceNumber: 2)
        isSwitching = true
        releaseFirstWrite.signal()
        wait(for: [completed], timeout: 3)

        XCTAssertEqual(results.count, 2)
        XCTAssertTrue(results[0].succeeded)
        XCTAssertFalse(results[1].succeeded)
        XCTAssertEqual(results[1].message, "正在切换显示内容")
        XCTAssertEqual(injectedSequences, [1])
        XCTAssertEqual(pasteboard.string(forType: .string), "first")
        _ = pasteboard.clearContents()
    }

    func testOversizedLocalClipboardIsNotSentToPhone() {
        let pasteboard = makePrivatePasteboard("oversized-outbound")
        let manager = ClipboardSyncManager(pasteboard: pasteboard)
        let unexpectedSend = XCTestExpectation(description: "oversized text must not send")
        unexpectedSend.isInverted = true
        manager.onLocalClipboardChanged = { _ in unexpectedSend.fulfill() }
        manager.startMonitoring()
        pasteboard.clearContents()
        XCTAssertTrue(pasteboard.setString(
            String(repeating: "超", count: ProtocolConstants.maximumClipboardTextByteCount / 3 + 1),
            forType: .string
        ))

        wait(for: [unexpectedSend], timeout: 0.7)
        manager.stopMonitoring()
        _ = pasteboard.clearContents()
    }
}
