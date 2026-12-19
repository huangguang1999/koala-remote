import Foundation
import AppKit
import Network
import CoreGraphics
import CoreImage
import CoreVideo
import KoalaShared

public enum ProbeDesktopSwipeParseError: Error, LocalizedError, Equatable {
    case invalidDirection(String)

    public var errorDescription: String? {
        switch self {
        case .invalidDirection(let rawValue):
            return "参数 --send-desktop-swipe 的方向无效：\(rawValue)（可选：previous-space、next-space、mission-control、app-expose）"
        }
    }
}

public struct ProbeRightHoldMenuConfiguration: Equatable, Sendable {
    public let holdDurationMilliseconds: Int
    public let downwardDragPoints: Double

    public init(holdDurationMilliseconds: Int, downwardDragPoints: Double) {
        self.holdDurationMilliseconds = holdDurationMilliseconds
        self.downwardDragPoints = downwardDragPoints
    }
}

public enum ProbeRightHoldMenuParseError: Error, LocalizedError, Equatable {
    case missingColon(String)
    case invalidFormat(String)
    case invalidNumber(String)
    case negativeValue(String)

    public var errorDescription: String? {
        switch self {
        case .missingColon(let rawValue):
            return "参数 --send-right-hold-menu 缺少冒号分隔符：\(rawValue)（格式应为 <按住毫秒>:<向下拖动点数>，例如 1000:0 或 600:45）"
        case .invalidFormat(let rawValue):
            return "参数 --send-right-hold-menu 格式无效：\(rawValue)（格式应为 <按住毫秒>:<向下拖动点数>，例如 1000:0 或 600:45）"
        case .invalidNumber(let rawValue):
            return "参数 --send-right-hold-menu 包含非数字值：\(rawValue)（按住毫秒需为非负整数，向下拖动点数需为非负数字）"
        case .negativeValue(let rawValue):
            return "参数 --send-right-hold-menu 不允许负数：\(rawValue)（按住毫秒与向下拖动点数均须大于或等于 0）"
        }
    }
}

public struct ProbeOptions {
    public var pairingStringOrFile: String?
    public var dataDirectoryPath: String?
    public var hostOverride: String?
    public var portOverride: UInt16?
    public var useTLSOverride: Bool?
    public var outputDirectoryPath: String
    public var testLogPath: String?
    public var targetSamplePNGCount: Int
    public var runUnauthenticatedCheck: Bool
    public var simulateLandscapeCheck: Bool
    public var desktopSwipeDirection: DesktopSwipeDirection?
    public var rightHoldMenuConfiguration: ProbeRightHoldMenuConfiguration?

    public init(
        pairingStringOrFile: String? = nil,
        dataDirectoryPath: String? = nil,
        hostOverride: String? = nil,
        portOverride: UInt16? = nil,
        useTLSOverride: Bool? = nil,
        outputDirectoryPath: String = "/tmp/koala-evidence/probe",
        testLogPath: String? = "/tmp/koala-evidence/test-window-events.log",
        targetSamplePNGCount: Int = 5,
        runUnauthenticatedCheck: Bool = false,
        simulateLandscapeCheck: Bool = false,
        desktopSwipeDirection: DesktopSwipeDirection? = nil,
        rightHoldMenuConfiguration: ProbeRightHoldMenuConfiguration? = nil
    ) {
        self.pairingStringOrFile = pairingStringOrFile
        self.dataDirectoryPath = dataDirectoryPath
        self.hostOverride = hostOverride
        self.portOverride = portOverride
        self.useTLSOverride = useTLSOverride
        self.outputDirectoryPath = outputDirectoryPath
        self.testLogPath = testLogPath
        self.targetSamplePNGCount = targetSamplePNGCount
        self.runUnauthenticatedCheck = runUnauthenticatedCheck
        self.simulateLandscapeCheck = simulateLandscapeCheck
        self.desktopSwipeDirection = desktopSwipeDirection
        self.rightHoldMenuConfiguration = rightHoldMenuConfiguration
    }

    public static func parseDesktopSwipeDirection(_ rawValue: String) throws -> DesktopSwipeDirection {
        switch rawValue {
        case "previous-space":
            return .previousSpace
        case "next-space":
            return .nextSpace
        case "mission-control":
            return .missionControl
        case "app-expose":
            return .applicationExpose
        default:
            throw ProbeDesktopSwipeParseError.invalidDirection(rawValue)
        }
    }

    public static func parseRightHoldMenuConfiguration(_ rawValue: String) throws -> ProbeRightHoldMenuConfiguration {
        guard rawValue.contains(":") else {
            throw ProbeRightHoldMenuParseError.missingColon(rawValue)
        }
        let parts = rawValue.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 2 else {
            throw ProbeRightHoldMenuParseError.invalidFormat(rawValue)
        }

        let holdPart = String(parts[0])
        let dragPart = String(parts[1])
        guard !holdPart.isEmpty,
              !dragPart.isEmpty,
              let holdDurationMilliseconds = Int(holdPart),
              let downwardDragPoints = Double(dragPart),
              downwardDragPoints.isFinite else {
            throw ProbeRightHoldMenuParseError.invalidNumber(rawValue)
        }

        if holdDurationMilliseconds < 0 || downwardDragPoints < 0 || holdPart.hasPrefix("-") || dragPart.hasPrefix("-") {
            throw ProbeRightHoldMenuParseError.negativeValue(rawValue)
        }

        return ProbeRightHoldMenuConfiguration(
            holdDurationMilliseconds: holdDurationMilliseconds,
            downwardDragPoints: downwardDragPoints
        )
    }

    public static func cliName(for direction: DesktopSwipeDirection) -> String {
        switch direction {
        case .previousSpace:
            return "previous-space"
        case .nextSpace:
            return "next-space"
        case .missionControl:
            return "mission-control"
        case .applicationExpose:
            return "app-expose"
        }
    }
}

public struct ProbeReport: Codable {
    public var codec: String
    public var logicalWidth: Double
    public var logicalHeight: Double
    public var pixelWidth: UInt32
    public var pixelHeight: UInt32
    public var backingScaleFactor: Double
    public var calibratedMinRTTMilliseconds: Double
    public var totalDecodedFrames: Int
    public var scrollingDurationSeconds: Double
    public var scrollingActualFPS: Double
    public var scrollingBitrateMbps: Double
    public var captureToDecodeMedianMilliseconds: Double
    public var captureToDecodeP95Milliseconds: Double
    public var scrollInputToDecodedChangeMedianMilliseconds: Double
    public var scrollInputToDecodedChangeP95Milliseconds: Double
    public var receivedRefinementFrame: Bool
    public var sentClickPoint: [Double]
    public var sentText: String
}

public final class ProbeClient {
    public let options: ProbeOptions
    private let ciContext = CIContext(options: [.useSoftwareRenderer: false])

    public init(options: ProbeOptions) {
        self.options = options
    }

    public func run() throws {
        if options.runUnauthenticatedCheck {
            let outDir = URL(fileURLWithPath: options.outputDirectoryPath, isDirectory: true)
            try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
            try executeUnauthenticatedRejectionTest()
            return
        }

        let credentials = try resolveCredentials()
        if let swipeDirection = options.desktopSwipeDirection {
            try executeDesktopSwipeProbe(credentials: credentials, direction: swipeDirection)
            return
        }
        if let rightHoldMenuConfiguration = options.rightHoldMenuConfiguration {
            try executeRightHoldMenuProbe(credentials: credentials, configuration: rightHoldMenuConfiguration)
            return
        }

        let outDir = URL(fileURLWithPath: options.outputDirectoryPath, isDirectory: true)
        try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
        try executeAuthenticatedBenchmark(credentials: credentials, outDir: outDir)
    }

    private static func makeHelloPayload() -> HelloPayload {
        HelloPayload(
            deviceModel: "iPhone 17 Pro Max (Probe)",
            screenWidthPoints: 440,
            screenHeightPoints: 956,
            screenScale: 3.0,
            safeAreaInsets: SafeAreaInsetsPayload(top: 62, bottom: 34, left: 0, right: 0),
            viewport: ViewportConfigurationPayload(
                availableWidthPoints: 440,
                availableHeightPoints: 894,
                screenScale: 3.0,
                orientation: .portrait,
                displaySizeTier: .largeText,
                preferredRefreshRate: 120.0
            ),
            qualityPreset: .automatic,
            supportsHEVC: true
        )
    }

    private func executeDesktopSwipeProbe(
        credentials: PairingCredentials,
        direction: DesktopSwipeDirection
    ) throws {
        guard let port = NWEndpoint.Port(rawValue: credentials.port) else {
            throw TransportError.invalidPort(credentials.port)
        }
        let parameters = try NetworkParametersBuilder.makeParameters(
            enableTLS: credentials.useTLS,
            masterSecret: credentials.secretKey
        )
        let connection = NWConnection(
            host: NWEndpoint.Host(credentials.host),
            port: port,
            using: parameters
        )
        let channel = NWConnectionTransportChannel(connection: connection)

        let lock = NSLock()
        let authSem = DispatchSemaphore(value: 0)
        let firstFrameSem = DispatchSemaphore(value: 0)
        var didSignalAuth = false
        var didSignalFirstFrame = false
        var hasReachedReady = false
        var isAuthenticated = false
        var didReceiveFirstFrame = false
        var isDisconnectingCleanly = false
        var terminalError: Error?
        var serverNonce = Data()
        var clientNonce = Data()

        func signalWaitersLocked() {
            if !didSignalAuth {
                didSignalAuth = true
                authSem.signal()
            }
            if !didSignalFirstFrame {
                didSignalFirstFrame = true
                firstFrameSem.signal()
            }
        }

        func recordFailure(_ error: Error) {
            lock.lock()
            let shouldIgnore = isDisconnectingCleanly
            if !shouldIgnore && terminalError == nil {
                terminalError = error
            }
            if !shouldIgnore {
                signalWaitersLocked()
            }
            lock.unlock()
        }

        let hello = Self.makeHelloPayload()

        channel.onReady = {
            lock.lock()
            hasReachedReady = true
            lock.unlock()
            channel.send(.hello(hello))
        }

        channel.onWaiting = { nwError in
            lock.lock()
            let authInProgress = !isAuthenticated
            let reachedReady = hasReachedReady
            lock.unlock()
            let detail = ConnectionErrorFormatter.format(
                nwError,
                isTLS: credentials.useTLS,
                duringAuthentication: authInProgress,
                hasReachedReady: reachedReady
            )
            recordFailure(TransportError.connectionFailed(detail))
        }

        channel.onDisconnect = { error in
            lock.lock()
            let clean = isDisconnectingCleanly
            let authInProgress = !isAuthenticated
            let reachedReady = hasReachedReady
            lock.unlock()
            guard !clean else { return }

            if let error = error {
                let detail = ConnectionErrorFormatter.format(
                    error,
                    isTLS: credentials.useTLS,
                    duringAuthentication: authInProgress,
                    hasReachedReady: reachedReady
                )
                recordFailure(TransportError.connectionFailed(detail))
            } else if authInProgress {
                recordFailure(TransportError.connectionFailed("认证完成前连接已断开"))
            } else {
                recordFailure(TransportError.connectionFailed("收到首帧视频前连接已断开"))
            }
        }

        channel.onMessage = { message in
            switch message {
            case .authenticationChallenge(let challenge):
                do {
                    let generatedClientNonce = try PairingCrypto.generateRandomBytes(count: 32)
                    let authenticationResponse = try PairingCrypto.makeClientAuthenticationResponse(
                        masterSecret: credentials.secretKey,
                        protocolVersion: hello.protocolVersion,
                        serverNonce: challenge.serverNonce,
                        clientNonce: generatedClientNonce,
                        initialDisplaySource: .virtualDisplay
                    )
                    lock.lock()
                    serverNonce = challenge.serverNonce
                    clientNonce = generatedClientNonce
                    lock.unlock()
                    channel.send(authenticationResponse)
                } catch {
                    recordFailure(error)
                }

            case .authenticationResult(let result):
                if !result.isAuthenticated {
                    let reason = result.message.isEmpty ? "服务端拒绝认证" : "服务端拒绝认证：\(result.message)"
                    recordFailure(TransportError.connectionFailed(reason))
                    return
                }
                lock.lock()
                let currentServerNonce = serverNonce
                let currentClientNonce = clientNonce
                lock.unlock()

                let okMutual = (try? PairingCrypto.verifyServerHMAC(
                    result.serverHMAC,
                    masterSecret: credentials.secretKey,
                    serverNonce: currentServerNonce,
                    clientNonce: currentClientNonce
                )) ?? false
                if !okMutual {
                    recordFailure(PairingSecurityError.serverAuthenticationFailed)
                    return
                }

                lock.lock()
                isAuthenticated = true
                if !didSignalAuth {
                    didSignalAuth = true
                    authSem.signal()
                }
                lock.unlock()

            case .videoFrame:
                lock.lock()
                if isAuthenticated && !didReceiveFirstFrame {
                    didReceiveFirstFrame = true
                    if !didSignalFirstFrame {
                        didSignalFirstFrame = true
                        firstFrameSem.signal()
                    }
                }
                lock.unlock()

            default:
                break
            }
        }

        channel.start()
        defer {
            lock.lock()
            isDisconnectingCleanly = true
            lock.unlock()
            channel.close()
        }

        guard authSem.wait(timeout: .now() + 15.0) == .success else {
            throw TransportError.connectionFailed("连接或认证超时")
        }
        lock.lock()
        let authErr = terminalError
        let authed = isAuthenticated
        lock.unlock()
        if let err = authErr {
            throw err
        }
        guard authed else {
            throw PairingSecurityError.authenticationFailed
        }

        guard firstFrameSem.wait(timeout: .now() + 10.0) == .success else {
            throw TransportError.connectionFailed("等待首帧视频超时")
        }
        lock.lock()
        let frameErr = terminalError
        let gotFirstFrame = didReceiveFirstFrame
        lock.unlock()
        if let err = frameErr {
            throw err
        }
        guard gotFirstFrame else {
            throw TransportError.connectionFailed("收到首帧视频前连接已断开")
        }

        let sendSem = DispatchSemaphore(value: 0)
        var sendError: Error?
        channel.send(.inputEvent(.desktopSwipeGesture(direction: direction))) { error in
            sendError = error
            sendSem.signal()
        }
        guard sendSem.wait(timeout: .now() + 3.0) == .success else {
            throw TransportError.connectionFailed("发送三指滑动消息超时")
        }
        if let err = sendError {
            let detail = ConnectionErrorFormatter.format(err, isTLS: credentials.useTLS, hasReachedReady: true)
            throw TransportError.connectionFailed("发送三指滑动消息失败：\(detail)")
        }

        let directionName = ProbeOptions.cliName(for: direction)
        print("[Probe] 已完成认证并收到首帧视频，向 \(credentials.host):\(credentials.port) 发送三指滑动消息：\(directionName)，等待 1.5 秒后断开")
        Thread.sleep(forTimeInterval: 1.5)
    }

    private static func formatLogTimestamp(_ date: Date = Date()) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "HH:mm:ss.SSS"
        return formatter.string(from: date)
    }

    private func executeRightHoldMenuProbe(
        credentials: PairingCredentials,
        configuration: ProbeRightHoldMenuConfiguration
    ) throws {
        func logStep(_ message: String) {
            print("[\(Self.formatLogTimestamp())] [Probe][右键菜单] \(message)")
            fflush(stdout)
        }

        guard let port = NWEndpoint.Port(rawValue: credentials.port) else {
            throw TransportError.invalidPort(credentials.port)
        }
        let parameters = try NetworkParametersBuilder.makeParameters(
            enableTLS: credentials.useTLS,
            masterSecret: credentials.secretKey
        )
        let connection = NWConnection(
            host: NWEndpoint.Host(credentials.host),
            port: port,
            using: parameters
        )
        let channel = NWConnectionTransportChannel(connection: connection)

        let lock = NSLock()
        let authSem = DispatchSemaphore(value: 0)
        let firstFrameSem = DispatchSemaphore(value: 0)
        var didSignalAuth = false
        var didSignalFirstFrame = false
        var hasReachedReady = false
        var isAuthenticated = false
        var didReceiveFirstFrame = false
        var isDisconnectingCleanly = false
        var terminalError: Error?
        var serverNonce = Data()
        var clientNonce = Data()
        var displayConfig: DisplayConfigurationPayload?

        func signalWaitersLocked() {
            if !didSignalAuth {
                didSignalAuth = true
                authSem.signal()
            }
            if !didSignalFirstFrame {
                didSignalFirstFrame = true
                firstFrameSem.signal()
            }
        }

        func recordFailure(_ error: Error) {
            lock.lock()
            let shouldIgnore = isDisconnectingCleanly
            if !shouldIgnore && terminalError == nil {
                terminalError = error
            }
            if !shouldIgnore {
                signalWaitersLocked()
            }
            lock.unlock()
        }

        let hello = Self.makeHelloPayload()

        channel.onReady = {
            lock.lock()
            hasReachedReady = true
            lock.unlock()
            channel.send(.hello(hello))
        }

        channel.onWaiting = { nwError in
            lock.lock()
            let authInProgress = !isAuthenticated
            let reachedReady = hasReachedReady
            lock.unlock()
            let detail = ConnectionErrorFormatter.format(
                nwError,
                isTLS: credentials.useTLS,
                duringAuthentication: authInProgress,
                hasReachedReady: reachedReady
            )
            recordFailure(TransportError.connectionFailed(detail))
        }

        channel.onDisconnect = { error in
            lock.lock()
            let clean = isDisconnectingCleanly
            let authInProgress = !isAuthenticated
            let reachedReady = hasReachedReady
            let gotFirstFrame = didReceiveFirstFrame
            lock.unlock()
            guard !clean else { return }

            if let error = error {
                let detail = ConnectionErrorFormatter.format(
                    error,
                    isTLS: credentials.useTLS,
                    duringAuthentication: authInProgress,
                    hasReachedReady: reachedReady
                )
                recordFailure(TransportError.connectionFailed(detail))
            } else if authInProgress {
                recordFailure(TransportError.connectionFailed("认证完成前连接已断开"))
            } else if !gotFirstFrame {
                recordFailure(TransportError.connectionFailed("收到首帧视频前连接已断开"))
            } else {
                recordFailure(TransportError.connectionFailed("发送右键菜单测试事件期间连接已断开"))
            }
        }

        channel.onMessage = { message in
            switch message {
            case .authenticationChallenge(let challenge):
                do {
                    let generatedClientNonce = try PairingCrypto.generateRandomBytes(count: 32)
                    let authenticationResponse = try PairingCrypto.makeClientAuthenticationResponse(
                        masterSecret: credentials.secretKey,
                        protocolVersion: hello.protocolVersion,
                        serverNonce: challenge.serverNonce,
                        clientNonce: generatedClientNonce,
                        initialDisplaySource: .virtualDisplay
                    )
                    lock.lock()
                    serverNonce = challenge.serverNonce
                    clientNonce = generatedClientNonce
                    lock.unlock()
                    channel.send(authenticationResponse)
                } catch {
                    recordFailure(error)
                }

            case .authenticationResult(let result):
                if !result.isAuthenticated {
                    let reason = result.message.isEmpty ? "服务端拒绝认证" : "服务端拒绝认证：\(result.message)"
                    recordFailure(TransportError.connectionFailed(reason))
                    return
                }
                lock.lock()
                let currentServerNonce = serverNonce
                let currentClientNonce = clientNonce
                lock.unlock()

                let okMutual = (try? PairingCrypto.verifyServerHMAC(
                    result.serverHMAC,
                    masterSecret: credentials.secretKey,
                    serverNonce: currentServerNonce,
                    clientNonce: currentClientNonce
                )) ?? false
                if !okMutual {
                    recordFailure(PairingSecurityError.serverAuthenticationFailed)
                    return
                }

                lock.lock()
                isAuthenticated = true
                if !didSignalAuth {
                    didSignalAuth = true
                    authSem.signal()
                }
                lock.unlock()

            case .displayConfiguration(let config):
                lock.lock()
                displayConfig = config
                lock.unlock()

            case .videoFrame:
                lock.lock()
                if isAuthenticated && !didReceiveFirstFrame {
                    didReceiveFirstFrame = true
                    if !didSignalFirstFrame {
                        didSignalFirstFrame = true
                        firstFrameSem.signal()
                    }
                }
                lock.unlock()

            default:
                break
            }
        }

        channel.start()
        defer {
            lock.lock()
            isDisconnectingCleanly = true
            lock.unlock()
            channel.close()
        }

        guard authSem.wait(timeout: .now() + 15.0) == .success else {
            throw TransportError.connectionFailed("连接或认证超时")
        }
        lock.lock()
        let authErr = terminalError
        let authed = isAuthenticated
        lock.unlock()
        if let err = authErr {
            throw err
        }
        guard authed else {
            throw PairingSecurityError.authenticationFailed
        }

        guard firstFrameSem.wait(timeout: .now() + 10.0) == .success else {
            throw TransportError.connectionFailed("等待首帧视频超时")
        }
        lock.lock()
        let frameErr = terminalError
        let gotFirstFrame = didReceiveFirstFrame
        let activeDisplay = displayConfig
        lock.unlock()
        if let err = frameErr {
            throw err
        }
        guard gotFirstFrame else {
            throw TransportError.connectionFailed("收到首帧视频前连接已断开")
        }

        let displayWidth = activeDisplay?.logicalWidth ?? 526.0
        let displayHeight = activeDisplay?.logicalHeight ?? 1068.0
        logStep("已完成认证并收到首帧视频，目标主机 \(credentials.host):\(credentials.port)（逻辑分辨率 \(Int(displayWidth.rounded()))×\(Int(displayHeight.rounded()))）")

        var layoutTargets = Self.parseLayoutFromTestLog(
            logPath: options.testLogPath,
            fallbackWidth: displayWidth,
            fallbackHeight: displayHeight
        )
        if !layoutTargets.hasContextMenuFromTestLog {
            for _ in 0..<10 {
                Thread.sleep(forTimeInterval: 0.05)
                layoutTargets = Self.parseLayoutFromTestLog(
                    logPath: options.testLogPath,
                    fallbackWidth: displayWidth,
                    fallbackHeight: displayHeight
                )
                if layoutTargets.hasContextMenuFromTestLog {
                    break
                }
            }
        }

        let startPoint = layoutTargets.contextMenuCenter
        if layoutTargets.hasContextMenuFromTestLog {
            logStep(String(format: "已从测试日志读取「右键菜单测试区」中心坐标：(%.1f, %.1f)", startPoint.x, startPoint.y))
        } else {
            logStep(String(format: "测试日志中未找到 contextMenu 坐标，使用默认「右键菜单测试区」中心坐标：(%.1f, %.1f)", startPoint.x, startPoint.y))
        }

        func sendInput(_ payload: InputEventPayload, stepName: String) throws {
            lock.lock()
            let existingError = terminalError
            lock.unlock()
            if let existingError = existingError {
                throw existingError
            }

            let sendSem = DispatchSemaphore(value: 0)
            var sendError: Error?
            channel.send(.inputEvent(payload)) { error in
                sendError = error
                sendSem.signal()
            }
            guard sendSem.wait(timeout: .now() + 3.0) == .success else {
                throw TransportError.connectionFailed("\(stepName)超时")
            }
            if let err = sendError {
                let detail = ConnectionErrorFormatter.format(err, isTLS: credentials.useTLS, hasReachedReady: true)
                throw TransportError.connectionFailed("\(stepName)失败：\(detail)")
            }
        }

        try sendInput(
            .pointerMove(x: startPoint.x, y: startPoint.y, modifierFlags: []),
            stepName: "移动指针至右键菜单测试区"
        )
        Thread.sleep(forTimeInterval: 0.03)

        try sendInput(
            .mouseDown(button: .right, x: startPoint.x, y: startPoint.y, modifierFlags: []),
            stepName: "发送右键按下"
        )
        logStep(
            String(
                format: "已在 (%.1f, %.1f) 发送右键按下，将按住 %d ms",
                startPoint.x,
                startPoint.y,
                configuration.holdDurationMilliseconds
            )
        )

        if configuration.holdDurationMilliseconds > 0 {
            Thread.sleep(forTimeInterval: Double(configuration.holdDurationMilliseconds) / 1000.0)
        }

        let releasePoint: CGPoint
        if configuration.downwardDragPoints > 0 {
            let dragStepCount = 10
            let dragDurationSeconds = 0.2
            let dragStepIntervalSeconds = dragDurationSeconds / Double(dragStepCount)
            let clampedTargetY = min(max(0.5, displayHeight - 0.5), startPoint.y + configuration.downwardDragPoints)
            for step in 1...dragStepCount {
                let progress = Double(step) / Double(dragStepCount)
                let stepY = startPoint.y + (clampedTargetY - startPoint.y) * progress
                try sendInput(
                    .mouseDragged(button: .right, x: startPoint.x, y: stepY, modifierFlags: []),
                    stepName: "发送右键向下拖动第 \(step)/\(dragStepCount) 步"
                )
                Thread.sleep(forTimeInterval: dragStepIntervalSeconds)
            }
            releasePoint = CGPoint(x: startPoint.x, y: clampedTargetY)
            logStep(
                String(
                    format: "右键向下拖动完成（%d 步，约 200 ms，请求 %.1f pt），终点坐标：(%.1f, %.1f)，等待 300 ms",
                    dragStepCount,
                    configuration.downwardDragPoints,
                    releasePoint.x,
                    releasePoint.y
                )
            )
        } else {
            releasePoint = startPoint
            logStep("右键按住时间已到（向下拖动点数为 0，不发送拖动），等待 300 ms")
        }

        Thread.sleep(forTimeInterval: 0.3)

        try sendInput(
            .mouseUp(button: .right, x: releasePoint.x, y: releasePoint.y, modifierFlags: []),
            stepName: "发送右键松开"
        )
        logStep(
            String(
                format: "已在 (%.1f, %.1f) 发送右键松开，等待 2.0 秒供观察与截图",
                releasePoint.x,
                releasePoint.y
            )
        )
        Thread.sleep(forTimeInterval: 2.0)

        try sendInput(
            .specialKey(key: .escape, modifierFlags: []),
            stepName: "发送 Esc 键关闭菜单"
        )
        logStep("已发送 Esc 键清理可能残留的右键菜单，等待 0.5 秒后断开")
        Thread.sleep(forTimeInterval: 0.5)

        logStep("测试流程完成，准备干净断开连接")
    }

    private func resolveCredentials() throws -> PairingCredentials {
        let fallbackHost = options.hostOverride ?? "127.0.0.1"
        let fallbackPort = options.portOverride ?? ProtocolConstants.defaultServerPort
        let fallbackTLS = options.useTLSOverride ?? false

        if let raw = options.pairingStringOrFile, !raw.isEmpty {
            let candidateString: String
            if FileManager.default.fileExists(atPath: raw) {
                candidateString = try String(contentsOfFile: raw, encoding: .utf8)
            } else {
                candidateString = raw
            }
            var parsed = try PairingCredentials.parse(
                pairingString: candidateString,
                fallbackHost: fallbackHost,
                fallbackPort: fallbackPort,
                fallbackTLS: fallbackTLS
            )
            if let h = options.hostOverride { parsed.host = h }
            if let p = options.portOverride { parsed.port = p }
            if let t = options.useTLSOverride { parsed.useTLS = t }
            return parsed
        }

        let dirURL = options.dataDirectoryPath.map { URL(fileURLWithPath: $0, isDirectory: true) }
        let store = PairingKeyStore(directoryURL: dirURL)
        let key = try store.loadOrCreateSecretKey()
        return try PairingCredentials(
            secretKey: key,
            host: fallbackHost,
            port: fallbackPort,
            useTLS: fallbackTLS,
            serverName: "LocalProbe"
        )
    }

    private func executeUnauthenticatedRejectionTest() throws {
        let host = options.hostOverride ?? "127.0.0.1"
        let portValue = options.portOverride ?? ProtocolConstants.defaultServerPort
        guard let port = NWEndpoint.Port(rawValue: portValue) else {
            throw TransportError.invalidPort(portValue)
        }

        print("=== [安全自查] 验证未认证连接注入输入与错误密钥连接均被拒绝 ===")

        // Case 1: Inject inputEvent immediately before hello/auth
        do {
            let params = try NetworkParametersBuilder.makeParameters(enableTLS: false, masterSecret: nil)
            let conn = NWConnection(host: NWEndpoint.Host(host), port: port, using: params)
            let channel = NWConnectionTransportChannel(connection: conn)
            let finished = DispatchSemaphore(value: 0)
            var receivedVideoFrames = 0
            var wasRejectedOrClosed = false

            channel.onReady = {
                channel.send(.inputEvent(.tap(button: .left, x: 100, y: 100, modifierFlags: [])))
            }
            channel.onMessage = { msg in
                switch msg {
                case .videoFrame, .videoParameterSets, .displayConfiguration:
                    receivedVideoFrames += 1
                case .authenticationResult(let res) where !res.isAuthenticated:
                    wasRejectedOrClosed = true
                    print("  [Case 1] 服务端显式返回认证拒绝：\(res.message)")
                default:
                    break
                }
            }
            channel.onDisconnect = { _ in
                wasRejectedOrClosed = true
                finished.signal()
            }
            channel.start()
            _ = finished.wait(timeout: .now() + 3.0)
            channel.close()
            guard wasRejectedOrClosed && receivedVideoFrames == 0 else {
                throw PairingSecurityError.authenticationFailed
            }
            print("  [Case 1 通过] 未握手直发 inputEvent 已遭拒绝并断开，收到视频帧数=0")
        }

        // Case 2: Wrong HMAC key attempt followed by inputEvent
        do {
            let fakeSecret = try PairingCrypto.generateRandomBytes(count: 32)
            let params = try NetworkParametersBuilder.makeParameters(enableTLS: false, masterSecret: nil)
            let conn = NWConnection(host: NWEndpoint.Host(host), port: port, using: params)
            let channel = NWConnectionTransportChannel(connection: conn)
            let finished = DispatchSemaphore(value: 0)
            var receivedVideoFrames = 0
            var explicitAuthReject = false

            let hello = HelloPayload(
                deviceModel: "UnpairedClient",
                screenWidthPoints: 440,
                screenHeightPoints: 956,
                screenScale: 3.0,
                safeAreaInsets: SafeAreaInsetsPayload(top: 62, bottom: 34)
            )
            channel.onReady = {
                channel.send(.hello(hello))
            }
            channel.onMessage = { msg in
                switch msg {
                case .authenticationChallenge(let challenge):
                    let nonce = (try? PairingCrypto.generateRandomBytes(count: 32)) ?? Data(repeating: 1, count: 32)
                    let authenticationResponse = try? PairingCrypto.makeClientAuthenticationResponse(
                        masterSecret: fakeSecret,
                        protocolVersion: hello.protocolVersion,
                        serverNonce: challenge.serverNonce,
                        clientNonce: nonce,
                        initialDisplaySource: .virtualDisplay
                    )
                    if let authenticationResponse {
                        channel.send(authenticationResponse)
                    }
                    channel.send(.inputEvent(.unicodeText("UNAUTHORIZED_TEST_INPUT")))
                case .authenticationResult(let res):
                    if !res.isAuthenticated {
                        explicitAuthReject = true
                        print("  [Case 2] 错误密钥 HMAC 被服务端拒绝：\(res.message)")
                    }
                case .videoFrame, .videoParameterSets, .displayConfiguration:
                    receivedVideoFrames += 1
                default:
                    break
                }
            }
            channel.onDisconnect = { _ in
                finished.signal()
            }
            channel.start()
            _ = finished.wait(timeout: .now() + 3.0)
            channel.close()
            guard explicitAuthReject && receivedVideoFrames == 0 else {
                throw PairingSecurityError.authenticationFailed
            }
            print("  [Case 2 通过] 错误密钥认证 + 紧随输入注入已遭拒绝，收到视频帧数=0")
        }

        print("=== [安全自查全部通过] ===")
    }

    private func executeAuthenticatedBenchmark(credentials: PairingCredentials, outDir: URL) throws {
        guard let port = NWEndpoint.Port(rawValue: credentials.port) else {
            throw TransportError.invalidPort(credentials.port)
        }
        let parameters = try NetworkParametersBuilder.makeParameters(
            enableTLS: credentials.useTLS,
            masterSecret: credentials.secretKey
        )
        let connection = NWConnection(
            host: NWEndpoint.Host(credentials.host),
            port: port,
            using: parameters
        )
        let channel = NWConnectionTransportChannel(connection: connection)
        let decoder = HardwareVideoDecoder()

        let lock = NSLock()
        let authAndDisplayReadySem = DispatchSemaphore(value: 0)
        let firstFrameSem = DispatchSemaphore(value: 0)
        var didSignalFirstFrame = false
        var serverNonce = Data()
        var clientNonce = Data()
        var displayConfig: DisplayConfigurationPayload?

        // Ping/Pong clock sync state
        let pingSem = DispatchSemaphore(value: 0)
        var pendingPingSeq: UInt64 = 0
        var pendingPingSendNs: UInt64 = 0
        var latestPong: (rttNs: UInt64, offsetNs: Int64)?

        // Frame metrics & scroll benchmark state (retain CVPixelBuffers in-memory; render PNGs after benchmark!)
        var totalDecodedCount = 0
        var samplePixelBuffers: [CVPixelBuffer] = []
        var latestListLumaSignature: Double = 0
        var waitingForLumaChangeFrom: Double?
        var lumaChangeDetectedAtNs: UInt64 = 0
        var lumaChangeFrameRecvNs: UInt64 = 0
        var lumaChangeFrameSeq: UInt64 = 0
        var currentFrameRecvNs: UInt64 = 0
        let lumaChangeSem = DispatchSemaphore(value: 0)

        var measureScrollingWindow = false
        var scrollWindowFrameCount = 0
        var scrollWindowEncodedBytes = 0
        var scrollWindowCaptureToDecodeMs: [Double] = []
        var calibratedClockOffsetNs: Int64 = 0

        var lastMotionPixelBuffer: CVPixelBuffer?
        var captureRefinementWait = false
        var refinementPixelBuffer: CVPixelBuffer?
        let refinementSem = DispatchSemaphore(value: 0)

        var collectInitialSamples = true
        decoder.onDecodedFrame = { [weak self] pixelBuffer, frame, _, decodeFinishNs in
            guard let self = self else { return }
            let lumaSig = Self.computeRegionLumaSignature(pixelBuffer: pixelBuffer)

            var didCaptureRefinement = false

            lock.lock()
            totalDecodedCount += 1
            latestListLumaSignature = lumaSig

            if collectInitialSamples && samplePixelBuffers.count < self.options.targetSamplePNGCount {
                samplePixelBuffers.append(pixelBuffer)
            }

            if !didSignalFirstFrame {
                didSignalFirstFrame = true
                firstFrameSem.signal()
            }

            if let baseline = waitingForLumaChangeFrom, abs(lumaSig - baseline) >= 0.45 {
                waitingForLumaChangeFrom = nil
                lumaChangeDetectedAtNs = decodeFinishNs
                lumaChangeFrameRecvNs = currentFrameRecvNs
                lumaChangeFrameSeq = frame.frameSequenceNumber
                lumaChangeSem.signal()
            }

            if measureScrollingWindow {
                scrollWindowFrameCount += 1
                scrollWindowEncodedBytes += frame.avccOrHvccData.count
                let serverEquivDecodeNs = Int64(decodeFinishNs) + calibratedClockOffsetNs
                let latencyMs = Double(serverEquivDecodeNs - Int64(frame.captureTimestampNanoseconds)) / 1_000_000.0
                if latencyMs >= 0 && latencyMs < 1000 {
                    scrollWindowCaptureToDecodeMs.append(latencyMs)
                }
                if !frame.isRefinementFrame {
                    lastMotionPixelBuffer = pixelBuffer
                }
            }

            if captureRefinementWait && frame.isRefinementFrame {
                captureRefinementWait = false
                refinementPixelBuffer = pixelBuffer
                didCaptureRefinement = true
            }
            lock.unlock()

            if didCaptureRefinement {
                refinementSem.signal()
            }
        }

        let hello = Self.makeHelloPayload()

        channel.onReady = {
            channel.send(.hello(hello))
        }

        var authError: Error?
        channel.onMessage = { message in
            switch message {
            case .authenticationChallenge(let challenge):
                do {
                    serverNonce = challenge.serverNonce
                    clientNonce = try PairingCrypto.generateRandomBytes(count: 32)
                    let authenticationResponse = try PairingCrypto.makeClientAuthenticationResponse(
                        masterSecret: credentials.secretKey,
                        protocolVersion: hello.protocolVersion,
                        serverNonce: serverNonce,
                        clientNonce: clientNonce,
                        initialDisplaySource: .virtualDisplay
                    )
                    channel.send(authenticationResponse)
                } catch {
                    authError = error
                    authAndDisplayReadySem.signal()
                }

            case .authenticationResult(let result):
                if !result.isAuthenticated {
                    authError = PairingSecurityError.authenticationFailed
                    authAndDisplayReadySem.signal()
                    return
                }
                let okMutual = (try? PairingCrypto.verifyServerHMAC(
                    result.serverHMAC,
                    masterSecret: credentials.secretKey,
                    serverNonce: serverNonce,
                    clientNonce: clientNonce
                )) ?? false
                if !okMutual {
                    authError = PairingSecurityError.serverAuthenticationFailed
                    authAndDisplayReadySem.signal()
                }

            case .displayConfiguration(let cfg):
                lock.lock()
                let isFirst = (displayConfig == nil)
                displayConfig = cfg
                lock.unlock()
                if isFirst {
                    authAndDisplayReadySem.signal()
                }

            case .videoParameterSets(let ps):
                try? decoder.updateParameterSets(ps)

            case .videoFrame(let frame):
                let recvNs = DispatchTime.now().uptimeNanoseconds
                lock.lock()
                currentFrameRecvNs = recvNs
                lock.unlock()
                _ = try? decoder.decode(frame)

            case .pong(let pong):
                let recvNs = DispatchTime.now().uptimeNanoseconds
                lock.lock()
                if pong.sequenceNumber == pendingPingSeq {
                    let rtt = recvNs - pendingPingSendNs
                    let midpointClient = Int64(pendingPingSendNs) + Int64(rtt / 2)
                    let offset = Int64(pong.serverTimestampNanoseconds) - midpointClient
                    latestPong = (rtt, offset)
                    lock.unlock()
                    pingSem.signal()
                } else {
                    lock.unlock()
                }

            default:
                break
            }
        }

        channel.start()
        defer {
            channel.close()
            decoder.invalidate()
        }

        guard authAndDisplayReadySem.wait(timeout: .now() + 25.0) == .success else {
            throw TransportError.connectionFailed("等待服务端认证与 DisplayConfiguration 超时")
        }
        if let err = authError {
            throw err
        }
        _ = firstFrameSem.wait(timeout: .now() + 8.0)

        lock.lock()
        guard let activeDisplay = displayConfig else {
            lock.unlock()
            throw TransportError.connectionFailed("未收到显示器配置")
        }
        lock.unlock()

        // 1. Calibrate clock offset via 16 ping/pong rounds
        var bestRTTNs: UInt64 = .max
        var bestOffsetNs: Int64 = 0
        for seq in 1...16 {
            let sendNs = DispatchTime.now().uptimeNanoseconds
            lock.lock()
            pendingPingSeq = UInt64(seq)
            pendingPingSendNs = sendNs
            latestPong = nil
            lock.unlock()

            channel.send(.ping(PingPongPayload(sequenceNumber: UInt64(seq), clientTimestampNanoseconds: sendNs)))
            if pingSem.wait(timeout: .now() + 1.0) == .success {
                lock.lock()
                if let sample = latestPong, sample.rttNs < bestRTTNs {
                    bestRTTNs = sample.rttNs
                    bestOffsetNs = sample.offsetNs
                }
                lock.unlock()
            }
            Thread.sleep(forTimeInterval: 0.01)
        }
        lock.lock()
        calibratedClockOffsetNs = bestOffsetNs
        lock.unlock()
        let minRTTMs = (bestRTTNs == .max) ? 0.0 : (Double(bestRTTNs) / 1_000_000.0)

        // 2. Read exact target coordinates from test window log (or fallback deterministic positions)
        Thread.sleep(forTimeInterval: 0.25)
        let layoutTargets = Self.parseLayoutFromTestLog(
            logPath: options.testLogPath,
            fallbackWidth: activeDisplay.logicalWidth,
            fallbackHeight: activeDisplay.logicalHeight
        )

        // 3. Inject button click, text-field click, and Chinese+English Unicode text
        let btnPoint = layoutTargets.buttonCenter
        let tfPoint = layoutTargets.textFieldCenter
        let listPoint = layoutTargets.scrollListCenter
        let testText = "你好 Koala 2026"

        channel.send(.inputEvent(.tap(button: .left, x: btnPoint.x, y: btnPoint.y, modifierFlags: [])))
        Thread.sleep(forTimeInterval: 0.15)
        channel.send(.inputEvent(.tap(button: .left, x: tfPoint.x, y: tfPoint.y, modifierFlags: [])))
        Thread.sleep(forTimeInterval: 0.15)
        channel.send(.inputEvent(.unicodeText(testText)))
        Thread.sleep(forTimeInterval: 0.30)

        // Defocus blinking text caret so stationary 250ms timer is not reset by cursor blink
        channel.send(.inputEvent(.tap(button: .left, x: min(activeDisplay.logicalWidth - 20, btnPoint.x + 220), y: btnPoint.y, modifierFlags: [])))
        Thread.sleep(forTimeInterval: 0.25)

        // Flush initial sample frames to disk and release pool CVPixelBuffers before latency & FPS benchmarks
        lock.lock()
        collectInitialSamples = false
        let earlySamples = samplePixelBuffers
        samplePixelBuffers.removeAll()
        lock.unlock()
        for (idx, pb) in earlySamples.enumerated() {
            if let cgImg = makeCGImage(from: pb) {
                Self.savePNG(cgImg, to: outDir.appendingPathComponent(String(format: "frame_%03d.png", idx + 1)))
            }
        }

        // Pre-position scroll list into the middle (negative deltaY scrolls down on macOS CGEvent: offsetY -> ~800pt out of 4080pt)
        channel.send(.inputEvent(.scroll(x: listPoint.x, y: listPoint.y, deltaX: 0, deltaY: -800, phase: .none, momentumPhase: .none)))
        Thread.sleep(forTimeInterval: 0.40)

        // 4. Measure discrete "Scroll Input Sent -> First Changed Frame Decoded" latency (12 impulses, strictly mid-list 800..890pt)
        var impulseSamples: [ImpulseSample] = []
        var scrollResponseLatenciesMs: [Double] = []
        for idx in 0..<12 {
            Thread.sleep(forTimeInterval: 0.34)
            lock.lock()
            let baseSig = latestListLumaSignature
            waitingForLumaChangeFrom = baseSig
            lumaChangeDetectedAtNs = 0
            lumaChangeFrameRecvNs = 0
            lumaChangeFrameSeq = 0
            lock.unlock()

            let delta: Double = (idx % 2 == 0) ? -90.0 : 90.0
            let sendNs = DispatchTime.now().uptimeNanoseconds
            channel.send(
                .inputEvent(
                    .scroll(
                        x: listPoint.x,
                        y: listPoint.y,
                        deltaX: 0,
                        deltaY: delta,
                        phase: .none,
                        momentumPhase: .none
                    )
                )
            )
            if lumaChangeSem.wait(timeout: .now() + 0.8) == .success {
                lock.lock()
                let detectedNs = lumaChangeDetectedAtNs
                let recvNs = lumaChangeFrameRecvNs
                let fSeq = lumaChangeFrameSeq
                lock.unlock()
                if detectedNs >= sendNs {
                    scrollResponseLatenciesMs.append(Double(detectedNs - sendNs) / 1_000_000.0)
                    impulseSamples.append(
                        ImpulseSample(
                            t0SendNs: sendNs,
                            frameSeq: fSeq,
                            t5cClientRecvNs: recvNs,
                            t6DecodeDoneNs: detectedNs
                        )
                    )
                }
            } else {
                lock.lock()
                waitingForLumaChangeFrom = nil
                lock.unlock()
            }
        }

        // 5. Measure 2.0-second continuous scrolling FPS, bitrate, and capture-to-decode latency (strictly mid-list 600..1680pt!)
        Thread.sleep(forTimeInterval: 0.35)
        lock.lock()
        scrollWindowFrameCount = 0
        scrollWindowEncodedBytes = 0
        scrollWindowCaptureToDecodeMs.removeAll()
        lastMotionPixelBuffer = nil
        measureScrollingWindow = true
        lock.unlock()

        let scrollStartNs = DispatchTime.now().uptimeNanoseconds
        // Drive continuous scroll at 90Hz (11.1ms steps, 180 steps over 2.0s) matching ProMotion high-rate touch feed so 60Hz+ frames never miss a vsync!
        let totalSteps = 180
        let stepIntervalNs = 11_111_111.0
        for step in 0..<totalSteps {
            // Scroll down -12pt for 90 steps (offsetY: 800 -> 1880), then up +12pt for 90 steps (1880 -> 800): 100% mid-list movement!
            let dy: Double = (step < 90) ? -12.0 : 12.0
            let phase: ScrollPhase = .none
            channel.send(
                .inputEvent(
                    .scroll(
                        x: listPoint.x,
                        y: listPoint.y,
                        deltaX: 0,
                        deltaY: dy,
                        phase: phase,
                        momentumPhase: .none
                    )
                )
            )
            if step == 90 {
                channel.send(
                    .receiverStatistics(
                        ReceiverStatisticsPayload(
                            intervalMilliseconds: 1000,
                            receivedFrameCount: UInt32(max(1, scrollWindowFrameCount)),
                            droppedFrameCount: 0,
                            averageDecodeMicroseconds: 1800,
                            p95DecodeMicroseconds: 2900,
                            rttMilliseconds: minRTTMs
                        )
                    )
                )
            }
            let targetNextNs = scrollStartNs + UInt64(Double(step + 1) * stepIntervalNs)
            while true {
                let nowNs = DispatchTime.now().uptimeNanoseconds
                if nowNs >= targetNextNs { break }
                let remNs = targetNextNs - nowNs
                if remNs > 2_000_000 {
                    usleep(UInt32((remNs - 1_200_000) / 1_000))
                }
            }
        }
        let scrollEndNs = DispatchTime.now().uptimeNanoseconds
        // Allow last in-flight frame from step 119 (~12ms) to finish decoding
        Thread.sleep(forTimeInterval: 0.015)

        lock.lock()
        measureScrollingWindow = false
        refinementPixelBuffer = nil
        captureRefinementWait = true
        lock.unlock()

        let gotRefinement = (refinementSem.wait(timeout: .now() + 2.5) == .success)

        // Save sample frames + before/after stationary crisp refinement images + 2x magnified text crops
        lock.lock()
        let capturedSamples = samplePixelBuffers
        let motionPB = lastMotionPixelBuffer
        let crispPB = refinementPixelBuffer
        let finalTotalDecoded = totalDecodedCount
        let measuredFrames = scrollWindowFrameCount
        let measuredBytes = scrollWindowEncodedBytes
        let frameLatencies = scrollWindowCaptureToDecodeMs
        lock.unlock()

        for (idx, pb) in capturedSamples.enumerated() {
            if let cgImg = makeCGImage(from: pb) {
                Self.savePNG(cgImg, to: outDir.appendingPathComponent(String(format: "frame_%03d.png", idx + 1)))
            }
        }
        if let motionPB = motionPB, let motionImg = makeCGImage(from: motionPB) {
            Self.savePNG(motionImg, to: outDir.appendingPathComponent("stationary_before_motion.png"))
            if let zoomed = Self.cropAndMagnify2x(image: motionImg) {
                Self.savePNG(zoomed, to: outDir.appendingPathComponent("stationary_before_motion_crop_2x.png"))
            }
        }
        if let crispPB = crispPB, let crispImg = makeCGImage(from: crispPB) {
            Self.savePNG(crispImg, to: outDir.appendingPathComponent("stationary_after_crisp.png"))
            if let zoomed = Self.cropAndMagnify2x(image: crispImg) {
                Self.savePNG(zoomed, to: outDir.appendingPathComponent("stationary_after_crisp_crop_2x.png"))
            }
        }

        // Optional landscape rotation check if requested
        if options.simulateLandscapeCheck {
            let rotStart = DispatchTime.now().uptimeNanoseconds
            channel.send(
                .updateViewport(
                    ViewportConfigurationPayload(
                        availableWidthPoints: 832,
                        availableHeightPoints: 440,
                        screenScale: 3.0,
                        orientation: .landscape,
                        displaySizeTier: .largeText,
                        preferredRefreshRate: 60.0
                    )
                )
            )
            Thread.sleep(forTimeInterval: 0.9)
            let rotMs = Double(DispatchTime.now().uptimeNanoseconds - rotStart) / 1_000_000.0
            print(String(format: "[Probe] 横屏视口切换完成 (%.1f ms)", rotMs))
        }

        let scrollDurationSec = max(0.1, Double(scrollEndNs - scrollStartNs) / 1_000_000_000.0)
        let scrollFPS = Double(measuredFrames) / scrollDurationSec
        let bitrateMbps = (Double(measuredBytes) * 8.0 / scrollDurationSec) / 1_000_000.0

        let report = ProbeReport(
            codec: activeDisplay.activeCodec.displayName,
            logicalWidth: activeDisplay.logicalWidth,
            logicalHeight: activeDisplay.logicalHeight,
            pixelWidth: activeDisplay.pixelWidth,
            pixelHeight: activeDisplay.pixelHeight,
            backingScaleFactor: activeDisplay.backingScaleFactor,
            calibratedMinRTTMilliseconds: minRTTMs,
            totalDecodedFrames: finalTotalDecoded,
            scrollingDurationSeconds: scrollDurationSec,
            scrollingActualFPS: scrollFPS,
            scrollingBitrateMbps: bitrateMbps,
            captureToDecodeMedianMilliseconds: Self.percentile(frameLatencies, p: 0.50),
            captureToDecodeP95Milliseconds: Self.percentile(frameLatencies, p: 0.95),
            scrollInputToDecodedChangeMedianMilliseconds: Self.percentile(scrollResponseLatenciesMs, p: 0.50),
            scrollInputToDecodedChangeP95Milliseconds: Self.percentile(scrollResponseLatenciesMs, p: 0.95),
            receivedRefinementFrame: gotRefinement,
            sentClickPoint: [btnPoint.x, btnPoint.y],
            sentText: testText
        )

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let jsonData = try encoder.encode(report)
        try jsonData.write(to: outDir.appendingPathComponent("probe_report.json"))

        print("==================== Probe 闭环压测报告 ====================")
        print(String(format: "编码格式：%@ | 逻辑分辨率：%.0fx%.0f pt | 物理像素：%ux%u (@%.1fx)",
                     report.codec, report.logicalWidth, report.logicalHeight, report.pixelWidth, report.pixelHeight, report.backingScaleFactor))
        print(String(format: "时钟校准最小 RTT：%.2f ms | 累计解码帧数：%d", report.calibratedMinRTTMilliseconds, report.totalDecodedFrames))
        print(String(format: "连续滚动实际帧率：%.1f fps | 实时码率：%.2f Mbps", report.scrollingActualFPS, report.scrollingBitrateMbps))
        print(String(format: "截屏->解码完成延迟：中位数(P50) = %.2f ms | P95 = %.2f ms",
                     report.captureToDecodeMedianMilliseconds, report.captureToDecodeP95Milliseconds))
        print(String(format: "发送滚动输入->首帧变化解码完成延迟：中位数(P50) = %.2f ms | P95 = %.2f ms",
                     report.scrollInputToDecodedChangeMedianMilliseconds, report.scrollInputToDecodedChangeP95Milliseconds))
        Self.printSixStageBreakdown(impulseSamples: impulseSamples, testLogPath: options.testLogPath)
        print(String(format: "静止 ~250ms 高清刷新帧已捕获：%@", report.receivedRefinementFrame ? "是" : "否"))
        print(String(format: "注入按钮点击坐标：(%.1f, %.1f) | 注入文本：%@", btnPoint.x, btnPoint.y, testText))
        print("证据输出目录：\(outDir.path)")
        print("============================================================")
    }

    private func makeCGImage(from pixelBuffer: CVPixelBuffer) -> CGImage? {
        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)
        let ciImage = CIImage(cvPixelBuffer: pixelBuffer)
        return ciContext.createCGImage(ciImage, from: CGRect(x: 0, y: 0, width: width, height: height))
    }

    private static func computeRegionLumaSignature(pixelBuffer: CVPixelBuffer) -> Double {
        CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(pixelBuffer) else { return 0 }
        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)
        let bytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer)
        let ptr = base.assumingMemoryBound(to: UInt8.self)

        // Sample a grid across the lower half (where the striped scrollable list lives)
        let yStart = Int(Double(height) * 0.45)
        let yEnd = Int(Double(height) * 0.90)
        let xStart = Int(Double(width) * 0.05)
        let xEnd = Int(Double(width) * 0.65)
        guard yEnd > yStart, xEnd > xStart else { return 0 }

        var weightedSum: Double = 0
        var count: Double = 0
        var rowIndex = 0
        for y in stride(from: yStart, to: yEnd, by: 6) {
            let rowOffset = y * bytesPerRow
            rowIndex += 1
            for x in stride(from: xStart, to: xEnd, by: 12) {
                let px = rowOffset + x * 4
                let b = Double(ptr[px])
                let g = Double(ptr[px + 1])
                let r = Double(ptr[px + 2])
                let luma = 0.2126 * r + 0.7152 * g + 0.0722 * b
                // Multiply by vertical position weight so vertical row shift changes signature strongly
                weightedSum += luma * Double((rowIndex % 7) + 1)
                count += 1
            }
        }
        return count > 0 ? (weightedSum / count) : 0
    }

    private static func cropAndMagnify2x(image: CGImage) -> CGImage? {
        // Crop header + top of scrollable list containing multi-size Chinese & English text
        let cropRect = CGRect(
            x: 0,
            y: min(56, max(0, image.height / 20)),
            width: min(920, image.width),
            height: min(560, max(100, image.height - 60))
        )
        guard let cropped = image.cropping(to: cropRect) else { return nil }
        let dstW = cropped.width * 2
        let dstH = cropped.height * 2
        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(
                  data: nil,
                  width: dstW,
                  height: dstH,
                  bitsPerComponent: 8,
                  bytesPerRow: 0,
                  space: colorSpace,
                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ) else {
            return cropped
        }
        ctx.interpolationQuality = .none // Nearest-neighbor 2x zoom so pixel compression differences are crystal clear
        ctx.draw(cropped, in: CGRect(x: 0, y: 0, width: dstW, height: dstH))
        return ctx.makeImage()
    }

    private static func savePNG(_ cgImage: CGImage, to url: URL) {
        let rep = NSBitmapImageRep(cgImage: cgImage)
        if let png = rep.representation(using: .png, properties: [:]) {
            try? png.write(to: url)
        }
    }

    private static func percentile(_ values: [Double], p: Double) -> Double {
        guard !values.isEmpty else { return 0 }
        let sorted = values.sorted()
        let index = min(sorted.count - 1, max(0, Int((Double(sorted.count - 1) * p).rounded())))
        return sorted[index]
    }

    private struct ImpulseSample {
        let t0SendNs: UInt64
        let frameSeq: UInt64
        let t5cClientRecvNs: UInt64
        let t6DecodeDoneNs: UInt64
    }

    private static func printSixStageBreakdown(
        impulseSamples: [ImpulseSample],
        testLogPath: String?
    ) {
        guard !impulseSamples.isEmpty,
              let logPath = testLogPath,
              let content = try? String(contentsOfFile: logPath, encoding: .utf8) else {
            return
        }
        let lines = content.split(separator: "\n")

        func parseUInt64(_ key: String, in line: Substring) -> UInt64? {
            guard let r = line.range(of: "\(key)=") else { return nil }
            let rest = line[r.upperBound...]
            let end = rest.firstIndex(where: { $0 == " " || $0 == "\n" }) ?? rest.endIndex
            return UInt64(rest[..<end])
        }

        var injectEvents: [(t1: UInt64, t1b: UInt64)] = []
        var windowScrolls: [(tEnter: UInt64, tCommit: UInt64)] = []
        var frameTimings: [UInt64: (t3: UInt64, t4: UInt64, t4b: UInt64)] = [:]

        for line in lines {
            if line.contains("[STAGE_INJECT]"),
               let t1 = parseUInt64("t1RecvNs", in: line),
               let t1b = parseUInt64("t1bPostNs", in: line) {
                injectEvents.append((t1, t1b))
            } else if line.contains("[SCROLL]"),
                      let tE = parseUInt64("tEnterNs", in: line),
                      let tC = parseUInt64("tCommitNs", in: line) {
                windowScrolls.append((tE, tC))
            } else if line.contains("[STAGE_FRAME]"),
                      let seq = parseUInt64("seq", in: line),
                      let t3 = parseUInt64("t3CaptureNs", in: line),
                      let t4 = parseUInt64("t4EncStartNs", in: line),
                      let t4b = parseUInt64("t4bEncDoneNs", in: line) {
                frameTimings[seq] = (t3, t4, t4b)
            }
        }

        var s1InjectMs: [Double] = []
        var s2RedrawMs: [Double] = []
        var s3SCStreamMs: [Double] = []
        var s4EncodeMs: [Double] = []
        var s5SendRecvMs: [Double] = []
        var s6DecodeMs: [Double] = []

        for sample in impulseSamples {
            guard let ft = frameTimings[sample.frameSeq],
                  let inj = injectEvents.first(where: { $0.t1 >= sample.t0SendNs && $0.t1b <= ft.t3 }),
                  let win = windowScrolls.first(where: { $0.tEnter >= inj.t1 && $0.tCommit <= ft.t3 + 5_000_000 }) else {
                continue
            }
            s1InjectMs.append(Double(inj.t1b - sample.t0SendNs) / 1_000_000.0)
            s2RedrawMs.append(Double(win.tCommit >= inj.t1b ? (win.tCommit - inj.t1b) : 0) / 1_000_000.0)
            s3SCStreamMs.append(Double(ft.t3 >= win.tCommit ? (ft.t3 - win.tCommit) : 0) / 1_000_000.0)
            s4EncodeMs.append(Double(ft.t4b - ft.t3) / 1_000_000.0)
            s5SendRecvMs.append(Double(sample.t5cClientRecvNs >= ft.t4b ? (sample.t5cClientRecvNs - ft.t4b) : 0) / 1_000_000.0)
            s6DecodeMs.append(Double(sample.t6DecodeDoneNs - sample.t5cClientRecvNs) / 1_000_000.0)
        }

        guard !s1InjectMs.isEmpty else { return }
        print(String(
            format: "  └─ 6段拆解(P50 ms): 1.发送+CGEvent=%.2f | 2.窗口重绘=%.2f | 3.SCStream交付=%.2f | 4.排队+编码=%.2f | 5.网络收发=%.2f | 6.解码+校验=%.2f (样本=%d)",
            percentile(s1InjectMs, p: 0.5),
            percentile(s2RedrawMs, p: 0.5),
            percentile(s3SCStreamMs, p: 0.5),
            percentile(s4EncodeMs, p: 0.5),
            percentile(s5SendRecvMs, p: 0.5),
            percentile(s6DecodeMs, p: 0.5),
            s1InjectMs.count
        ))
    }

    internal struct LayoutTargets: Equatable {
        var buttonCenter: CGPoint
        var textFieldCenter: CGPoint
        var scrollListCenter: CGPoint
        var contextMenuCenter: CGPoint
        var hasContextMenuFromTestLog: Bool
    }

    internal static func parseLayoutFromTestLog(
        logPath: String?,
        fallbackWidth: Double,
        fallbackHeight: Double
    ) -> LayoutTargets {
        var result = LayoutTargets(
            buttonCenter: CGPoint(x: 110, y: 185),
            textFieldCenter: CGPoint(x: fallbackWidth * 0.45, y: 228),
            scrollListCenter: CGPoint(x: fallbackWidth * 0.5, y: fallbackHeight * 0.62),
            contextMenuCenter: CGPoint(x: fallbackWidth * 0.5, y: 280),
            hasContextMenuFromTestLog: false
        )
        guard let path = logPath,
              let content = try? String(contentsOfFile: path, encoding: .utf8) else {
            return result
        }
        let lines = content.split(separator: "\n").reversed()
        guard let layoutLine = lines.first(where: { $0.contains("[LAYOUT]") }) else {
            return result
        }

        func extractPair(_ key: String, in text: Substring) -> CGPoint? {
            guard let keyRange = text.range(of: "\(key)=(") else { return nil }
            let after = text[keyRange.upperBound...]
            guard let closeIdx = after.firstIndex(of: ")") else { return nil }
            let pair = after[..<closeIdx].split(separator: ",")
            guard pair.count == 2,
                  let x = Double(pair[0]),
                  let y = Double(pair[1]) else {
                return nil
            }
            return CGPoint(x: x, y: y)
        }

        if let btn = extractPair("button", in: layoutLine) { result.buttonCenter = btn }
        if let tf = extractPair("textField", in: layoutLine) { result.textFieldCenter = tf }
        if let sl = extractPair("scrollList", in: layoutLine) { result.scrollListCenter = sl }
        if let menu = extractPair("contextMenu", in: layoutLine) {
            result.contextMenuCenter = menu
            result.hasContextMenuFromTestLog = true
        }
        return result
    }
}
