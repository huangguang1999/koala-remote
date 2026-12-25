import Foundation
import KoalaShared

@MainActor
extension KoalaSessionClient {
    public var formattedRTTDisplayText: String {
        guard hasMeasuredRTT else { return "-- ms" }
        if latestRTTMilliseconds < 10.0 {
            return String(format: "%.1f ms", latestRTTMilliseconds)
        }
        return "\(Int(latestRTTMilliseconds.rounded())) ms"
    }

    var formattedReceiveBitrateDisplayText: String {
        ConnectionDiagnosticsTextBuilder.formatBitrate(liveReceiveBitrateMbps)
    }

    var macAudioStatisticsDisplayText: String {
        macAudioStatistics.displayText
    }

    var macAudioStatisticsCompactDisplayText: String {
        String(localized: "\(String(macAudioStatistics.receivedFrameCount)) 帧 · \(String(macAudioStatistics.bufferedMilliseconds)) ms · 断续 \(String(macAudioStatistics.interruptionCount)) 次")
    }

    var mostRecentFailureDisplayText: String? {
        guard let failure = connectionDiagnosticsSnapshot.mostRecentFailure else { return nil }
        let relative = ConnectionDiagnosticsTextBuilder.relativeFailureTime(since: failure.timestamp, now: Date())
        return "\(failure.path.localizedTitle) · \(failure.stage.displayTitle) · \(failure.reason) · \(relative)"
    }

    /// 供状态栏与连接页紧凑展示的「路径 · RTT」摘要（如 `中继 · 28 ms`、`局域网 · 4.2 ms`、`USB · 1.1 ms`）。
    public var connectionPathAndRTTSummaryText: String? {
        guard let path = activeConnectionPath else { return nil }
        return "\(path.localizedTitle) · \(formattedRTTDisplayText)"
    }

    public var effectiveRelayConfiguration: RelayConfiguration? {
        if let activeRelay = activeCredentials?.relayConfiguration {
            return activeRelay
        }
        if let active = activeCredentials,
           let matched = hostStore.savedHosts.first(where: {
               $0.id == SavedHostStore.hostIdentifier(for: active)
                   && $0.secretKeyHex.caseInsensitiveCompare(active.secretKeyHex) == .orderedSame
           })?.relayConfiguration {
            return matched
        }
        if activeCredentials != nil {
            return nil
        }
        return hostStore.mostRecentCredentials?.relayConfiguration
    }

    /// 供设置页安全展示的中继服务器主机名（绝不包含令牌、路径或房间号）。
    public var relayHostDisplayText: String {
        effectiveRelayConfiguration?.hostName ?? String(localized: "未配置")
    }

    /// 供设置页安全展示的中继连接状态（绝不包含令牌）。
    public var relayStatusDisplayText: String {
        guard effectiveRelayConfiguration != nil else {
            if let relayError = lastRelayConnectionError {
                return relayError.localizedText
            }
            return String(localized: "未配置")
        }
        if connectionState.isConnected {
            if activeConnectionPath == .relay {
                return String(localized: "已通过中继连接")
            }
            if let path = activeConnectionPath {
                return String(localized: "待命（当前走\(path.localizedTitle)）")
            }
        }
        if isRelayLegInFlight {
            return String(localized: "正在连接中继…")
        }
        if let relayError = lastRelayConnectionError {
            return relayError.localizedText
        }
        return String(localized: "已配置（待命）")
    }

    public static let phoneNetworkUnavailableMessage = String(localized: "手机没有网络连接：恢复网络后会自动重连")

    public var isPhoneNetworkUnavailable: Bool {
        lastObservedPathSnapshot?.isNetworkUnavailable ?? false
    }

    public var usbListeningBannerTitle: String {
        if isPhoneNetworkUnavailable {
            return String(localized: "等待手机恢复网络")
        }
        if isLANBackoffReconnectActive {
            if effectiveRelayConfiguration != nil {
                let onlyRetriesRelay = forceRelayMode
                    || (!isSimulatorEnvironment && recentDirectConnectCredentials?.isLoopbackHost == true)
                if onlyRetriesRelay {
                    return String(localized: "正在经中继重试连接…")
                }
                return String(localized: "正在重试连接（局域网 / 中继）…")
            }
            return String(localized: "正在重试局域网连接…")
        }
        return String(localized: "等待 Mac 通过 USB 连接…")
    }

    public var usbListeningBannerSubtitle: String {
        if isPhoneNetworkUnavailable {
            return Self.phoneNetworkUnavailableMessage
        }
        if isLANBackoffReconnectActive {
            return String(localized: "也可以插上数据线走 USB")
        }
        if isFallbackToUSBFromDirectConnect {
            return String(localized: "局域网没连上：可以点上方「重试」再试一次，或插上数据线走 USB")
        }
        return String(localized: "请确认数据线已连接，并且 Mac 上的 Koala 正在运行")
    }

    public static let accessibilityPermissionBannerText =
        String(localized: "Mac 缺少辅助功能权限，触控和键盘不会生效。请在 Mac 的「系统设置 → 隐私与安全性 → 辅助功能」（macOS 27 起叫「设备控制和数据访问」）里打开 Koala；如果是在终端里运行 koala-mac，就打开「终端」。")

    public var shouldShowAccessibilityPermissionBanner: Bool {
        guard let status = macStatus else { return false }
        return (!status.isAccessibilityTrusted || !status.hasPostEventAccess) && !isAccessibilityBannerDismissed
    }

    public var shouldShowMacLockedBanner: Bool {
        macStatus?.isScreenLocked == true
    }
}
