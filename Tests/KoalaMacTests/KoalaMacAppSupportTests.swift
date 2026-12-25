import XCTest
import AppKit
import CoreGraphics
import CoreImage
import Darwin
import IOKit.pwr_mgt
import KoalaShared
@testable import KoalaMacKit

private final class T38FakeLifecycleMonitor: MacSystemLifecycleMonitoring {
    var onWillSleep: (() -> Void)?
    var onWillPowerOff: (() -> Void)?
    var onDidWake: (() -> Void)?

    private(set) var startCallCount = 0
    private(set) var stopCallCount = 0

    func start() { startCallCount += 1 }
    func stop() { stopCallCount += 1 }
}

private final class T38FakeSignalSource: MacTerminationSignalSource, @unchecked Sendable {
    var onSignal: ((MacTerminationSignal) -> Void)?

    private(set) var startCallCount = 0
    private(set) var stopCallCount = 0

    func start() { startCallCount += 1 }
    func stop() { stopCallCount += 1 }
}

private final class T38FakeTransportChannel: MessageTransportChannel, @unchecked Sendable {
    let remoteDescription: String
    var onMessage: ((ProtocolMessage) -> Void)?
    var onDisconnect: ((Error?) -> Void)?

    private let lock = NSLock()
    private var _sentMessages: [ProtocolMessage] = []
    private var isClosed = false

    var sentMessages: [ProtocolMessage] {
        lock.lock()
        defer { lock.unlock() }
        return _sentMessages
    }

    init(remoteDescription: String) {
        self.remoteDescription = remoteDescription
    }

    func start() {}

    func send(_ message: ProtocolMessage, completion: ((Error?) -> Void)?) {
        lock.lock()
        _sentMessages.append(message)
        lock.unlock()
        completion?(nil)
    }

    func close() {
        lock.lock()
        guard !isClosed else {
            lock.unlock()
            return
        }
        isClosed = true
        lock.unlock()
        onDisconnect?(nil)
    }
}

final class KoalaMacAppSupportTests: XCTestCase {

    // MARK: - Helpers

    private func makeTemporaryDirectory(prefix: String = "koala-appsupport-tests") throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: directory)
        }
        return directory
    }

    /// Returns a loopback port that is free now and lies below the range the kernel hands out for
    /// port-0 binds and outgoing connections (`net.inet.ip.portrange.first`, 49152 by default). A
    /// port probed from that range can go to another process's connection before the server binds
    /// it: while the Mac and relay suites ran alongside, 10 of 900 servers started on such a port
    /// failed with "address in use". A port below the range is taken only by a process that binds
    /// that exact number. The Koala default ports are skipped.
    ///
    /// The iOS tests keep a copy, `allocateFreeLoopbackTestPort` in `ios/Tests/LoopbackTestPort.swift`,
    /// because the iOS test target cannot compile a file from this SwiftPM target. Change them together.
    private func allocateFreeLoopbackTestPort() throws -> UInt16 {
        var automaticRangeFirst: Int32 = 49_152
        var size = MemoryLayout<Int32>.size
        if sysctlbyname("net.inet.ip.portrange.first", &automaticRangeFirst, &size, nil, 0) != 0 {
            automaticRangeFirst = 49_152
        }
        let upper = Int(automaticRangeFirst)
        let lower = max(1_025, upper - 20_000)
        let reserved: Set<UInt16> = [ProtocolConstants.defaultServerPort, ProtocolConstants.defaultUSBDevicePort]
        if lower < upper {
            for _ in 0..<64 {
                let port = UInt16(Int.random(in: lower..<upper))
                if !reserved.contains(port), try canBindLoopback(port: port) {
                    return port
                }
            }
        }
        throw NSError(
            domain: "KoalaMacAppSupportTests",
            code: 1,
            userInfo: [NSLocalizedDescriptionKey: "未能在 \(lower)..<\(upper) 中找到空闲的测试回环端口"]
        )
    }

    private func canBindLoopback(port: UInt16) throws -> Bool {
        let sock = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
        guard sock >= 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        defer { close(sock) }
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        let bindResult = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(sock, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        return bindResult == 0
    }

    /// 在执行闭包期间用 POSIX 管道截取标准输出（`STDOUT_FILENO`），执行完毕后恢复原标准输出并返回捕获文本。
    private func captureStandardOutput(_ body: () throws -> Void) throws -> String {
        fflush(stdout)
        var pipeFDs: [Int32] = [0, 0]
        guard pipe(&pipeFDs) == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        let readFD = pipeFDs[0]
        let writeFD = pipeFDs[1]
        let savedStdout = dup(STDOUT_FILENO)
        guard savedStdout >= 0 else {
            close(readFD)
            close(writeFD)
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }

        var writeClosed = false
        var stdoutRestored = false
        defer {
            fflush(stdout)
            if !stdoutRestored {
                _ = dup2(savedStdout, STDOUT_FILENO)
            }
            close(savedStdout)
            if !writeClosed {
                close(writeFD)
            }
            close(readFD)
        }

        guard dup2(writeFD, STDOUT_FILENO) >= 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }

        // 在后台线程并发排空管道，避免大量输出写满内核管道缓冲。
        final class PipeDrainBuffer: @unchecked Sendable {
            var data = Data()
        }
        let buffer = PipeDrainBuffer()
        let drainGroup = DispatchGroup()
        drainGroup.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            var chunk = [UInt8](repeating: 0, count: 4096)
            while true {
                let count = Darwin.read(readFD, &chunk, chunk.count)
                if count > 0 {
                    buffer.data.append(chunk, count: count)
                } else {
                    break
                }
            }
            drainGroup.leave()
        }

        try body()
        fflush(stdout)
        _ = dup2(savedStdout, STDOUT_FILENO)
        stdoutRestored = true
        close(writeFD)
        writeClosed = true

        drainGroup.wait()
        return String(data: buffer.data, encoding: .utf8) ?? ""
    }

    private func makeIsolatedServer(
        options: MacServerOptions,
        processTerminationHandler: @escaping () -> Void = {}
    ) -> MacStreamServer {
        let server = MacStreamServer(
            options: options,
            systemLifecycleMonitor: T38FakeLifecycleMonitor(),
            terminationSignalSource: T38FakeSignalSource(),
            screenCaptureAccessProvider: { true },
            processTerminationHandler: processTerminationHandler
        )
        server.displayStreamRebuildHookForTesting = { _, _, _ in }
        return server
    }

    private static func authenticateFakePhone(
        on server: MacStreamServer,
        secret: Data,
        connectionPath: SessionConnectionPath,
        deviceModel: String,
        protocolVersion: UInt16 = ProtocolConstants.protocolVersion
    ) throws -> T38FakeTransportChannel {
        let channel = T38FakeTransportChannel(remoteDescription: "t38-\(connectionPath.rawValue)")
        server.attachTestChannel(channel, masterSecret: secret, connectionPath: connectionPath)
        channel.onMessage?(
            .hello(
                HelloPayload(
                    protocolVersion: protocolVersion,
                    deviceModel: deviceModel,
                    screenWidthPoints: 440,
                    screenHeightPoints: 956,
                    screenScale: 3,
                    safeAreaInsets: SafeAreaInsetsPayload(top: 0, bottom: 0)
                )
            )
        )
        let challengeMessage = try XCTUnwrap(channel.sentMessages.first)
        guard case .authenticationChallenge(let challenge) = challengeMessage else {
            XCTFail("预期收到 authenticationChallenge")
            return channel
        }
        let clientNonce = try PairingCrypto.generateRandomBytes(count: 32)
        let response = try PairingCrypto.makeClientAuthenticationResponse(
            masterSecret: secret,
            protocolVersion: protocolVersion,
            serverNonce: challenge.serverNonce,
            clientNonce: clientNonce
        )
        channel.onMessage?(response)
        server.flushSessionSetupQueueForTesting()
        return channel
    }

    // MARK: - 1. printsPairingToConsole & pairingURI

    /// Runs on the main actor, as `KoalaAppController.startServerIfEligible` does, so `start()`
    /// sets `pairingURI` before it returns. The test checks only what `start()` prints and
    /// publishes, so it does not wait for the loopback listener to become ready.
    @MainActor
    func testStartWithPrintsPairingToConsoleFalseOmitsPairingStringFromStdoutAndSetsPairingURI() async throws {
        let tempDir = try makeTemporaryDirectory(prefix: "koala-appsupport-print-suppress")
        let dataDir = tempDir.appendingPathComponent("data", isDirectory: true)
        let filesDir = tempDir.appendingPathComponent("files", isDirectory: true)
        let testPort = try allocateFreeLoopbackTestPort()

        let options = MacServerOptions(
            port: testPort,
            allowLAN: false,
            enableUSB: false,
            dataDirectoryPath: dataDir.path,
            relayConfiguration: nil,
            enableAudio: false,
            enableFiles: false,
            filesDirectoryPath: filesDir.path,
            printsPairingToConsole: false
        )
        let server = makeIsolatedServer(options: options)

        let capturedStdout = try captureStandardOutput {
            try server.start()
        }

        let pairingURI = try XCTUnwrap(server.pairingURI, "在主线程调用 start() 时，返回前就应设置 pairingURI")
        XCTAssertTrue(pairingURI.hasPrefix("koala://pair?"))
        let parsedCredentials = try PairingCredentials.parse(pairingString: pairingURI)
        let secretHex = parsedCredentials.secretKey.map { String(format: "%02x", $0) }.joined()

        XCTAssertTrue(
            capturedStdout.contains("Koala Mac 服务端已启动"),
            "其它启动信息仍应照常输出到标准输出"
        )
        XCTAssertFalse(capturedStdout.contains(pairingURI), "printsPairingToConsole=false 时标准输出不得含配对串")
        XCTAssertFalse(capturedStdout.contains("koala://"), "标准输出不得含 koala:// 前缀")
        XCTAssertFalse(capturedStdout.contains(secretHex), "标准输出不得含配对密钥十六进制文本")
        XCTAssertFalse(capturedStdout.contains("配对二维码"), "标准输出不得打印终端二维码标题")

        let stopped = expectation(description: "服务干净关闭")
        server.shutdown {
            stopped.fulfill()
        }
        await fulfillment(of: [stopped], timeout: 3.0)
    }

    // MARK: - 2. onActiveSessionChange & shutdown

    func testOnActiveSessionChangeDeliversSummaryAndNilOnMainThread() async throws {
        let server = makeIsolatedServer(options: MacServerOptions())
        let secret = Data(repeating: 0x42, count: 32)

        let connectedUSB = expectation(description: "USB 会话认证回调")
        let switchedToRelay = expectation(description: "中继会话接管回调")
        let disconnected = expectation(description: "会话断开回调 nil")

        var observedEvents: [MacActiveSessionSummary?] = []
        var allCallbacksOnMainThread = true

        server.onActiveSessionChange = { summary in
            if !Thread.isMainThread {
                allCallbacksOnMainThread = false
            }
            observedEvents.append(summary)
            switch observedEvents.count {
            case 1:
                connectedUSB.fulfill()
            case 2:
                switchedToRelay.fulfill()
            case 3:
                disconnected.fulfill()
            default:
                break
            }
        }

        // 从后台线程驱动认证和断开，验证回调始终派发到主线程。
        final class SessionDriverBox: @unchecked Sendable {
            let server: MacStreamServer
            var activeRelayChannel: T38FakeTransportChannel?
            init(server: MacStreamServer) { self.server = server }
        }
        let box = SessionDriverBox(server: server)
        let authQueue = DispatchQueue(label: KoalaIdentifiers.queueLabel("test.auth"))

        authQueue.async {
            _ = try? Self.authenticateFakePhone(
                on: box.server,
                secret: secret,
                connectionPath: .usb,
                deviceModel: "iPhone 14 Pro"
            )
        }
        await fulfillment(of: [connectedUSB], timeout: 2.0)

        authQueue.async {
            box.activeRelayChannel = try? Self.authenticateFakePhone(
                on: box.server,
                secret: secret,
                connectionPath: .relay,
                deviceModel: "iPhone 16 Pro"
            )
        }
        await fulfillment(of: [switchedToRelay], timeout: 2.0)

        authQueue.async {
            box.activeRelayChannel?.close()
        }
        await fulfillment(of: [disconnected], timeout: 2.0)

        XCTAssertTrue(allCallbacksOnMainThread, "onActiveSessionChange 必须在主线程回调")
        XCTAssertEqual(
            observedEvents,
            [
                MacActiveSessionSummary(connectionPath: .usb, deviceModel: "iPhone 14 Pro"),
                MacActiveSessionSummary(connectionPath: .relay, deviceModel: "iPhone 16 Pro"),
                nil
            ]
        )
        XCTAssertEqual(observedEvents[0]?.connectionPathTitle, "USB")
        XCTAssertEqual(observedEvents[1]?.connectionPathTitle, "中继")
    }

    func testShutdownNotifiesAuthenticatedPhoneAndCompletesWithoutExitingProcess() async throws {
        var terminationCallCount = 0
        let server = makeIsolatedServer(
            options: MacServerOptions(),
            processTerminationHandler: {
                terminationCallCount += 1
            }
        )
        let secret = Data(repeating: 0x5A, count: 32)
        let connected = expectation(description: "认证成功")
        let cleared = expectation(description: "会话清空回调 nil")

        server.onActiveSessionChange = { summary in
            if summary != nil {
                connected.fulfill()
            } else {
                cleared.fulfill()
            }
        }

        let channel = try Self.authenticateFakePhone(
            on: server,
            secret: secret,
            connectionPath: .lan,
            deviceModel: "iPhone 15",
            protocolVersion: 3
        )
        await fulfillment(of: [connected], timeout: 2.0)

        let shutdownDone = expectation(description: "shutdown 完成回调")
        server.shutdown {
            XCTAssertTrue(Thread.isMainThread)
            shutdownDone.fulfill()
        }

        await fulfillment(of: [cleared, shutdownDone], timeout: 3.0)
        XCTAssertEqual(terminationCallCount, 0, "shutdown(completion:) 不得触发 exit 终止回调")
        let endingReasons = channel.sentMessages.compactMap { msg -> SessionEndingReason? in
            guard case .sessionEnding(let payload) = msg else { return nil }
            return payload.reason
        }
        XCTAssertEqual(endingReasons, [.serviceStopping])
    }

    // MARK: - 3. onListenerFailure

    func testOnListenerFailureReportsConflictWhenTwoServersBindSamePort() async throws {
        let tempDir = try makeTemporaryDirectory(prefix: "koala-appsupport-port-conflict")
        let testPort = try allocateFreeLoopbackTestPort()

        let options1 = MacServerOptions(
            port: testPort,
            allowLAN: false,
            enableUSB: false,
            dataDirectoryPath: tempDir.appendingPathComponent("s1").path,
            enableAudio: false,
            enableFiles: false,
            printsPairingToConsole: false
        )
        let options2 = MacServerOptions(
            port: testPort,
            allowLAN: false,
            enableUSB: false,
            dataDirectoryPath: tempDir.appendingPathComponent("s2").path,
            enableAudio: false,
            enableFiles: false,
            printsPairingToConsole: false
        )

        let server1 = makeIsolatedServer(options: options1)
        let server1Ready = expectation(description: "第一个服务监听就绪")
        server1.onListenerReadyForTesting = {
            server1Ready.fulfill()
        }
        try server1.start()
        await fulfillment(of: [server1Ready], timeout: 3.0)

        let server2 = makeIsolatedServer(options: options2)
        let failureReceived = expectation(description: "第二个服务收到监听失败回调")
        var failureMessage: String?
        var callbackWasOnMainThread = false
        server2.onListenerFailure = { message in
            callbackWasOnMainThread = Thread.isMainThread
            failureMessage = message
            failureReceived.fulfill()
        }
        try server2.start()
        await fulfillment(of: [failureReceived], timeout: 3.0)

        XCTAssertTrue(callbackWasOnMainThread, "onListenerFailure 必须在主线程回调")
        let unwrappedMessage = try XCTUnwrap(failureMessage)
        XCTAssertFalse(unwrappedMessage.isEmpty)
        XCTAssertTrue(unwrappedMessage.contains("\(testPort)"), "失败说明应包含冲突端口号：\(unwrappedMessage)")

        let stop1 = expectation(description: "停止第一个服务")
        let stop2 = expectation(description: "停止第二个服务")
        server2.shutdown { stop2.fulfill() }
        server1.shutdown { stop1.fulfill() }
        await fulfillment(of: [stop1, stop2], timeout: 3.0)
    }

    func testFailedListenerServerStopAndCleanupStopsSubsystemsOnMainThreadWithoutExitingAndAllowsRetryOnSamePort() async throws {
        let tempDir = try makeTemporaryDirectory(prefix: "koala-appsupport-cleanup-retry")
        let testPort = try allocateFreeLoopbackTestPort()

        let holderOptions = MacServerOptions(
            port: testPort,
            allowLAN: false,
            enableUSB: false,
            dataDirectoryPath: tempDir.appendingPathComponent("holder").path,
            enableAudio: false,
            enableFiles: false,
            printsPairingToConsole: false
        )
        let portHolderServer = makeIsolatedServer(options: holderOptions)
        let holderReady = expectation(description: "占端口服务监听就绪")
        portHolderServer.onListenerReadyForTesting = {
            holderReady.fulfill()
        }
        try portHolderServer.start()
        await fulfillment(of: [holderReady], timeout: 3.0)

        let failedLifecycleMonitor = T38FakeLifecycleMonitor()
        let failedSignalSource = T38FakeSignalSource()
        var terminationCallCount = 0
        let failedOptions = MacServerOptions(
            port: testPort,
            allowLAN: false,
            enableUSB: false,
            dataDirectoryPath: tempDir.appendingPathComponent("failed").path,
            enableAudio: false,
            enableFiles: false,
            printsPairingToConsole: false
        )
        let failedServer = MacStreamServer(
            options: failedOptions,
            systemLifecycleMonitor: failedLifecycleMonitor,
            terminationSignalSource: failedSignalSource,
            screenCaptureAccessProvider: { true },
            processTerminationHandler: {
                terminationCallCount += 1
            }
        )
        failedServer.displayStreamRebuildHookForTesting = { _, _, _ in }

        let failureReceived = expectation(description: "冲突服务收到监听失败回调")
        failedServer.onListenerFailure = { _ in
            failureReceived.fulfill()
        }
        try failedServer.start()
        XCTAssertEqual(failedLifecycleMonitor.startCallCount, 1)
        XCTAssertEqual(failedSignalSource.startCallCount, 1)
        await fulfillment(of: [failureReceived], timeout: 3.0)

        let cleanupCompleted = expectation(description: "失败服务完成 stopAndCleanup")
        var cleanupCallbackWasOnMainThread = false
        failedServer.stopAndCleanup {
            cleanupCallbackWasOnMainThread = Thread.isMainThread
            cleanupCompleted.fulfill()
        }
        await fulfillment(of: [cleanupCompleted], timeout: 3.0)

        XCTAssertTrue(cleanupCallbackWasOnMainThread, "stopAndCleanup completion 必须在主线程回调")
        XCTAssertEqual(terminationCallCount, 0, "stopAndCleanup(completion:) 不得触发进程退出")
        XCTAssertEqual(failedLifecycleMonitor.stopCallCount, 1, "监听失败清理时必须停止系统生命周期监听器")
        XCTAssertEqual(failedSignalSource.stopCallCount, 1, "监听失败清理时应停止终止信号源")

        // 释放占端口的一方后，在同一端口新建的服务应能正常进入就绪状态。
        let holderStopped = expectation(description: "占端口服务已释放")
        portHolderServer.shutdown {
            holderStopped.fulfill()
        }
        await fulfillment(of: [holderStopped], timeout: 3.0)

        let retryOptions = MacServerOptions(
            port: testPort,
            allowLAN: false,
            enableUSB: false,
            dataDirectoryPath: tempDir.appendingPathComponent("retry").path,
            enableAudio: false,
            enableFiles: false,
            printsPairingToConsole: false
        )
        let retryServer = makeIsolatedServer(options: retryOptions)
        let retryReady = expectation(description: "重试新建的服务进入监听就绪状态")
        retryServer.onListenerReadyForTesting = {
            retryReady.fulfill()
        }
        retryServer.onListenerFailure = { reason in
            XCTFail("端口释放后重试不应再次失败：\(reason)")
        }
        try retryServer.start()
        await fulfillment(of: [retryReady], timeout: 3.0)
        XCTAssertNotNil(retryServer.pairingURI)

        let retryStopped = expectation(description: "停止重试成功的服务")
        retryServer.shutdown {
            retryStopped.fulfill()
        }
        await fulfillment(of: [retryStopped], timeout: 3.0)
    }

    // MARK: - 4. PairingQRCodeImageRenderer

    func testPairingQRCodeImageRendererDecodesBackOriginalFakePairingStringAndPreservesCrispQuietZone() throws {
        // 使用全零假密钥的测试配对串，不使用任何真实密钥。
        let fakeKey = String(repeating: "0", count: 64)
        let fakePairingURI = "koala://pair?host=127.0.0.1&port=49999&key=\(fakeKey)&usb=1&name=FakeTestMac"

        XCTAssertNil(PairingQRCodeImageRenderer.renderCGImage(for: ""))

        let cgImage = try XCTUnwrap(
            PairingQRCodeImageRenderer.renderCGImage(for: fakePairingURI, moduleScale: 8, extraQuietZoneModules: 3)
        )
        let nsImage = try XCTUnwrap(
            PairingQRCodeImageRenderer.renderNSImage(for: fakePairingURI, pointSize: 220)
        )
        XCTAssertEqual(nsImage.size, NSSize(width: 220, height: 220))
        XCTAssertGreaterThan(cgImage.width, 200)
        XCTAssertEqual(cgImage.width, cgImage.height)

        // 用 CIDetector 解回原字符串。
        let detector = try XCTUnwrap(
            CIDetector(
                ofType: CIDetectorTypeQRCode,
                context: nil,
                options: [CIDetectorAccuracy: CIDetectorAccuracyHigh]
            )
        )
        let features = detector.features(in: CIImage(cgImage: cgImage))
        let qrFeatures = features.compactMap { $0 as? CIQRCodeFeature }
        XCTAssertEqual(qrFeatures.count, 1)
        XCTAssertEqual(qrFeatures.first?.messageString, fakePairingURI)

        // 核验四周留白为纯白，且全部像素仅含纯白或纯黑（放大时未发生插值模糊）。
        let width = cgImage.width
        let height = cgImage.height
        var pixelBytes = [UInt8](repeating: 0, count: width * height * 4)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let readContext = try XCTUnwrap(
            CGContext(
                data: &pixelBytes,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: width * 4,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
            )
        )
        readContext.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))

        // 顶部与底部边缘 8 px 静区必须全为纯白 (255, 255, 255)。
        for y in [0, 7, height - 8, height - 1] {
            for x in 0..<width {
                let offset = (y * width + x) * 4
                XCTAssertEqual(pixelBytes[offset], 255)
                XCTAssertEqual(pixelBytes[offset + 1], 255)
                XCTAssertEqual(pixelBytes[offset + 2], 255)
            }
        }

        // 所有像素不应有中间灰阶值（0 或 255），确认整数倍无插值放大。
        var sawIntermediateGray = false
        for idx in stride(from: 0, to: pixelBytes.count, by: 4) {
            let r = pixelBytes[idx]
            if r != 0 && r != 255 {
                sawIntermediateGray = true
                break
            }
        }
        XCTAssertFalse(sawIntermediateGray, "二维码放大时不应产生灰阶插值像素")
    }

    // MARK: - 5. RelayConfigurationFileStore

    func testRelayConfigurationFileStorePermissionsRoundTripTokenRetentionValidationAndRedaction() throws {
        let tempRoot = try makeTemporaryDirectory(prefix: "koala-appsupport-relay-store")
        let configDir = tempRoot.appendingPathComponent("custom-koala-config", isDirectory: true)
        let relayFileURL = configDir.appendingPathComponent("relay.json", isDirectory: false)
        let store = RelayConfigurationFileStore(fileURL: relayFileURL)

        // 初始不存在时为 .notConfigured
        XCTAssertEqual(store.loadState(), .notConfigured)

        // 首次保存：自动创建目录 0700、文件 0600，读回一致
        let saved = try store.save(
            url: "wss://relay.example.com/koala-relay/",
            tokenInput: "fake-unit-test-token-1001"
        )
        XCTAssertEqual(saved.url, "wss://relay.example.com/koala-relay")
        XCTAssertEqual(saved.token, "fake-unit-test-token-1001")

        var dirStat = stat()
        XCTAssertEqual(stat(configDir.path, &dirStat), 0)
        XCTAssertEqual(dirStat.st_mode & 0o777, 0o700, "配置目录权限必须为 0700")

        var fileStat = stat()
        XCTAssertEqual(stat(relayFileURL.path, &fileStat), 0)
        XCTAssertEqual(fileStat.st_mode & 0o777, 0o600, "配置文件权限必须为 0600")

        XCTAssertEqual(store.loadState(), .loaded(saved))

        // 令牌留空（空串、空白、nil）时保留原令牌
        let updatedEmpty = try store.save(url: "wss://relay2.example.com:8443", tokenInput: "   ")
        XCTAssertEqual(updatedEmpty.url, "wss://relay2.example.com:8443")
        XCTAssertEqual(updatedEmpty.token, "fake-unit-test-token-1001")

        let updatedNil = try store.save(url: "ws://127.0.0.1:9900/relay", tokenInput: nil)
        XCTAssertEqual(updatedNil.url, "ws://127.0.0.1:9900/relay")
        XCTAssertEqual(updatedNil.token, "fake-unit-test-token-1001")
        XCTAssertEqual(store.loadState(), .loaded(updatedNil))

        // 无效地址拒绝保存，且原文件保持完好
        let sensitiveToken = "fake-secret-token-never-leak-998877"
        let invalidURLs = [
            "",
            "https://relay.example.com",
            "wss://relay.example.com/koala?room=123",
            "\(sensitiveToken)://relay.example.com",
            "not a url \(sensitiveToken)"
        ]
        for badURL in invalidURLs {
            XCTAssertThrowsError(try store.save(url: badURL, tokenInput: sensitiveToken)) { error in
                let combinedText = "\(error.localizedDescription) | \(error) | \(String(reflecting: error))"
                XCTAssertFalse(
                    combinedText.contains(sensitiveToken),
                    "错误描述不得泄露任何令牌片段：\(combinedText)"
                )
            }
        }
        // 原已保存配置不受失败写入影响
        XCTAssertEqual(store.loadState(), .loaded(updatedNil))

        // 损坏的配置文件包含令牌时，loadState 与 loadExternalConfiguration 的错误信息也不得包含令牌
        let brokenJSONURL = tempRoot.appendingPathComponent("broken-relay.json", isDirectory: false)
        try Data("{\"url\": \"http://bad\", \"token\": \"\(sensitiveToken)\"}".utf8)
            .write(to: brokenJSONURL, options: .atomic)
        XCTAssertThrowsError(try store.loadExternalConfiguration(at: brokenJSONURL)) { error in
            let combinedText = "\(error.localizedDescription) | \(error) | \(String(reflecting: error))"
            XCTAssertFalse(combinedText.contains(sensitiveToken))
        }

        let brokenStore = RelayConfigurationFileStore(fileURL: brokenJSONURL)
        if case .invalid(let invalidReason) = brokenStore.loadState() {
            XCTAssertFalse(invalidReason.contains(sensitiveToken))
        } else {
            XCTFail("损坏配置应返回 .invalid")
        }
    }

    // MARK: - 6. KeepAwakeAssertionController

    func testKeepAwakeAssertionControllerIdempotencyAndProcessAssertionInspection() {
        XCTAssertEqual(
            KeepAwakeAssertionController.defaultAssertionName,
            "Koala: keep this Mac awake on AC power for remote access"
        )
        XCTAssertTrue(
            KeepAwakeAssertionController.defaultAssertionName.unicodeScalars.allSatisfy(\.isASCII),
            "电源断言名称必须为纯 ASCII，避免 pmset -g assertions 显示为空字符串"
        )

        let uniqueTestName = "\(KeepAwakeAssertionController.defaultAssertionName) (unit-test-\(UUID().uuidString))"
        let controller = KeepAwakeAssertionController(assertionName: uniqueTestName)
        defer { controller.setEnabled(false) }

        let currentPID = ProcessInfo.processInfo.processIdentifier
        XCTAssertFalse(controller.isEnabled)
        XCTAssertEqual(
            KeepAwakeAssertionController.matchingAssertionCount(
                forProcessIdentifier: currentPID,
                assertionName: uniqueTestName
            ),
            0
        )

        // 开启
        XCTAssertTrue(controller.setEnabled(true))
        XCTAssertTrue(controller.isEnabled)
        let firstAssertionID = controller.currentAssertionID
        XCTAssertNotEqual(firstAssertionID, IOPMAssertionID(0))
        XCTAssertEqual(
            KeepAwakeAssertionController.matchingAssertionCount(
                forProcessIdentifier: currentPID,
                assertionName: uniqueTestName
            ),
            1,
            "开启后通过 IOPMCopyAssertionsByProcess 应能查到本进程的这条 PreventSystemSleep 断言"
        )

        // 重复开启（幂等）
        XCTAssertTrue(controller.setEnabled(true))
        XCTAssertTrue(controller.isEnabled)
        XCTAssertEqual(controller.currentAssertionID, firstAssertionID)
        XCTAssertEqual(
            KeepAwakeAssertionController.matchingAssertionCount(
                forProcessIdentifier: currentPID,
                assertionName: uniqueTestName
            ),
            1,
            "重复开启不应泄漏多余的电源断言"
        )

        // 关闭
        XCTAssertTrue(controller.setEnabled(false))
        XCTAssertFalse(controller.isEnabled)
        XCTAssertEqual(controller.currentAssertionID, IOPMAssertionID(0))
        XCTAssertEqual(
            KeepAwakeAssertionController.matchingAssertionCount(
                forProcessIdentifier: currentPID,
                assertionName: uniqueTestName
            ),
            0,
            "关闭后通过 IOPMCopyAssertionsByProcess 应查不到该断言"
        )

        // 重复关闭（幂等）
        XCTAssertTrue(controller.setEnabled(false))
        XCTAssertFalse(controller.isEnabled)
        XCTAssertEqual(
            KeepAwakeAssertionController.matchingAssertionCount(
                forProcessIdentifier: currentPID,
                assertionName: uniqueTestName
            ),
            0
        )
    }

    // MARK: - 7. 菜单栏 SF Symbol

    func testMenuBarSFSymbolsAreAvailableAsTemplateImages() {
        let expectedSymbols: [KoalaMenuBarIconState: String] = [
            .waitingForPhone: "iphone.gen3",
            .connected: "iphone.gen3.radiowaves.left.and.right",
            .attentionRequired: "exclamationmark.triangle"
        ]
        for state in KoalaMenuBarIconState.allCases {
            XCTAssertEqual(state.symbolName, expectedSymbols[state])
            let rawSymbol = NSImage(systemSymbolName: state.symbolName, accessibilityDescription: "Koala")
            XCTAssertNotNil(rawSymbol, "本机应能取到菜单栏 SF Symbol：\(state.symbolName)")
            let templateImage = state.makeTemplateImage()
            XCTAssertNotNil(templateImage)
            XCTAssertTrue(templateImage?.isTemplate == true)
        }
    }

    // MARK: - 8. 登录项路径资格、启动参数域覆盖项与日志轮转

    func testLoginItemEligibilityLaunchOverridesAndLogRotation() throws {
        let fakeHome = URL(fileURLWithPath: "/Users/testuser", isDirectory: true)
        let temporaryBuildDir = try makeTemporaryDirectory(prefix: "koala-appsupport-login-item")
        let temporaryKoalaApp = temporaryBuildDir
            .appendingPathComponent("app", isDirectory: true)
            .appendingPathComponent("Koala.app", isDirectory: true)
        try FileManager.default.createDirectory(at: temporaryKoalaApp, withIntermediateDirectories: true)
        XCTAssertTrue(
            KoalaLoginItemEligibility.isEligibleApplicationBundleURL(
                URL(fileURLWithPath: "/Applications/Koala.app"),
                homeDirectoryURL: fakeHome
            )
        )
        XCTAssertTrue(
            KoalaLoginItemEligibility.isEligibleApplicationBundleURL(
                URL(fileURLWithPath: "/Users/testuser/Applications/Koala.app"),
                homeDirectoryURL: fakeHome
            )
        )
        XCTAssertFalse(
            KoalaLoginItemEligibility.isEligibleApplicationBundleURL(
                temporaryKoalaApp,
                homeDirectoryURL: fakeHome
            )
        )
        XCTAssertFalse(
            KoalaLoginItemEligibility.isEligibleApplicationBundleURL(
                URL(fileURLWithPath: "/Users/testuser/Downloads/Koala.app"),
                homeDirectoryURL: fakeHome
            )
        )

        let overrides = KoalaLaunchOverrides.fromArgumentDomain([
            "KoalaPort": "47911",
            "KoalaDataDir": "/tmp/koala-data",
            "KoalaFilesDir": "/tmp/koala-files",
            "KoalaUSB": "NO",
            "KoalaRelay": "NO",
            "KoalaStartWithoutPermissions": "YES",
            "KoalaLogPath": "/tmp/koala.log"
        ])
        XCTAssertEqual(overrides.port, 47911)
        XCTAssertEqual(overrides.dataDirectoryPath, "/tmp/koala-data")
        XCTAssertEqual(overrides.filesDirectoryPath, "/tmp/koala-files")
        XCTAssertEqual(overrides.enableUSB, false)
        XCTAssertEqual(overrides.enableRelay, false)
        XCTAssertTrue(overrides.startWithoutPermissions)
        XCTAssertEqual(overrides.logPath, "/tmp/koala.log")

        let logDir = try makeTemporaryDirectory(prefix: "koala-appsupport-log-rotate")
        let logURL = logDir.appendingPathComponent("koala.log", isDirectory: false)
        try Data(repeating: 0x61, count: 1024).write(to: logURL)
        XCTAssertFalse(try KoalaLogRedirector.rotateLogFileIfNeeded(at: logURL, maximumBytes: 2048))
        XCTAssertTrue(FileManager.default.fileExists(atPath: logURL.path))

        try Data(repeating: 0x62, count: 3000).write(to: logURL)
        XCTAssertTrue(try KoalaLogRedirector.rotateLogFileIfNeeded(at: logURL, maximumBytes: 2048))
        XCTAssertFalse(FileManager.default.fileExists(atPath: logURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: logURL.path + ".1"))
    }

    // MARK: - 9. 辅助功能授权对象定位与后台权限轮询周期

    func testAccessibilityApplicationLocatorResolvesKoalaFromCurrentProcessBundleExecutable() throws {
        let currentPID = getpid()
        var queriedPIDs: [pid_t] = []

        // 不显式传 startingProcessIdentifier，直接验证默认从当前进程 getpid() 开始查找，
        // 当自身位于 .../Koala.app/Contents/MacOS/Koala（父进程为 launchd = 1）时直接返回 Koala。
        let resolvedFromDefaultStart = AccessibilityApplicationLocator.applicationName(
            parentProcessIdentifierProvider: { pid in
                pid == currentPID ? 1 : nil
            },
            executablePathProvider: { pid in
                queriedPIDs.append(pid)
                if pid == currentPID {
                    return "/Applications/Koala.app/Contents/MacOS/Koala"
                }
                return "/sbin/launchd"
            }
        )
        XCTAssertEqual(resolvedFromDefaultStart, "Koala")
        XCTAssertEqual(queriedPIDs, [currentPID], "当前进程本身在 Koala.app 内时应直接命中，不再向上查 launchd")

        // 位于任意构建输出目录的 Koala.app 同样返回 Koala。
        let stagingDir = try makeTemporaryDirectory(prefix: "koala-appsupport-staging")
        let stagingExecutablePath = stagingDir
            .appendingPathComponent("app2", isDirectory: true)
            .appendingPathComponent("Koala.app", isDirectory: true)
            .appendingPathComponent("Contents", isDirectory: true)
            .appendingPathComponent("MacOS", isDirectory: true)
            .appendingPathComponent("Koala", isDirectory: false)
            .path
        let resolvedFromStagingPath = AccessibilityApplicationLocator.applicationName(
            startingProcessIdentifier: 512,
            parentProcessIdentifierProvider: { _ in 1 },
            executablePathProvider: { pid in
                pid == 512 ? stagingExecutablePath : "/sbin/launchd"
            }
        )
        XCTAssertEqual(resolvedFromStagingPath, "Koala")

        // 命令行可执行文件不在 .app 内时，继续向父进程查找宿主应用，保持命令行版行为不变。
        let resolvedFromCLI = AccessibilityApplicationLocator.applicationName(
            startingProcessIdentifier: 600,
            parentProcessIdentifierProvider: { pid in
                pid == 600 ? 601 : nil
            },
            executablePathProvider: { pid in
                if pid == 600 {
                    return "/usr/local/bin/koala-mac"
                }
                if pid == 601 {
                    return "/System/Applications/Utilities/Terminal.app/Contents/MacOS/Terminal"
                }
                return nil
            }
        )
        XCTAssertEqual(resolvedFromCLI, "Terminal")
    }

    func testScreenCaptureSettingsClickRequestsAccessEveryTimeSoARemovedEntryComesBack() {
        func actions(hasRequestedBefore: Bool) -> [String] {
            var performed: [String] = []
            KoalaScreenCaptureSettingsAction.perform(
                hasRequestedBefore: hasRequestedBefore,
                requestAccess: { performed.append("request") },
                openPrivacyPane: { performed.append("open") }
            )
            return performed
        }

        // 第一次点击：只申请，由系统的申请框带用户去设置
        XCTAssertEqual(actions(hasRequestedBefore: false), ["request"])
        // 以前申请过、记录可能已被用户用减号删掉：先申请，让 Koala 回到列表里，再打开设置页
        XCTAssertEqual(actions(hasRequestedBefore: true), ["request", "open"])
    }

    func testPermissionPollSchedulePollsInBackgroundWhenPermissionsMissingAndStopsAfterServerStarts() {
        // 窗口未打开、权限未齐且非 -KoalaStartWithoutPermissions：后台每 2 秒静默轮询
        XCTAssertEqual(
            KoalaPermissionPollSchedule.interval(
                isTerminating: false,
                isOnboardingWindowVisible: false,
                hasAllPermissions: false,
                isServerRunning: false,
                hasServerFailure: false,
                startWithoutPermissions: false
            ),
            2.0
        )

        // 窗口打开期间：始终保留每秒 1 次
        XCTAssertEqual(
            KoalaPermissionPollSchedule.interval(
                isTerminating: false,
                isOnboardingWindowVisible: true,
                hasAllPermissions: false,
                isServerRunning: false,
                hasServerFailure: false,
                startWithoutPermissions: false
            ),
            1.0
        )
        XCTAssertEqual(
            KoalaPermissionPollSchedule.interval(
                isTerminating: false,
                isOnboardingWindowVisible: true,
                hasAllPermissions: true,
                isServerRunning: true,
                hasServerFailure: false,
                startWithoutPermissions: false
            ),
            1.0
        )

        // 窗口已关闭、两项权限刚集齐但服务尚未启动（也未失败）：保持 2 秒轮询直到启动完成
        XCTAssertEqual(
            KoalaPermissionPollSchedule.interval(
                isTerminating: false,
                isOnboardingWindowVisible: false,
                hasAllPermissions: true,
                isServerRunning: false,
                hasServerFailure: false,
                startWithoutPermissions: false
            ),
            2.0
        )

        // 窗口已关闭、两项权限集齐且服务已启动：停止轮询
        XCTAssertNil(
            KoalaPermissionPollSchedule.interval(
                isTerminating: false,
                isOnboardingWindowVisible: false,
                hasAllPermissions: true,
                isServerRunning: true,
                hasServerFailure: false,
                startWithoutPermissions: false
            )
        )

        // -KoalaStartWithoutPermissions YES 且窗口关闭：不在后台轮询权限
        XCTAssertNil(
            KoalaPermissionPollSchedule.interval(
                isTerminating: false,
                isOnboardingWindowVisible: false,
                hasAllPermissions: false,
                isServerRunning: true,
                hasServerFailure: false,
                startWithoutPermissions: true
            )
        )

        // 退出过程中：无论窗口是否可见均停止轮询
        XCTAssertNil(
            KoalaPermissionPollSchedule.interval(
                isTerminating: true,
                isOnboardingWindowVisible: true,
                hasAllPermissions: false,
                isServerRunning: false,
                hasServerFailure: false,
                startWithoutPermissions: false
            )
        )
    }

    /// 服务停止后要恢复系统对 SIGINT、SIGTERM 的默认处理，否则菜单栏 App 里服务启动失败并清理后，`kill` 结束不了进程。
    func testTerminationSignalSourceRestoresDefaultDispositionWhenLastInstanceStops() {
        func handlerBits(_ signalNumber: Int32) -> Int {
            var action = sigaction()
            sigaction(signalNumber, nil, &action)
            return unsafeBitCast(action.__sigaction_u.__sa_handler, to: Int.self)
        }
        var savedInterrupt = sigaction()
        var savedTerminate = sigaction()
        sigaction(SIGINT, nil, &savedInterrupt)
        sigaction(SIGTERM, nil, &savedTerminate)
        defer {
            sigaction(SIGINT, &savedInterrupt, nil)
            sigaction(SIGTERM, &savedTerminate, nil)
        }
        let ignoreBits = unsafeBitCast(SIG_IGN, to: Int.self)
        let defaultBits = unsafeBitCast(SIG_DFL, to: Int.self)
        XCTAssertNotEqual(ignoreBits, defaultBits)
        XCTAssertEqual(DispatchMacTerminationSignalSource.activeInstanceCountForTesting, 0)

        let first = DispatchMacTerminationSignalSource()
        let second = DispatchMacTerminationSignalSource()
        first.start()
        second.start()
        XCTAssertEqual(handlerBits(SIGTERM), ignoreBits)
        XCTAssertEqual(handlerBits(SIGINT), ignoreBits)

        first.stop()
        // 还有实例在接管信号，不能提前恢复默认处理。
        XCTAssertEqual(handlerBits(SIGTERM), ignoreBits)
        XCTAssertEqual(handlerBits(SIGINT), ignoreBits)
        // 重复停止不能让计数变成负数。
        first.stop()
        XCTAssertEqual(DispatchMacTerminationSignalSource.activeInstanceCountForTesting, 1)

        second.stop()
        XCTAssertEqual(handlerBits(SIGTERM), defaultBits)
        XCTAssertEqual(handlerBits(SIGINT), defaultBits)
        XCTAssertEqual(DispatchMacTerminationSignalSource.activeInstanceCountForTesting, 0)

        // 从未启动的实例停止时不改动信号处理。
        signal(SIGTERM, SIG_IGN)
        DispatchMacTerminationSignalSource().stop()
        XCTAssertEqual(handlerBits(SIGTERM), ignoreBits)
    }
}
