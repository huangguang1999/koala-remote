import Foundation
import KoalaShared

/// 连接阶段只描述诊断与展示，不替代现有连接、重试和退避状态机。
enum ConnectionStage: String, Equatable, Sendable {
    case connectingMac
    case connectingRelay
    case waitingForMac
    case waitingForUSB
    case authenticating
    case waitingForFirstFrame
    case operational

    var displayTitle: String {
        switch self {
        case .connectingMac:
            return String(localized: "连接 Mac")
        case .connectingRelay:
            return String(localized: "连接中继服务器")
        case .waitingForMac:
            return String(localized: "等待 Mac 上线")
        case .waitingForUSB:
            return String(localized: "等待 Mac 经 USB 连入")
        case .authenticating:
            return String(localized: "端到端认证")
        case .waitingForFirstFrame:
            return String(localized: "等待首帧")
        case .operational:
            return String(localized: "可操作")
        }
    }

    static func initial(for path: SessionConnectionPath) -> ConnectionStage {
        switch path {
        case .usb:
            return .waitingForUSB
        case .lan:
            return .connectingMac
        case .relay:
            return .connectingRelay
        }
    }

    fileprivate var progressRank: Int {
        switch self {
        case .connectingMac, .connectingRelay, .waitingForUSB:
            return 0
        case .waitingForMac:
            return 1
        case .authenticating:
            return 2
        case .waitingForFirstFrame:
            return 3
        case .operational:
            return 4
        }
    }
}

enum ConnectionDiagnosticEventResult: Equatable, Sendable {
    case started
    case inProgress
    case succeeded
    case failed(String)
    case automaticReconnect(Int)

    var displayText: String {
        switch self {
        case .started:
            return String(localized: "开始")
        case .inProgress:
            return String(localized: "进行中")
        case .succeeded:
            return String(localized: "成功")
        case .failed(let reason):
            return String(localized: "失败：\(reason)")
        case .automaticReconnect(let count):
            return String(localized: "第 \(String(count)) 次自动重连")
        }
    }
}

struct ConnectionDiagnosticEvent: Equatable, Sendable {
    let timestamp: Date
    let attemptIdentifier: UInt64
    let path: SessionConnectionPath
    let stage: ConnectionStage
    let result: ConnectionDiagnosticEventResult
}

struct ConnectionFailureDiagnostic: Equatable, Sendable {
    let timestamp: Date
    let attemptIdentifier: UInt64
    let path: SessionConnectionPath
    let stage: ConnectionStage
    let reason: String
}

struct ConnectionDiagnosticsSnapshot: Equatable, Sendable {
    var currentAttemptIdentifier: UInt64?
    var displayPath: SessionConnectionPath?
    var displayStage: ConnectionStage?
    var displayedFailure: ConnectionFailureDiagnostic?
    var mostRecentFailure: ConnectionFailureDiagnostic?
    var currentAttemptFirstFailure: ConnectionFailureDiagnostic?
    var connectionDuration: TimeInterval?
    var automaticReconnectCount: Int
    var events: [ConnectionDiagnosticEvent]

    static let empty = ConnectionDiagnosticsSnapshot(
        currentAttemptIdentifier: nil,
        displayPath: nil,
        displayStage: nil,
        displayedFailure: nil,
        mostRecentFailure: nil,
        currentAttemptFirstFailure: nil,
        connectionDuration: nil,
        automaticReconnectCount: 0,
        events: []
    )
}

/// 值类型连接记录器。每次尝试按路径保存独立进度；失败先锁存，最终展示哪一路由现有竞速决策指定。
struct ConnectionDiagnosticsRecorder {
    private struct LegState {
        var stage: ConnectionStage
        var failure: ConnectionFailureDiagnostic?
        var isCancelled = false
        var lastChangeSequence: UInt64
    }

    private struct Attempt {
        let identifier: UInt64
        let startedAt: Date
        var legs: [SessionConnectionPath: LegState] = [:]
        var firstFailure: ConnectionFailureDiagnostic?
    }

    private static let eventCapacity = 20
    private var nextAttemptIdentifier: UInt64 = 0
    private var changeSequence: UInt64 = 0
    private var currentAttempt: Attempt?
    private var displayedFailure: ConnectionFailureDiagnostic?
    private var mostRecentFailure: ConnectionFailureDiagnostic?
    private var connectionDuration: TimeInterval?
    private var automaticReconnectCount = 0
    private var events: [ConnectionDiagnosticEvent] = []

    var snapshot: ConnectionDiagnosticsSnapshot {
        let displayLeg = currentDisplayLeg
        return ConnectionDiagnosticsSnapshot(
            currentAttemptIdentifier: currentAttempt?.identifier,
            displayPath: displayLeg?.key,
            displayStage: displayLeg?.value.stage,
            displayedFailure: displayedFailure,
            mostRecentFailure: mostRecentFailure,
            currentAttemptFirstFailure: currentAttempt?.firstFailure,
            connectionDuration: connectionDuration,
            automaticReconnectCount: automaticReconnectCount,
            events: events
        )
    }

    private var currentDisplayLeg: (key: SessionConnectionPath, value: LegState)? {
        guard let attempt = currentAttempt else { return nil }
        let activeLegs = attempt.legs.filter { !$0.value.isCancelled && $0.value.failure == nil }
        let candidates = activeLegs.isEmpty
            ? attempt.legs.filter { !$0.value.isCancelled }
            : activeLegs
        return candidates.max { lhs, rhs in
            if lhs.value.stage.progressRank == rhs.value.stage.progressRank {
                return lhs.value.lastChangeSequence < rhs.value.lastChangeSequence
            }
            return lhs.value.stage.progressRank < rhs.value.stage.progressRank
        }
    }

    mutating func beginAttempt(
        path: SessionConnectionPath,
        at timestamp: Date,
        preserveDisplayedFailure: Bool = false
    ) {
        nextAttemptIdentifier &+= 1
        currentAttempt = Attempt(identifier: nextAttemptIdentifier, startedAt: timestamp)
        connectionDuration = nil
        if !preserveDisplayedFailure {
            displayedFailure = nil
        }
        startLeg(path: path, at: timestamp, result: .started)
    }

    mutating func startLeg(
        path: SessionConnectionPath,
        at timestamp: Date,
        result: ConnectionDiagnosticEventResult = .inProgress
    ) {
        guard currentAttempt != nil else {
            beginAttempt(path: path, at: timestamp)
            return
        }
        if currentAttempt?.legs[path] != nil {
            return
        }
        changeSequence &+= 1
        currentAttempt?.legs[path] = LegState(
            stage: .initial(for: path),
            lastChangeSequence: changeSequence
        )
        appendEvent(path: path, stage: .initial(for: path), result: result, at: timestamp)
    }

    mutating func advance(
        path: SessionConnectionPath,
        to stage: ConnectionStage,
        at timestamp: Date
    ) {
        guard let attempt = currentAttempt,
              var leg = attempt.legs[path],
              !leg.isCancelled,
              leg.failure == nil,
              stage != .operational,
              stage.progressRank >= leg.stage.progressRank,
              stage != leg.stage else {
            return
        }
        changeSequence &+= 1
        leg.stage = stage
        leg.lastChangeSequence = changeSequence
        currentAttempt?.legs[path] = leg
        appendEvent(path: path, stage: stage, result: .inProgress, at: timestamp)
    }

    mutating func cancelOtherLegs(winner: SessionConnectionPath) {
        guard var attempt = currentAttempt else { return }
        for path in attempt.legs.keys where path != winner {
            attempt.legs[path]?.isCancelled = true
        }
        currentAttempt = attempt
    }

    mutating func recordFailure(
        path: SessionConnectionPath,
        reason: String,
        at timestamp: Date
    ) {
        if currentAttempt == nil {
            beginAttempt(path: path, at: timestamp)
        }
        if currentAttempt?.legs[path] == nil {
            startLeg(path: path, at: timestamp)
        }
        guard let attempt = currentAttempt,
              let leg = attempt.legs[path],
              leg.failure == nil else {
            return
        }
        let failure = ConnectionFailureDiagnostic(
            timestamp: timestamp,
            attemptIdentifier: attempt.identifier,
            path: path,
            stage: leg.stage,
            reason: reason
        )
        currentAttempt?.legs[path]?.failure = failure
        if currentAttempt?.firstFailure == nil {
            currentAttempt?.firstFailure = failure
        }
        mostRecentFailure = failure
        appendEvent(path: path, stage: leg.stage, result: .failed(reason), at: timestamp)
    }

    /// 最终展示失败必须显式指定路径，与 ConnectionRacePlanner 选出的错误原因保持同源。
    mutating func presentFailure(
        path: SessionConnectionPath,
        reason: String,
        at timestamp: Date
    ) {
        recordFailure(path: path, reason: reason, at: timestamp)
        guard let failure = currentAttempt?.legs[path]?.failure else { return }
        displayedFailure = failure
    }

    mutating func clearDisplayedFailure() {
        displayedFailure = nil
    }

    mutating func markOperational(
        path: SessionConnectionPath,
        attemptIdentifier: UInt64? = nil,
        at timestamp: Date
    ) {
        guard let attempt = currentAttempt,
              attemptIdentifier == nil || attempt.identifier == attemptIdentifier,
              var leg = attempt.legs[path],
              !leg.isCancelled,
              leg.failure == nil,
              leg.stage != .operational else {
            return
        }
        changeSequence &+= 1
        leg.stage = .operational
        leg.lastChangeSequence = changeSequence
        currentAttempt?.legs[path] = leg
        connectionDuration = max(0, timestamp.timeIntervalSince(attempt.startedAt))
        appendEvent(path: path, stage: .operational, result: .succeeded, at: timestamp)
    }

    mutating func recordAutomaticReconnect(at timestamp: Date) {
        automaticReconnectCount += 1
        guard let displayLeg = currentDisplayLeg else { return }
        appendEvent(
            path: displayLeg.key,
            stage: displayLeg.value.stage,
            result: .automaticReconnect(automaticReconnectCount),
            at: timestamp
        )
    }

    private mutating func appendEvent(
        path: SessionConnectionPath,
        stage: ConnectionStage,
        result: ConnectionDiagnosticEventResult,
        at timestamp: Date
    ) {
        guard let attemptIdentifier = currentAttempt?.identifier else { return }
        events.append(
            ConnectionDiagnosticEvent(
                timestamp: timestamp,
                attemptIdentifier: attemptIdentifier,
                path: path,
                stage: stage,
                result: result
            )
        )
        if events.count > Self.eventCapacity {
            events.removeFirst(events.count - Self.eventCapacity)
        }
    }
}

/// 最近一个采样窗口内收到的视频字节数；会话层在既有统计锁内调用。
struct ReceivedVideoBitrateMeter {
    private var receivedBytes: UInt64 = 0

    mutating func recordVideoBytes(_ byteCount: Int) {
        guard byteCount > 0 else { return }
        receivedBytes += UInt64(byteCount)
    }

    mutating func consumeSample(elapsedSeconds: TimeInterval = 1.0) -> Double {
        defer { receivedBytes = 0 }
        guard elapsedSeconds > 0 else { return 0 }
        return Double(receivedBytes) * 8.0 / elapsedSeconds / 1_000_000.0
    }
}

struct ConnectionDiagnosticReport {
    let generatedAt: Date
    let appVersion: String
    let buildNumber: String
    let systemVersion: String
    let deviceModel: String
    let currentPath: String
    let roundTripTime: String
    let framesPerSecond: Int
    let receiveBitrateMbps: Double
    let audioStatistics: MacAudioPlaybackStatistics
    let codecAndRefreshRate: String
    let virtualDisplaySize: String
    let relayHost: String
    let relayStatus: String
    let lastKnownMacState: String
    let automaticReconnectCount: Int
    let connectionDuration: TimeInterval?
    let events: [ConnectionDiagnosticEvent]
}

enum ConnectionDiagnosticsTextBuilder {
    static func makeText(
        report: ConnectionDiagnosticReport,
        sensitiveValues: [String]
    ) -> String {
        let relaySummary = relayAddressSummary(report.relayHost)
        var lines = [
            String(localized: "Koala 连接诊断"),
            String(localized: "生成时间：\(eventTimestamp(report.generatedAt))"),
            String(localized: "App 版本：\(report.appVersion)（构建号 \(report.buildNumber)）"),
            String(localized: "iOS 版本：\(report.systemVersion)"),
            String(localized: "机型：\(report.deviceModel)"),
            String(localized: "当前路径：\(report.currentPath)"),
            String(localized: "往返延迟：\(report.roundTripTime)"),
            String(localized: "帧率：\(String(report.framesPerSecond)) fps"),
            String(localized: "接收码率：\(formatBitrate(report.receiveBitrateMbps))"),
            String(localized: "Mac 声音：\(report.audioStatistics.displayText)"),
            String(localized: "编码与刷新率：\(report.codecAndRefreshRate)"),
            String(localized: "显示器尺寸：\(report.virtualDisplaySize)"),
            String(localized: "中继地址：\(relaySummary)"),
            String(localized: "中继状态：\(relayStatusSummary(report.relayStatus))"),
            String(localized: "最近一次已知的 Mac 状态：\(report.lastKnownMacState)"),
            String(localized: "本次运行自动重连次数：\(String(report.automaticReconnectCount))"),
            String(localized: "本次连接耗时：\(report.connectionDuration.map(formatDuration) ?? "--")"),
            String(localized: "最近连接事件（最多 20 条）：")
        ]
        if report.events.isEmpty {
            lines.append(String(localized: "无"))
        } else {
            for event in report.events.suffix(20) {
                lines.append(
                    "\(eventTimestamp(event.timestamp)) | \(event.path.localizedTitle) | \(event.stage.displayTitle) | \(event.result.displayText)"
                )
            }
        }
        return redact(
            lines.joined(separator: "\n"),
            sensitiveValues: sensitiveValues,
            additionalLiteralsToHide: relayLiteralCandidates(report.relayHost)
        )
    }

    /// 导出中继地址时只保留白名单摘要：未配置、已配置，以及地址是否使用 wss（或非回环 ws）；
    /// 不回显主机名、路径、端口或查询参数。
    static func relayAddressSummary(_ rawValue: String) -> String {
        let trimmed = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let notConfigured = String(localized: "未配置")
        guard !trimmed.isEmpty, trimmed != notConfigured else {
            return notConfigured
        }
        let lowered = trimmed.lowercased()
        if lowered.hasPrefix("wss://") {
            return String(localized: "已配置（wss）")
        }
        if lowered.hasPrefix("ws://") {
            return String(localized: "已配置（ws）")
        }
        return String(localized: "已配置")
    }

    /// 中继状态字段只允许已知固定文案与带数字的固定模板，其余一律收敛为「未知」。
    /// 状态文字和这里比对的文字都是手机当前语言的版本（`relayStatusDisplayText`）。
    static func relayStatusSummary(_ rawValue: String) -> String {
        let trimmed = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        var fixedValues: Set<String> = [
            String(localized: "未配置"),
            String(localized: "已配置（待命）"),
            String(localized: "正在连接中继…"),
            String(localized: "已通过中继连接"),
            RelayConnectionError.macOffline.localizedText,
            RelayConnectionError.unauthorizedToken.localizedText,
            RelayConnectionError.invalidRoomIdentifier.localizedText,
            RelayConnectionError.roomLimitExceeded.localizedText,
            RelayConnectionError.payloadOrBacklogTooLarge.localizedText,
            RelayConnectionError.dataBeforePaired.localizedText,
            RelayConnectionError.unreachable(nil).localizedText,
            RelayConnectionError.notConfigured.localizedText
        ]
        for path in SessionConnectionPath.allCases {
            fixedValues.insert(String(localized: "待命（当前走\(path.localizedTitle)）"))
        }
        if fixedValues.contains(trimmed) {
            return trimmed
        }
        // 带数字的模板：取出文字里的每一段数字，按它重新生成模板文字，完全一致才保留。
        for digits in trimmed.split(whereSeparator: { !$0.isASCII || !$0.isNumber }) {
            guard let code = Int(digits) else { continue }
            if (100...599).contains(code),
               RelayConnectionError.unexpectedHTTPStatus(code).localizedText == trimmed {
                return trimmed
            }
            if RelayConnectionError.unexpectedCloseCode(code).localizedText == trimmed {
                return trimmed
            }
        }
        return String(localized: "未知")
    }

    /// 如果中继原始值里带有主机名或地址，导出文本中任何位置出现它都要隐藏。
    private static func relayLiteralCandidates(_ rawRelayHost: String) -> [String] {
        let trimmed = rawRelayHost.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != String(localized: "未配置") else { return [] }
        var candidates: [String] = [trimmed]
        if let components = URLComponents(string: trimmed) {
            if let host = components.host, !host.isEmpty {
                candidates.append(host)
                if let port = components.port {
                    candidates.append("\(host):\(port)")
                }
            }
        } else if let hostPart = trimmed.split(separator: ":", maxSplits: 1).first, !hostPart.isEmpty {
            candidates.append(String(hostPart))
        }
        return candidates.filter { $0.count >= 3 }
    }

    static func redact(
        _ text: String,
        sensitiveValues: [String],
        additionalLiteralsToHide: [String] = []
    ) -> String {
        var result = LogRedaction.redact(
            text,
            placeholder: String(localized: "[已隐藏]"),
            sensitiveValues: additionalLiteralsToHide + sensitiveValues,
            expandSensitiveValueVariants: true
        )
        // 最终兜底：无论各字段内容如何变化，整段导出文本最后再经过一次统一脱敏。
        result = LogRedaction.redact(result, placeholder: String(localized: "[已隐藏]"))
        return result
    }

    static func formatBitrate(_ value: Double) -> String {
        String(format: "%.2f Mbps", max(0, value))
    }

    static func formatDuration(_ value: TimeInterval) -> String {
        let seconds = String(format: value < 10 ? "%.2f" : "%.1f", max(0, value))
        return String(localized: "\(seconds) 秒")
    }

    static func relativeFailureTime(since timestamp: Date, now: Date) -> String {
        let elapsed = max(0, now.timeIntervalSince(timestamp))
        if elapsed < 5 {
            return String(localized: "刚刚")
        }
        if elapsed < 60 {
            return String(localized: "\(String(Int(elapsed))) 秒前")
        }
        if elapsed < 3_600 {
            return String(localized: "\(String(Int(elapsed / 60))) 分钟前")
        }
        return String(localized: "\(String(Int(elapsed / 3_600))) 小时前")
    }

    private static func eventTimestamp(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: date)
    }
}
