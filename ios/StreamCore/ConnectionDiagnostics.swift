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
            return "连接 Mac"
        case .connectingRelay:
            return "连接中继服务器"
        case .waitingForMac:
            return "等待 Mac 上线"
        case .waitingForUSB:
            return "等待 Mac 经 USB 连入"
        case .authenticating:
            return "端到端认证"
        case .waitingForFirstFrame:
            return "等待首帧"
        case .operational:
            return "可操作"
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
            return "开始"
        case .inProgress:
            return "进行中"
        case .succeeded:
            return "成功"
        case .failed(let reason):
            return "失败：\(reason)"
        case .automaticReconnect(let count):
            return "第 \(count) 次自动重连"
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
            "Koala 连接诊断",
            "生成时间：\(eventTimestamp(report.generatedAt))",
            "App 版本：\(report.appVersion)（构建号 \(report.buildNumber)）",
            "iOS 版本：\(report.systemVersion)",
            "机型：\(report.deviceModel)",
            "当前路径：\(report.currentPath)",
            "往返延迟：\(report.roundTripTime)",
            "帧率：\(report.framesPerSecond) fps",
            "接收码率：\(formatBitrate(report.receiveBitrateMbps))",
            "Mac 声音：\(report.audioStatistics.displayText)",
            "编码与刷新率：\(report.codecAndRefreshRate)",
            "显示器尺寸：\(report.virtualDisplaySize)",
            "中继地址：\(relaySummary)",
            "中继状态：\(relayStatusSummary(report.relayStatus))",
            "最近一次已知的 Mac 状态：\(report.lastKnownMacState)",
            "本次运行自动重连次数：\(report.automaticReconnectCount)",
            "本次连接耗时：\(report.connectionDuration.map(formatDuration) ?? "--")",
            "最近连接事件（最多 20 条）："
        ]
        if report.events.isEmpty {
            lines.append("无")
        } else {
            for event in report.events.suffix(20) {
                lines.append(
                    "\(eventTimestamp(event.timestamp)) | \(event.path.displayTitle) | \(event.stage.displayTitle) | \(event.result.displayText)"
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
        guard !trimmed.isEmpty, trimmed != "未配置" else {
            return "未配置"
        }
        let lowered = trimmed.lowercased()
        if lowered.hasPrefix("wss://") {
            return "已配置（wss）"
        }
        if lowered.hasPrefix("ws://") {
            return "已配置（ws）"
        }
        return "已配置"
    }

    /// 中继状态字段只允许已知固定文案与带数字的固定模板，其余一律收敛为「未知」。
    static func relayStatusSummary(_ rawValue: String) -> String {
        let trimmed = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let fixedValues: Set<String> = [
            "未配置",
            "待命（当前走USB）",
            "待命（当前走局域网）",
            "待命（当前走中继）",
            "已配置（待命）",
            "正在连接中继…",
            "已通过中继连接",
            "Mac 不在线：中继上没有这台 Mac",
            "中继令牌错误",
            "中继请求无效：房间号格式不正确",
            "中继繁忙：当前房间的连接数已达上限，请稍后重试",
            "中继连接已断开：单条消息或转发积压超过上限",
            "中继协议错误：配对完成前发送了数据（1008）",
            "连不上中继服务器",
            "未配置中继服务器：请先在 Mac 端配置中继并同步配对信息"
        ]
        if fixedValues.contains(trimmed) {
            return trimmed
        }
        if trimmed.hasPrefix("连不上中继服务器（HTTP ") && trimmed.hasSuffix("）"),
           let code = Int(trimmed.dropFirst("连不上中继服务器（HTTP ".count).dropLast()),
           (100...599).contains(code) {
            return trimmed
        }
        if trimmed.hasPrefix("中继连接已断开（代码 "),
           trimmed.hasSuffix("）"),
           let code = Int(trimmed.dropFirst("中继连接已断开（代码 ".count).dropLast()) {
            return "中继连接已断开（代码 \(code)）"
        }
        return "未知"
    }

    /// 如果中继原始值里带有主机名或地址，导出文本中任何位置出现它都要隐藏。
    private static func relayLiteralCandidates(_ rawRelayHost: String) -> [String] {
        let trimmed = rawRelayHost.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != "未配置" else { return [] }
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
            placeholder: "[已隐藏]",
            sensitiveValues: additionalLiteralsToHide + sensitiveValues,
            expandSensitiveValueVariants: true
        )
        // 最终兜底：无论各字段内容如何变化，整段导出文本最后再经过一次统一脱敏。
        result = LogRedaction.redact(result, placeholder: "[已隐藏]")
        return result
    }

    static func formatBitrate(_ value: Double) -> String {
        String(format: "%.2f Mbps", max(0, value))
    }

    static func formatDuration(_ value: TimeInterval) -> String {
        if value < 10 {
            return String(format: "%.2f 秒", max(0, value))
        }
        return String(format: "%.1f 秒", max(0, value))
    }

    static func relativeFailureTime(since timestamp: Date, now: Date) -> String {
        let elapsed = max(0, now.timeIntervalSince(timestamp))
        if elapsed < 5 {
            return "刚刚"
        }
        if elapsed < 60 {
            return "\(Int(elapsed)) 秒前"
        }
        if elapsed < 3_600 {
            return "\(Int(elapsed / 60)) 分钟前"
        }
        return "\(Int(elapsed / 3_600)) 小时前"
    }

    private static func eventTimestamp(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: date)
    }
}
