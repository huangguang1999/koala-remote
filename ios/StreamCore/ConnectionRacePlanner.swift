import Foundation
import KoalaShared

/// 单次连接竞速中的候选链路（USB 走独立本机监听通道，不参与外呼竞速）。
internal enum ConnectionRaceLeg: String, Equatable, Hashable, Sendable {
    case lan
    case relay

    var sessionConnectionPath: SessionConnectionPath {
        switch self {
        case .lan:
            return .lan
        case .relay:
            return .relay
        }
    }
}

/// 连接失败后的重试策略：
/// - `standard`：常规传输断开/超时，沿用既有快速重连与退避；
/// - `exponentialBackoff`：收到中继 `4404`（Mac 不在线）或 `4429`（房间连接数/速率超限），必须跳过紧循环直接按指数退避并立即向用户显示中文原因；
/// - `manualOnly`：收到中继 HTTP `401`（令牌错误）、`400`（房间号格式无效）、`1008`（配对前发数据）或未配置中继等确定性配置错误，停止自动重试并展示中文原因。
internal enum ConnectionFailureRetryPolicy: Equatable, Sendable {
    case standard
    case exponentialBackoff
    case manualOnly

    static func fromRelayError(_ error: RelayConnectionError) -> ConnectionFailureRetryPolicy {
        switch error {
        case .macOffline, .roomLimitExceeded:
            return .exponentialBackoff
        case .unauthorizedToken, .invalidRoomIdentifier, .dataBeforePaired, .notConfigured:
            return .manualOnly
        case .payloadOrBacklogTooLarge, .unexpectedHTTPStatus, .unexpectedCloseCode, .unreachable:
            return .standard
        }
    }
}

/// 单条候选链路的失败快照。
internal struct ConnectionRaceFailureRecord: Equatable, Sendable {
    let leg: ConnectionRaceLeg
    let message: String
    let retryPolicy: ConnectionFailureRetryPolicy
    let isAuthenticationOrProtocolRejection: Bool

    init(
        leg: ConnectionRaceLeg,
        message: String,
        retryPolicy: ConnectionFailureRetryPolicy = .standard,
        isAuthenticationOrProtocolRejection: Bool = false
    ) {
        self.leg = leg
        self.message = message
        self.retryPolicy = retryPolicy
        self.isAuthenticationOrProtocolRejection = isAuthenticationOrProtocolRejection
    }
}

/// `ConnectionRacePlanner` 输出的纯状态机动作，由 `KoalaSessionClient` 执行真实网络与定时器副作用。
internal enum ConnectionRaceAction: Equatable, Sendable {
    case startLeg(attemptIdentifier: UInt64, leg: ConnectionRaceLeg)
    case scheduleRelayFallbackTimer(attemptIdentifier: UInt64, delaySeconds: TimeInterval)
    case cancelRelayFallbackTimer(attemptIdentifier: UInt64)
    case cancelLeg(attemptIdentifier: UInt64, leg: ConnectionRaceLeg)
    case promoteWinner(attemptIdentifier: UInt64, leg: ConnectionRaceLeg)
    case failAttempt(attemptIdentifier: UInt64, leg: ConnectionRaceLeg, message: String, retryPolicy: ConnectionFailureRetryPolicy)
}

/// 局域网与跨网中继连接路径竞速状态机：
/// 1. 每次发起连接分配单调递增的 `attemptIdentifier`，任何旧 attempt 的晚到回调一律丢弃；
/// 2. 未启用 `--force-relay` 且配置了中继时，先发起局域网连接并启动 `300 ms` 计时器：
///    - 若 `300 ms` 内局域网完成 TLS + HMAC 双向认证，立即取消计时器并采用局域网；
///    - 若 `300 ms` 内局域网提前失败，立即取消计时器并拉起中继，不空等剩余时间；
///    - 若 `300 ms` 到期局域网仍未完成双向认证，并发拉起中继，谁先完成双向认证采用谁并立即取消另一路；
/// 3. 启用 `--force-relay` 时跳过局域网只走中继（未配置中继时直接报中文未配置错误）。
internal struct ConnectionRacePlanner: Sendable {
    static let defaultRelayFallbackDelaySeconds: TimeInterval = 0.300

    struct AttemptSnapshot: Equatable, Sendable {
        let attemptIdentifier: UInt64
        let startedLegs: Set<ConnectionRaceLeg>
        let failedLegs: Set<ConnectionRaceLeg>
        let winningLeg: ConnectionRaceLeg?
        let isRelayTimerScheduled: Bool
        let isTerminalFailureResolved: Bool
    }

    private struct AttemptContext: Sendable {
        let attemptIdentifier: UInt64
        let canAttemptLAN: Bool
        let hasRelayConfiguration: Bool
        let forceRelay: Bool
        var startedLegs: Set<ConnectionRaceLeg> = []
        var failedLegs: [ConnectionRaceLeg: ConnectionRaceFailureRecord] = [:]
        var winningLeg: ConnectionRaceLeg?
        var isRelayTimerScheduled: Bool = false
        var isTerminalFailureResolved: Bool = false
    }

    let relayFallbackDelaySeconds: TimeInterval
    private(set) var currentAttemptIdentifier: UInt64 = 0
    private var activeAttempt: AttemptContext?

    init(relayFallbackDelaySeconds: TimeInterval = ConnectionRacePlanner.defaultRelayFallbackDelaySeconds) {
        self.relayFallbackDelaySeconds = max(0.01, relayFallbackDelaySeconds)
    }

    var activeAttemptSnapshot: AttemptSnapshot? {
        guard let attempt = activeAttempt else { return nil }
        return AttemptSnapshot(
            attemptIdentifier: attempt.attemptIdentifier,
            startedLegs: attempt.startedLegs,
            failedLegs: Set(attempt.failedLegs.keys),
            winningLeg: attempt.winningLeg,
            isRelayTimerScheduled: attempt.isRelayTimerScheduled,
            isTerminalFailureResolved: attempt.isTerminalFailureResolved
        )
    }

    /// 使当前正在进行的竞速失效并推进单调递增 `attemptIdentifier`，供断开连接、USB 抢占或切换目标前调用。
    @discardableResult
    mutating func invalidateCurrentAttempt() -> UInt64 {
        currentAttemptIdentifier &+= 1
        activeAttempt = nil
        return currentAttemptIdentifier
    }

    mutating func beginAttempt(
        canAttemptLAN: Bool,
        hasRelayConfiguration: Bool,
        forceRelay: Bool
    ) -> (attemptIdentifier: UInt64, actions: [ConnectionRaceAction]) {
        currentAttemptIdentifier &+= 1
        let attemptID = currentAttemptIdentifier
        var context = AttemptContext(
            attemptIdentifier: attemptID,
            canAttemptLAN: canAttemptLAN,
            hasRelayConfiguration: hasRelayConfiguration,
            forceRelay: forceRelay
        )

        if forceRelay {
            guard hasRelayConfiguration else {
                context.isTerminalFailureResolved = true
                activeAttempt = context
                return (
                    attemptID,
                    [
                        .failAttempt(
                            attemptIdentifier: attemptID,
                            leg: .relay,
                            message: RelayConnectionError.notConfigured.userFacingMessage,
                            retryPolicy: .manualOnly
                        )
                    ]
                )
            }
            context.startedLegs.insert(.relay)
            activeAttempt = context
            return (attemptID, [.startLeg(attemptIdentifier: attemptID, leg: .relay)])
        }

        if !canAttemptLAN {
            if hasRelayConfiguration {
                context.startedLegs.insert(.relay)
                activeAttempt = context
                return (attemptID, [.startLeg(attemptIdentifier: attemptID, leg: .relay)])
            } else {
                context.startedLegs.insert(.lan)
                activeAttempt = context
                return (attemptID, [.startLeg(attemptIdentifier: attemptID, leg: .lan)])
            }
        }

        context.startedLegs.insert(.lan)
        var actions: [ConnectionRaceAction] = [
            .startLeg(attemptIdentifier: attemptID, leg: .lan)
        ]
        if hasRelayConfiguration {
            context.isRelayTimerScheduled = true
            actions.append(
                .scheduleRelayFallbackTimer(
                    attemptIdentifier: attemptID,
                    delaySeconds: relayFallbackDelaySeconds
                )
            )
        }
        activeAttempt = context
        return (attemptID, actions)
    }

    mutating func handleRelayFallbackTimerFired(attemptIdentifier: UInt64) -> [ConnectionRaceAction] {
        guard var context = activeAttempt,
              context.attemptIdentifier == attemptIdentifier,
              context.winningLeg == nil,
              !context.isTerminalFailureResolved else {
            return []
        }
        context.isRelayTimerScheduled = false
        guard context.hasRelayConfiguration,
              !context.startedLegs.contains(.relay) else {
            activeAttempt = context
            return []
        }
        context.startedLegs.insert(.relay)
        activeAttempt = context
        return [.startLeg(attemptIdentifier: attemptIdentifier, leg: .relay)]
    }

    mutating func handleLegAuthenticated(
        attemptIdentifier: UInt64,
        leg: ConnectionRaceLeg
    ) -> [ConnectionRaceAction] {
        guard var context = activeAttempt,
              context.attemptIdentifier == attemptIdentifier,
              context.winningLeg == nil,
              !context.isTerminalFailureResolved,
              context.startedLegs.contains(leg),
              context.failedLegs[leg] == nil else {
            return []
        }

        context.winningLeg = leg
        var actions: [ConnectionRaceAction] = []
        if context.isRelayTimerScheduled {
            context.isRelayTimerScheduled = false
            actions.append(.cancelRelayFallbackTimer(attemptIdentifier: attemptIdentifier))
        }
        for candidate in [ConnectionRaceLeg.lan, .relay]
        where candidate != leg && context.startedLegs.contains(candidate) && context.failedLegs[candidate] == nil {
            actions.append(.cancelLeg(attemptIdentifier: attemptIdentifier, leg: candidate))
        }
        actions.append(.promoteWinner(attemptIdentifier: attemptIdentifier, leg: leg))
        activeAttempt = context
        return actions
    }

    mutating func handleLegFailed(
        attemptIdentifier: UInt64,
        failure: ConnectionRaceFailureRecord
    ) -> [ConnectionRaceAction] {
        guard var context = activeAttempt,
              context.attemptIdentifier == attemptIdentifier,
              context.winningLeg == nil,
              !context.isTerminalFailureResolved,
              context.startedLegs.contains(failure.leg),
              context.failedLegs[failure.leg] == nil else {
            return []
        }

        context.failedLegs[failure.leg] = failure
        var actions: [ConnectionRaceAction] = []

        // 局域网在 300 ms 窗口内提前失败：立即取消等待计时器并启动中继链路。
        if failure.leg == .lan,
           context.hasRelayConfiguration,
           !context.startedLegs.contains(.relay) {
            if context.isRelayTimerScheduled {
                context.isRelayTimerScheduled = false
                actions.append(.cancelRelayFallbackTimer(attemptIdentifier: attemptIdentifier))
            }
            context.startedLegs.insert(.relay)
            actions.append(.startLeg(attemptIdentifier: attemptIdentifier, leg: .relay))
            activeAttempt = context
            return actions
        }

        let remainingInFlightLegs = context.startedLegs.subtracting(context.failedLegs.keys)
        if !remainingInFlightLegs.isEmpty {
            activeAttempt = context
            return actions
        }

        context.isTerminalFailureResolved = true
        if context.isRelayTimerScheduled {
            context.isRelayTimerScheduled = false
            actions.append(.cancelRelayFallbackTimer(attemptIdentifier: attemptIdentifier))
        }

        let chosenFailure = Self.selectPrimaryFailure(from: context.failedLegs)
        let mergedPolicy = Self.mergeRetryPolicies(
            lanPolicy: context.failedLegs[.lan]?.retryPolicy,
            relayPolicy: context.failedLegs[.relay]?.retryPolicy
        )
        actions.append(
            .failAttempt(
                attemptIdentifier: attemptIdentifier,
                leg: chosenFailure.leg,
                message: chosenFailure.message,
                retryPolicy: mergedPolicy
            )
        )
        activeAttempt = context
        return actions
    }

    private static func selectPrimaryFailure(
        from failedLegs: [ConnectionRaceLeg: ConnectionRaceFailureRecord]
    ) -> ConnectionRaceFailureRecord {
        if let lanFailure = failedLegs[.lan], let relayFailure = failedLegs[.relay] {
            if lanFailure.isAuthenticationOrProtocolRejection && relayFailure.retryPolicy != .manualOnly {
                return lanFailure
            }
            return relayFailure
        }
        if let relayFailure = failedLegs[.relay] {
            return relayFailure
        }
        return failedLegs[.lan]!
    }

    private static func mergeRetryPolicies(
        lanPolicy: ConnectionFailureRetryPolicy?,
        relayPolicy: ConnectionFailureRetryPolicy?
    ) -> ConnectionFailureRetryPolicy {
        if let relayPolicy = relayPolicy {
            return relayPolicy
        }
        return lanPolicy ?? .standard
    }
}
