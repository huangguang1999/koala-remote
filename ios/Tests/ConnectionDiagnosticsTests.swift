import XCTest
import KoalaShared
@testable import Koala

final class ConnectionDiagnosticsTests: XCTestCase {
    private let startDate = Date(timeIntervalSince1970: 1_700_000_000)

    func testLANStagesReachOperationalOnlyAfterFirstDecodedFrameAndRecordDuration() {
        var recorder = ConnectionDiagnosticsRecorder()
        recorder.beginAttempt(path: .lan, at: startDate)
        XCTAssertEqual(recorder.snapshot.displayStage, .connectingMac)

        recorder.advance(path: .lan, to: .authenticating, at: startDate.addingTimeInterval(0.2))
        recorder.advance(path: .lan, to: .waitingForFirstFrame, at: startDate.addingTimeInterval(0.4))
        XCTAssertEqual(recorder.snapshot.displayStage, .waitingForFirstFrame)
        XCTAssertNil(recorder.snapshot.connectionDuration)

        recorder.markOperational(path: .lan, at: startDate.addingTimeInterval(1.25))
        XCTAssertEqual(recorder.snapshot.displayStage, .operational)
        XCTAssertEqual(recorder.snapshot.connectionDuration ?? 0, 1.25, accuracy: 0.0001)
    }

    func testRelayStagesIncludeConnectingServerAndWaitingForMac() {
        var recorder = ConnectionDiagnosticsRecorder()
        recorder.beginAttempt(path: .relay, at: startDate)
        XCTAssertEqual(recorder.snapshot.displayStage, .connectingRelay)

        recorder.advance(path: .relay, to: .waitingForMac, at: startDate.addingTimeInterval(0.1))
        XCTAssertEqual(recorder.snapshot.displayStage, .waitingForMac)
        recorder.advance(path: .relay, to: .authenticating, at: startDate.addingTimeInterval(0.2))
        recorder.advance(path: .relay, to: .waitingForFirstFrame, at: startDate.addingTimeInterval(0.3))
        recorder.markOperational(path: .relay, at: startDate.addingTimeInterval(0.8))
        XCTAssertEqual(recorder.snapshot.displayStage, .operational)
        XCTAssertEqual(recorder.snapshot.connectionDuration ?? 0, 0.8, accuracy: 0.0001)
    }

    func testUSBStagesStartWithWaitingForMacInboundConnection() {
        var recorder = ConnectionDiagnosticsRecorder()
        recorder.beginAttempt(path: .usb, at: startDate)
        XCTAssertEqual(recorder.snapshot.displayStage, .waitingForUSB)

        recorder.advance(path: .usb, to: .authenticating, at: startDate.addingTimeInterval(2))
        recorder.advance(path: .usb, to: .waitingForFirstFrame, at: startDate.addingTimeInterval(2.1))
        recorder.markOperational(path: .usb, at: startDate.addingTimeInterval(2.4))
        XCTAssertEqual(recorder.snapshot.displayStage, .operational)
        XCTAssertEqual(recorder.snapshot.connectionDuration ?? 0, 2.4, accuracy: 0.0001)
    }

    func testFirstRealFailureIsLockedAgainstLaterDisconnectCallbacks() {
        var recorder = ConnectionDiagnosticsRecorder()
        recorder.beginAttempt(path: .relay, at: startDate)
        recorder.advance(path: .relay, to: .waitingForMac, at: startDate.addingTimeInterval(0.1))
        recorder.recordFailure(path: .relay, reason: "Mac 不在线", at: startDate.addingTimeInterval(0.2))
        recorder.recordFailure(path: .relay, reason: "连接已断开", at: startDate.addingTimeInterval(0.3))
        recorder.presentFailure(path: .relay, reason: "连接已断开", at: startDate.addingTimeInterval(0.3))

        XCTAssertEqual(recorder.snapshot.currentAttemptFirstFailure?.reason, "Mac 不在线")
        XCTAssertEqual(recorder.snapshot.displayedFailure?.reason, "Mac 不在线")
        XCTAssertEqual(recorder.snapshot.displayedFailure?.stage, .waitingForMac)
        XCTAssertEqual(recorder.snapshot.events.filter {
            if case .failed = $0.result { return true }
            return false
        }.count, 1)
    }

    func testRaceShowsFurthestLegAndFinalFailureStageMatchesChosenReasonPath() {
        var recorder = ConnectionDiagnosticsRecorder()
        recorder.beginAttempt(path: .lan, at: startDate)
        recorder.startLeg(path: .relay, at: startDate.addingTimeInterval(0.1))
        recorder.advance(path: .relay, to: .waitingForMac, at: startDate.addingTimeInterval(0.2))
        XCTAssertEqual(recorder.snapshot.displayPath, .relay)
        XCTAssertEqual(recorder.snapshot.displayStage, .waitingForMac)

        recorder.advance(path: .lan, to: .authenticating, at: startDate.addingTimeInterval(0.3))
        XCTAssertEqual(recorder.snapshot.displayPath, .lan)
        XCTAssertEqual(recorder.snapshot.displayStage, .authenticating)

        recorder.recordFailure(path: .lan, reason: "局域网认证失败", at: startDate.addingTimeInterval(0.4))
        XCTAssertEqual(recorder.snapshot.displayPath, .relay)
        recorder.recordFailure(path: .relay, reason: "Mac 不在线", at: startDate.addingTimeInterval(0.5))
        recorder.presentFailure(path: .relay, reason: "Mac 不在线", at: startDate.addingTimeInterval(0.5))

        XCTAssertEqual(recorder.snapshot.currentAttemptFirstFailure?.path, .lan)
        XCTAssertEqual(recorder.snapshot.displayedFailure?.path, .relay)
        XCTAssertEqual(recorder.snapshot.displayedFailure?.stage, .waitingForMac)
        XCTAssertEqual(recorder.snapshot.displayedFailure?.reason, "Mac 不在线")
    }

    func testReceivedVideoBitrateMeterComputesMbpsAndResetsEachSample() {
        var meter = ReceivedVideoBitrateMeter()
        meter.recordVideoBytes(125_000)
        XCTAssertEqual(meter.consumeSample(elapsedSeconds: 1.0), 1.0, accuracy: 0.0001)

        meter.recordVideoBytes(250_000)
        XCTAssertEqual(meter.consumeSample(elapsedSeconds: 0.5), 4.0, accuracy: 0.0001)
        XCTAssertEqual(meter.consumeSample(elapsedSeconds: 1.0), 0)
    }

    func testAutomaticReconnectCountAccumulatesAcrossAttempts() {
        var recorder = ConnectionDiagnosticsRecorder()
        recorder.beginAttempt(path: .lan, at: startDate)
        recorder.recordAutomaticReconnect(at: startDate.addingTimeInterval(0.1))
        recorder.beginAttempt(path: .lan, at: startDate.addingTimeInterval(1))
        recorder.recordAutomaticReconnect(at: startDate.addingTimeInterval(1.1))

        XCTAssertEqual(recorder.snapshot.automaticReconnectCount, 2)
        XCTAssertEqual(recorder.snapshot.events.filter {
            if case .automaticReconnect = $0.result { return true }
            return false
        }.count, 2)
    }

    func testDiagnosticTextRedactsSecretsTokenPasswordInputClipboardAndFullRoomIdentifier() {
        let fakeSecret = String(repeating: "ab", count: 32)
        let fakeToken = String(repeating: "t", count: 24)
        let fakePassword = String(repeating: "p", count: 18)
        let fakeInput = "fake-typed-text-315"
        let fakeClipboard = "fake-clipboard-text-886"
        let fakeRoom = String(repeating: "0123456789abcdef", count: 4)
        let event = ConnectionDiagnosticEvent(
            timestamp: startDate,
            attemptIdentifier: 1,
            path: .relay,
            stage: .authenticating,
            result: .failed("\(fakeSecret) \(fakeToken) \(fakePassword) \(fakeInput) \(fakeClipboard) \(fakeRoom)")
        )
        let report = ConnectionDiagnosticReport(
            generatedAt: startDate,
            appVersion: "1.0",
            buildNumber: "23",
            systemVersion: "26.0",
            deviceModel: "iPhone-Test",
            currentPath: "中继",
            roundTripTime: "20 ms",
            framesPerSecond: 60,
            receiveBitrateMbps: 2.5,
            audioStatistics: MacAudioPlaybackStatistics(
                receivedFrameCount: 88,
                bufferedMilliseconds: 63,
                interruptionCount: 2
            ),
            codecAndRefreshRate: "HEVC · 60Hz",
            virtualDisplaySize: "440×956 pt (@2x)",
            relayHost: "wss://relay.example.com/koala-relay",
            relayStatus: "连接失败 raw-relay-secret-host",
            lastKnownMacState: "无",
            automaticReconnectCount: 3,
            connectionDuration: 1.25,
            events: [event]
        )

        let text = ConnectionDiagnosticsTextBuilder.makeText(
            report: report,
            sensitiveValues: [fakeSecret, fakeToken, fakePassword, fakeInput, fakeClipboard, fakeRoom]
        )
        for sensitive in [
            fakeSecret,
            fakeToken,
            fakePassword,
            fakeInput,
            fakeClipboard,
            fakeRoom,
            "relay.example.com",
            "raw-relay-secret-host"
        ] {
            XCTAssertFalse(text.contains(sensitive), "诊断文本不应包含敏感值：\(sensitive)")
        }
        XCTAssertTrue(text.contains("App 版本：1.0（构建号 23）"))
        XCTAssertTrue(text.contains("接收码率：2.50 Mbps"))
        XCTAssertTrue(text.contains("Mac 声音：已接收 88 帧 · 缓冲 63 ms · 断续 2 次"))
        XCTAssertTrue(text.contains("本次连接耗时：1.25 秒"))
        XCTAssertTrue(text.contains("中继地址：已配置"))
        XCTAssertTrue(text.contains("中继状态：未知"))
        XCTAssertTrue(text.contains("最近连接事件（最多 20 条）："))
    }

    func testDiagnosticEventsUseTwentyEntryRingBufferAcrossAttempts() {
        var recorder = ConnectionDiagnosticsRecorder()
        for index in 0..<25 {
            let timestamp = startDate.addingTimeInterval(TimeInterval(index))
            recorder.beginAttempt(path: .lan, at: timestamp)
            recorder.advance(path: .lan, to: .authenticating, at: timestamp.addingTimeInterval(0.1))
        }

        XCTAssertEqual(recorder.snapshot.events.count, 20)
        XCTAssertEqual(recorder.snapshot.events.first?.attemptIdentifier, 16)
        XCTAssertEqual(recorder.snapshot.events.last?.attemptIdentifier, 25)
    }

    func testDiagnosticRelaySummaryOnlyKeepsConfiguredAndWss() {
        XCTAssertEqual(ConnectionDiagnosticsTextBuilder.relayAddressSummary("未配置"), "未配置")
        XCTAssertEqual(ConnectionDiagnosticsTextBuilder.relayAddressSummary(""), "未配置")
        XCTAssertEqual(ConnectionDiagnosticsTextBuilder.relayAddressSummary("wss://relay.example.com/koala-relay"), "已配置（wss）")
        XCTAssertEqual(ConnectionDiagnosticsTextBuilder.relayAddressSummary("WSS://relay.example.com:8443"), "已配置（wss）")
        XCTAssertEqual(ConnectionDiagnosticsTextBuilder.relayAddressSummary("ws://203.0.113.2:8080/x"), "已配置（ws）")
        XCTAssertEqual(ConnectionDiagnosticsTextBuilder.relayAddressSummary("relay.example.com"), "已配置")
    }

    func testDiagnosticRelayStatusWhitelistDropsArbitraryText() {
        let allowed = [
            "未配置", "已配置（待命）", "正在连接中继…", "已通过中继连接", "待命（当前走局域网）",
            "Mac 不在线：中继上没有这台 Mac", "中继令牌错误", "连不上中继服务器（HTTP 503）",
            "中继连接已断开（代码 1006）"
        ]
        for value in allowed {
            XCTAssertEqual(ConnectionDiagnosticsTextBuilder.relayStatusSummary(value), value)
        }
        for rejected in [
            "wss://relay.example.com/koala-relay?token=secret",
            "失败：Bearer secret-token",
            "中继连接已断开（代码 abc）",
            "待命（当前走 relay.example.com）"
        ] {
            XCTAssertEqual(ConnectionDiagnosticsTextBuilder.relayStatusSummary(rejected), "未知")
        }
    }

    func testDiagnosticTextAlwaysRedactsSecretsEvenWithoutSensitiveValues() {
        let relayToken = String(repeating: "t", count: 24)
        let input = "Bearer \(relayToken) wss://relay.example.com/v1/phone?room=\(String(repeating: "ab", count: 32))&token=\(relayToken) koala://pair?key=\(String(repeating: "ab", count: 32))"
        let output = ConnectionDiagnosticsTextBuilder.redact(
            input,
            sensitiveValues: [],
            additionalLiteralsToHide: ["relay.example.com"]
        )
        XCTAssertFalse(output.contains(relayToken))
        XCTAssertFalse(output.contains("relay.example.com"))
        XCTAssertFalse(output.contains(String(repeating: "ab", count: 32)))
        XCTAssertFalse(output.contains("koala://pair?key="))
        XCTAssertTrue(output.contains("[已隐藏]"))
    }
}
