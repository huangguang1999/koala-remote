import Foundation
import Network
import XCTest
import KoalaShared
@testable import Koala

/// The interface text is written in Simplified Chinese and looked up in the String Catalog
/// (`ios/Resources/Localizable.xcstrings`), whose keys are those Chinese literals. On a phone set to
/// Simplified Chinese every text must stay exactly what the code wrote before it went through the catalog.
///
/// The `KoalaiOS` test action pins the language to zh-Hans (`project.yml`), so the lookups here resolve as
/// they do on such a phone. Each expected value below is the text the code produced before it was moved
/// into the catalog. The two table tests check the compiled zh-Hans and en tables in the app bundle as a
/// whole: every key resolves to itself in zh-Hans, and every key has an English value with the same format
/// arguments.
final class SimplifiedChineseTextTests: XCTestCase {
    private let fixedDate = Date(timeIntervalSince1970: 1_797_000_000)

    override func setUpWithError() throws {
        try super.setUpWithError()
        XCTAssertEqual(
            Bundle.main.preferredLocalizations.first,
            "zh-Hans",
            "these tests compare Simplified Chinese text; the KoalaiOS test action must run in zh-Hans"
        )
    }

    // MARK: - Compiled tables

    func testSimplifiedChineseTableResolvesEveryKeyToItsSourceText() throws {
        let table = try compiledTable(localization: "zh-Hans")
        XCTAssertFalse(table.isEmpty)
        for (key, value) in table where Self.containsHan(key) {
            XCTAssertEqual(Self.withoutArgumentPositions(value), key, "zh-Hans value of \(key)")
        }
    }

    func testEnglishTableTranslatesEveryKeyWithTheSameFormatArguments() throws {
        let chinese = try compiledTable(localization: "zh-Hans")
        let english = try compiledTable(localization: "en")
        let pluralKeys = try compiledPluralKeys(localization: "en")
        for key in chinese.keys {
            if pluralKeys.contains(key) {
                continue
            }
            guard let value = english[key] else {
                XCTFail("no English value for \(key)")
                continue
            }
            XCTAssertFalse(value.isEmpty, "English value of \(key)")
            XCTAssertFalse(Self.containsHan(value), "English value of \(key) contains Chinese: \(value)")
            XCTAssertEqual(
                Self.formatArguments(of: value),
                Self.formatArguments(of: key),
                "English value of \(key) must take the same format arguments: \(value)"
            )
        }
    }

    /// `String(localized:)` formats an interpolated integer with the current locale ("1,000"), while the
    /// plain strings it replaced printed the digits alone ("1000"). Interpolating `String(value)` keeps the
    /// old text, and the key then takes `%@`. Plural keys live in the stringsdict table and are not checked.
    func testSimplifiedChineseKeysTakeNumbersAsText() throws {
        let table = try compiledTable(localization: "zh-Hans")
        for key in table.keys where Self.containsHan(key) {
            for argument in Self.formatArguments(of: key) {
                XCTAssertEqual(argument, "@", "\(key) formats a number with the locale; interpolate String(value)")
            }
        }
    }

    // MARK: - Session layer (ios/StreamCore)

    func testConnectionStageAndEventTextsAreUnchanged() {
        let stages: [(ConnectionStage, String)] = [
            (.connectingMac, "连接 Mac"),
            (.connectingRelay, "连接中继服务器"),
            (.waitingForMac, "等待 Mac 上线"),
            (.waitingForUSB, "等待 Mac 经 USB 连入"),
            (.authenticating, "端到端认证"),
            (.waitingForFirstFrame, "等待首帧"),
            (.operational, "可操作"),
        ]
        for (stage, expected) in stages {
            XCTAssertEqual(stage.displayTitle, expected)
        }
        let results: [(ConnectionDiagnosticEventResult, String)] = [
            (.started, "开始"),
            (.inProgress, "进行中"),
            (.succeeded, "成功"),
            (.failed("手机网络不可用"), "失败：手机网络不可用"),
            (.automaticReconnect(3), "第 3 次自动重连"),
            (.automaticReconnect(1_000), "第 1000 次自动重连"),
        ]
        for (result, expected) in results {
            XCTAssertEqual(result.displayText, expected)
        }
    }

    func testRelativeTimeDurationAndRelaySummaryTextsAreUnchanged() {
        let elapsed: [(TimeInterval, String)] = [
            (0, "刚刚"), (4.9, "刚刚"), (30, "30 秒前"), (600, "10 分钟前"), (7_200, "2 小时前"),
        ]
        for (seconds, expected) in elapsed {
            XCTAssertEqual(
                ConnectionDiagnosticsTextBuilder.relativeFailureTime(since: fixedDate.addingTimeInterval(-seconds), now: fixedDate),
                expected
            )
        }
        XCTAssertEqual(ConnectionDiagnosticsTextBuilder.formatDuration(3.25), "3.25 秒")
        XCTAssertEqual(ConnectionDiagnosticsTextBuilder.formatDuration(42), "42.0 秒")

        let addresses: [(String, String)] = [
            ("", "未配置"), ("未配置", "未配置"), ("wss://relay.example.com", "已配置（wss）"),
            ("ws://127.0.0.1:18700", "已配置（ws）"), ("relay.example.com", "已配置"),
        ]
        for (raw, expected) in addresses {
            XCTAssertEqual(ConnectionDiagnosticsTextBuilder.relayAddressSummary(raw), expected)
        }
        let statuses: [(String, String)] = [
            ("未配置", "未配置"),
            ("待命（当前走USB）", "待命（当前走USB）"),
            ("待命（当前走局域网）", "待命（当前走局域网）"),
            ("待命（当前走中继）", "待命（当前走中继）"),
            ("已配置（待命）", "已配置（待命）"),
            ("正在连接中继…", "正在连接中继…"),
            ("已通过中继连接", "已通过中继连接"),
            ("Mac 不在线：中继上没有这台 Mac", "Mac 不在线：中继上没有这台 Mac"),
            ("中继令牌错误", "中继令牌错误"),
            ("连不上中继服务器", "连不上中继服务器"),
            ("连不上中继服务器（HTTP 502）", "连不上中继服务器（HTTP 502）"),
            ("中继连接已断开（代码 4500）", "中继连接已断开（代码 4500）"),
            ("relay.example.com", "未知"),
        ]
        for (raw, expected) in statuses {
            XCTAssertEqual(ConnectionDiagnosticsTextBuilder.relayStatusSummary(raw), expected)
        }
        XCTAssertEqual(
            ConnectionDiagnosticsTextBuilder.redact("key 0123456789abcdef0123456789abcdef", sensitiveValues: ["0123456789abcdef0123456789abcdef"]),
            "key [已隐藏]"
        )
    }

    func testDiagnosticsReportIsUnchanged() {
        let report = ConnectionDiagnosticReport(
            generatedAt: fixedDate,
            appVersion: "1.0",
            buildNumber: "42",
            systemVersion: "26.0",
            deviceModel: "iPhone",
            currentPath: "局域网",
            roundTripTime: "4.2 ms",
            framesPerSecond: 60,
            receiveBitrateMbps: 12.5,
            audioStatistics: MacAudioPlaybackStatistics(receivedFrameCount: 10, bufferedMilliseconds: 40, interruptionCount: 0),
            codecAndRefreshRate: "HEVC · 60Hz",
            virtualDisplaySize: "390×844 pt (@3x)",
            relayHost: "未配置",
            relayStatus: "未配置",
            lastKnownMacState: "无",
            automaticReconnectCount: 1,
            connectionDuration: 12.3,
            events: [
                ConnectionDiagnosticEvent(timestamp: fixedDate, attemptIdentifier: 1, path: .lan, stage: .connectingMac, result: .started),
                ConnectionDiagnosticEvent(timestamp: fixedDate.addingTimeInterval(1), attemptIdentifier: 1, path: .relay, stage: .waitingForMac, result: .failed("连接超时")),
                ConnectionDiagnosticEvent(timestamp: fixedDate.addingTimeInterval(2), attemptIdentifier: 2, path: .usb, stage: .operational, result: .automaticReconnect(1)),
            ]
        )
        XCTAssertEqual(
            ConnectionDiagnosticsTextBuilder.makeText(report: report, sensitiveValues: []),
            """
            Koala 连接诊断
            生成时间：2026-12-11T14:40:00.000Z
            App 版本：1.0（构建号 42）
            iOS 版本：26.0
            机型：iPhone
            当前路径：局域网
            往返延迟：4.2 ms
            帧率：60 fps
            接收码率：12.50 Mbps
            Mac 声音：已接收 10 帧 · 缓冲 40 ms · 断续 0 次
            编码与刷新率：HEVC · 60Hz
            显示器尺寸：390×844 pt (@3x)
            中继地址：未配置
            中继状态：未配置
            最近一次已知的 Mac 状态：无
            本次运行自动重连次数：1
            本次连接耗时：12.3 秒
            最近连接事件（最多 20 条）：
            2026-12-11T14:40:00.000Z | 局域网 | 连接 Mac | 开始
            2026-12-11T14:40:01.000Z | 中继 | 等待 Mac 上线 | 失败：连接超时
            2026-12-11T14:40:02.000Z | USB | 可操作 | 第 1 次自动重连
            """
        )

        let empty = ConnectionDiagnosticReport(
            generatedAt: fixedDate, appVersion: "--", buildNumber: "--", systemVersion: "26.0", deviceModel: "iPhone",
            currentPath: "未连接", roundTripTime: "-- ms", framesPerSecond: 0, receiveBitrateMbps: 0,
            audioStatistics: MacAudioPlaybackStatistics(), codecAndRefreshRate: "--", virtualDisplaySize: "--",
            relayHost: "wss://relay.example.com", relayStatus: "正在连接中继…", lastKnownMacState: "无",
            automaticReconnectCount: 0, connectionDuration: nil, events: []
        )
        let emptyText = ConnectionDiagnosticsTextBuilder.makeText(report: empty, sensitiveValues: [])
        XCTAssertTrue(emptyText.hasSuffix("本次连接耗时：--\n最近连接事件（最多 20 条）：\n无"), emptyText)
        XCTAssertTrue(emptyText.contains("\n中继地址：已配置（wss）\n中继状态：正在连接中继…\n"), emptyText)
    }

    func testDisplaySourceAudioAndLastKnownStateTextsAreUnchanged() {
        let display = PhysicalDisplayInfo(
            displayIdentifier: 7, name: "Sample Display", logicalWidth: 1512, logicalHeight: 982,
            renderedPixelWidth: 3024, renderedPixelHeight: 1964, isMain: true
        )
        XCTAssertEqual(DisplaySourceRowPresentation.primaryTitle(for: display), "Sample Display · 1512×982 点")
        XCTAssertEqual(
            DisplaySourceRowPresentation.primaryTitle(for: display, showsDisplayIdentifier: true),
            "Sample Display · 1512×982 点 · #7"
        )
        XCTAssertEqual(DisplaySourceRowPresentation.secondaryTitle(for: display), "渲染 3024×1964 像素")

        let audio = MacAudioPlaybackStatistics(receivedFrameCount: 1234, bufferedMilliseconds: 60, interruptionCount: 2)
        XCTAssertEqual(audio.displayText, "已接收 1234 帧 · 缓冲 60 ms · 断续 2 次")

        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.dateFormat = "HH:mm"
        let time = formatter.string(from: fixedDate)
        let states: [(SessionEndingReason, String)] = [
            (.systemSleep, "Mac 已睡眠（\(time)）：唤醒后会自动重连"),
            (.serviceStopping, "Mac 上的 Koala 服务已停止（\(time)）：重新运行 serve 后会自动重连"),
            (.systemPowerOff, "Mac 已关机或注销（\(time)）"),
            (.screenCapturePermissionMissing, "Mac 缺少屏幕录制权限：在系统设置的隐私与安全性里允许后重新运行 serve"),
        ]
        for (reason, expected) in states {
            XCTAssertEqual(LastKnownMacState(reason: reason, timestamp: fixedDate.timeIntervalSince1970).displayText, expected)
        }
    }

    @MainActor
    func testSessionNoticeConstantsAreUnchanged() {
        XCTAssertEqual(KoalaSessionClient.phoneNetworkUnavailableMessage, "手机没有网络连接：恢复网络后会自动重连")
        XCTAssertEqual(
            KoalaSessionClient.accessibilityPermissionBannerText,
            "Mac 缺少辅助功能权限，触控和键盘不会生效。请在 Mac 的「系统设置 → 隐私与安全性 → 辅助功能」（macOS 27 起叫「设备控制和数据访问」）里打开 Koala；如果是在终端里运行 koala-mac，就打开「终端」。"
        )
        XCTAssertEqual(KoalaSessionClient.viewOnlyModeBlockedNoticeText, "观看模式下不发送到 Mac")
        XCTAssertEqual(KoalaSessionClient.viewOnlyTouchIgnoredNoticeText, "观看模式：触摸不会发给 Mac")
    }

    func testMacSwitcherRowTextsAreUnchanged() {
        let studio = SavedMacHost(
            id: "a", displayName: "Studio", host: "127.0.0.1", port: 47800, useTLS: false,
            secretKeyHex: String(repeating: "a", count: 64), lastConnectedTimestamp: fixedDate.timeIntervalSince1970 - 90
        )
        let laptop = SavedMacHost(
            id: "b", displayName: "Laptop", host: "192.0.2.10", port: 47800, useTLS: true,
            secretKeyHex: String(repeating: "b", count: 64), lastConnectedTimestamp: fixedDate.timeIntervalSince1970 - 4_000
        )
        func texts(path: SessionConnectionPath?, connected: Bool, switching: String?) -> [String] {
            MacSwitcherPresentation.rows(
                hosts: [studio, laptop], currentHostID: "a", activeConnectionPath: path,
                isConnected: connected, switchingHostID: switching, now: fixedDate
            ).flatMap { [$0.detail, $0.accessibilityLabel] }
        }
        XCTAssertEqual(
            texts(path: .relay, connected: true, switching: nil),
            ["中继", "Studio，当前，中继", "上次连接 · 1 小时前", "Laptop，上次连接 · 1 小时前"]
        )
        XCTAssertEqual(
            texts(path: .relay, connected: false, switching: nil),
            ["未连接", "Studio，当前，未连接", "上次连接 · 1 小时前", "Laptop，上次连接 · 1 小时前"]
        )
        XCTAssertEqual(
            texts(path: .lan, connected: true, switching: "b"),
            ["局域网", "Studio，当前，局域网", "上次连接 · 1 小时前", "Laptop，正在切换"]
        )
        XCTAssertEqual(texts(path: nil, connected: true, switching: nil).first, "已连接")
    }

    // MARK: - Interface layer (ios/Interaction)

    /// The segment titles were the Chinese `displayTitle` strings, which KoalaShared still has.
    func testSegmentTitlesAreUnchanged() {
        for tier in DisplaySizeTier.allCases {
            XCTAssertEqual(String(localized: tier.localizedTitle), tier.displayTitle)
        }
        for preset in VideoQualityPreset.allCases {
            XCTAssertEqual(String(localized: preset.localizedTitle), preset.displayTitle)
        }
        XCTAssertEqual(TouchInteractionMode.allCases.map { String(localized: $0.localizedTitle) }, ["触控板", "直接触控"])
        XCTAssertEqual(SessionConnectionPath.allCases.map(\.localizedTitle), SessionConnectionPath.allCases.map(\.displayTitle))
    }

    func testFileTransferStatusTextsAreUnchanged() {
        func status(
            _ direction: PhoneFileTransferDirection,
            _ state: PhoneFileTransferState,
            path: SessionConnectionPath? = .usb
        ) -> String {
            FileTransferPresentation.statusText(PhoneFileTransferItem(
                id: 1, direction: direction, name: "sample.bin", totalByteCount: 200_000, confirmedByteCount: 50_000,
                path: path, state: state, localFileURL: nil, startedAt: nil
            ))
        }
        XCTAssertEqual(status(.upload, .waitingForConnection), "发到 Mac · 等待连接")
        XCTAssertEqual(status(.download, .waitingForConnection), "从 Mac 下载 · 等待连接")
        XCTAssertEqual(status(.upload, .queued), "发到 Mac · 排队中")
        XCTAssertEqual(status(.download, .queued), "从 Mac 下载 · 排队中")
        let speed = FileTransferPresentation.byteCount(0)
        XCTAssertEqual(status(.upload, .transferring), "发到 Mac · 25% · \(speed)/s · USB")
        XCTAssertEqual(status(.download, .transferring, path: .lan), "从 Mac 下载 · 25% · \(speed)/s · 局域网")
        XCTAssertEqual(status(.upload, .transferring, path: .relay), "发到 Mac · 25% · \(speed)/s · 中继")
        XCTAssertEqual(status(.download, .transferring, path: nil), "从 Mac 下载 · 25% · \(speed)/s · 当前链路")
        XCTAssertEqual(status(.upload, .completed), "已发到 Mac · 校验一致")
        XCTAssertEqual(status(.download, .completed), "已保存 · 校验一致")
        XCTAssertEqual(status(.upload, .failed("无法打开待发送文件")), "发到 Mac · 无法打开待发送文件")
        XCTAssertEqual(status(.upload, .cancelled), "发到 Mac · 已取消")
        XCTAssertEqual(status(.download, .cancelled), "从 Mac 下载 · 已取消")
    }

    func testSavedMacSubtitlesAreUnchanged() throws {
        let relay = try RelayConfiguration(url: "wss://relay.example.com", token: "token-for-tests")
        func subtitle(_ host: String, useTLS: Bool = true, usbAvailable: Bool = false, relay configured: RelayConfiguration? = nil) -> String {
            var saved = SavedMacHost(
                id: "a", displayName: "Studio", host: host, port: 47800, useTLS: useTLS,
                secretKeyHex: String(repeating: "a", count: 64), lastConnectedTimestamp: fixedDate.timeIntervalSince1970
            )
            saved.usbAvailable = usbAvailable
            saved.relayConfiguration = configured
            return ConnectionHomeView.savedHostSubtitle(saved)
        }
        XCTAssertEqual(subtitle("127.0.0.1"), "127.0.0.1:47800 · USB 自动连接")
        XCTAssertEqual(subtitle("127.0.0.1", relay: relay), "127.0.0.1:47800 · USB 自动连接 · 中继已配置")
        XCTAssertEqual(subtitle("192.0.2.10"), "192.0.2.10:47800 · TLS-PSK")
        XCTAssertEqual(subtitle("192.0.2.10", useTLS: false), "192.0.2.10:47800 · 明文直连")
        XCTAssertEqual(subtitle("192.0.2.10", usbAvailable: true), "192.0.2.10:47800 · TLS-PSK（失败回退 USB）")
        XCTAssertEqual(
            subtitle("192.0.2.10", useTLS: false, usbAvailable: true, relay: relay),
            "192.0.2.10:47800 · 明文直连（失败回退 USB） · 中继已配置"
        )
        XCTAssertEqual(subtitle("2001:db8::1", relay: relay), "[2001:db8::1]:47800 · TLS-PSK · 中继已配置")
    }

    // MARK: - KoalaShared errors (ios/StreamCore/SharedErrorText.swift)

    /// The phone words KoalaShared's errors itself, and in Simplified Chinese each one must be exactly the text
    /// KoalaShared writes for the Mac's logs, which is what the phone showed before. Every case is listed, with
    /// numbers large enough that a localized format would add a thousands separator.
    func testSharedErrorTextsAreTheTextsKoalaSharedWrites() {
        let relayErrors: [RelayConnectionError] = [
            .macOffline, .unauthorizedToken, .invalidRoomIdentifier, .roomLimitExceeded, .payloadOrBacklogTooLarge,
            .dataBeforePaired, .unexpectedHTTPStatus(503), .unexpectedCloseCode(4500), .unreachable(nil),
            .unreachable("detail"), .notConfigured,
        ]
        for error in relayErrors {
            XCTAssertEqual(error.localizedText, error.userFacingMessage, "\(error)")
        }

        let relayConfigurationErrors: [RelayConfigurationError] = [
            .emptyURL, .invalidURL("x"), .unsupportedScheme("ws"), .unsupportedScheme("WS"),
            .unsupportedScheme("http"), .missingHost, .unexpectedQueryOrFragment,
            .fileReadFailed("/tmp/relay.json"), .invalidJSONFormat(.missingField("url")),
            .invalidJSONFormat(.typeMismatch(fieldPath: "url")), .invalidJSONFormat(.typeMismatch(fieldPath: "")),
            .invalidJSONFormat(.valueMissing(fieldPath: "token")), .invalidJSONFormat(.valueMissing(fieldPath: "")),
            .invalidJSONFormat(.notAJSONObject), .invalidJSONFormat(.unparsable),
        ]
        for error in relayConfigurationErrors {
            XCTAssertEqual(error.localizedText, error.errorDescription, "\(error)")
        }

        let problems: [PairingStringProblem] = [
            .empty, .unparsableURI, .wrongPath, .missingParameters, .missingKey, .invalidPort("abc"),
            .invalidUSB("maybe"), .invalidUSBPort("99999"), .invalidRelay, .neitherPairingStringNorKey,
            .savedKeyCorrupted,
        ]
        for problem in problems {
            XCTAssertEqual(problem.localizedText, problem.chineseText, "\(problem)")
        }

        let securityErrors: [PairingSecurityError] = [
            .keyTooShort(byteCount: 1234), .randomGenerationFailed(-25300), .fileOperationFailed("detail"),
            .invalidPairingString(.missingKey), .protocolVersionMismatch(clientVersion: 9, serverVersion: 8),
            .unauthenticatedMessageRejected(.hello), .authenticationFailed, .serverAuthenticationFailed,
            .invalidSessionNonce, .unlockEncryptionFailed("detail"), .unlockDecryptionFailed,
        ]
        for error in securityErrors {
            XCTAssertEqual(error.localizedText, error.errorDescription, "\(error)")
        }

        let codecErrors: [BinaryCodecError] = [
            .truncatedData(needed: 12345, remaining: 1234), .invalidUTF8String,
            .invalidEnumRawValue(typeName: "Sample", rawValue: 1234), .invalidFrameMagic(0x0BEF),
            .payloadTooLarge(1_234_567), .negativeOrInvalidLength(-1234), .invalidValue(field: "sample"),
            .trailingBytes(1234),
        ]
        for error in codecErrors {
            XCTAssertEqual(error.localizedText, error.errorDescription, "\(error)")
        }

        let messages: [ConnectionFailureMessage] = relayErrors.map { .relay($0) }
            + relayConfigurationErrors.map { .invalidRelayConfiguration($0) }
            + problems.map { .invalidPairingString($0) }
            + [
                .pairingKeyTooShort(byteCount: 1234), .invalidPort(0), .keyMismatch,
                .protocolVersionMismatch(phoneVersion: 9, macVersion: 8), .pairingFailure(detail: "detail"),
                .timedOut, .closedByMac, .closedBeforeAuthentication, .connectionSetupFailed(detail: "detail"),
                .sendFailed(detail: "detail"), .hostNotResolved, .networkUnreachable, .connectionRefused,
                .localPortInUse(detail: "detail"), .resetByPeer(detail: "detail"), .networkFailure(detail: "detail"),
                .unknownNetworkError(detail: "detail"), .usbPortInUse(port: 47801),
                .usbPortPermissionDenied(port: 47801), .usbLoopbackUnavailable(port: 47801),
                .usbListenerFailed(detail: "detail"),
            ]
        for message in messages {
            XCTAssertEqual(message.localizedText, message.chineseText, "\(message)")
        }

        for notice in [USBSelectionNotice.unpaired, .usbMacDiffers(displayName: "Mac Studio")] {
            XCTAssertEqual(notice.localizedText, notice.chineseText, "\(notice)")
        }
    }

    /// The phone's formatter wraps another error's text as a detail in the phone's language; in Simplified
    /// Chinese the whole text is what KoalaShared's formatter writes.
    func testLocalizedConnectionErrorTextIsTheFormattersText() {
        let errors: [Error] = [
            RelayConnectionError.unexpectedCloseCode(4500), RelayConfigurationError.missingHost,
            PairingSecurityError.invalidPairingString(.wrongPath), PairingSecurityError.invalidSessionNonce,
            PairingSecurityError.unlockDecryptionFailed, TransportError.connectionClosed,
            TransportError.connectionFailed("detail"), NWErrorSample.refused, NWErrorSample.reset,
            NSError(domain: "CustomTestDomain", code: 7, userInfo: [NSLocalizedDescriptionKey: "synthetic-fault-7"]),
        ]
        for error in errors {
            for (ready, authenticated) in [(false, false), (true, false), (true, true)] {
                XCTAssertEqual(
                    ConnectionErrorFormatter.localizedText(
                        error, isTLS: true, duringAuthentication: !authenticated,
                        hasReachedReady: ready, wasAuthenticated: authenticated
                    ),
                    ConnectionErrorFormatter.format(
                        error, isTLS: true, duringAuthentication: !authenticated,
                        hasReachedReady: ready, wasAuthenticated: authenticated
                    ),
                    "\(error)"
                )
            }
            XCTAssertEqual(
                ConnectionErrorFormatter.localizedUSBListenerText(error, port: 47801),
                ConnectionErrorFormatter.formatUSBListenerError(error, port: 47801),
                "\(error)"
            )
        }
        for error in [NWErrorSample.inUse, NWErrorSample.permissionDenied, NWErrorSample.loopbackUnavailable] {
            XCTAssertEqual(
                ConnectionErrorFormatter.localizedUSBListenerText(error, port: 47801),
                ConnectionErrorFormatter.formatUSBListenerError(error, port: 47801),
                "\(error)"
            )
        }
        // A KoalaShared error inserted as a detail is the phone's text for it, not its description.
        XCTAssertEqual(
            ConnectionErrorFormatter.localizedDetail(BinaryCodecError.trailingBytes(1234)),
            BinaryCodecError.trailingBytes(1234).localizedText
        )
    }

    // MARK: - Info.plist (ios/Resources/InfoPlist.xcstrings)

    /// The permission texts and the document type name the system shows for the app. Their keys are the Info.plist
    /// keys (the type name for a document type), so the zh-Hans value must be the text the Info.plist holds, which
    /// is the text a Simplified Chinese phone showed before the catalog existed. Two texts differ on purpose: the
    /// photo library text is new, and the camera text says the code is shown on the Mac rather than in its
    /// terminal, because the menu bar app shows it in its settings window and only `koala-mac` in a terminal.
    func testInfoPlistTextsAreUnchangedInSimplifiedChineseAndTranslatedInEnglish() throws {
        let previousTexts = [
            "NSCameraUsageDescription": "用于扫描 Mac 上显示的配对二维码以完成加密配对。",
            "NSLocalNetworkUsageDescription": "用于在局域网自动发现并连接你的 Mac 上的 Koala 服务。",
            "NSPhotoLibraryAddUsageDescription": "用于把你从 Mac 收到的图片存到相册。",
            "任意文件": "任意文件",
        ]
        let info = try XCTUnwrap(Bundle.main.infoDictionary)
        let documentTypes = try XCTUnwrap(info["CFBundleDocumentTypes"] as? [[String: Any]])
        XCTAssertEqual(documentTypes.compactMap { $0["CFBundleTypeName"] as? String }, ["任意文件"])
        for key in ["NSCameraUsageDescription", "NSLocalNetworkUsageDescription", "NSPhotoLibraryAddUsageDescription"] {
            XCTAssertEqual(info[key] as? String, previousTexts[key], "Info.plist value of \(key)")
            XCTAssertEqual(Bundle.main.object(forInfoDictionaryKey: key) as? String, previousTexts[key], "zh-Hans \(key)")
        }

        let chinese = try compiledTable(name: "InfoPlist", localization: "zh-Hans")
        XCTAssertEqual(chinese, previousTexts)
        let english = try compiledTable(name: "InfoPlist", localization: "en")
        XCTAssertEqual(Set(english.keys), Set(previousTexts.keys))
        for (key, value) in english {
            XCTAssertFalse(value.isEmpty, "English value of \(key)")
            XCTAssertFalse(Self.containsHan(value), "English value of \(key) contains Chinese: \(value)")
        }
    }

    // MARK: - Helpers

    private func compiledTable(name: String = "Localizable", localization: String) throws -> [String: String] {
        let path = try XCTUnwrap(
            Bundle.main.path(forResource: name, ofType: "strings", inDirectory: nil, forLocalization: localization),
            "\(name).strings for \(localization) in the app bundle"
        )
        return try XCTUnwrap(NSDictionary(contentsOfFile: path) as? [String: String], "\(localization) table")
    }

    /// Keys with plural variations are compiled into Localizable.stringsdict instead of the strings table.
    private func compiledPluralKeys(localization: String) throws -> Set<String> {
        guard let path = Bundle.main.path(
            forResource: "Localizable", ofType: "stringsdict", inDirectory: nil, forLocalization: localization
        ) else {
            return []
        }
        let dictionary = try XCTUnwrap(NSDictionary(contentsOfFile: path) as? [String: Any])
        return Set(dictionary.keys)
    }

    private static func containsHan(_ text: String) -> Bool {
        text.unicodeScalars.contains { (0x4E00...0x9FFF).contains($0.value) }
    }

    private static let argumentPattern = try! NSRegularExpression(
        pattern: "%(?:([0-9]+)\\$)?(?:\\.[0-9]+)?(hh|h|ll|l|q|z|t|j)?([@dDuUxXoOfeEgGcCsSpaA%])"
    )

    /// `%1$@` and `%@` are the same argument in a format with one argument per position.
    private static func withoutArgumentPositions(_ text: String) -> String {
        text.replacingOccurrences(of: "%([0-9]+)\\$", with: "%", options: .regularExpression)
    }

    /// The format arguments in order of position: `%2$@ … %1$lld` is `["lld", "@"]`.
    private static func formatArguments(of text: String) -> [String] {
        let range = NSRange(text.startIndex..., in: text)
        var arguments: [(position: Int, kind: String)] = []
        var next = 1
        for match in argumentPattern.matches(in: text, range: range) {
            let conversion = (text as NSString).substring(with: match.range(at: 3))
            if conversion == "%" { continue }
            let length = match.range(at: 2).location == NSNotFound ? "" : (text as NSString).substring(with: match.range(at: 2))
            let position: Int
            if match.range(at: 1).location != NSNotFound, let explicit = Int((text as NSString).substring(with: match.range(at: 1))) {
                position = explicit
            } else {
                position = next
                next += 1
            }
            arguments.append((position, length + conversion))
        }
        return arguments.sorted { $0.position < $1.position }.map(\.kind)
    }
}

/// System network errors the formatter maps to its own texts.
private enum NWErrorSample {
    static let refused = NWError.posix(.ECONNREFUSED)
    static let reset = NWError.posix(.ECONNRESET)
    static let inUse = NWError.posix(.EADDRINUSE)
    static let permissionDenied = NWError.posix(.EACCES)
    static let loopbackUnavailable = NWError.posix(.EADDRNOTAVAIL)
}
