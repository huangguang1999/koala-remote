import XCTest
import Darwin
import Network
import SwiftUI
import UIKit
import KoalaShared
@testable import Koala

final class KoalaiOSTests: XCTestCase {

    func testViewportZoomTransformBijectiveCoordinateMapping() {
        let displayConfig = DisplayConfigurationPayload(
            displayIdentifier: 1,
            logicalWidth: 526,
            logicalHeight: 1068,
            pixelWidth: 1052,
            pixelHeight: 2136,
            backingScaleFactor: 2.0,
            refreshRate: 120.0,
            orientation: .portrait,
            displaySizeTier: .largeText,
            activeCodec: .hevc
        )
        let viewSize = CGSize(width: 440, height: 894)

        // 1. Identity transform (scale = 1.0, offset = .zero)
        let identity = ViewportZoomTransform.identity
        let centerView = CGPoint(x: 220, y: 447)
        let centerRemote = identity.mapViewPointToRemoteDisplay(centerView, viewSize: viewSize, displayConfig: displayConfig)
        XCTAssertEqual(centerRemote.x, 263.0, accuracy: 0.01)
        XCTAssertEqual(centerRemote.y, 534.0, accuracy: 0.01)

        // 2. Local 2.0x zoom with pan offset (+40, -60)
        var zoomed = ViewportZoomTransform(scale: 2.0, offset: CGPoint(x: 40, y: -60))
        zoomed.clampOffset(for: viewSize)

        let testRemote = CGPoint(x: 185.0, y: 612.0)
        let mappedView = zoomed.mapRemoteDisplayPointToView(testRemote, viewSize: viewSize, displayConfig: displayConfig)
        let recoveredRemote = zoomed.mapViewPointToRemoteDisplay(mappedView, viewSize: viewSize, displayConfig: displayConfig)
        XCTAssertEqual(recoveredRemote.x, testRemote.x, accuracy: 0.05)
        XCTAssertEqual(recoveredRemote.y, testRemote.y, accuracy: 0.05)
    }

    func testTrackpadDeltaClampingInsideDisplay() {
        let displayConfig = DisplayConfigurationPayload(
            displayIdentifier: 1,
            logicalWidth: 526,
            logicalHeight: 1068,
            pixelWidth: 1052,
            pixelHeight: 2136,
            backingScaleFactor: 2.0,
            refreshRate: 120.0,
            orientation: .portrait,
            displaySizeTier: .largeText,
            activeCodec: .hevc
        )
        let viewSize = CGSize(width: 440, height: 894)
        let transform = ViewportZoomTransform.identity

        let clampedMax = transform.applyTrackpadDelta(
            CGVector(dx: 5000, dy: 9000),
            from: CGPoint(x: 200, y: 200),
            viewSize: viewSize,
            displayConfig: displayConfig
        )
        XCTAssertEqual(clampedMax.x, 525.5, accuracy: 0.01)
        XCTAssertEqual(clampedMax.y, 1067.5, accuracy: 0.01)

        let clampedMin = transform.applyTrackpadDelta(
            CGVector(dx: -5000, dy: -9000),
            from: CGPoint(x: 200, y: 200),
            viewSize: viewSize,
            displayConfig: displayConfig
        )
        XCTAssertEqual(clampedMin.x, 0.5, accuracy: 0.01)
        XCTAssertEqual(clampedMin.y, 0.5, accuracy: 0.01)
    }

    @MainActor
    func testSavedHostStoreUpsertAndMostRecent() throws {
        let suiteName = "KoalaTestSuite.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = SavedHostStore(defaults: defaults)
        let key = Data(repeating: 0x5A, count: 32)
        let creds = try PairingCredentials(
            secretKey: key,
            host: "100.64.1.10",
            port: 47800,
            useTLS: true,
            serverName: "StudioMac"
        )
        store.upsert(from: creds)
        XCTAssertEqual(store.savedHosts.count, 1)
        XCTAssertEqual(store.mostRecentCredentials, creds)
    }

    func testChinesePinyinIMEMarkedTextIgnoredAndCommittedOnlySent() {
        let tracker = CommittedTextIMETracker()
        var modifierState = OneShotModifierBarState()

        // 1. Intermediate Pinyin composition ("suishenping" with markedTextRange != nil) -> MUST NOT emit text
        let markedStep1 = tracker.processTextChange(
            currentText: CommittedTextIMETracker.sentinelString + "sui shen ping",
            hasMarkedText: true,
            consumeArmedModifiers: { modifierState.consumeArmedModifiers() }
        )
        XCTAssertEqual(markedStep1.action, .ignoreMarkedComposition)
        XCTAssertFalse(markedStep1.shouldResetToSentinel)

        // 2. Candidate confirmed ("手机屏" with markedTextRange == nil) -> emits committed Chinese characters once
        let committedStep = tracker.processTextChange(
            currentText: CommittedTextIMETracker.sentinelString + "手机屏",
            hasMarkedText: false,
            consumeArmedModifiers: { modifierState.consumeArmedModifiers() }
        )
        XCTAssertEqual(committedStep.action, .committedText("手机屏"))
        XCTAssertTrue(committedStep.shouldResetToSentinel)
    }

    func testOneShotModifierBarLockAndAutoConsume() {
        let tracker = CommittedTextIMETracker()
        var modifierState = OneShotModifierBarState()
        XCTAssertFalse(modifierState.hasArmedModifiers)

        modifierState.toggle(.command)
        modifierState.toggle(.shift)
        XCTAssertTrue(modifierState.isArmed(.command))
        XCTAssertTrue(modifierState.isArmed(.shift))

        // Typing 'z' while ⌘⇧ are armed emits modifiedCharacter("z", [.command, .shift]) and auto-clears locks
        let result = tracker.processTextChange(
            currentText: CommittedTextIMETracker.sentinelString + "Z",
            hasMarkedText: false,
            consumeArmedModifiers: { modifierState.consumeArmedModifiers() }
        )
        XCTAssertEqual(result.action, .modifiedCharacter(character: "z", modifiers: [.command, .shift]))
        XCTAssertTrue(result.shouldResetToSentinel)
        XCTAssertFalse(modifierState.hasArmedModifiers)
    }

    func testSentinelBackspaceAndReturnKeyDetection() {
        let tracker = CommittedTextIMETracker()
        var modifierState = OneShotModifierBarState()

        let backspaceResult = tracker.processTextChange(
            currentText: "",
            hasMarkedText: false,
            consumeArmedModifiers: { modifierState.consumeArmedModifiers() }
        )
        XCTAssertEqual(backspaceResult.action, .backspace)
        XCTAssertTrue(backspaceResult.shouldResetToSentinel)

        let returnResult = tracker.processTextChange(
            currentText: CommittedTextIMETracker.sentinelString + "\n",
            hasMarkedText: false,
            consumeArmedModifiers: { modifierState.consumeArmedModifiers() }
        )
        XCTAssertEqual(returnResult.action, .returnKey(precedingText: nil))
        XCTAssertTrue(returnResult.shouldResetToSentinel)
    }

    @MainActor
    func testLocalZoomClampingBounds() {
        let viewSize = CGSize(width: 440, height: 894)
        let excessive = ViewportZoomTransform(scale: 2.0, offset: CGPoint(x: 999, y: -999))
        let clamped = TouchGestureOverlayRepresentable.Coordinator.clampZoomTransform(excessive, in: viewSize)
        XCTAssertEqual(clamped.scale, 2.0, accuracy: 0.001)
        XCTAssertEqual(clamped.offset.x, 220.0, accuracy: 0.01)
        XCTAssertEqual(clamped.offset.y, -447.0, accuracy: 0.01)
    }

    @MainActor
    func testApplyPairingStringLoopbackAndUSBEntersUSBListenerOnRealDevice() throws {
        let suiteName = "KoalaTestSuite.USBRoute.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let usbPort = try allocateFreeLoopbackTestPort()
        let store = SavedHostStore(defaults: defaults)
        store.isUSBAutoListenEnabled = false
        let client = KoalaSessionClient(
            hostStore: store,
            isSimulatorEnvironment: false
        )
        defer { client.disconnect() }

        let key = Data(repeating: 0x3C, count: 32)
        let creds = try PairingCredentials(
            secretKey: key,
            host: "127.0.0.1",
            port: 47800,
            useTLS: false,
            serverName: "TestStudio",
            usbAvailable: true,
            usbPort: usbPort
        )

        let accepted = client.applyPairingString(creds.toPairingURIString())
        XCTAssertTrue(accepted)
        XCTAssertEqual(store.savedHosts.count, 1)
        XCTAssertEqual(store.mostRecentCredentials?.secretKey, key)
        XCTAssertTrue(store.isUSBAutoListenEnabled)
        XCTAssertEqual(client.connectionState, .listeningUSB(usbPort))
        XCTAssertNil(client.lastConnectionError)
    }

    @MainActor
    func testApplyPairingStringInvalidFormatSurfacesChineseError() {
        let suiteName = "KoalaTestSuite.BadPair.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = SavedHostStore(defaults: defaults)
        let client = KoalaSessionClient(
            hostStore: store,
            isSimulatorEnvironment: false
        )
        defer { client.disconnect() }

        let accepted = client.applyPairingString("koala://pair?host=127.0.0.1&port=notaport&key=zz")
        XCTAssertFalse(accepted)
        XCTAssertEqual(client.lastConnectionError?.canRetry, false)
        XCTAssertTrue(client.lastConnectionError?.message.contains("配对串格式错误") ?? false)
        if case .failed(let msg) = client.connectionState {
            XCTAssertTrue(msg.contains("配对串格式错误"))
        } else {
            XCTFail("Expected .failed state, got \(client.connectionState)")
        }
    }

    @MainActor
    func testDirectConnectRefusedFallsBackToUSBListeningAndKeepsErrorWithRetry() async throws {
        let suiteName = "KoalaTestSuite.Fallback.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let closedDirectPort = try allocateFreeLoopbackTestPort()
        let fallbackUSBPort = try allocateFreeLoopbackTestPort()

        let store = SavedHostStore(defaults: defaults)
        store.isUSBAutoListenEnabled = true
        let key = Data(repeating: 0x7A, count: 32)
        let savedCreds = try PairingCredentials(
            secretKey: key,
            host: "127.0.0.1",
            port: closedDirectPort,
            useTLS: false,
            serverName: "StudioMac",
            usbAvailable: true,
            usbPort: fallbackUSBPort
        )
        store.upsert(from: savedCreds)

        // isSimulatorEnvironment: true lets loopback enter direct-connect path and hit ECONNREFUSED deterministically.
        let client = KoalaSessionClient(
            hostStore: store,
            isSimulatorEnvironment: true,
            directConnectTimeoutSeconds: 2.0
        )
        defer { client.disconnect() }

        let accepted = client.applyPairingString(savedCreds.toPairingURIString())
        XCTAssertTrue(accepted)
        XCTAssertTrue(client.connectionState.isConnecting)

        let deadline = Date().addingTimeInterval(3.0)
        while client.connectionState.isConnecting && Date() < deadline {
            try await Task.sleep(nanoseconds: 50_000_000)
        }

        XCTAssertEqual(client.connectionState, .listeningUSB(fallbackUSBPort))
        XCTAssertEqual(client.lastConnectionError?.canRetry, true)
        XCTAssertTrue(
            client.lastConnectionError?.message.contains("Mac 服务没运行或端口不对") ?? false,
            "Unexpected error message: \(client.lastConnectionError?.message ?? "nil")"
        )
    }

    @MainActor
    func testDirectConnectAuthenticationTimeoutExitsConnectingWithChineseReason() async throws {
        let suiteName = "KoalaTestSuite.Timeout.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        // Bind a silent TCP server on an ephemeral loopback port that accepts connections but never replies.
        let listenFD = socket(AF_INET, SOCK_STREAM, 0)
        XCTAssertGreaterThanOrEqual(listenFD, 0)
        defer { Darwin.close(listenFD) }

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        let bindRes = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(listenFD, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        XCTAssertEqual(bindRes, 0)
        XCTAssertEqual(Darwin.listen(listenFD, 4), 0)

        var boundAddr = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let nameRes = withUnsafeMutablePointer(to: &boundAddr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getsockname(listenFD, $0, &len)
            }
        }
        XCTAssertEqual(nameRes, 0)
        let silentPort = UInt16(bigEndian: boundAddr.sin_port)

        let store = SavedHostStore(defaults: defaults)
        store.isUSBAutoListenEnabled = false
        let client = KoalaSessionClient(
            hostStore: store,
            isSimulatorEnvironment: true,
            directConnectTimeoutSeconds: 0.35
        )
        defer { client.disconnect() }

        let creds = try PairingCredentials(
            secretKey: Data(repeating: 0x91, count: 32),
            host: "127.0.0.1",
            port: silentPort,
            useTLS: false,
            serverName: "SilentMac"
        )
        client.applyPairingCredentials(creds)
        XCTAssertTrue(client.connectionState.isConnecting)

        let deadline = Date().addingTimeInterval(2.5)
        while client.connectionState.isConnecting && Date() < deadline {
            try await Task.sleep(nanoseconds: 50_000_000)
        }

        XCTAssertEqual(client.lastConnectionError?.canRetry, true)
        XCTAssertTrue(
            client.lastConnectionError?.message.contains("不在同一网络，或者防火墙拦住了") ?? false,
            "Unexpected timeout error: \(client.lastConnectionError?.message ?? "nil")"
        )
        if case .failed(let msg) = client.connectionState {
            XCTAssertTrue(msg.contains("不在同一网络，或者防火墙拦住了"))
        } else {
            XCTFail("Expected .failed state when USB auto-listen is off, got \(client.connectionState)")
        }
    }

    // MARK: - T2 Rework Regression Tests

    private final class MockClientTransportChannel: ClientSessionTransportChannel {
        let remoteDescription: String
        var onMessage: ((ProtocolMessage) -> Void)?
        var onDisconnect: ((Error?) -> Void)?
        var onReady: (() -> Void)?
        var onWaiting: ((NWError) -> Void)?

        var emitDisconnectOnClose: Bool
        var extraDisconnectErrorAfterClose: Error?
        private let sendLock = NSLock()
        private var _sentMessages: [ProtocolMessage] = []
        var sentMessages: [ProtocolMessage] {
            sendLock.lock()
            defer { sendLock.unlock() }
            return _sentMessages
        }
        private(set) var didStart = false
        private(set) var didClose = false

        init(
            remoteDescription: String = "mock-endpoint",
            emitDisconnectOnClose: Bool = true,
            extraDisconnectErrorAfterClose: Error? = nil
        ) {
            self.remoteDescription = remoteDescription
            self.emitDisconnectOnClose = emitDisconnectOnClose
            self.extraDisconnectErrorAfterClose = extraDisconnectErrorAfterClose
        }

        func start() {
            didStart = true
        }

        func send(_ message: ProtocolMessage, completion: ((Error?) -> Void)?) {
            sendLock.lock()
            _sentMessages.append(message)
            sendLock.unlock()
            completion?(nil)
        }

        func close() {
            guard !didClose else { return }
            didClose = true
            if emitDisconnectOnClose {
                // 模拟 NWConnection.cancel() 触发的 .cancelled -> onDisconnect(nil) 及异步残留断开回调。
                onDisconnect?(nil)
                if let extraError = extraDisconnectErrorAfterClose {
                    DispatchQueue.global().asyncAfter(deadline: .now() + 0.02) { [weak self] in
                        self?.onDisconnect?(extraError)
                    }
                }
            }
        }
    }

    /// 在主线程上轮询，直到 `condition` 成立，超时则记一次失败。认证结果和紧随其后的消息同一轮送进来时，
    /// 后面的消息先由晋升闸门暂存，认证后在后台队列排空，再切回主线程处理；CI 机器忙时这一圈会超过任何固定的
    /// sleep（2026-12-22 公开 CI 上显示配置晚于 60 毫秒才生效），所以等结果本身，不等固定时长。
    @MainActor
    private func waitUntil(
        _ description: String,
        timeout: TimeInterval = 3.0,
        condition: () -> Bool
    ) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() && Date() < deadline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertTrue(condition(), "\(description)：\(timeout) 秒内没有等到")
    }

    /// 绑定并保持一个真实回环监听 socket（用于复现 EADDRINUSE），调用方负责 Darwin.close。
    private func bindAndHoldLoopbackListeningSocket() throws -> (fd: Int32, port: UInt16) {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        XCTAssertGreaterThanOrEqual(fd, 0)
        var reuse: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        let bindRes = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        XCTAssertEqual(bindRes, 0)
        XCTAssertEqual(Darwin.listen(fd, 4), 0)

        var boundAddr = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let nameRes = withUnsafeMutablePointer(to: &boundAddr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getsockname(fd, $0, &len)
            }
        }
        XCTAssertEqual(nameRes, 0)
        return (fd, UInt16(bigEndian: boundAddr.sin_port))
    }

    @MainActor
    func testUSBAutoListenerForceRestartIsIdempotentWhileSetupOrReady() async throws {
        let suiteName = "KoalaTestSuite.USBIdempotent.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let usbPort = try allocateFreeLoopbackTestPort()
        let key = Data(repeating: 0x4E, count: 32)
        let store = SavedHostStore(defaults: defaults)
        let client = KoalaSessionClient(hostStore: store, isSimulatorEnvironment: false)
        defer { client.disconnect() }

        // 首次启动后立刻以 forceRestart: true 再调用一次（模拟 --auto-pair 后紧跟 willEnterForeground）。
        client.startUSBAutoListener(port: usbPort, secretKey: key, preserveConnectionError: false, forceRestart: false)
        XCTAssertEqual(client.usbListenerCreationCount, 1)

        client.startUSBAutoListener(port: usbPort, secretKey: key, preserveConnectionError: false, forceRestart: true)
        XCTAssertEqual(client.usbListenerCreationCount, 1, "同端口同密钥在 setup 状态 forceRestart 不应创建第二个监听器")
        XCTAssertEqual(client.connectionState, .listeningUSB(usbPort))
        XCTAssertNil(client.lastConnectionError)

        // 等待监听器进入 ready 后再次 forceRestart，仍应保持幂等、不重建且无 EADDRINUSE 报错。
        try await Task.sleep(nanoseconds: 250_000_000)
        client.startUSBAutoListener(port: usbPort, secretKey: key, preserveConnectionError: false, forceRestart: true)
        try await Task.sleep(nanoseconds: 150_000_000)

        XCTAssertEqual(client.usbListenerCreationCount, 1, "同端口同密钥在 ready 状态 forceRestart 不应创建第二个监听器")
        XCTAssertEqual(client.connectionState, .listeningUSB(usbPort))
        XCTAssertNil(client.lastConnectionError)
    }

    @MainActor
    func testUSBAutoListenerWaitsForCancelledBeforeRebindingSamePort() async throws {
        let suiteName = "KoalaTestSuite.USBRebind.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let usbPort = try allocateFreeLoopbackTestPort()
        let key = Data(repeating: 0x52, count: 32)
        let store = SavedHostStore(defaults: defaults)
        let client = KoalaSessionClient(hostStore: store, isSimulatorEnvironment: false)
        defer { client.disconnect() }

        client.startUSBAutoListener(port: usbPort, secretKey: key)
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(client.usbListenerCreationCount, 1)

        // 显式 stop 后立即重绑同一端口：应等待旧监听器进入 .cancelled 再创建新监听器，不触发 EADDRINUSE。
        client.stopUSBAutoListener()
        client.startUSBAutoListener(port: usbPort, secretKey: key)

        try await Task.sleep(nanoseconds: 350_000_000)
        XCTAssertEqual(client.usbListenerCreationCount, 2)
        XCTAssertEqual(client.connectionState, .listeningUSB(usbPort))
        XCTAssertNil(client.lastConnectionError)
    }

    @MainActor
    func testUSBAutoListenerAddressInUseRetriesSilentlyAndShowsChineseErrorWhenExhausted() async throws {
        let suiteName = "KoalaTestSuite.USBEAddrInUse.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let (occupiedFD, occupiedPort) = try bindAndHoldLoopbackListeningSocket()
        var closedOccupiedFD = false
        defer {
            if !closedOccupiedFD { Darwin.close(occupiedFD) }
        }

        let key = Data(repeating: 0x61, count: 32)
        let store = SavedHostStore(defaults: defaults)
        let client = KoalaSessionClient(
            hostStore: store,
            isSimulatorEnvironment: false,
            usbListenerRetryBudgetSeconds: 0.45,
            usbListenerInitialRetryDelaySeconds: 0.1
        )
        defer { client.disconnect() }

        // 1. 端口持续被占用超过退避预算：期间不报错，耗尽后报中文端口占用错误且不带「连接失败：」前缀。
        client.startUSBAutoListener(port: occupiedPort, secretKey: key)
        try await Task.sleep(nanoseconds: 120_000_000)
        XCTAssertEqual(client.connectionState, .listeningUSB(occupiedPort), "退避重试期间应保持等待 USB 连接状态")
        XCTAssertNil(client.lastConnectionError, "退避重试期间不应提前展示错误")

        let deadline = Date().addingTimeInterval(2.0)
        while client.lastConnectionError == nil && Date() < deadline {
            try await Task.sleep(nanoseconds: 50_000_000)
        }

        let expectedMessage = "USB 端口 \(occupiedPort) 被占用，请稍后重试或重启 App"
        XCTAssertEqual(client.lastConnectionError?.message, expectedMessage)
        XCTAssertFalse(client.lastConnectionError?.message.contains("连接失败：") ?? true)
        XCTAssertEqual(client.connectionState, .failed(expectedMessage))

        // 2. 端口占用在退避窗口内释放：应自动恢复进入监听且无任何报错。
        let recoverClient = KoalaSessionClient(
            hostStore: store,
            isSimulatorEnvironment: false,
            usbListenerRetryBudgetSeconds: 1.5,
            usbListenerInitialRetryDelaySeconds: 0.1
        )
        defer { recoverClient.disconnect() }

        recoverClient.startUSBAutoListener(port: occupiedPort, secretKey: key)
        try await Task.sleep(nanoseconds: 150_000_000)
        XCTAssertEqual(recoverClient.connectionState, .listeningUSB(occupiedPort))
        XCTAssertNil(recoverClient.lastConnectionError)

        Darwin.close(occupiedFD)
        closedOccupiedFD = true
        try await Task.sleep(nanoseconds: 500_000_000)

        XCTAssertEqual(recoverClient.connectionState, .listeningUSB(occupiedPort))
        XCTAssertNil(recoverClient.lastConnectionError)
    }

    @MainActor
    func testTimeoutAndWaitingReasonsAreNeverOverwrittenBySubsequentDisconnect() async throws {
        let suiteName = "KoalaTestSuite.NoOverwrite.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = SavedHostStore(defaults: defaults)
        store.isUSBAutoListenEnabled = false
        let key = Data(repeating: 0x83, count: 32)
        let creds = try PairingCredentials(
            secretKey: key,
            host: "203.0.113.254",
            port: 47800,
            useTLS: false,
            serverName: "UnreachableMac"
        )

        // 1. 超时先确定原因后，通道 close() 触发的同步/异步 onDisconnect(nil/ECONNRESET) 绝不能改写原因。
        let timeoutChannel = MockClientTransportChannel(
            emitDisconnectOnClose: true,
            extraDisconnectErrorAfterClose: NWError.posix(.ECONNRESET)
        )
        let timeoutClient = KoalaSessionClient(
            hostStore: store,
            isSimulatorEnvironment: false,
            directConnectTimeoutSeconds: 0.2,
            directChannelFactory: { _ in timeoutChannel }
        )
        defer { timeoutClient.disconnect() }

        timeoutClient.applyPairingCredentials(creds)
        XCTAssertTrue(timeoutClient.connectionState.isConnecting)

        try await Task.sleep(nanoseconds: 450_000_000)
        // 额外再投递一次迟到的 onDisconnect(nil)，模拟队列乱序到达。
        timeoutChannel.onDisconnect?(nil)
        try await Task.sleep(nanoseconds: 80_000_000)

        XCTAssertEqual(timeoutClient.lastConnectionError?.message, "连接超时：不在同一网络，或者防火墙拦住了")
        XCTAssertEqual(timeoutClient.connectionState, .failed("连接超时：不在同一网络，或者防火墙拦住了"))
        XCTAssertFalse(timeoutClient.lastConnectionError?.message.contains("Mac 端结束了连接") ?? true)

        // 2. waiting 先确定拒绝原因后，后续 onDisconnect(nil) 绝不能改写原因。
        let waitingChannel = MockClientTransportChannel(emitDisconnectOnClose: true)
        let waitingClient = KoalaSessionClient(
            hostStore: store,
            isSimulatorEnvironment: false,
            directConnectTimeoutSeconds: 2.0,
            directChannelFactory: { _ in waitingChannel }
        )
        defer { waitingClient.disconnect() }

        waitingClient.applyPairingCredentials(creds)
        waitingChannel.onWaiting?(NWError.posix(.ECONNREFUSED))
        try await Task.sleep(nanoseconds: 120_000_000)
        waitingChannel.onDisconnect?(nil)
        try await Task.sleep(nanoseconds: 80_000_000)

        XCTAssertEqual(waitingClient.lastConnectionError?.message, "连接被拒绝：Mac 服务没运行或端口不对")
        XCTAssertEqual(waitingClient.connectionState, .failed("连接被拒绝：Mac 服务没运行或端口不对"))

        // 3. 未 ready 或已 ready 但未认证时收到 onDisconnect(nil)，绝不能展示「Mac 端结束了连接」。
        let preReadyChannel = MockClientTransportChannel(emitDisconnectOnClose: false)
        let preReadyClient = KoalaSessionClient(
            hostStore: store,
            isSimulatorEnvironment: false,
            directConnectTimeoutSeconds: 2.0,
            directChannelFactory: { _ in preReadyChannel }
        )
        defer { preReadyClient.disconnect() }

        preReadyClient.applyPairingCredentials(creds)
        preReadyChannel.onDisconnect?(nil)
        try await Task.sleep(nanoseconds: 120_000_000)
        XCTAssertFalse(preReadyClient.lastConnectionError?.message.contains("Mac 端结束了连接") ?? true)
        XCTAssertEqual(preReadyClient.lastConnectionError?.message, "连接超时：不在同一网络，或者防火墙拦住了")

        let preAuthChannel = MockClientTransportChannel(emitDisconnectOnClose: false)
        let preAuthClient = KoalaSessionClient(
            hostStore: store,
            isSimulatorEnvironment: false,
            directConnectTimeoutSeconds: 2.0,
            directChannelFactory: { _ in preAuthChannel }
        )
        defer { preAuthClient.disconnect() }

        preAuthClient.applyPairingCredentials(creds)
        preAuthChannel.onReady?()
        try await Task.sleep(nanoseconds: 50_000_000)
        preAuthChannel.onDisconnect?(nil)
        try await Task.sleep(nanoseconds: 120_000_000)
        XCTAssertFalse(preAuthClient.lastConnectionError?.message.contains("Mac 端结束了连接") ?? true)
    }

    @MainActor
    func testLanPlusUSBPairingAttemptsDirectConnectFirstThenFallsBackToUSBOnRealDevice() async throws {
        let suiteName = "KoalaTestSuite.LanUSBFallback.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let fallbackUSBPort = try allocateFreeLoopbackTestPort()
        let store = SavedHostStore(defaults: defaults)
        // 首次安装场景：hostStore 为空，默认开启 USB 自动监听。
        XCTAssertTrue(store.savedHosts.isEmpty)
        XCTAssertTrue(store.isUSBAutoListenEnabled)

        let silentChannel = MockClientTransportChannel(emitDisconnectOnClose: true)
        let client = KoalaSessionClient(
            hostStore: store,
            isSimulatorEnvironment: false,
            directConnectTimeoutSeconds: 0.25,
            directChannelFactory: { _ in silentChannel }
        )
        defer { client.disconnect() }

        let key = Data(repeating: 0x99, count: 32)
        let lanUSBCreds = try PairingCredentials(
            secretKey: key,
            host: "198.51.100.50",
            port: 47800,
            useTLS: true,
            serverName: "StudioLanUSB",
            usbAvailable: true,
            usbPort: fallbackUSBPort
        )

        // 真机上 serve --lan --usb 配对串应先尝试直连局域网，而不是跳过局域网直接等 USB。
        let accepted = client.applyPairingString(lanUSBCreds.toPairingURIString())
        XCTAssertTrue(accepted)
        XCTAssertEqual(client.connectionState, .connecting("198.51.100.50:47800"))
        XCTAssertTrue(silentChannel.didStart)

        // 直连超时后，应保留超时中文原因与重试按钮，并持久化密钥自动回退至 USB 监听。
        let deadline = Date().addingTimeInterval(2.0)
        while client.connectionState.isConnecting && Date() < deadline {
            try await Task.sleep(nanoseconds: 40_000_000)
        }

        XCTAssertEqual(client.connectionState, .listeningUSB(fallbackUSBPort))
        XCTAssertEqual(store.savedHosts.count, 1)
        XCTAssertEqual(store.mostRecentCredentials?.secretKey, key)
        XCTAssertEqual(client.lastConnectionError?.canRetry, true)
        XCTAssertEqual(client.lastConnectionError?.message, "连接超时：不在同一网络，或者防火墙拦住了")
    }

    @MainActor
    func testMacStatusBannersAndEncryptedUnlockRoundTripOnClient() async throws {
        let suiteName = "KoalaTestSuite.MacStatusUnlock.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = SavedHostStore(defaults: defaults)
        store.isUSBAutoListenEnabled = false

        let key = try PairingCrypto.generateRandomBytes(count: 32)
        let gate = ServerSessionSecurityGate(masterSecret: key)
        var capturedUnlockRequests: [UnlockMacRequestPayload] = []

        let mockChannel = MockClientTransportChannel(emitDisconnectOnClose: false)
        let client = KoalaSessionClient(
            hostStore: store,
            isSimulatorEnvironment: false,
            directConnectTimeoutSeconds: 3.0,
            directChannelFactory: { _ in mockChannel }
        )
        defer { client.disconnect() }

        let creds = try PairingCredentials(
            secretKey: key,
            host: "198.51.100.90",
            port: 47800,
            useTLS: true,
            serverName: "StudioUnlockTest"
        )
        client.applyPairingCredentials(creds)
        mockChannel.onReady?()

        // Wait for client Hello and drive full HMAC handshake through ServerSessionSecurityGate
        try await Task.sleep(nanoseconds: 80_000_000)
        guard let helloMsg = mockChannel.sentMessages.first(where: { $0.messageType == .hello }) else {
            return XCTFail("客户端应先发送 Hello")
        }
        guard case .sendChallenge(let challenge) = try gate.processIncomingMessage(helloMsg) else {
            return XCTFail("服务端门禁应返回认证挑战")
        }
        mockChannel.onMessage?(.authenticationChallenge(challenge))

        try await Task.sleep(nanoseconds: 80_000_000)
        guard let authRespMsg = mockChannel.sentMessages.first(where: { $0.messageType == .authenticationResponseWithInitialDisplaySource }) else {
            return XCTFail("客户端应发送带初始显示源的 HMAC 认证响应")
        }
        guard case .authenticationResponseWithInitialDisplaySource(let authenticationPayload) = authRespMsg else {
            return XCTFail("协议 7 客户端应使用 0xA5")
        }
        XCTAssertEqual(authenticationPayload.initialTarget, .virtualDisplay)
        guard case .authenticationSucceeded(let okResult, _) = try gate.processIncomingMessage(authRespMsg) else {
            return XCTFail("服务端门禁应认证通过")
        }
        mockChannel.onMessage?(.authenticationResult(okResult))
        try await Task.sleep(nanoseconds: 80_000_000)

        // Both sides must retain serverNonce and clientNonce after authentication
        let serverNonces = try XCTUnwrap(gate.authenticatedNonces)
        let clientNonces = try XCTUnwrap(client.retainedSessionNonces)
        XCTAssertEqual(clientNonces.serverNonce, serverNonces.serverNonce)
        XCTAssertEqual(clientNonces.clientNonce, serverNonces.clientNonce)

        // 1. Missing Accessibility permission shows dismissible banner, and granting permission clears it
        mockChannel.onMessage?(
            .macStatus(MacStatusPayload(isScreenLocked: false, isAccessibilityTrusted: false, hasPostEventAccess: false))
        )
        try await Task.sleep(nanoseconds: 60_000_000)
        XCTAssertTrue(client.shouldShowAccessibilityPermissionBanner)
        XCTAssertFalse(client.shouldShowMacLockedBanner)
        XCTAssertEqual(
            KoalaSessionClient.accessibilityPermissionBannerText,
            "Mac 缺少辅助功能权限，触控和键盘不会生效。请在 Mac 的「系统设置 → 隐私与安全性 → 辅助功能」（macOS 27 起叫「设备控制和数据访问」）里打开 Koala；如果是在终端里运行 koala-mac，就打开「终端」。"
        )

        client.dismissAccessibilityPermissionBanner()
        XCTAssertFalse(client.shouldShowAccessibilityPermissionBanner)

        mockChannel.onMessage?(
            .macStatus(MacStatusPayload(isScreenLocked: false, isAccessibilityTrusted: true, hasPostEventAccess: true))
        )
        try await Task.sleep(nanoseconds: 60_000_000)
        XCTAssertFalse(client.shouldShowAccessibilityPermissionBanner)
        XCTAssertFalse(client.isAccessibilityBannerDismissed)

        // 2. When Mac is not locked, submitting password is rejected locally without sending over wire
        XCTAssertFalse(client.submitMacUnlockPassword("ShouldNotSend!1"))
        XCTAssertEqual(client.latestUnlockFeedback?.status, .notLocked)
        XCTAssertEqual(client.latestUnlockFeedback?.message, "Mac 当前未锁屏")
        XCTAssertFalse(mockChannel.sentMessages.contains(where: { $0.messageType == .unlockMacRequest }))

        // 3. Mac locked -> banner appears, submitting password encrypts with session HKDF key and sends request
        mockChannel.onMessage?(
            .macStatus(MacStatusPayload(isScreenLocked: true, isAccessibilityTrusted: true, hasPostEventAccess: true))
        )
        try await Task.sleep(nanoseconds: 60_000_000)
        XCTAssertTrue(client.shouldShowMacLockedBanner)

        let submitted = client.submitMacUnlockPassword("Pass@2026!")
        XCTAssertTrue(submitted)
        XCTAssertTrue(client.isUnlockingMac)

        for msg in mockChannel.sentMessages {
            if case .unlockMacRequest(let req) = msg {
                capturedUnlockRequests.append(req)
            }
        }
        let sentUnlock = try XCTUnwrap(capturedUnlockRequests.last)
        var decryptedBytes = try PairingCrypto.decryptUnlockPasswordBytes(
            sentUnlock.sealedBoxData,
            masterSecret: key,
            serverNonce: serverNonces.serverNonce,
            clientNonce: serverNonces.clientNonce
        )
        XCTAssertEqual(String(decoding: decryptedBytes, as: UTF8.self), "Pass@2026!")
        SecureZeroing.wipe(&decryptedBytes)

        // 4. Wrong password feedback keeps locked banner visible for retry; success auto-hides locked banner
        mockChannel.onMessage?(
            .unlockMacResponse(UnlockMacResponsePayload(status: .stillLocked, message: "Mac 仍处于锁屏状态，可能密码错误，请重试"))
        )
        try await Task.sleep(nanoseconds: 60_000_000)
        XCTAssertFalse(client.isUnlockingMac)
        XCTAssertEqual(client.latestUnlockFeedback?.status, .stillLocked)
        XCTAssertTrue(client.shouldShowMacLockedBanner)

        mockChannel.onMessage?(
            .unlockMacResponse(UnlockMacResponsePayload(status: .succeeded, message: "Mac 已解锁"))
        )
        try await Task.sleep(nanoseconds: 60_000_000)
        XCTAssertFalse(client.isUnlockingMac)
        XCTAssertEqual(client.latestUnlockFeedback?.status, .succeeded)
        XCTAssertFalse(client.shouldShowMacLockedBanner)
    }

    // MARK: - T2b Foreground Direct Reconnect Regression Tests

    @MainActor
    func testForegroundReconnectsLANFromFailedAndCancelsQueuedReconnectTask() async throws {
        let suiteName = "KoalaTestSuite.ForegroundLAN.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = SavedHostStore(defaults: defaults)
        store.isUSBAutoListenEnabled = false

        let key = try PairingCrypto.generateRandomBytes(count: 32)
        let lanCreds = try PairingCredentials(
            secretKey: key,
            host: "198.51.100.88",
            port: 47800,
            useTLS: true,
            serverName: "StudioLAN"
        )

        var createdChannels: [MockClientTransportChannel] = []
        let client = KoalaSessionClient(
            hostStore: store,
            isSimulatorEnvironment: false,
            directConnectTimeoutSeconds: 3.0,
            directChannelFactory: { _ in
                let ch = MockClientTransportChannel(emitDisconnectOnClose: false)
                createdChannels.append(ch)
                return ch
            }
        )
        defer { client.disconnect() }

        // 1. Initial direct attempt fails -> enters .failed
        client.applyPairingCredentials(lanCreds)
        XCTAssertEqual(createdChannels.count, 1)
        XCTAssertEqual(client.connectionState, .connecting("198.51.100.88:47800"))

        createdChannels[0].onWaiting?(NWError.posix(.ECONNREFUSED))
        try await Task.sleep(nanoseconds: 80_000_000)
        if case .failed = client.connectionState {
            // expected
        } else {
            return XCTFail("预期进入 .failed 状态，实际为 \(client.connectionState)")
        }

        // 2. Posting willEnterForegroundNotification in .failed must launch exactly 1 new direct connection
        NotificationCenter.default.post(name: UIApplication.willEnterForegroundNotification, object: nil)
        try await Task.sleep(nanoseconds: 80_000_000)
        XCTAssertEqual(createdChannels.count, 2, "局域网凭据在 .failed 回到前台应发起一次直连")
        XCTAssertEqual(client.connectionState, .connecting("198.51.100.88:47800"))
        XCTAssertTrue(createdChannels[1].didStart)

        // While already .connecting, another foreground notification must NOT start a duplicate connection
        NotificationCenter.default.post(name: UIApplication.willEnterForegroundNotification, object: nil)
        try await Task.sleep(nanoseconds: 80_000_000)
        XCTAssertEqual(createdChannels.count, 2, ".connecting 期间回到前台不应重复发起连接")

        // 3. Complete full auth + display config, then drop connection -> enters .reconnecting with queued 1.5s reconnectTask
        let liveChannel = createdChannels[1]
        let gate = ServerSessionSecurityGate(masterSecret: key)
        liveChannel.onReady?()
        try await waitUntil("手机发出 Hello") {
            liveChannel.sentMessages.contains { $0.messageType == .hello }
        }
        let helloMsg = try XCTUnwrap(liveChannel.sentMessages.first(where: { $0.messageType == .hello }))
        guard case .sendChallenge(let challenge) = try gate.processIncomingMessage(helloMsg) else {
            return XCTFail("Expected challenge")
        }
        liveChannel.onMessage?(.authenticationChallenge(challenge))
        try await waitUntil("手机回应认证挑战") {
            liveChannel.sentMessages.contains { $0.messageType == .authenticationResponseWithInitialDisplaySource }
        }
        let authRespMsg = try XCTUnwrap(liveChannel.sentMessages.first(where: { $0.messageType == .authenticationResponseWithInitialDisplaySource }))
        guard case .authenticationSucceeded(let okResult, _) = try gate.processIncomingMessage(authRespMsg) else {
            return XCTFail("Expected auth success")
        }
        liveChannel.onMessage?(.authenticationResult(okResult))
        liveChannel.onMessage?(
            .displayConfiguration(
                DisplayConfigurationPayload(
                    displayIdentifier: 1,
                    logicalWidth: 526,
                    logicalHeight: 1068,
                    pixelWidth: 1052,
                    pixelHeight: 2136,
                    backingScaleFactor: 2.0,
                    refreshRate: 60.0,
                    orientation: .portrait,
                    displaySizeTier: .largeText,
                    activeCodec: .hevc
                )
            )
        )
        try await waitUntil("认证后暂存的显示配置排空，会话进入已连接") {
            client.connectionState.isConnected
        }
        XCTAssertTrue(client.connectionState.isConnected)

        // Drop live channel -> schedules 1.5s reconnectTask
        liveChannel.onDisconnect?(NWError.posix(.ECONNRESET))
        try await Task.sleep(nanoseconds: 60_000_000)
        if case .reconnecting = client.connectionState {
            // expected
        } else {
            return XCTFail("预期进入 .reconnecting 状态，实际为 \(client.connectionState)")
        }
        XCTAssertEqual(createdChannels.count, 2)

        // Immediately post foreground -> launches 1 reconnect right away and cancels queued reconnectTask
        NotificationCenter.default.post(name: UIApplication.willEnterForegroundNotification, object: nil)
        try await Task.sleep(nanoseconds: 80_000_000)
        XCTAssertEqual(createdChannels.count, 3, ".reconnecting 回到前台应立即发起一次重连")

        // Wait past the original 1.5s reconnectTask delay: must NOT spawn a second overlapping connection
        try await Task.sleep(nanoseconds: 1_700_000_000)
        XCTAssertEqual(createdChannels.count, 3, "排队中的 reconnectTask 必须已被取消，绝不能并发拉起两条连接")

        // 4. Explicit user disconnect -> foreground must NOT auto-reconnect
        client.disconnect()
        XCTAssertEqual(client.connectionState, .disconnected)
        NotificationCenter.default.post(name: UIApplication.willEnterForegroundNotification, object: nil)
        try await Task.sleep(nanoseconds: 80_000_000)
        XCTAssertEqual(createdChannels.count, 3, "用户主动断开后回到前台不应自动重连")
    }

    @MainActor
    func testDisplaySizeTierAndQualityPresetPersistAcrossLaunchAndSendInHello() async throws {
        let suiteName = "KoalaTestSuite.SettingsPersistence.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = SavedHostStore(defaults: defaults)
        store.isUSBAutoListenEnabled = false

        // 1. Fresh launch defaults
        let firstLaunchClient = KoalaSessionClient(
            hostStore: store,
            userDefaults: defaults,
            isSimulatorEnvironment: false
        )
        defer { firstLaunchClient.disconnect() }
        XCTAssertEqual(firstLaunchClient.displaySizeTier, .largeText)
        XCTAssertEqual(firstLaunchClient.qualityPreset, .automatic)
        XCTAssertEqual(firstLaunchClient.interactionMode, .trackpad)

        // Update preferences (simulating user selection in ControlSheet)
        firstLaunchClient.setDisplaySizeTier(.moreSpace, currentViewportSize: CGSize(width: 440, height: 894), scale: 3.0)
        firstLaunchClient.setQualityPreset(.crispText)
        firstLaunchClient.interactionMode = .directTouch
        XCTAssertEqual(firstLaunchClient.displaySizeTier, .moreSpace)
        XCTAssertEqual(firstLaunchClient.qualityPreset, .crispText)
        XCTAssertEqual(firstLaunchClient.interactionMode, .directTouch)

        // 2. Simulate app relaunch with same isolated UserDefaults suite
        let key = try PairingCrypto.generateRandomBytes(count: 32)
        let creds = try PairingCredentials(
            secretKey: key,
            host: "198.51.100.91",
            port: 47800,
            useTLS: true,
            serverName: "StudioPersistenceTest"
        )
        let mockChannel1 = MockClientTransportChannel(emitDisconnectOnClose: false)
        let secondLaunchClient = KoalaSessionClient(
            hostStore: store,
            userDefaults: defaults,
            isSimulatorEnvironment: false,
            directConnectTimeoutSeconds: 3.0,
            directChannelFactory: { _ in mockChannel1 }
        )
        defer { secondLaunchClient.disconnect() }

        XCTAssertEqual(secondLaunchClient.displaySizeTier, .moreSpace, "重启后应恢复上次保存的显示尺寸档位")
        XCTAssertEqual(secondLaunchClient.qualityPreset, .crispText, "重启后应恢复上次保存的画质档位")
        XCTAssertEqual(secondLaunchClient.interactionMode, .directTouch)

        // Connect and verify Hello carries persisted displaySizeTier and qualityPreset
        secondLaunchClient.applyPairingCredentials(creds)
        mockChannel1.onReady?()
        try await Task.sleep(nanoseconds: 80_000_000)

        guard case .hello(let firstHello) = mockChannel1.sentMessages.first(where: { $0.messageType == .hello }) else {
            return XCTFail("重连后客户端应立即发送 Hello")
        }
        XCTAssertEqual(firstHello.viewport.displaySizeTier, .moreSpace, "Hello.viewport.displaySizeTier 应携带持久化的显示尺寸档位")
        XCTAssertEqual(firstHello.qualityPreset, .crispText, "Hello.qualityPreset 应携带持久化的画质档位")

        // 3. Switch preferences again, relaunch once more, and verify updated values are sent in Hello
        secondLaunchClient.setDisplaySizeTier(.standard, currentViewportSize: CGSize(width: 832, height: 440), scale: 3.0)
        secondLaunchClient.setQualityPreset(.dataSaver)

        let mockChannel2 = MockClientTransportChannel(emitDisconnectOnClose: false)
        let thirdLaunchClient = KoalaSessionClient(
            hostStore: store,
            userDefaults: defaults,
            isSimulatorEnvironment: false,
            directConnectTimeoutSeconds: 3.0,
            directChannelFactory: { _ in mockChannel2 }
        )
        defer { thirdLaunchClient.disconnect() }

        XCTAssertEqual(thirdLaunchClient.displaySizeTier, .standard)
        XCTAssertEqual(thirdLaunchClient.qualityPreset, .dataSaver)

        thirdLaunchClient.applyPairingCredentials(creds)
        mockChannel2.onReady?()
        try await Task.sleep(nanoseconds: 80_000_000)

        guard case .hello(let secondHello) = mockChannel2.sentMessages.first(where: { $0.messageType == .hello }) else {
            return XCTFail("第三次启动连接后客户端应发送 Hello")
        }
        XCTAssertEqual(secondHello.viewport.displaySizeTier, .standard)
        XCTAssertEqual(secondHello.qualityPreset, .dataSaver)
    }

    // MARK: - T2c Foreground Direct Retry from .listeningUSB & Exponential Backoff Reconnect

    @MainActor
    func testForegroundInUSBListeningWithLANCredentialsStartsDirectConnectWhileKeepingUSBListener() async throws {
        let suiteName = "KoalaTestSuite.T2cForegroundUSB.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let fallbackUSBPort = try allocateFreeLoopbackTestPort()
        let store = SavedHostStore(defaults: defaults)
        XCTAssertTrue(store.isUSBAutoListenEnabled, "默认应开启 USB 有线自动连接")

        let key = try PairingCrypto.generateRandomBytes(count: 32)
        let pureLANCreds = try PairingCredentials(
            secretKey: key,
            host: "198.51.100.92",
            port: 47800,
            useTLS: true,
            serverName: "StudioPureLAN",
            usbAvailable: false,
            usbPort: fallbackUSBPort
        )
        store.upsert(from: pureLANCreds)

        var createdChannels: [MockClientTransportChannel] = []
        let client = KoalaSessionClient(
            hostStore: store,
            userDefaults: defaults,
            isSimulatorEnvironment: false,
            directConnectTimeoutSeconds: 3.0,
            directChannelFactory: { _ in
                let ch = MockClientTransportChannel(emitDisconnectOnClose: false)
                createdChannels.append(ch)
                return ch
            }
        )
        defer { client.disconnect() }

        // 先进入 .listeningUSB 状态（模拟应用启动或回退后处于 USB 等待态）
        client.startUSBAutoListener(port: fallbackUSBPort, secretKey: key)
        try await Task.sleep(nanoseconds: 150_000_000)
        XCTAssertEqual(client.connectionState, .listeningUSB(fallbackUSBPort))
        XCTAssertEqual(client.usbListenerCreationCount, 1)
        XCTAssertEqual(createdChannels.count, 0)

        // USB 开关开着、最近凭据为局域网地址、.listeningUSB 状态下回到前台：保留 USB 监听的同时发起一次直连
        NotificationCenter.default.post(name: UIApplication.willEnterForegroundNotification, object: nil)
        try await Task.sleep(nanoseconds: 80_000_000)

        XCTAssertEqual(createdChannels.count, 1, ".listeningUSB 状态下局域网凭据回到前台必须发起一次直连")
        XCTAssertTrue(createdChannels[0].didStart)
        XCTAssertEqual(client.connectionState, .connecting("198.51.100.92:47800"))
        XCTAssertEqual(client.usbListenerCreationCount, 1, "发起直连时应保留原有 USB 监听器，不应销毁重建")

        // 直连失败后应按既有路径回到 USB 监听、保留错误原因，且等待框展示兼顾局域网与 USB 的提示文案
        createdChannels[0].onWaiting?(NWError.posix(.ECONNREFUSED))
        try await Task.sleep(nanoseconds: 100_000_000)

        XCTAssertEqual(client.connectionState, .listeningUSB(fallbackUSBPort))
        XCTAssertEqual(client.usbListenerCreationCount, 1)
        XCTAssertEqual(client.lastConnectionError?.message, "连接被拒绝：Mac 服务没运行或端口不对")
        XCTAssertFalse(client.isLANBackoffReconnectActive)
        XCTAssertTrue(client.isFallbackToUSBFromDirectConnect)
        XCTAssertEqual(client.usbListeningBannerTitle, "等待 Mac 通过 USB 连接…")
        XCTAssertEqual(
            client.usbListeningBannerSubtitle,
            "局域网没连上：可以点上方「重试」再试一次，或插上数据线走 USB"
        )

        // 对比：纯回环 USB 凭据在 .listeningUSB 回到前台不应发起直连，文案保持纯 USB 引导
        let usbSuiteName = "KoalaTestSuite.T2cLoopbackOnly.\(UUID().uuidString)"
        let usbDefaults = UserDefaults(suiteName: usbSuiteName)!
        defer { usbDefaults.removePersistentDomain(forName: usbSuiteName) }

        let usbOnlyPort = try allocateFreeLoopbackTestPort()
        let usbStore = SavedHostStore(defaults: usbDefaults)
        let loopbackCreds = try PairingCredentials(
            secretKey: key,
            host: "127.0.0.1",
            port: 47800,
            useTLS: false,
            serverName: "LoopbackOnlyMac",
            usbAvailable: true,
            usbPort: usbOnlyPort
        )
        usbStore.upsert(from: loopbackCreds)

        var loopbackDirectCount = 0
        let usbOnlyClient = KoalaSessionClient(
            hostStore: usbStore,
            userDefaults: usbDefaults,
            isSimulatorEnvironment: false,
            directConnectTimeoutSeconds: 2.0,
            directChannelFactory: { _ in
                loopbackDirectCount += 1
                return MockClientTransportChannel(emitDisconnectOnClose: false)
            }
        )
        defer { usbOnlyClient.disconnect() }

        usbOnlyClient.startUSBAutoListener(port: usbOnlyPort, secretKey: key)
        try await Task.sleep(nanoseconds: 120_000_000)
        NotificationCenter.default.post(name: UIApplication.willEnterForegroundNotification, object: nil)
        try await Task.sleep(nanoseconds: 80_000_000)

        XCTAssertEqual(loopbackDirectCount, 0, "回环地址凭据不应发起局域网直连")
        XCTAssertEqual(usbOnlyClient.connectionState, .listeningUSB(usbOnlyPort))
        XCTAssertFalse(usbOnlyClient.isLANBackoffReconnectActive)
        XCTAssertFalse(usbOnlyClient.isFallbackToUSBFromDirectConnect)
        XCTAssertEqual(usbOnlyClient.usbListeningBannerTitle, "等待 Mac 通过 USB 连接…")
        XCTAssertEqual(
            usbOnlyClient.usbListeningBannerSubtitle,
            "请确认数据线已连接，并且 Mac 上的 Koala 正在运行"
        )
    }

    @MainActor
    func testLiveDisconnectBackoffRetriesContinuePauseInBackgroundAndStopOnConnectOrDisconnect() async throws {
        let suiteName = "KoalaTestSuite.T2cBackoff.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let fallbackUSBPort = try allocateFreeLoopbackTestPort()
        let store = SavedHostStore(defaults: defaults)
        store.isUSBAutoListenEnabled = true

        let key = try PairingCrypto.generateRandomBytes(count: 32)
        let pureLANCreds = try PairingCredentials(
            secretKey: key,
            host: "198.51.100.93",
            port: 47800,
            useTLS: true,
            serverName: "StudioBackoffLAN",
            usbAvailable: false,
            usbPort: fallbackUSBPort
        )

        // 先校验默认退避梯度：2、4、8、16 秒，之后每 30 秒一次
        let defaultClient = KoalaSessionClient(
            hostStore: store,
            userDefaults: defaults,
            isSimulatorEnvironment: false
        )
        defer { defaultClient.disconnect() }
        XCTAssertEqual(defaultClient.nextBackoffReconnectDelaySeconds(attemptIndex: 0), 2.0)
        XCTAssertEqual(defaultClient.nextBackoffReconnectDelaySeconds(attemptIndex: 1), 4.0)
        XCTAssertEqual(defaultClient.nextBackoffReconnectDelaySeconds(attemptIndex: 2), 8.0)
        XCTAssertEqual(defaultClient.nextBackoffReconnectDelaySeconds(attemptIndex: 3), 16.0)
        XCTAssertEqual(defaultClient.nextBackoffReconnectDelaySeconds(attemptIndex: 4), 30.0)
        XCTAssertEqual(defaultClient.nextBackoffReconnectDelaySeconds(attemptIndex: 9), 30.0)

        var createdChannels: [MockClientTransportChannel] = []
        let client = KoalaSessionClient(
            hostStore: store,
            userDefaults: defaults,
            isSimulatorEnvironment: false,
            directConnectTimeoutSeconds: 3.0,
            fastReconnectDelaySeconds: 0.04,
            backoffReconnectIntervalsSeconds: [0.05, 0.09, 0.14],
            directChannelFactory: { _ in
                let ch = MockClientTransportChannel(emitDisconnectOnClose: false)
                createdChannels.append(ch)
                return ch
            }
        )
        defer { client.disconnect() }

        func completeHandshakeAndConnect(on channel: MockClientTransportChannel) async throws {
            let gate = ServerSessionSecurityGate(masterSecret: key)
            channel.onReady?()
            let helloDeadline = Date().addingTimeInterval(1.0)
            while !channel.sentMessages.contains(where: { $0.messageType == .hello }) && Date() < helloDeadline {
                try await Task.sleep(nanoseconds: 15_000_000)
            }
            let helloMsg = try XCTUnwrap(channel.sentMessages.first(where: { $0.messageType == .hello }))
            guard case .sendChallenge(let challenge) = try gate.processIncomingMessage(helloMsg) else {
                XCTFail("Expected auth challenge")
                return
            }
            channel.onMessage?(.authenticationChallenge(challenge))
            let respDeadline = Date().addingTimeInterval(1.0)
            while !channel.sentMessages.contains(where: { $0.messageType == .authenticationResponseWithInitialDisplaySource }) && Date() < respDeadline {
                try await Task.sleep(nanoseconds: 15_000_000)
            }
            let authRespMsg = try XCTUnwrap(channel.sentMessages.first(where: { $0.messageType == .authenticationResponseWithInitialDisplaySource }))
            guard case .authenticationSucceeded(let okResult, _) = try gate.processIncomingMessage(authRespMsg) else {
                XCTFail("Expected auth success")
                return
            }
            channel.onMessage?(.authenticationResult(okResult))
            channel.onMessage?(
                .displayConfiguration(
                    DisplayConfigurationPayload(
                        displayIdentifier: 1,
                        logicalWidth: 526,
                        logicalHeight: 1068,
                        pixelWidth: 1052,
                        pixelHeight: 2136,
                        backingScaleFactor: 2.0,
                        refreshRate: 60.0,
                        orientation: .portrait,
                        displaySizeTier: .largeText,
                        activeCodec: .hevc
                    )
                )
            )
            let connDeadline = Date().addingTimeInterval(1.0)
            while !client.connectionState.isConnected && Date() < connDeadline {
                try await Task.sleep(nanoseconds: 15_000_000)
            }
            XCTAssertTrue(client.connectionState.isConnected)
        }

        func waitForChannelCount(_ expected: Int, timeout: TimeInterval = 1.5) async throws {
            let deadline = Date().addingTimeInterval(timeout)
            while createdChannels.count < expected && Date() < deadline {
                try await Task.sleep(nanoseconds: 15_000_000)
            }
            XCTAssertGreaterThanOrEqual(createdChannels.count, expected)
        }

        // 1. 首次纯局域网连接成功并保存为最近凭据
        client.applyPairingCredentials(pureLANCreds)
        try await waitForChannelCount(1)
        try await completeHandshakeAndConnect(on: createdChannels[0])

        // 2. 停掉 Mac 服务 -> 触发 3 次快速重连并全部失败
        createdChannels[0].onDisconnect?(NWError.posix(.ECONNRESET))
        for expectedCount in 2...4 {
            try await waitForChannelCount(expectedCount)
            createdChannels[expectedCount - 1].onWaiting?(NWError.posix(.ECONNREFUSED))
            try await Task.sleep(nanoseconds: 25_000_000)
        }

        // 3 次快速重连失败后，应回退至 .listeningUSB 且进入持续退避重试状态，标题与副标题分工清晰且不重复
        XCTAssertEqual(client.connectionState, .listeningUSB(fallbackUSBPort))
        XCTAssertTrue(client.isLANBackoffReconnectActive)
        XCTAssertTrue(client.isFallbackToUSBFromDirectConnect)
        XCTAssertEqual(client.usbListeningBannerTitle, "正在重试局域网连接…")
        XCTAssertEqual(client.usbListeningBannerSubtitle, "也可以插上数据线走 USB")
        XCTAssertEqual(client.lastConnectionError?.message, "连接被拒绝：Mac 服务没运行或端口不对")

        // 3. 验证前台退避重试持续发起（至少连续触发 2 次退避直连）
        try await waitForChannelCount(5)
        createdChannels[4].onWaiting?(NWError.posix(.ECONNREFUSED))
        try await waitForChannelCount(6)
        createdChannels[5].onWaiting?(NWError.posix(.ECONNREFUSED))
        try await Task.sleep(nanoseconds: 20_000_000)

        // 4. 切到后台时暂停退避重试（超过最大退避间隔后也不再新增连接）
        NotificationCenter.default.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
        try await Task.sleep(nanoseconds: 30_000_000)
        let countAtBackground = createdChannels.count
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(createdChannels.count, countAtBackground, "切到后台后必须暂停退避重试")

        // 5. 切回前台立即发起一次直连；连上后清空重试状态并停止退避重试
        NotificationCenter.default.post(name: UIApplication.willEnterForegroundNotification, object: nil)
        try await waitForChannelCount(countAtBackground + 1)
        let recoveredChannel = createdChannels[countAtBackground]
        try await completeHandshakeAndConnect(on: recoveredChannel)

        XCTAssertFalse(client.isLANBackoffReconnectActive)
        XCTAssertFalse(client.isFallbackToUSBFromDirectConnect)
        XCTAssertNil(client.lastConnectionError)
        let countAfterReconnect = createdChannels.count
        try await Task.sleep(nanoseconds: 260_000_000)
        XCTAssertEqual(createdChannels.count, countAfterReconnect, "重新连上后必须停止退避重试")

        // 6. 再次断线进入退避后，用户主动 disconnect() 必须彻底停止退避重试
        recoveredChannel.onDisconnect?(NWError.posix(.ECONNRESET))
        for step in 1...3 {
            let expected = countAfterReconnect + step
            try await waitForChannelCount(expected)
            createdChannels[expected - 1].onWaiting?(NWError.posix(.ECONNREFUSED))
            try await Task.sleep(nanoseconds: 25_000_000)
        }
        // 等一次退避尝试拉起后，用户主动断开
        try await waitForChannelCount(countAfterReconnect + 4)
        client.disconnect()
        let countAfterDisconnect = createdChannels.count
        XCTAssertEqual(client.connectionState, .disconnected)
        XCTAssertFalse(client.isLANBackoffReconnectActive)

        try await Task.sleep(nanoseconds: 300_000_000)
        NotificationCenter.default.post(name: UIApplication.willEnterForegroundNotification, object: nil)
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(createdChannels.count, countAfterDisconnect, "用户主动断开后退避重试与前台重连都必须停止")
    }

    // MARK: - T7 Launch Orientation Argument & Scene Activation Tests

    func testLaunchOrientationPreferenceParsingSupportsLandscapeLandscapeLeftAndPortrait() {
        XCTAssertNil(LaunchOrientationPreference.parse(arguments: ["Koala"]))
        XCTAssertNil(LaunchOrientationPreference.parse(arguments: ["Koala", "--orientation"]))
        XCTAssertNil(LaunchOrientationPreference.parse(arguments: ["Koala", "--orientation", "upsideDown"]))

        let landscape = LaunchOrientationPreference.parse(arguments: ["Koala", "--orientation", "landscape"])
        XCTAssertEqual(landscape, .landscapeRight)
        XCTAssertEqual(landscape?.interfaceOrientationMask, .landscapeRight)

        let landscapeRight = LaunchOrientationPreference.parse(arguments: ["Koala", "--orientation", "landscapeRight"])
        XCTAssertEqual(landscapeRight, .landscapeRight)
        XCTAssertEqual(landscapeRight?.interfaceOrientationMask, .landscapeRight)

        let landscapeLeft = LaunchOrientationPreference.parse(arguments: ["Koala", "--orientation", "landscapeLeft"])
        XCTAssertEqual(landscapeLeft, .landscapeLeft)
        XCTAssertEqual(landscapeLeft?.interfaceOrientationMask, .landscapeLeft)

        let landscapeLeftHyphen = LaunchOrientationPreference.parse(arguments: ["Koala", "--orientation", "landscape-left"])
        XCTAssertEqual(landscapeLeftHyphen, .landscapeLeft)

        let portrait = LaunchOrientationPreference.parse(arguments: ["Koala", "--orientation", "PORTRAIT"])
        XCTAssertEqual(portrait, .portrait)
        XCTAssertEqual(portrait?.interfaceOrientationMask, .portrait)
    }

    @MainActor
    func testLaunchOrientationCoordinatorWaitsForActiveSceneCallsSetNeedsUpdateBeforeRequestAndLogsError() {
        @MainActor
        final class MockLaunchSceneTarget: LaunchOrientationSceneTarget {
            var isForegroundActive: Bool
            var rootViewControllerCount: Int
            var callOrder: [String] = []
            var requestedMasks: [UIInterfaceOrientationMask] = []
            var simulatedError: Error?

            init(isForegroundActive: Bool, rootViewControllerCount: Int) {
                self.isForegroundActive = isForegroundActive
                self.rootViewControllerCount = rootViewControllerCount
            }

            func markRootViewControllersNeedOrientationUpdate() {
                callOrder.append("setNeedsUpdateOfSupportedInterfaceOrientations")
            }

            func requestOrientationUpdate(
                mask: UIInterfaceOrientationMask,
                errorHandler: @escaping (Error) -> Void
            ) {
                callOrder.append("requestGeometryUpdate")
                requestedMasks.append(mask)
                if let simulatedError {
                    errorHandler(simulatedError)
                }
            }
        }

        // 1. 无 --orientation 启动参数时：不设置强制方向掩码，不触发旋转请求
        var normalForcedMasks: [UIInterfaceOrientationMask?] = []
        let normalCoordinator = LaunchOrientationCoordinator(
            arguments: ["Koala"],
            setForcedMask: { normalForcedMasks.append($0) }
        )
        let activeSceneForNormal = MockLaunchSceneTarget(isForegroundActive: true, rootViewControllerCount: 1)
        XCTAssertNil(normalCoordinator.requestedOrientation)
        XCTAssertTrue(normalForcedMasks.isEmpty)
        XCTAssertFalse(normalCoordinator.applyIfSceneActive(scenes: [activeSceneForNormal], trigger: "onAppear"))
        XCTAssertTrue(activeSceneForNormal.callOrder.isEmpty)

        // 2. 带 --orientation landscape 启动时：先等待 scene 进入 foregroundActive 且有 rootVC，
        //    激活后必须先调用 setNeedsUpdateOfSupportedInterfaceOrientations 再调用 requestGeometryUpdate，
        //    并且透传 errorHandler 记录失败原因，之后重复触发不再重复请求。
        var forcedMasks: [UIInterfaceOrientationMask?] = []
        var loggedErrors: [String] = []
        let coordinator = LaunchOrientationCoordinator(
            arguments: ["Koala", "--orientation", "landscape"],
            setForcedMask: { forcedMasks.append($0) },
            onErrorLogged: { loggedErrors.append($0) }
        )
        XCTAssertEqual(coordinator.requestedOrientation, .landscapeRight)
        XCTAssertEqual(forcedMasks.last ?? nil, .landscapeRight)

        let scene = MockLaunchSceneTarget(isForegroundActive: false, rootViewControllerCount: 1)
        scene.simulatedError = NSError(
            domain: "KoalaLaunchTest",
            code: 42,
            userInfo: [NSLocalizedDescriptionKey: "scene geometry unsupported"]
        )

        // Scene 尚未激活时延迟执行
        XCTAssertFalse(coordinator.applyIfSceneActive(scenes: [scene], trigger: "onAppear"))
        XCTAssertFalse(coordinator.didApplyOrientation)
        XCTAssertTrue(scene.callOrder.isEmpty)

        // Scene 虽已激活但尚未挂载 rootViewController 时继续等待
        scene.isForegroundActive = true
        scene.rootViewControllerCount = 0
        XCTAssertFalse(coordinator.applyIfSceneActive(scenes: [scene], trigger: "UIScene.didActivateNotification"))
        XCTAssertTrue(scene.callOrder.isEmpty)

        // Scene 已激活且具备 rootViewController 后立即执行，顺序严格且只执行一次
        scene.rootViewControllerCount = 1
        XCTAssertTrue(coordinator.applyIfSceneActive(scenes: [scene], trigger: "scenePhase.active"))
        XCTAssertTrue(coordinator.didApplyOrientation)
        XCTAssertEqual(
            scene.callOrder,
            ["setNeedsUpdateOfSupportedInterfaceOrientations", "requestGeometryUpdate"]
        )
        XCTAssertEqual(scene.requestedMasks, [.landscapeRight])
        XCTAssertEqual(loggedErrors.count, 1)
        XCTAssertTrue(loggedErrors[0].contains("landscapeRight"))
        XCTAssertTrue(loggedErrors[0].contains("scene geometry unsupported"))

        // 再次触发激活回调不再重复请求
        XCTAssertFalse(coordinator.applyIfSceneActive(scenes: [scene], trigger: "UIScene.didActivateNotification"))
        XCTAssertEqual(scene.requestedMasks.count, 1)
    }

    // MARK: - T9 DesignSystem Tokens & KoalaSegmentedControl Tests

    func testDesignSystemLightAndDarkColorTokensAndDynamicTraitResolution() {
        func assertToken(
            _ token: RGBAColorToken,
            hex: UInt32,
            alpha: CGFloat = 1.0,
            file: StaticString = #filePath,
            line: UInt = #line
        ) {
            let expected = RGBAColorToken(hex: hex, alpha: alpha)
            XCTAssertEqual(token.red, expected.red, accuracy: 0.001, file: file, line: line)
            XCTAssertEqual(token.green, expected.green, accuracy: 0.001, file: file, line: line)
            XCTAssertEqual(token.blue, expected.blue, accuracy: 0.001, file: file, line: line)
            XCTAssertEqual(token.alpha, expected.alpha, accuracy: 0.001, file: file, line: line)
        }

        func assertResolvedUIColor(
            _ keyPath: KeyPath<DesignPalette, RGBAColorToken>,
            style: UIUserInterfaceStyle,
            expected: RGBAColorToken,
            file: StaticString = #filePath,
            line: UInt = #line
        ) {
            let resolved = DesignSystem.Colors.dynamicUIColor(keyPath)
                .resolvedColor(with: UITraitCollection(userInterfaceStyle: style))
            var r: CGFloat = 0
            var g: CGFloat = 0
            var b: CGFloat = 0
            var a: CGFloat = 0
            XCTAssertTrue(resolved.getRed(&r, green: &g, blue: &b, alpha: &a), file: file, line: line)
            XCTAssertEqual(r, expected.red, accuracy: 0.002, file: file, line: line)
            XCTAssertEqual(g, expected.green, accuracy: 0.002, file: file, line: line)
            XCTAssertEqual(b, expected.blue, accuracy: 0.002, file: file, line: line)
            XCTAssertEqual(a, expected.alpha, accuracy: 0.002, file: file, line: line)
        }

        // Brand & geometry tokens
        XCTAssertEqual(AppBrand.displayName, "Koala")
        XCTAssertEqual(AppBrand.settingsTitle, "Koala 设置")
        XCTAssertEqual(AppBrand.connectButtonTitle, "连接 Mac")
        XCTAssertEqual(AppBrand.connectButtonAccessibilityLabel, "连接 Mac")
        XCTAssertEqual(DesignSystem.Radius.card, 12)
        XCTAssertEqual(DesignSystem.Radius.control, 8)
        XCTAssertEqual(DesignSystem.Radius.tag, 5)
        XCTAssertEqual(DesignSystem.Border.width, 1)

        // Light palette
        let light = DesignSystem.palette(for: .light)
        XCTAssertEqual(light, DesignSystem.light)
        assertToken(light.pageBackground, hex: 0xF4F4F6)
        assertToken(light.cardBackground, hex: 0xFFFFFF)
        assertToken(light.border, hex: 0xE3E3E8)
        assertToken(light.primaryText, hex: 0x1C1C21)
        assertToken(light.secondaryText, hex: 0x4B4B53)
        assertToken(light.tertiaryText, hex: 0x6E6E73)
        assertToken(light.accent, hex: 0x2F6B5A)
        assertToken(light.accentForeground, hex: 0xFFFFFF)
        assertToken(light.relayPathIndicator, hex: 0x4F46E5)
        XCTAssertEqual(light.subtleFill, RGBAColorToken(red: 0, green: 0, blue: 0, alpha: 0.05))
        assertToken(light.success, hex: 0x34C759)
        assertToken(light.warning, hex: 0xFF9500)
        assertToken(light.danger, hex: 0xD70015)
        XCTAssertEqual(light.floatingSurface, RGBAColorToken(red: 1, green: 1, blue: 1, alpha: 0.82))
        assertToken(light.toggleTint, hex: 0x2F6B5A)

        // Dark palette
        let dark = DesignSystem.palette(for: .dark)
        XCTAssertEqual(dark, DesignSystem.dark)
        assertToken(dark.pageBackground, hex: 0x1A1A1E)
        assertToken(dark.cardBackground, hex: 0x232327)
        assertToken(dark.border, hex: 0x333339)
        assertToken(dark.primaryText, hex: 0xEDEDF1)
        assertToken(dark.secondaryText, hex: 0xB9B9C1)
        assertToken(dark.tertiaryText, hex: 0x98989D)
        assertToken(dark.accent, hex: 0x8CC7B2)
        assertToken(dark.accentForeground, hex: 0x0E2A22)
        assertToken(dark.relayPathIndicator, hex: 0xA5B4FC)
        XCTAssertEqual(dark.subtleFill, RGBAColorToken(red: 1, green: 1, blue: 1, alpha: 0.07))
        assertToken(dark.success, hex: 0x34C759)
        assertToken(dark.warning, hex: 0xFF9F0A)
        assertToken(dark.danger, hex: 0xFF453A)
        XCTAssertEqual(
            dark.floatingSurface,
            RGBAColorToken(red: 40.0 / 255.0, green: 40.0 / 255.0, blue: 42.0 / 255.0, alpha: 0.82)
        )
        assertToken(dark.toggleTint, hex: 0x3D8A71)

        // Dynamic UIColor resolves correctly across light & dark traits
        assertResolvedUIColor(\.pageBackground, style: .light, expected: light.pageBackground)
        assertResolvedUIColor(\.pageBackground, style: .dark, expected: dark.pageBackground)
        assertResolvedUIColor(\.cardBackground, style: .light, expected: light.cardBackground)
        assertResolvedUIColor(\.cardBackground, style: .dark, expected: dark.cardBackground)
        assertResolvedUIColor(\.border, style: .light, expected: light.border)
        assertResolvedUIColor(\.border, style: .dark, expected: dark.border)
        assertResolvedUIColor(\.primaryText, style: .light, expected: light.primaryText)
        assertResolvedUIColor(\.primaryText, style: .dark, expected: dark.primaryText)
        assertResolvedUIColor(\.accent, style: .light, expected: light.accent)
        assertResolvedUIColor(\.accent, style: .dark, expected: dark.accent)
        assertResolvedUIColor(\.relayPathIndicator, style: .light, expected: light.relayPathIndicator)
        assertResolvedUIColor(\.relayPathIndicator, style: .dark, expected: dark.relayPathIndicator)
        assertResolvedUIColor(\.floatingSurface, style: .light, expected: light.floatingSurface)
        assertResolvedUIColor(\.floatingSurface, style: .dark, expected: dark.floatingSurface)
        assertResolvedUIColor(\.toggleTint, style: .light, expected: light.toggleTint)
        assertResolvedUIColor(\.toggleTint, style: .dark, expected: dark.toggleTint)
    }

    @MainActor
    func testMagpieSegmentedControlSelectionStateAndTransitions() {
        var currentTier: DisplaySizeTier = .largeText
        let tierBinding = Binding<DisplaySizeTier>(
            get: { currentTier },
            set: { currentTier = $0 }
        )
        let tierControl = KoalaSegmentedControl(
            options: [.largeText, .standard, .moreSpace],
            selection: tierBinding
        ) { $0.localizedTitle }

        XCTAssertTrue(tierControl.isSelected(.largeText))
        XCTAssertFalse(tierControl.isSelected(.standard))
        XCTAssertFalse(tierControl.isSelected(.moreSpace))
        XCTAssertEqual(tierControl.selectedIndex, 0)

        tierControl.select(.standard)
        XCTAssertEqual(currentTier, .standard)
        XCTAssertTrue(tierControl.isSelected(.standard))
        XCTAssertFalse(tierControl.isSelected(.largeText))
        XCTAssertEqual(tierControl.selectedIndex, 1)

        tierControl.select(.moreSpace)
        XCTAssertEqual(currentTier, .moreSpace)
        XCTAssertTrue(tierControl.isSelected(.moreSpace))
        XCTAssertEqual(tierControl.selectedIndex, 2)

        // Selecting an option outside the configured options array must be ignored
        var subsetSelection: DisplaySizeTier = .standard
        let subsetControl = KoalaSegmentedControl(
            options: [.largeText, .standard],
            selection: Binding(get: { subsetSelection }, set: { subsetSelection = $0 })
        ) { $0.localizedTitle }
        XCTAssertEqual(subsetControl.selectedIndex, 1)
        subsetControl.select(.moreSpace)
        XCTAssertEqual(subsetSelection, .standard)
        XCTAssertTrue(subsetControl.isSelected(.standard))
    }

    // MARK: - T10 App Icon & Brand Asset Tests

    func testAppBrandMarkImageConstantAndBundleAssetLoads() {
        XCTAssertEqual(AppBrand.markImageName, "KoalaMark")

        let appBundle = Bundle(for: KoalaIOSAppDelegate.self)
        let markImage = UIImage(named: AppBrand.markImageName, in: appBundle, compatibleWith: nil)
        XCTAssertNotNil(markImage, "App bundle should contain compiled \(AppBrand.markImageName) image asset")
        if let markImage {
            XCTAssertGreaterThan(markImage.size.width, 0)
            XCTAssertGreaterThan(markImage.size.height, 0)
        }
    }

    // MARK: - T11 Floating Shortcut Bar Bottom Layout Tests

    func testFloatingShortcutBarBottomLayoutPortraitPinyinAndEnglishKeyboards() {
        let screenHeight: CGFloat = 852
        let portraitBottomSafeArea: CGFloat = 34

        // 1. Portrait Pinyin keyboard with candidate bar (top y = 516 -> overlap = 336)
        let pinyinOverlap: CGFloat = 336
        let pinyinLayout = FloatingShortcutBarBottomLayout.compute(
            overlappingHeight: pinyinOverlap,
            bottomSafeAreaInset: portraitBottomSafeArea
        )
        XCTAssertEqual(
            FloatingShortcutBarBottomLayout.bottomSpacing(
                overlappingHeight: pinyinOverlap,
                bottomSafeAreaInset: portraitBottomSafeArea
            ),
            302,
            accuracy: 0.001
        )
        XCTAssertEqual(pinyinLayout.bottomSpacing, 302, accuracy: 0.001)
        XCTAssertEqual(pinyinLayout.safeAreaBackgroundExtension, 0, accuracy: 0.001)
        // Bar bottom edge inside safe-area container must align flush with keyboard top (gap = 0)
        let pinyinBarBottomY = (screenHeight - portraitBottomSafeArea) - pinyinLayout.bottomSpacing
        XCTAssertEqual(pinyinBarBottomY, screenHeight - pinyinOverlap, accuracy: 0.001)
        XCTAssertEqual(
            FloatingShortcutBarBottomLayout.toastBottomSpacing(
                overlappingHeight: pinyinOverlap,
                bottomSafeAreaInset: portraitBottomSafeArea,
                isShortcutBarVisible: true
            ),
            354,
            accuracy: 0.001
        )

        // 2. Portrait English keyboard without candidate bar (top y = 561 -> overlap = 291)
        let englishOverlap: CGFloat = 291
        let englishLayout = FloatingShortcutBarBottomLayout.compute(
            overlappingHeight: englishOverlap,
            bottomSafeAreaInset: portraitBottomSafeArea
        )
        XCTAssertEqual(englishLayout.bottomSpacing, 257, accuracy: 0.001)
        XCTAssertEqual(englishLayout.safeAreaBackgroundExtension, 0, accuracy: 0.001)
        let englishBarBottomY = (screenHeight - portraitBottomSafeArea) - englishLayout.bottomSpacing
        XCTAssertEqual(englishBarBottomY, screenHeight - englishOverlap, accuracy: 0.001)
        XCTAssertEqual(
            FloatingShortcutBarBottomLayout.toastBottomSpacing(
                overlappingHeight: englishOverlap,
                bottomSafeAreaInset: portraitBottomSafeArea,
                isShortcutBarVisible: true
            ),
            309,
            accuracy: 0.001
        )
    }

    func testFloatingShortcutBarBottomLayoutDismissedAndExternalHardwareKeyboardOnly() {
        let portraitBottomSafeArea: CGFloat = 34

        // 1. Keyboard completely dismissed: bar hidden, toast sits 28 pt above safe area
        let dismissedLayout = FloatingShortcutBarBottomLayout.compute(
            overlappingHeight: 0,
            bottomSafeAreaInset: portraitBottomSafeArea
        )
        XCTAssertEqual(dismissedLayout.bottomSpacing, 0, accuracy: 0.001)
        XCTAssertEqual(
            FloatingShortcutBarBottomLayout.toastBottomSpacing(
                overlappingHeight: 0,
                bottomSafeAreaInset: portraitBottomSafeArea,
                isShortcutBarVisible: false
            ),
            28,
            accuracy: 0.001
        )

        // 2. External hardware keyboard only (isKeyboardPresented == true, overlappingHeight == 0):
        // buttons stay above Home indicator (bottomSpacing == 0) while background fills 34 pt to screen bottom
        let externalKeyboardLayout = FloatingShortcutBarBottomLayout.compute(
            overlappingHeight: 0,
            bottomSafeAreaInset: portraitBottomSafeArea
        )
        XCTAssertEqual(externalKeyboardLayout.bottomSpacing, 0, accuracy: 0.001)
        XCTAssertEqual(externalKeyboardLayout.safeAreaBackgroundExtension, 34, accuracy: 0.001)
        XCTAssertEqual(
            FloatingShortcutBarBottomLayout.toastBottomSpacing(
                overlappingHeight: 0,
                bottomSafeAreaInset: portraitBottomSafeArea,
                isShortcutBarVisible: true
            ),
            52,
            accuracy: 0.001
        )

        // 3. Partial overlap smaller than bottom safe area (e.g. small accessory bar or mid-transition):
        // buttons still stay above Home indicator while background fills only the remaining safe-area gap
        let partialOverlapLayout = FloatingShortcutBarBottomLayout.compute(
            overlappingHeight: 15,
            bottomSafeAreaInset: portraitBottomSafeArea
        )
        XCTAssertEqual(partialOverlapLayout.bottomSpacing, 0, accuracy: 0.001)
        XCTAssertEqual(partialOverlapLayout.safeAreaBackgroundExtension, 19, accuracy: 0.001)
    }

    func testFloatingShortcutBarBottomLayoutLandscapeAndEdgeCases() {
        let landscapeScreenHeight: CGFloat = 393
        let landscapeBottomSafeArea: CGFloat = 21

        // 1. Landscape software keyboard (overlap = 190, bottom safe area = 21)
        let landscapeKeyboardOverlap: CGFloat = 190
        let landscapeLayout = FloatingShortcutBarBottomLayout.compute(
            overlappingHeight: landscapeKeyboardOverlap,
            bottomSafeAreaInset: landscapeBottomSafeArea
        )
        XCTAssertEqual(landscapeLayout.bottomSpacing, 169, accuracy: 0.001)
        XCTAssertEqual(landscapeLayout.safeAreaBackgroundExtension, 0, accuracy: 0.001)
        let landscapeBarBottomY = (landscapeScreenHeight - landscapeBottomSafeArea) - landscapeLayout.bottomSpacing
        XCTAssertEqual(landscapeBarBottomY, landscapeScreenHeight - landscapeKeyboardOverlap, accuracy: 0.001)
        XCTAssertEqual(
            FloatingShortcutBarBottomLayout.toastBottomSpacing(
                overlappingHeight: landscapeKeyboardOverlap,
                bottomSafeAreaInset: landscapeBottomSafeArea,
                isShortcutBarVisible: true
            ),
            221,
            accuracy: 0.001
        )

        // 2. Landscape external hardware keyboard only (overlap = 0, bottom safe area = 21)
        let landscapeExternalLayout = FloatingShortcutBarBottomLayout.compute(
            overlappingHeight: 0,
            bottomSafeAreaInset: landscapeBottomSafeArea
        )
        XCTAssertEqual(landscapeExternalLayout.bottomSpacing, 0, accuracy: 0.001)
        XCTAssertEqual(landscapeExternalLayout.safeAreaBackgroundExtension, 21, accuracy: 0.001)

        // 3. Zero bottom safe area device & defensive clamping for negative values
        let noSafeAreaLayout = FloatingShortcutBarBottomLayout.compute(
            overlappingHeight: 260,
            bottomSafeAreaInset: 0
        )
        XCTAssertEqual(noSafeAreaLayout.bottomSpacing, 260, accuracy: 0.001)
        XCTAssertEqual(noSafeAreaLayout.safeAreaBackgroundExtension, 0, accuracy: 0.001)

        let negativeInputsLayout = FloatingShortcutBarBottomLayout.compute(
            overlappingHeight: -12,
            bottomSafeAreaInset: -8
        )
        XCTAssertEqual(negativeInputsLayout.bottomSpacing, 0, accuracy: 0.001)
        XCTAssertEqual(negativeInputsLayout.safeAreaBackgroundExtension, 0, accuracy: 0.001)
    }

    // MARK: - T13 Normal-Path Zero-Regression & Aspect-Fit Letterboxing Tests

    @MainActor
    func testNormalAndAspectPreservingPathsRemainFullBleedAndPixelIdentical() {
        func makeDisplayConfig(width: Double, height: Double, orientation: ScreenOrientation, tier: DisplaySizeTier) -> DisplayConfigurationPayload {
            DisplayConfigurationPayload(
                displayIdentifier: 1,
                logicalWidth: width,
                logicalHeight: height,
                pixelWidth: UInt32(width * 2),
                pixelHeight: UInt32(height * 2),
                backingScaleFactor: 2.0,
                refreshRate: 120.0,
                orientation: orientation,
                displaySizeTier: tier,
                activeCodec: .hevc
            )
        }

        // Common iPhone viewports (including iPhone 17 Pro Max portrait & landscape + aspect-preserving widening)
        let normalCases: [(name: String, viewSize: CGSize, config: DisplayConfigurationPayload)] = [
            ("iPhone17ProMax Portrait largeText", CGSize(width: 440, height: 894), makeDisplayConfig(width: 526, height: 1068, orientation: .portrait, tier: .largeText)),
            ("iPhone17ProMax Portrait standard", CGSize(width: 440, height: 894), makeDisplayConfig(width: 604, height: 1230, orientation: .portrait, tier: .standard)),
            ("iPhone17ProMax Portrait moreSpace", CGSize(width: 440, height: 894), makeDisplayConfig(width: 684, height: 1390, orientation: .portrait, tier: .moreSpace)),
            ("iPhone17ProMax Portrait proportional 550", CGSize(width: 440, height: 894), makeDisplayConfig(width: 550, height: 1118, orientation: .portrait, tier: .largeText)),
            ("iPhone17ProMax Portrait proportional 700", CGSize(width: 440, height: 894), makeDisplayConfig(width: 700, height: 1420, orientation: .portrait, tier: .standard)),
            ("iPhone17ProMax Landscape largeText", CGSize(width: 832, height: 440), makeDisplayConfig(width: 994, height: 526, orientation: .landscape, tier: .largeText)),
            ("iPhone17ProMax Landscape standard", CGSize(width: 832, height: 440), makeDisplayConfig(width: 1144, height: 604, orientation: .landscape, tier: .standard)),
            ("iPhone17ProMax Landscape moreSpace", CGSize(width: 832, height: 440), makeDisplayConfig(width: 1294, height: 684, orientation: .landscape, tier: .moreSpace)),
            ("iPhone17ProMax Landscape widened 1420", CGSize(width: 832, height: 440), makeDisplayConfig(width: 1420, height: 750, orientation: .landscape, tier: .standard)),
            ("iPhone16Pro Portrait standard", CGSize(width: 393, height: 793), makeDisplayConfig(width: 604, height: 1220, orientation: .portrait, tier: .standard)),
            ("iPhone16Pro Landscape standard", CGSize(width: 734, height: 393), makeDisplayConfig(width: 1130, height: 604, orientation: .landscape, tier: .standard)),
            ("iPhoneSE Portrait largeText", CGSize(width: 375, height: 647), makeDisplayConfig(width: 526, height: 908, orientation: .portrait, tier: .largeText)),
        ]

        let zoomed = ViewportZoomTransform(scale: 2.5, offset: CGPoint(x: 45, y: -70))
        for item in normalCases {
            let fullRect = CGRect(origin: .zero, size: item.viewSize)
            XCTAssertFalse(
                ViewportZoomTransform.isLetterboxed(in: item.viewSize, displayConfig: item.config),
                "\(item.name) 不应触发黑边"
            )
            XCTAssertEqual(
                ViewportZoomTransform.videoContentRect(in: item.viewSize, displayConfig: item.config),
                fullRect,
                "\(item.name) 必须保持全屏铺满"
            )

            // Verify pixel-identical mapping against original full-bleed equations (unzoomed & zoomed)
            let sampleViewPt = CGPoint(x: item.viewSize.width * 0.37, y: item.viewSize.height * 0.63)
            let unzoomedRemote = ViewportZoomTransform.identity.mapViewPointToRemoteDisplay(
                sampleViewPt,
                viewSize: item.viewSize,
                displayConfig: item.config
            )
            XCTAssertEqual(unzoomedRemote.x, 0.37 * item.config.logicalWidth, accuracy: 0.0001, item.name)
            XCTAssertEqual(unzoomedRemote.y, 0.63 * item.config.logicalHeight, accuracy: 0.0001, item.name)

            let center = CGPoint(x: item.viewSize.width / 2.0, y: item.viewSize.height / 2.0)
            let expectedUnzoomedX = center.x + (sampleViewPt.x - center.x - zoomed.offset.x) / zoomed.scale
            let expectedUnzoomedY = center.y + (sampleViewPt.y - center.y - zoomed.offset.y) / zoomed.scale
            let expectedRemoteX = min(1.0, max(0.0, expectedUnzoomedX / item.viewSize.width)) * item.config.logicalWidth
            let expectedRemoteY = min(1.0, max(0.0, expectedUnzoomedY / item.viewSize.height)) * item.config.logicalHeight
            let actualZoomedRemote = zoomed.mapViewPointToRemoteDisplay(
                sampleViewPt,
                viewSize: item.viewSize,
                displayConfig: item.config
            )
            XCTAssertEqual(actualZoomedRemote.x, expectedRemoteX, accuracy: 0.0001, item.name)
            XCTAssertEqual(actualZoomedRemote.y, expectedRemoteY, accuracy: 0.0001, item.name)

            // Verify trackpad delta matches original full-bleed speed identically
            let startRemote = CGPoint(x: item.config.logicalWidth * 0.4, y: item.config.logicalHeight * 0.5)
            let delta = CGVector(dx: 16, dy: -12)
            let trackpadNext = zoomed.applyTrackpadDelta(
                delta,
                from: startRemote,
                viewSize: item.viewSize,
                displayConfig: item.config
            )
            let expectedTrackpadX = startRemote.x + delta.dx * (CGFloat(item.config.logicalWidth) / (item.viewSize.width * zoomed.scale)) * 1.25
            let expectedTrackpadY = startRemote.y + delta.dy * (CGFloat(item.config.logicalHeight) / (item.viewSize.height * zoomed.scale)) * 1.25
            XCTAssertEqual(trackpadNext.x, expectedTrackpadX, accuracy: 0.0001, item.name)
            XCTAssertEqual(trackpadNext.y, expectedTrackpadY, accuracy: 0.0001, item.name)
        }

        // StreamSurfaceUIView on iPhone 17 Pro Max normal standard config stays edge-to-edge `.resize`
        let surface = StreamSurfaceUIView(frame: CGRect(x: 0, y: 0, width: 440, height: 894))
        surface.layoutIfNeeded()
        surface.updateDisplayConfiguration(normalCases[1].config)
        XCTAssertEqual(surface.videoLayerFrameForTesting, CGRect(x: 0, y: 0, width: 440, height: 894))
        XCTAssertEqual(surface.videoContentsGravityForTesting, .resize)
    }

    @MainActor
    func testLetterboxedWidenedDisplayAspectFitCoordinatesAndStreamSurfaceLayout() {
        let viewSize = CGSize(width: 440, height: 894)
        let settingsConfig = DisplayConfigurationPayload(
            displayIdentifier: 2,
            logicalWidth: 740,
            logicalHeight: 1420,
            pixelWidth: 1480,
            pixelHeight: 2840,
            backingScaleFactor: 2.0,
            refreshRate: 120.0,
            orientation: .portrait,
            displaySizeTier: .standard,
            activeCodec: .hevc
        )
        let ceilingConfig = DisplayConfigurationPayload(
            displayIdentifier: 3,
            logicalWidth: 1420,
            logicalHeight: 1420,
            pixelWidth: 2840,
            pixelHeight: 2840,
            backingScaleFactor: 2.0,
            refreshRate: 120.0,
            orientation: .portrait,
            displaySizeTier: .standard,
            activeCodec: .hevc
        )

        // 1. 740x1420 System Settings display inside 440x894 portrait view -> centered top/bottom black bars
        XCTAssertTrue(ViewportZoomTransform.isLetterboxed(in: viewSize, displayConfig: settingsConfig))
        let contentRect = ViewportZoomTransform.videoContentRect(in: viewSize, displayConfig: settingsConfig)
        let expectedHeight = 440.0 / (740.0 / 1420.0)
        let expectedOriginY = (894.0 - expectedHeight) / 2.0
        XCTAssertEqual(contentRect.minX, 0, accuracy: 0.001)
        XCTAssertEqual(contentRect.width, 440, accuracy: 0.001)
        XCTAssertEqual(contentRect.height, expectedHeight, accuracy: 0.001)
        XCTAssertEqual(contentRect.minY, expectedOriginY, accuracy: 0.001)

        // 2. 1420x1420 ceiling square display -> centered 440x440 square at y=227
        let squareRect = ViewportZoomTransform.videoContentRect(in: viewSize, displayConfig: ceilingConfig)
        XCTAssertEqual(squareRect.minX, 0, accuracy: 0.001)
        XCTAssertEqual(squareRect.minY, 227, accuracy: 0.001)
        XCTAssertEqual(squareRect.width, 440, accuracy: 0.001)
        XCTAssertEqual(squareRect.height, 440, accuracy: 0.001)

        // 3. Unzoomed & zoomed bijective mapping inside contentRect
        let identity = ViewportZoomTransform.identity
        let topLeftView = identity.mapRemoteDisplayPointToView(.zero, viewSize: viewSize, displayConfig: settingsConfig)
        XCTAssertEqual(topLeftView.x, 0, accuracy: 0.01)
        XCTAssertEqual(topLeftView.y, expectedOriginY, accuracy: 0.01)

        let bottomRightView = identity.mapRemoteDisplayPointToView(
            CGPoint(x: 740, y: 1420),
            viewSize: viewSize,
            displayConfig: settingsConfig
        )
        XCTAssertEqual(bottomRightView.x, 440, accuracy: 0.01)
        XCTAssertEqual(bottomRightView.y, expectedOriginY + expectedHeight, accuracy: 0.01)

        var zoomed = ViewportZoomTransform(scale: 2.0, offset: CGPoint(x: 30, y: -50))
        zoomed.clampOffset(for: viewSize)
        let sampleRemote = CGPoint(x: 512, y: 980)
        let mappedView = zoomed.mapRemoteDisplayPointToView(sampleRemote, viewSize: viewSize, displayConfig: settingsConfig)
        let recoveredRemote = zoomed.mapViewPointToRemoteDisplay(mappedView, viewSize: viewSize, displayConfig: settingsConfig)
        XCTAssertEqual(recoveredRemote.x, sampleRemote.x, accuracy: 0.05)
        XCTAssertEqual(recoveredRemote.y, sampleRemote.y, accuracy: 0.05)

        // 4. Black bar hit-testing (unzoomed vs zoomed when black bars move offscreen)
        XCTAssertFalse(identity.isViewPointInsideVideoContent(CGPoint(x: 220, y: 10), viewSize: viewSize, displayConfig: settingsConfig))
        XCTAssertFalse(identity.isViewPointInsideVideoContent(CGPoint(x: 220, y: 884), viewSize: viewSize, displayConfig: settingsConfig))
        XCTAssertTrue(identity.isViewPointInsideVideoContent(CGPoint(x: 220, y: expectedOriginY + 2), viewSize: viewSize, displayConfig: settingsConfig))
        XCTAssertTrue(identity.isViewPointInsideVideoContent(CGPoint(x: 220, y: 447), viewSize: viewSize, displayConfig: settingsConfig))
        // At 2x zoom centered at origin, top y=10 unzooms to y=228.5 which is inside video content
        let centeredZoom = ViewportZoomTransform(scale: 2.0, offset: .zero)
        XCTAssertTrue(centeredZoom.isViewPointInsideVideoContent(CGPoint(x: 220, y: 10), viewSize: viewSize, displayConfig: settingsConfig))

        // 5. Trackpad movement is isotropic (dx/dy scale identically) and stays clamped inside contentRect
        let moved = identity.applyTrackpadDelta(
            CGVector(dx: 20, dy: 20),
            from: CGPoint(x: 370, y: 710),
            viewSize: viewSize,
            displayConfig: settingsConfig
        )
        XCTAssertEqual(moved.x - 370, moved.y - 710, accuracy: 0.05, "黑边模式下触控板 X/Y 灵敏度应等比例")

        let clampedTopLeft = identity.applyTrackpadDelta(
            CGVector(dx: -9999, dy: -9999),
            from: CGPoint(x: 370, y: 710),
            viewSize: viewSize,
            displayConfig: settingsConfig
        )
        let clampedViewPoint = identity.mapRemoteDisplayPointToView(clampedTopLeft, viewSize: viewSize, displayConfig: settingsConfig)
        XCTAssertGreaterThanOrEqual(clampedViewPoint.y, contentRect.minY)
        XCTAssertLessThanOrEqual(clampedViewPoint.y, contentRect.maxY)

        // 6. StreamSurfaceUIView renders aspect-fit rect with streamCanvasBlack background
        let surface = StreamSurfaceUIView(frame: CGRect(origin: .zero, size: viewSize))
        surface.layoutIfNeeded()
        surface.updateDisplayConfiguration(settingsConfig)
        XCTAssertEqual(surface.videoLayerFrameForTesting.minX, contentRect.minX, accuracy: 0.01)
        XCTAssertEqual(surface.videoLayerFrameForTesting.minY, contentRect.minY, accuracy: 0.01)
        XCTAssertEqual(surface.videoLayerFrameForTesting.width, contentRect.width, accuracy: 0.01)
        XCTAssertEqual(surface.videoLayerFrameForTesting.height, contentRect.height, accuracy: 0.01)
        XCTAssertEqual(surface.videoContentsGravityForTesting, .resizeAspect)
        XCTAssertEqual(surface.backgroundColor, UIColor(DesignSystem.Colors.streamCanvasBlack))
    }

    @MainActor
    func testDirectTouchInLetterboxBlackBarsIgnoredWhileContentAndOngoingDragWork() async throws {
        let suiteName = "KoalaTestSuite.T13LetterboxTouch.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = SavedHostStore(defaults: defaults)
        store.isUSBAutoListenEnabled = false
        let key = try PairingCrypto.generateRandomBytes(count: 32)
        let gate = ServerSessionSecurityGate(masterSecret: key)
        let mockChannel = MockClientTransportChannel(emitDisconnectOnClose: false)
        let client = KoalaSessionClient(
            hostStore: store,
            userDefaults: defaults,
            isSimulatorEnvironment: false,
            directConnectTimeoutSeconds: 3.0,
            directChannelFactory: { _ in mockChannel }
        )
        defer { client.disconnect() }

        let creds = try PairingCredentials(
            secretKey: key,
            host: "198.51.100.95",
            port: 47800,
            useTLS: true,
            serverName: "StudioLetterboxTest"
        )
        client.applyPairingCredentials(creds)
        mockChannel.onReady?()
        try await waitUntil("手机发出 Hello") {
            mockChannel.sentMessages.contains { $0.messageType == .hello }
        }

        guard let helloMsg = mockChannel.sentMessages.first(where: { $0.messageType == .hello }),
              case .sendChallenge(let challenge) = try gate.processIncomingMessage(helloMsg) else {
            return XCTFail("握手未收到 Hello")
        }
        mockChannel.onMessage?(.authenticationChallenge(challenge))
        try await waitUntil("手机回应认证挑战") {
            mockChannel.sentMessages.contains { $0.messageType == .authenticationResponseWithInitialDisplaySource }
        }

        guard let authResp = mockChannel.sentMessages.first(where: { $0.messageType == .authenticationResponseWithInitialDisplaySource }),
              case .authenticationSucceeded(let okResult, _) = try gate.processIncomingMessage(authResp) else {
            return XCTFail("握手认证未通过")
        }
        mockChannel.onMessage?(.authenticationResult(okResult))

        let settingsConfig = DisplayConfigurationPayload(
            displayIdentifier: 4,
            logicalWidth: 740,
            logicalHeight: 1420,
            pixelWidth: 1480,
            pixelHeight: 2840,
            backingScaleFactor: 2.0,
            refreshRate: 120.0,
            orientation: .portrait,
            displaySizeTier: .standard,
            activeCodec: .hevc
        )
        mockChannel.onMessage?(.displayConfiguration(settingsConfig))
        // 显示配置生效之前，黑边判断没有画面可比，滚动会按当前指针发出，点击则被丢弃。
        try await waitUntil("认证后暂存的显示配置排空并生效") {
            client.displayConfiguration == settingsConfig
        }

        let viewSize = CGSize(width: 440, height: 894)
        let baselineCount = mockChannel.sentMessages.count
        let baselinePointer = client.pointerPositionInDisplay

        // 1. Direct touches in top & bottom black bars must NOT send any input events to Mac
        client.clickAtViewPoint(CGPoint(x: 220, y: 10), in: viewSize)
        client.clickAtViewPoint(CGPoint(x: 220, y: 885), in: viewSize)
        client.beginDirectDrag(at: CGPoint(x: 220, y: 10), in: viewSize)
        client.sendScroll(atViewPoint: CGPoint(x: 220, y: 10), in: viewSize, deltaX: 0, deltaY: -30, phase: .changed)
        XCTAssertEqual(mockChannel.sentMessages.count, baselineCount, "落在黑边里的直接触控不应向 Mac 发送任何输入事件")
        XCTAssertEqual(client.pointerPositionInDisplay, baselinePointer)

        // 2. Direct tap inside content rect sends exact mapped remote coordinate (center -> 370, 710)
        client.clickAtViewPoint(CGPoint(x: 220, y: 447), in: viewSize)
        XCTAssertEqual(mockChannel.sentMessages.count, baselineCount + 1)
        guard case .inputEvent(.tap(_, let tapX, let tapY, _)) = mockChannel.sentMessages.last else {
            return XCTFail("预期发送 .tap 输入事件")
        }
        XCTAssertEqual(tapX, 370.0, accuracy: 0.1)
        XCTAssertEqual(tapY, 710.0, accuracy: 0.1)

        // 3. Ongoing direct drag started inside content clamps smoothly to content edge if finger crosses into black bar
        client.beginDirectDrag(at: CGPoint(x: 220, y: 447), in: viewSize)
        client.updateDirectDrag(at: CGPoint(x: 220, y: 5), in: viewSize)
        client.endDirectDrag(at: CGPoint(x: 220, y: 5), in: viewSize)
        guard case .inputEvent(.mouseUp(_, let upX, let upY, _)) = mockChannel.sentMessages.last else {
            return XCTFail("拖拽结束应发出 .mouseUp")
        }
        XCTAssertEqual(upX, 370.0, accuracy: 0.1)
        XCTAssertEqual(upY, 0.0, accuracy: 0.1)
    }

    @MainActor
    func testStartupWideningNoticePublishesAndClearsOnDisconnect() async throws {
        let suiteName = "KoalaTestSuite.T13bStartupNotice.\\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = SavedHostStore(defaults: defaults)
        store.isUSBAutoListenEnabled = false
        let key = try PairingCrypto.generateRandomBytes(count: 32)
        let gate = ServerSessionSecurityGate(masterSecret: key)
        let mockChannel = MockClientTransportChannel(emitDisconnectOnClose: false)
        let client = KoalaSessionClient(
            hostStore: store,
            userDefaults: defaults,
            isSimulatorEnvironment: false,
            directConnectTimeoutSeconds: 3.0,
            directChannelFactory: { _ in mockChannel }
        )
        defer { client.disconnect() }

        let creds = try PairingCredentials(
            secretKey: key,
            host: "198.51.100.96",
            port: 47800,
            useTLS: true,
            serverName: "StudioStartupNoticeTest"
        )
        client.applyPairingCredentials(creds)
        mockChannel.onReady?()
        try await waitUntil("手机发出 Hello") {
            mockChannel.sentMessages.contains { $0.messageType == .hello }
        }

        guard let helloMsg = mockChannel.sentMessages.first(where: { $0.messageType == .hello }),
              case .sendChallenge(let challenge) = try gate.processIncomingMessage(helloMsg) else {
            return XCTFail("握手未收到 Hello")
        }
        mockChannel.onMessage?(.authenticationChallenge(challenge))
        try await waitUntil("手机回应认证挑战") {
            mockChannel.sentMessages.contains { $0.messageType == .authenticationResponseWithInitialDisplaySource }
        }

        guard let authResp = mockChannel.sentMessages.first(where: { $0.messageType == .authenticationResponseWithInitialDisplaySource }),
              case .authenticationSucceeded(let okResult, _) = try gate.processIncomingMessage(authResp) else {
            return XCTFail("握手认证未通过")
        }
        mockChannel.onMessage?(.authenticationResult(okResult))

        let widenedConfig = DisplayConfigurationPayload(
            displayIdentifier: 7,
            logicalWidth: 740,
            logicalHeight: 1420,
            pixelWidth: 1480,
            pixelHeight: 2840,
            backingScaleFactor: 2.0,
            refreshRate: 120.0,
            orientation: .portrait,
            displaySizeTier: .largeText,
            activeCodec: .hevc
        )
        let expectedNotice = "这个窗口最窄 740 pt，手机屏已放宽到 740 pt 以完整显示"
        mockChannel.onMessage?(.displayConfiguration(widenedConfig))
        mockChannel.onMessage?(
            .activateApplicationResponse(
                ActivateApplicationResponsePayload(
                    processIdentifier: 1234,
                    succeeded: true,
                    message: expectedNotice
                )
            )
        )
        try await waitUntil("认证后暂存的窗口提示排空并显示") {
            client.windowActionNotice?.text == expectedNotice
        }

        XCTAssertEqual(client.windowActionNotice?.text, expectedNotice)

        client.disconnect()
        XCTAssertNil(client.windowActionNotice, "断开连接后应清空上一会话的窗口提示")
    }

    // MARK: - T14 Three-Finger Desktop Swipe Classifier, Coordinator & System Editing Guard Tests

    func testDesktopSwipeGestureClassifierCoversFourDirectionsThresholdsAndRejections() {
        // 1. All four directions matching Mac trackpad semantics
        XCTAssertEqual(
            DesktopSwipeGestureClassifier.classify(
                translation: CGPoint(x: -72, y: 8),
                velocity: CGPoint(x: -240, y: 15)
            ),
            .nextSpace,
            "三指向左滑应切换到右侧桌面 (nextSpace)"
        )
        XCTAssertEqual(
            DesktopSwipeGestureClassifier.classify(
                translation: CGPoint(x: 68, y: -12),
                velocity: CGPoint(x: 200, y: -20)
            ),
            .previousSpace,
            "三指向右滑应切换到左侧桌面 (previousSpace)"
        )
        XCTAssertEqual(
            DesktopSwipeGestureClassifier.classify(
                translation: CGPoint(x: 15, y: -80),
                velocity: CGPoint(x: 20, y: -300)
            ),
            .missionControl,
            "三指向上滑应打开调度中心 (missionControl)"
        )
        XCTAssertEqual(
            DesktopSwipeGestureClassifier.classify(
                translation: CGPoint(x: -10, y: 75),
                velocity: CGPoint(x: -10, y: 260)
            ),
            .applicationExpose,
            "三指向下滑应显示应用窗口 (applicationExpose)"
        )

        // 2. Exact boundary threshold (60 pt, ratio 1.5) vs just outside
        XCTAssertEqual(
            DesktopSwipeGestureClassifier.classify(
                translation: CGPoint(x: -60, y: 40),
                velocity: .zero
            ),
            .nextSpace
        )
        XCTAssertNil(
            DesktopSwipeGestureClassifier.classify(
                translation: CGPoint(x: -60, y: 41),
                velocity: .zero
            ),
            "主轴/副轴比低于 1.5 时不应触发"
        )

        // 3. Insufficient displacement (normal speed & even fast micro-jitter)
        XCTAssertNil(
            DesktopSwipeGestureClassifier.classify(
                translation: CGPoint(x: -59, y: 0),
                velocity: CGPoint(x: -150, y: 0)
            )
        )
        XCTAssertNil(
            DesktopSwipeGestureClassifier.classify(
                translation: CGPoint(x: 35, y: 4),
                velocity: CGPoint(x: 120, y: 0)
            )
        )
        XCTAssertNil(
            DesktopSwipeGestureClassifier.classify(
                translation: CGPoint(x: 0, y: -35),
                velocity: CGPoint(x: 0, y: -200)
            )
        )
        XCTAssertNil(
            DesktopSwipeGestureClassifier.classify(
                translation: CGPoint(x: -25, y: 0),
                velocity: CGPoint(x: -900, y: 0)
            ),
            "极短位移即使速度很高也不应触发，避免三指轻点抖动误判"
        )
        XCTAssertNil(
            DesktopSwipeGestureClassifier.classify(translation: .zero, velocity: .zero)
        )

        // 4. Diagonal gestures must not trigger in any quadrant
        XCTAssertNil(
            DesktopSwipeGestureClassifier.classify(
                translation: CGPoint(x: 80, y: 80),
                velocity: CGPoint(x: 300, y: 300)
            )
        )
        XCTAssertNil(
            DesktopSwipeGestureClassifier.classify(
                translation: CGPoint(x: -90, y: 70),
                velocity: CGPoint(x: -300, y: 230)
            )
        )
        XCTAssertNil(
            DesktopSwipeGestureClassifier.classify(
                translation: CGPoint(x: 65, y: -85),
                velocity: CGPoint(x: 200, y: -250)
            )
        )
        XCTAssertNil(
            DesktopSwipeGestureClassifier.classify(
                translation: CGPoint(x: -75, y: -75),
                velocity: CGPoint(x: -220, y: -220)
            )
        )

        // 5. Fast flick, reversed swipe cancellation, and non-finite defense
        XCTAssertEqual(
            DesktopSwipeGestureClassifier.classify(
                translation: CGPoint(x: -45, y: 5),
                velocity: CGPoint(x: -650, y: 30)
            ),
            .nextSpace,
            "快速轻甩（>= 40 pt 且主轴速度 >= 550 pt/s）应识别为对应方向"
        )
        XCTAssertNil(
            DesktopSwipeGestureClassifier.classify(
                translation: CGPoint(x: -45, y: 5),
                velocity: CGPoint(x: -650, y: 500)
            ),
            "斜向快速轻甩不应触发"
        )
        XCTAssertNil(
            DesktopSwipeGestureClassifier.classify(
                translation: CGPoint(x: -70, y: 0),
                velocity: CGPoint(x: 260, y: 0)
            ),
            "反向回拉速度明显时应视为取消手势"
        )
        XCTAssertNil(
            DesktopSwipeGestureClassifier.classify(
                translation: CGPoint(x: CGFloat.nan, y: 0),
                velocity: .zero
            )
        )
        XCTAssertNil(
            DesktopSwipeGestureClassifier.classify(
                translation: CGPoint(x: -80, y: 0),
                velocity: CGPoint(x: 0, y: CGFloat.infinity)
            )
        )
    }

    @MainActor
    func testThreeFingerSwipeCoordinatorBothModesFireOnceAndDisableSystemEditingGestures() async throws {
        // 1. Verify system three-finger editing gestures are disabled on overlay view, hidden text view, and hosting VC
        let overlayView = TouchGestureOverlayUIView(frame: CGRect(x: 0, y: 0, width: 440, height: 894))
        XCTAssertEqual(overlayView.editingInteractionConfiguration, .none)

        let textView = RemoteHardwareAndIMETextView(frame: CGRect(x: 0, y: 0, width: 2, height: 2))
        XCTAssertEqual(textView.editingInteractionConfiguration, .none)

        let keyboardVC = FloatingKeyboardResponderViewController(textView: textView)
        XCTAssertEqual(keyboardVC.editingInteractionConfiguration, .none)
        _ = keyboardVC.view
        XCTAssertTrue(textView.superview === keyboardVC.view)

        // 2. Connect a session client over MockClientTransportChannel
        let suiteName = "KoalaTestSuite.T14ThreeFingerSwipe.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = SavedHostStore(defaults: defaults)
        store.isUSBAutoListenEnabled = false
        let key = try PairingCrypto.generateRandomBytes(count: 32)
        let gate = ServerSessionSecurityGate(masterSecret: key)
        let mockChannel = MockClientTransportChannel(emitDisconnectOnClose: false)
        let client = KoalaSessionClient(
            hostStore: store,
            userDefaults: defaults,
            isSimulatorEnvironment: false,
            directConnectTimeoutSeconds: 3.0,
            directChannelFactory: { _ in mockChannel }
        )
        defer { client.disconnect() }

        let creds = try PairingCredentials(
            secretKey: key,
            host: "198.51.100.97",
            port: 47800,
            useTLS: true,
            serverName: "StudioSwipeTest"
        )
        client.applyPairingCredentials(creds)
        mockChannel.onReady?()
        try await waitUntil("手机发出 Hello") {
            mockChannel.sentMessages.contains { $0.messageType == .hello }
        }

        guard let helloMsg = mockChannel.sentMessages.first(where: { $0.messageType == .hello }),
              case .sendChallenge(let challenge) = try gate.processIncomingMessage(helloMsg) else {
            return XCTFail("握手未收到 Hello")
        }
        mockChannel.onMessage?(.authenticationChallenge(challenge))
        try await waitUntil("手机回应认证挑战") {
            mockChannel.sentMessages.contains { $0.messageType == .authenticationResponseWithInitialDisplaySource }
        }

        guard let authResp = mockChannel.sentMessages.first(where: { $0.messageType == .authenticationResponseWithInitialDisplaySource }),
              case .authenticationSucceeded(let okResult, _) = try gate.processIncomingMessage(authResp) else {
            return XCTFail("握手认证未通过")
        }
        mockChannel.onMessage?(.authenticationResult(okResult))
        try await Task.sleep(nanoseconds: 40_000_000)

        var areControlsHidden = false
        var isLocalZoomModeActive = false
        var modifierState = OneShotModifierBarState()
        let coordinator = TouchGestureOverlayRepresentable.Coordinator(
            session: client,
            areControlsHidden: Binding(get: { areControlsHidden }, set: { areControlsHidden = $0 }),
            isLocalZoomModeActive: Binding(get: { isLocalZoomModeActive }, set: { isLocalZoomModeActive = $0 }),
            modifierState: Binding(get: { modifierState }, set: { modifierState = $0 })
        )
        coordinator.installRecognizers(on: overlayView)

        let threePan = try XCTUnwrap(coordinator.threeFingerPanRecognizerForTesting)
        XCTAssertEqual(threePan.minimumNumberOfTouches, 3)
        XCTAssertEqual(threePan.maximumNumberOfTouches, 3)
        XCTAssertNotNil(coordinator.threeFingerTapRecognizerForTesting)
        XCTAssertNotNil(coordinator.threeFingerDoubleTapRecognizerForTesting)
        XCTAssertNotNil(coordinator.pinchRecognizerForTesting)
        XCTAssertEqual(overlayView.gestureRecognizers?.count, 10)

        func sentDesktopSwipes() -> [DesktopSwipeDirection] {
            mockChannel.sentMessages.compactMap { msg in
                if case .inputEvent(.desktopSwipeGesture(let direction)) = msg {
                    return direction
                }
                return nil
            }
        }

        // 3. Trackpad mode: triggers once per gesture even across repeated .changed updates + .ended
        client.interactionMode = .trackpad
        coordinator.processThreeFingerPanState(.began, translation: .zero, velocity: .zero)
        coordinator.processThreeFingerPanState(.changed, translation: CGPoint(x: -24, y: 0), velocity: CGPoint(x: -120, y: 0))
        XCTAssertTrue(sentDesktopSwipes().isEmpty)

        coordinator.processThreeFingerPanState(.changed, translation: CGPoint(x: -72, y: 6), velocity: CGPoint(x: -260, y: 10))
        coordinator.processThreeFingerPanState(.changed, translation: CGPoint(x: -140, y: 10), velocity: CGPoint(x: -310, y: 12))
        coordinator.processThreeFingerPanState(.ended, translation: CGPoint(x: -165, y: 12), velocity: CGPoint(x: -200, y: 10))
        XCTAssertEqual(sentDesktopSwipes(), [.nextSpace], "单次三指滑动只应发送一次 desktopSwipeGesture")

        // Next gesture in trackpad mode (fast flick up -> missionControl)
        coordinator.processThreeFingerPanState(.began, translation: .zero, velocity: .zero)
        coordinator.processThreeFingerPanState(.ended, translation: CGPoint(x: 4, y: -46), velocity: CGPoint(x: 10, y: -640))
        XCTAssertEqual(sentDesktopSwipes(), [.nextSpace, .missionControl])

        // Diagonal gesture emits nothing
        coordinator.processThreeFingerPanState(.began, translation: .zero, velocity: .zero)
        coordinator.processThreeFingerPanState(.changed, translation: CGPoint(x: 80, y: 80), velocity: CGPoint(x: 240, y: 240))
        coordinator.processThreeFingerPanState(.ended, translation: CGPoint(x: 90, y: 85), velocity: CGPoint(x: 200, y: 190))
        XCTAssertEqual(sentDesktopSwipes(), [.nextSpace, .missionControl])

        // 4. Direct-touch mode: also triggers once per gesture for right & down swipes
        client.interactionMode = .directTouch
        coordinator.processThreeFingerPanState(.began, translation: .zero, velocity: .zero)
        coordinator.processThreeFingerPanState(.changed, translation: CGPoint(x: 78, y: -8), velocity: CGPoint(x: 280, y: -15))
        coordinator.processThreeFingerPanState(.changed, translation: CGPoint(x: 130, y: -10), velocity: CGPoint(x: 320, y: -10))
        coordinator.processThreeFingerPanState(.ended, translation: CGPoint(x: 150, y: -12), velocity: CGPoint(x: 180, y: -5))
        XCTAssertEqual(sentDesktopSwipes(), [.nextSpace, .missionControl, .previousSpace])

        coordinator.processThreeFingerPanState(.began, translation: .zero, velocity: .zero)
        coordinator.processThreeFingerPanState(.changed, translation: CGPoint(x: -8, y: 74), velocity: CGPoint(x: -12, y: 250))
        coordinator.processThreeFingerPanState(.ended, translation: CGPoint(x: -10, y: 95), velocity: CGPoint(x: -10, y: 180))
        XCTAssertEqual(sentDesktopSwipes(), [.nextSpace, .missionControl, .previousSpace, .applicationExpose])
    }

    // MARK: - T15 Chinese IME Armed Shortcut Interception Tests

    func testChineseIMEMarkedCompositionShortcutInterceptionFiveCases() {
        let tracker = CommittedTextIMETracker()
        let sentinel = CommittedTextIMETracker.sentinelString

        // 1. 预设 ⌘（以及 ⌃、⌥、⌘⇧）时拼音首字母 -> 立即作为组合键发送并消费修饰键
        do {
            var modifierState = OneShotModifierBarState()
            modifierState.toggle(.command)
            let result = tracker.processTextChange(
                currentText: sentinel + "a",
                hasMarkedText: true,
                armedModifiers: modifierState.armedModifiers,
                wasInMarkedComposition: false,
                consumeArmedModifiers: { modifierState.consumeArmedModifiers() }
            )
            XCTAssertEqual(result.action, .modifiedCharacter(character: "a", modifiers: [.command]))
            XCTAssertTrue(result.shouldResetToSentinel)
            XCTAssertFalse(modifierState.hasArmedModifiers, "触发组合键后应消费预设 ⌘")
        }

        do {
            var modifierState = OneShotModifierBarState()
            modifierState.toggle(.control)
            let result = tracker.processTextChange(
                currentText: sentinel + "C",
                hasMarkedText: true,
                armedModifiers: modifierState.armedModifiers,
                wasInMarkedComposition: false,
                consumeArmedModifiers: { modifierState.consumeArmedModifiers() }
            )
            XCTAssertEqual(result.action, .modifiedCharacter(character: "c", modifiers: [.control]))
            XCTAssertTrue(result.shouldResetToSentinel)
            XCTAssertFalse(modifierState.hasArmedModifiers)
        }

        do {
            var modifierState = OneShotModifierBarState()
            modifierState.toggle(.option)
            modifierState.toggle(.shift)
            let result = tracker.processTextChange(
                currentText: sentinel + "w",
                hasMarkedText: true,
                armedModifiers: modifierState.armedModifiers,
                wasInMarkedComposition: false,
                consumeArmedModifiers: { modifierState.consumeArmedModifiers() }
            )
            XCTAssertEqual(result.action, .modifiedCharacter(character: "w", modifiers: [.option, .shift]))
            XCTAssertTrue(result.shouldResetToSentinel)
            XCTAssertFalse(modifierState.hasArmedModifiers)
        }

        // 2. 只预设 ⇧ 时 -> 不拦截拼音组字，也不消费 ⇧
        do {
            var modifierState = OneShotModifierBarState()
            modifierState.toggle(.shift)
            let result = tracker.processTextChange(
                currentText: sentinel + "a",
                hasMarkedText: true,
                armedModifiers: modifierState.armedModifiers,
                wasInMarkedComposition: false,
                consumeArmedModifiers: { modifierState.consumeArmedModifiers() }
            )
            XCTAssertEqual(result.action, .ignoreMarkedComposition)
            XCTAssertFalse(result.shouldResetToSentinel)
            XCTAssertEqual(modifierState.armedModifiers, [.shift], "仅预设 ⇧ 时不应拦截组字也不应消费 ⇧")
        }

        // 3. 无预设修饰键时 -> 拼音组字期间不发送，确认上屏才发送
        do {
            var modifierState = OneShotModifierBarState()
            let composing = tracker.processTextChange(
                currentText: sentinel + "a",
                hasMarkedText: true,
                armedModifiers: modifierState.armedModifiers,
                wasInMarkedComposition: false,
                consumeArmedModifiers: { modifierState.consumeArmedModifiers() }
            )
            XCTAssertEqual(composing.action, .ignoreMarkedComposition)
            XCTAssertFalse(composing.shouldResetToSentinel)

            let committed = tracker.processTextChange(
                currentText: sentinel + "啊",
                hasMarkedText: false,
                armedModifiers: modifierState.armedModifiers,
                wasInMarkedComposition: true,
                consumeArmedModifiers: { modifierState.consumeArmedModifiers() }
            )
            XCTAssertEqual(committed.action, .committedText("啊"))
            XCTAssertTrue(committed.shouldResetToSentinel)
        }

        // 4. 组字中途（已有多个字母，或已在组字态退回单字母）-> 不拦截也不消费 ⌘
        do {
            var modifierState = OneShotModifierBarState()
            modifierState.toggle(.command)
            let multiLetter = tracker.processTextChange(
                currentText: sentinel + "ni",
                hasMarkedText: true,
                armedModifiers: modifierState.armedModifiers,
                wasInMarkedComposition: false,
                consumeArmedModifiers: { modifierState.consumeArmedModifiers() }
            )
            XCTAssertEqual(multiLetter.action, .ignoreMarkedComposition)
            XCTAssertFalse(multiLetter.shouldResetToSentinel)
            XCTAssertEqual(modifierState.armedModifiers, [.command])

            let alreadyComposingSingleLetter = tracker.processTextChange(
                currentText: sentinel + "n",
                hasMarkedText: true,
                armedModifiers: modifierState.armedModifiers,
                wasInMarkedComposition: true,
                consumeArmedModifiers: { modifierState.consumeArmedModifiers() }
            )
            XCTAssertEqual(alreadyComposingSingleLetter.action, .ignoreMarkedComposition)
            XCTAssertFalse(alreadyComposingSingleLetter.shouldResetToSentinel)
            XCTAssertEqual(modifierState.armedModifiers, [.command])
        }

        // 5. 数字（markedText 与直接提交两条路径均生效）；非 ASCII 单字不拦截
        do {
            var modifierState = OneShotModifierBarState()
            modifierState.toggle(.command)
            let markedDigit = tracker.processTextChange(
                currentText: sentinel + "1",
                hasMarkedText: true,
                armedModifiers: modifierState.armedModifiers,
                wasInMarkedComposition: false,
                consumeArmedModifiers: { modifierState.consumeArmedModifiers() }
            )
            XCTAssertEqual(markedDigit.action, .modifiedCharacter(character: "1", modifiers: [.command]))
            XCTAssertTrue(markedDigit.shouldResetToSentinel)
            XCTAssertFalse(modifierState.hasArmedModifiers)

            modifierState.toggle(.command)
            let directDigit = tracker.processTextChange(
                currentText: sentinel + "9",
                hasMarkedText: false,
                armedModifiers: modifierState.armedModifiers,
                wasInMarkedComposition: false,
                consumeArmedModifiers: { modifierState.consumeArmedModifiers() }
            )
            XCTAssertEqual(directDigit.action, .modifiedCharacter(character: "9", modifiers: [.command]))
            XCTAssertTrue(directDigit.shouldResetToSentinel)
            XCTAssertFalse(modifierState.hasArmedModifiers)

            modifierState.toggle(.command)
            let markedChinese = tracker.processTextChange(
                currentText: sentinel + "啊",
                hasMarkedText: true,
                armedModifiers: modifierState.armedModifiers,
                wasInMarkedComposition: false,
                consumeArmedModifiers: { modifierState.consumeArmedModifiers() }
            )
            XCTAssertEqual(markedChinese.action, .ignoreMarkedComposition)
            XCTAssertFalse(markedChinese.shouldResetToSentinel)
            XCTAssertEqual(modifierState.armedModifiers, [.command])
        }
    }

    @MainActor
    func testFloatingKeyboardCoordinatorCancelsMarkedCompositionAndSendsShortcutWithoutLeakingText() async throws {
        let suiteName = "KoalaTestSuite.T15IMEShortcut.\\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = SavedHostStore(defaults: defaults)
        store.isUSBAutoListenEnabled = false
        let key = try PairingCrypto.generateRandomBytes(count: 32)
        let gate = ServerSessionSecurityGate(masterSecret: key)
        let mockChannel = MockClientTransportChannel(emitDisconnectOnClose: false)
        let client = KoalaSessionClient(
            hostStore: store,
            userDefaults: defaults,
            isSimulatorEnvironment: false,
            directConnectTimeoutSeconds: 3.0,
            directChannelFactory: { _ in mockChannel }
        )
        defer { client.disconnect() }

        let creds = try PairingCredentials(
            secretKey: key,
            host: "198.51.100.97",
            port: 47800,
            useTLS: true,
            serverName: "StudioIMETest"
        )
        client.applyPairingCredentials(creds)
        mockChannel.onReady?()
        try await waitUntil("手机发出 Hello") {
            mockChannel.sentMessages.contains { $0.messageType == .hello }
        }

        guard let helloMsg = mockChannel.sentMessages.first(where: { $0.messageType == .hello }),
              case .sendChallenge(let challenge) = try gate.processIncomingMessage(helloMsg) else {
            return XCTFail("握手未收到 Hello")
        }
        mockChannel.onMessage?(.authenticationChallenge(challenge))
        try await waitUntil("手机回应认证挑战") {
            mockChannel.sentMessages.contains { $0.messageType == .authenticationResponseWithInitialDisplaySource }
        }

        guard let authResp = mockChannel.sentMessages.first(where: { $0.messageType == .authenticationResponseWithInitialDisplaySource }),
              case .authenticationSucceeded(let okResult, _) = try gate.processIncomingMessage(authResp) else {
            return XCTFail("握手认证未通过")
        }
        mockChannel.onMessage?(.authenticationResult(okResult))
        try await Task.sleep(nanoseconds: 40_000_000)

        var isKeyboardPresented = true
        var modifierState = OneShotModifierBarState()
        let coordinator = FloatingKeyboardResponderRepresentable.Coordinator(
            session: client,
            isKeyboardPresented: Binding(get: { isKeyboardPresented }, set: { isKeyboardPresented = $0 }),
            modifierState: Binding(get: { modifierState }, set: { modifierState = $0 })
        )

        let textView = RemoteHardwareAndIMETextView(frame: CGRect(x: 0, y: 0, width: 20, height: 20))
        textView.coordinator = coordinator
        textView.delegate = coordinator
        textView.text = CommittedTextIMETracker.sentinelString
        textView.selectedRange = NSRange(location: (CommittedTextIMETracker.sentinelString as NSString).length, length: 0)

        // 1. Arm ⌘ and simulate Chinese Pinyin starting composition with "a"
        // Calling setMarkedText on UITextView synchronously notifies delegate.textViewDidChange.
        modifierState.toggle(.command)
        textView.setMarkedText("a", selectedRange: NSRange(location: 1, length: 0))

        // Composition must be cancelled immediately, sentinel restored, and ⌘ consumed
        XCTAssertNil(textView.markedTextRange, "触发组合键后应立即清掉 markedTextRange")
        XCTAssertEqual(textView.text, CommittedTextIMETracker.sentinelString, "应恢复哨兵文本防止字母泄漏")
        XCTAssertFalse(modifierState.hasArmedModifiers, "预设 ⌘ 应被消费")

        // Let main-actor Task + deferred inputDelegate flush complete
        try await Task.sleep(nanoseconds: 80_000_000)

        let modifiedEvents: [(String, InputModifierFlags)] = mockChannel.sentMessages.compactMap { msg in
            if case .inputEvent(.modifiedCharacter(let ch, let mods)) = msg {
                return (ch, mods)
            }
            return nil
        }
        let unicodeEvents: [String] = mockChannel.sentMessages.compactMap { msg in
            if case .inputEvent(.unicodeText(let text)) = msg {
                return text
            }
            return nil
        }
        XCTAssertEqual(modifiedEvents.count, 1)
        XCTAssertEqual(modifiedEvents.first?.0, "a")
        XCTAssertEqual(modifiedEvents.first?.1, [.command])
        XCTAssertTrue(unicodeEvents.isEmpty, "取消组字后不应再把字母作为普通文字发送")

        // 2. Shift-only armed: marked composition continues untouched
        modifierState.toggle(.shift)
        textView.setMarkedText("a", selectedRange: NSRange(location: 1, length: 0))
        try await Task.sleep(nanoseconds: 50_000_000)

        XCTAssertNotNil(textView.markedTextRange, "仅预设 ⇧ 时不应取消拼音组字")
        XCTAssertEqual(modifierState.armedModifiers, [.shift])
        XCTAssertEqual(
            mockChannel.sentMessages.filter {
                if case .inputEvent(.modifiedCharacter) = $0 { return true }
                return false
            }.count,
            1
        )

        // 3. Mid-composition (already has multiple letters): arming ⌘ does not intercept
        modifierState.toggle(.command)
        textView.setMarkedText("an", selectedRange: NSRange(location: 2, length: 0))
        try await Task.sleep(nanoseconds: 50_000_000)

        XCTAssertNotNil(textView.markedTextRange, "组字中途（多个字母）不应取消组字")
        XCTAssertEqual(modifierState.armedModifiers, [.shift, .command])
        XCTAssertEqual(
            mockChannel.sentMessages.filter {
                if case .inputEvent(.modifiedCharacter) = $0 { return true }
                return false
            }.count,
            1
        )
    }

    // MARK: - T18 MomentumScrollIntegrator ProMotion 120 Hz Tests

    func testMomentumScrollIntegratorMatchesLegacySixtyHertzAlgorithmExactly() {
        struct LegacyStep: Equatable {
            let deltaX: Double
            let deltaY: Double
            let phase: KoalaShared.ScrollPhase
        }

        // 旧版 60 Hz 按次算法参考实现（与改造前 TouchGestureOverlayView 完全一致）
        func runLegacySixtyHertz(velocity: CGPoint) -> [LegacyStep] {
            guard hypot(Double(velocity.x), Double(velocity.y)) >= 110.0 else {
                return []
            }
            var velocityX = Double(velocity.x) / 60.0
            var velocityY = Double(velocity.y) / 60.0
            var isFirst = true
            var steps: [LegacyStep] = []
            while true {
                if hypot(velocityX, velocityY) < 0.45 {
                    steps.append(LegacyStep(deltaX: 0, deltaY: 0, phase: .ended))
                    break
                }
                let phase: KoalaShared.ScrollPhase = isFirst ? .began : .changed
                isFirst = false
                steps.append(LegacyStep(deltaX: velocityX, deltaY: velocityY, phase: phase))
                velocityX *= 0.935
                velocityY *= 0.935
            }
            return steps
        }

        let speeds: [Double] = [110.0, 500.0, 2000.0, 5000.0]
        let unitDirections: [(Double, Double)] = [
            (0.0, 1.0),
            (0.0, -1.0),
            (1.0, 0.0),
            (-1.0, 0.0),
            (0.6, -0.8)
        ]

        let sixtyHertzDeltaTime = 1.0 / 60.0
        for speed in speeds {
            for (dirX, dirY) in unitDirections {
                let initialVelocity = CGPoint(x: speed * dirX, y: speed * dirY)
                let legacySteps = runLegacySixtyHertz(velocity: initialVelocity)

                guard var integrator = MomentumScrollIntegrator(velocityPointsPerSecond: initialVelocity) else {
                    XCTFail("速度 \(speed) pt/s 应成功创建 MomentumScrollIntegrator")
                    continue
                }

                var actualSteps: [LegacyStep] = []
                while actualSteps.count < 500 {
                    switch integrator.step(deltaTimeSeconds: sixtyHertzDeltaTime) {
                    case .scroll(let dx, let dy, let phase):
                        actualSteps.append(LegacyStep(deltaX: dx, deltaY: dy, phase: phase))
                    case .ended:
                        actualSteps.append(LegacyStep(deltaX: 0, deltaY: 0, phase: .ended))
                    }
                    if actualSteps.last?.phase == .ended {
                        break
                    }
                }

                XCTAssertEqual(
                    actualSteps.count,
                    legacySteps.count,
                    "60 Hz 下步数与停止时刻必须与旧算法一致（speed=\(speed), dir=(\(dirX),\(dirY))）"
                )
                for (index, (actual, expected)) in zip(actualSteps, legacySteps).enumerated() {
                    XCTAssertEqual(actual.phase, expected.phase, "第 \(index) 步 phase 不一致")
                    XCTAssertEqual(actual.deltaX, expected.deltaX, accuracy: 1e-12, "第 \(index) 步 deltaX 不一致")
                    XCTAssertEqual(actual.deltaY, expected.deltaY, accuracy: 1e-12, "第 \(index) 步 deltaY 不一致")
                }

                // 停止后再次调用仍保持 .ended
                XCTAssertEqual(integrator.step(deltaTimeSeconds: sixtyHertzDeltaTime), .ended)
            }
        }
    }

    func testMomentumScrollIntegrator120HertzAndJitterMatch60HertzDisplacementAndDuration() {
        struct SimulationSummary {
            let totalDisplacementX: Double
            let totalDisplacementY: Double
            let activeStepCount: Int
            let activeDurationSeconds: Double
            let phases: [KoalaShared.ScrollPhase]

            var totalDistance: Double {
                hypot(totalDisplacementX, totalDisplacementY)
            }
        }

        func simulate(velocity: CGPoint, deltaTimeProvider: (Int) -> Double) -> SimulationSummary {
            guard var integrator = MomentumScrollIntegrator(velocityPointsPerSecond: velocity) else {
                XCTFail("速度 \(velocity) 应成功创建积分器")
                return SimulationSummary(totalDisplacementX: 0, totalDisplacementY: 0, activeStepCount: 0, activeDurationSeconds: 0, phases: [])
            }
            var sumX = 0.0
            var sumY = 0.0
            var activeSteps = 0
            var activeDuration = 0.0
            var phases: [KoalaShared.ScrollPhase] = []

            for tick in 0..<1000 {
                let deltaTime = deltaTimeProvider(tick)
                switch integrator.step(deltaTimeSeconds: deltaTime) {
                case .scroll(let dx, let dy, let phase):
                    sumX += dx
                    sumY += dy
                    activeSteps += 1
                    activeDuration += MomentumScrollIntegrator.clampedDeltaTimeSeconds(deltaTime)
                    phases.append(phase)
                case .ended:
                    phases.append(.ended)
                    return SimulationSummary(
                        totalDisplacementX: sumX,
                        totalDisplacementY: sumY,
                        activeStepCount: activeSteps,
                        activeDurationSeconds: activeDuration,
                        phases: phases
                    )
                }
            }
            XCTFail("积分器未在 1000 步内自然结束")
            return SimulationSummary(totalDisplacementX: sumX, totalDisplacementY: sumY, activeStepCount: activeSteps, activeDurationSeconds: activeDuration, phases: phases)
        }

        let speeds: [Double] = [110.0, 500.0, 2000.0, 5000.0]
        let unitDirections: [(Double, Double)] = [
            (0.0, 1.0),
            (0.0, -1.0),
            (1.0, 0.0),
            (-1.0, 0.0)
        ]
        let oneSixtyHertzFrame = 1.0 / 60.0

        for speed in speeds {
            for (dirX, dirY) in unitDirections {
                let velocity = CGPoint(x: speed * dirX, y: speed * dirY)
                let run60 = simulate(velocity: velocity) { _ in 1.0 / 60.0 }
                let run120 = simulate(velocity: velocity) { _ in 1.0 / 120.0 }
                let runJitterA = simulate(velocity: velocity) { tick in (tick % 2 == 0) ? (1.0 / 120.0) : (1.0 / 60.0) }
                let runJitterB = simulate(velocity: velocity) { tick in (tick % 2 == 0) ? (1.0 / 60.0) : (1.0 / 120.0) }

                for (label, run) in [("120Hz", run120), ("jitter-120/60", runJitterA), ("jitter-60/120", runJitterB)] {
                    XCTAssertEqual(run.phases.first, .began, "\(label) 首帧必须是 .began")
                    XCTAssertEqual(run.phases.last, .ended, "\(label) 末帧必须是 .ended")
                    if run.phases.count > 2 {
                        XCTAssertTrue(
                            run.phases.dropFirst().dropLast().allSatisfy { $0 == .changed },
                            "\(label) 中间帧必须全部为 .changed"
                        )
                    }

                    let displacementRelativeError = abs(run.totalDistance - run60.totalDistance) / run60.totalDistance
                    let durationDifference = abs(run.activeDurationSeconds - run60.activeDurationSeconds)

                    XCTAssertLessThan(
                        displacementRelativeError,
                        0.01,
                        "\(label) speed=\(speed) dir=(\(dirX),\(dirY)) 总位移相对误差 \(displacementRelativeError * 100)% 超过 1%"
                    )
                    XCTAssertLessThanOrEqual(
                        durationDifference,
                        oneSixtyHertzFrame + 1e-9,
                        "\(label) speed=\(speed) dir=(\(dirX),\(dirY)) 总时长差 \(durationDifference)s 超过 1 帧 (1/60s)"
                    )

                    // 方向符号保持一致
                    if dirX > 0 { XCTAssertGreaterThan(run.totalDisplacementX, 0) }
                    if dirX < 0 { XCTAssertLessThan(run.totalDisplacementX, 0) }
                    if dirY > 0 { XCTAssertGreaterThan(run.totalDisplacementY, 0) }
                    if dirY < 0 { XCTAssertLessThan(run.totalDisplacementY, 0) }
                }

                if dirX == 0 && dirY == 1 {
                    let err120Pct = abs(run120.totalDistance - run60.totalDistance) / run60.totalDistance * 100.0
                    let errJitterPct = abs(runJitterA.totalDistance - run60.totalDistance) / run60.totalDistance * 100.0
                    print(String(
                        format: "[T18_METRICS] speed=%.0f | 60Hz: dist=%.3fpt steps=%d dur=%.4fs | 120Hz: dist=%.3fpt (err=%.4f%%) steps=%d dur=%.4fs (dtDiff=%.4fs) | jitter: dist=%.3fpt (err=%.4f%%) steps=%d dur=%.4fs (dtDiff=%.4fs)",
                        speed,
                        run60.totalDistance, run60.activeStepCount, run60.activeDurationSeconds,
                        run120.totalDistance, err120Pct, run120.activeStepCount, run120.activeDurationSeconds,
                        abs(run120.activeDurationSeconds - run60.activeDurationSeconds),
                        runJitterA.totalDistance, errJitterPct, runJitterA.activeStepCount, runJitterA.activeDurationSeconds,
                        abs(runJitterA.activeDurationSeconds - run60.activeDurationSeconds)
                    ))
                }
            }
        }
    }

    func testMomentumScrollIntegratorClampsAbnormalDeltaTimeAndResolvesDisplayLinkTimestamps() {
        // 1. 异常大 dt (0.5s) 必须被夹到 1/30s
        XCTAssertEqual(
            MomentumScrollIntegrator.clampedDeltaTimeSeconds(0.5),
            1.0 / 30.0,
            accuracy: 1e-12
        )
        // 2. 异常极小或负 dt 必须被夹到 1/240s
        XCTAssertEqual(
            MomentumScrollIntegrator.clampedDeltaTimeSeconds(0.001),
            1.0 / 240.0,
            accuracy: 1e-12
        )
        XCTAssertEqual(
            MomentumScrollIntegrator.clampedDeltaTimeSeconds(-0.1),
            1.0 / 240.0,
            accuracy: 1e-12
        )
        // 3. NaN / Inf 安全回退 1/60s
        XCTAssertEqual(
            MomentumScrollIntegrator.clampedDeltaTimeSeconds(.nan),
            1.0 / 60.0,
            accuracy: 1e-12
        )
        XCTAssertEqual(
            MomentumScrollIntegrator.clampedDeltaTimeSeconds(.infinity),
            1.0 / 60.0,
            accuracy: 1e-12
        )

        // 4. 0.5s 卡顿步与 1/30s 步输出位移和衰减后速度必须完全一致
        var stalledIntegrator = MomentumScrollIntegrator(velocityPointsPerSecond: CGPoint(x: 0, y: 1800))!
        var clampedIntegrator = MomentumScrollIntegrator(velocityPointsPerSecond: CGPoint(x: 0, y: 1800))!
        let stalledStep = stalledIntegrator.step(deltaTimeSeconds: 0.5)
        let clampedStep = clampedIntegrator.step(deltaTimeSeconds: 1.0 / 30.0)
        XCTAssertEqual(stalledStep, clampedStep)
        XCTAssertEqual(stalledIntegrator, clampedIntegrator)

        // 5. CADisplayLink 时间戳解析：首帧用 targetTimestamp - currentTimestamp，后续用 currentTimestamp - previousTimestamp
        let firstFrameDeltaTime = MomentumScrollIntegrator.resolvedDeltaTimeSeconds(
            currentTimestamp: 100.0,
            targetTimestamp: 100.0 + 1.0 / 120.0,
            previousTimestamp: nil
        )
        XCTAssertEqual(firstFrameDeltaTime, 1.0 / 120.0, accuracy: 1e-12)

        let secondFrameDeltaTime = MomentumScrollIntegrator.resolvedDeltaTimeSeconds(
            currentTimestamp: 100.0 + 1.0 / 120.0,
            targetTimestamp: 100.0 + 2.0 / 120.0,
            previousTimestamp: 100.0
        )
        XCTAssertEqual(secondFrameDeltaTime, 1.0 / 120.0, accuracy: 1e-12)

        let stalledTimestampDeltaTime = MomentumScrollIntegrator.resolvedDeltaTimeSeconds(
            currentTimestamp: 100.5,
            targetTimestamp: 100.5 + 1.0 / 120.0,
            previousTimestamp: 100.0
        )
        XCTAssertEqual(stalledTimestampDeltaTime, 1.0 / 30.0, accuracy: 1e-12)
    }

    func testMomentumScrollIntegratorStartThresholdRejectsBelow110PointsPerSecond() {
        let belowThresholdVelocities: [CGPoint] = [
            .zero,
            CGPoint(x: 109.9, y: 0),
            CGPoint(x: -109.9, y: 0),
            CGPoint(x: 0, y: 109.9),
            CGPoint(x: 0, y: -109.9),
            CGPoint(x: 77.0, y: 77.0), // hypot ≈ 108.89 < 110
            CGPoint(x: Double.nan, y: 200),
            CGPoint(x: 200, y: Double.infinity)
        ]
        for velocity in belowThresholdVelocities {
            XCTAssertFalse(
                MomentumScrollIntegrator.shouldStart(velocityPointsPerSecond: velocity),
                "速度 \(velocity) 低于 110 pt/s 或非有限值时不应启动惯性"
            )
            XCTAssertNil(MomentumScrollIntegrator(velocityPointsPerSecond: velocity))
        }

        let atOrAboveThresholdVelocities: [CGPoint] = [
            CGPoint(x: 110.0, y: 0),
            CGPoint(x: -110.0, y: 0),
            CGPoint(x: 0, y: 110.0),
            CGPoint(x: 0, y: -110.0),
            CGPoint(x: 66.0, y: -88.0) // hypot == 110.0
        ]
        for velocity in atOrAboveThresholdVelocities {
            XCTAssertTrue(MomentumScrollIntegrator.shouldStart(velocityPointsPerSecond: velocity))
            XCTAssertNotNil(MomentumScrollIntegrator(velocityPointsPerSecond: velocity))
        }
    }
}
