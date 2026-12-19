import XCTest
import KoalaShared
@testable import KoalaMacKit

private final class FakeMacAudioCaptureSource: MacAudioCaptureSource {
    var onAudioSamples: ((MacAudioPCMSample) -> Void)?
    var onFailure: ((Error) -> Void)?
    var startError: Error?
    private(set) var startCount = 0
    private(set) var stopCount = 0

    func start(completion: @escaping (Error?) -> Void) {
        startCount += 1
        completion(startError)
    }

    func stop() {
        stopCount += 1
    }

    func emit(samples: [Float], frameCount: Int = 1024) {
        onAudioSamples?(
            MacAudioPCMSample(
                interleavedFloatSamples: samples,
                frameCount: frameCount,
                captureTimestampNanoseconds: DispatchTime.now().uptimeNanoseconds
            )
        )
    }
}

private final class FakeMacAudioLifecycleMonitor: MacSystemLifecycleMonitoring {
    var onWillSleep: (() -> Void)?
    var onWillPowerOff: (() -> Void)?
    var onDidWake: (() -> Void)?
    func start() {}
    func stop() {}
}

private final class FakeMacAudioTerminationSignals: MacTerminationSignalSource {
    var onSignal: ((MacTerminationSignal) -> Void)?
    func start() {}
    func stop() {}
}

private final class FakeMacAudioChannel: MessageTransportChannel {
    let remoteDescription = "fake-audio-channel"
    var onMessage: ((ProtocolMessage) -> Void)?
    var onDisconnect: ((Error?) -> Void)?
    private(set) var sentMessages: [ProtocolMessage] = []

    func start() {}
    func send(_ message: ProtocolMessage, completion: ((Error?) -> Void)?) {
        sentMessages.append(message)
        completion?(nil)
    }
    func close() {}
}

final class MacAudioSessionControllerTests: XCTestCase {
    func testOnlyRequestedSessionsReceiveAudioAndLastDisableStopsCapture() {
        let source = FakeMacAudioCaptureSource()
        let controller = MacAudioSessionController(captureSourceFactory: { source })
        defer { controller.stopAll() }
        let first = UUID(), second = UUID()
        var configurations: [([UUID], AudioConfigurationPayload)] = []
        controller.onConfiguration = { configurations.append(($0, $1)) }

        controller.setAudioRequested(true, for: first)
        controller.flushForTesting()
        XCTAssertEqual(source.startCount, 1)
        XCTAssertEqual(configurations.last?.0, [first])
        XCTAssertEqual(configurations.last?.1.isAvailable, true)

        controller.setAudioRequested(true, for: second)
        controller.flushForTesting()
        XCTAssertEqual(source.startCount, 1)
        XCTAssertEqual(configurations.last?.0, [second])

        controller.setAudioRequested(false, for: first)
        controller.flushForTesting()
        XCTAssertEqual(source.stopCount, 0)
        controller.removeSession(second)
        controller.flushForTesting()
        XCTAssertEqual(source.stopCount, 1, "最后一个请求会话结束后必须停止独立声音流")
    }

    func testInitialSilenceIsSuppressedAndHangoverDoesNotRestartSoundLog() throws {
        let source = FakeMacAudioCaptureSource()
        let framesPerPacket = Int(try AACAudioEncoder().configuration.framesPerPacket)
        let controller = MacAudioSessionController(captureSourceFactory: { source })
        defer { controller.stopAll() }
        let session = UUID()
        var frames: [AudioFramePayload] = []
        var logs: [String] = []
        controller.onAudioFrame = { _, frame in frames.append(frame) }
        controller.onLog = { logs.append($0) }
        controller.setAudioRequested(true, for: session)
        controller.flushForTesting()

        source.emit(
            samples: [Float](repeating: 0, count: framesPerPacket * 2),
            frameCount: framesPerPacket
        )
        controller.flushForTesting()
        XCTAssertTrue(frames.isEmpty)

        source.emit(samples: sineSamples(frameCount: framesPerPacket), frameCount: framesPerPacket)
        controller.flushForTesting()
        XCTAssertEqual(frames.map(\.sequenceNumber), [2])
        source.emit(
            samples: [Float](repeating: 0, count: framesPerPacket * 2),
            frameCount: framesPerPacket
        )
        source.emit(samples: sineSamples(frameCount: framesPerPacket), frameCount: framesPerPacket)
        controller.flushForTesting()
        XCTAssertEqual(frames.map(\.sequenceNumber), [2, 3, 4])
        XCTAssertEqual(logs.filter { $0.contains("声音开始") }, [
            "[Audio] 声音开始 seq=2"
        ])
    }

    func testHangoverSendsThreeHundredMillisecondsOfSilenceAndPreservesSequenceNumbers() throws {
        let source = FakeMacAudioCaptureSource()
        let framesPerPacket = Int(try AACAudioEncoder().configuration.framesPerPacket)
        let controller = MacAudioSessionController(captureSourceFactory: { source })
        defer { controller.stopAll() }
        let session = UUID()
        var frames: [AudioFramePayload] = []
        var logs: [String] = []
        controller.onAudioFrame = { _, frame in frames.append(frame) }
        controller.onLog = { logs.append($0) }
        controller.setAudioRequested(true, for: session)
        controller.flushForTesting()

        source.emit(samples: sineSamples(frameCount: framesPerPacket), frameCount: framesPerPacket)
        controller.flushForTesting()
        let packetDuration = try XCTUnwrap(frames.first?.durationNanoseconds)
        for _ in 0..<40 {
            source.emit(
                samples: [Float](repeating: 0, count: framesPerPacket * 2),
                frameCount: framesPerPacket
            )
        }
        controller.flushForTesting()

        let expectedSilentPacketCount = Int(300_000_000 / packetDuration)
        XCTAssertEqual(frames.count, 1 + expectedSilentPacketCount, "有声包后应继续发送约 300 ms 静音包")
        XCTAssertEqual(
            frames.map(\.sequenceNumber),
            Array(1...UInt64(1 + expectedSilentPacketCount)),
            "发送中的有声包和 hangover 静音包序号必须连续"
        )

        source.emit(samples: sineSamples(frameCount: framesPerPacket), frameCount: framesPerPacket)
        controller.flushForTesting()
        XCTAssertEqual(frames.last?.sequenceNumber, 42, "未发送的 12 个静音包也必须占用序号")
        XCTAssertEqual(logs.filter { $0.contains("声音开始") }, [
            "[Audio] 声音开始 seq=1",
            "[Audio] 声音开始 seq=42"
        ])
    }

    func testAudibleTailDuringHangoverDoesNotLogRepeatedSoundStart() throws {
        let source = FakeMacAudioCaptureSource()
        let framesPerPacket = Int(try AACAudioEncoder().configuration.framesPerPacket)
        let controller = MacAudioSessionController(captureSourceFactory: { source })
        defer { controller.stopAll() }
        let session = UUID()
        var frames: [AudioFramePayload] = []
        var logs: [String] = []
        controller.onAudioFrame = { _, frame in frames.append(frame) }
        controller.onLog = { logs.append($0) }
        controller.setAudioRequested(true, for: session)
        controller.flushForTesting()

        for _ in 0..<3 {
            source.emit(samples: sineSamples(frameCount: framesPerPacket), frameCount: framesPerPacket)
            source.emit(
                samples: [Float](repeating: 0, count: framesPerPacket * 2),
                frameCount: framesPerPacket
            )
        }
        controller.flushForTesting()
        XCTAssertEqual(frames.map(\.sequenceNumber), [1, 2, 3, 4, 5, 6])
        XCTAssertEqual(logs.filter { $0.contains("声音开始") }, [
            "[Audio] 声音开始 seq=1"
        ], "阈值附近的渐弱尾巴仍属于同一段发送，不能重复记录声音开始")
    }

    func testCaptureFailureReturnsUnavailableAndDoesNotRetryWithinSession() {
        let source = FakeMacAudioCaptureSource()
        source.startError = NSError(domain: "T31", code: 1, userInfo: [
            NSLocalizedDescriptionKey: "缺少屏幕录制权限"
        ])
        let controller = MacAudioSessionController(captureSourceFactory: { source })
        defer { controller.stopAll() }
        let session = UUID()
        var configurations: [AudioConfigurationPayload] = []
        var logs: [String] = []
        controller.onConfiguration = { _, configuration in configurations.append(configuration) }
        controller.onLog = { logs.append($0) }

        controller.setAudioRequested(true, for: session)
        controller.flushForTesting()
        XCTAssertEqual(source.startCount, 1)
        XCTAssertEqual(configurations.last?.unavailableReason, "缺少屏幕录制权限")
        XCTAssertEqual(logs.filter { $0.contains("采集失败") }.count, 1)

        controller.setAudioRequested(false, for: session)
        controller.setAudioRequested(true, for: session)
        controller.flushForTesting()
        XCTAssertEqual(source.startCount, 1, "同一会话重新打开开关不能再次触发采集或授权")
        XCTAssertEqual(configurations.filter { !$0.isAvailable }.count, 2)
        XCTAssertEqual(logs.filter { $0.contains("采集失败") }.count, 1)
    }

    func testNoAudioOptionNeverCreatesCaptureSource() {
        var factoryCount = 0
        let controller = MacAudioSessionController(
            isAudioEnabled: false,
            captureSourceFactory: {
                factoryCount += 1
                return FakeMacAudioCaptureSource()
            }
        )
        defer { controller.stopAll() }
        let session = UUID()
        var configuration: AudioConfigurationPayload?
        controller.onConfiguration = { _, value in configuration = value }
        controller.setAudioRequested(true, for: session)
        controller.flushForTesting()
        XCTAssertEqual(factoryCount, 0)
        XCTAssertEqual(configuration?.unavailableReason, "Mac 已通过 --no-audio 关闭声音")
    }

    func testServeNoAudioOptionDisablesFeatureWithoutStartingServe() throws {
        let result = try MacServerOptions.parseServeArguments(["--no-audio"])
        guard case .options(let options) = result else {
            return XCTFail("--no-audio 应解析为 serve 选项")
        }
        XCTAssertFalse(options.enableAudio)
        XCTAssertTrue(MacServerOptions().enableAudio)
    }

    func testMacServerNeverStartsOrSendsAudioForProtocolV4Phone() async throws {
        for version: UInt16 in [4, 5] {
            let source = FakeMacAudioCaptureSource()
            let audioController = MacAudioSessionController(captureSourceFactory: { source })
            let server = MacStreamServer(
                options: MacServerOptions(enableTestWindow: true),
                systemLifecycleMonitor: FakeMacAudioLifecycleMonitor(),
                terminationSignalSource: FakeMacAudioTerminationSignals(),
                screenCaptureAccessProvider: { true },
                processTerminationHandler: {},
                audioSessionController: audioController
            )
            server.displayStreamRebuildHookForTesting = { _, _, _ in }
            let channel = FakeMacAudioChannel()
            let secret = Data(repeating: 0x31, count: 32)
            authenticate(channel: channel, server: server, secret: secret, version: version)

            channel.onMessage?(.audioStreamRequest(AudioStreamRequestPayload(isEnabled: true)))
            audioController.flushForTesting()
            let audioMessages = channel.sentMessages.filter {
                $0.messageType == .audioConfiguration || $0.messageType == .audioFrame
            }
            if version < ProtocolConstants.audioMinimumProtocolVersion {
                XCTAssertEqual(source.startCount, 0)
                XCTAssertTrue(audioMessages.isEmpty, "旧手机绝不能收到音频消息")
                await stopAndWait(server)
                continue
            }

            XCTAssertEqual(source.startCount, 1)
            guard case .audioConfiguration(let configuration)? = audioMessages.first else {
                await stopAndWait(server)
                return XCTFail("协议 5 应收到音频配置")
            }
            let frameCount = Int(configuration.framesPerPacket)
            source.emit(samples: sineSamples(frameCount: frameCount), frameCount: frameCount)
            audioController.flushForTesting()
            XCTAssertTrue(channel.sentMessages.contains { $0.messageType == .audioFrame })
            channel.onMessage?(.audioStreamRequest(AudioStreamRequestPayload(isEnabled: false)))
            audioController.flushForTesting()
            XCTAssertEqual(source.stopCount, 1)
            await stopAndWait(server)
        }
    }

    private func stopAndWait(_ server: MacStreamServer) async {
        await withCheckedContinuation { continuation in
            server.stopAndCleanup {
                continuation.resume()
            }
        }
    }

    private func authenticate(
        channel: FakeMacAudioChannel,
        server: MacStreamServer,
        secret: Data,
        version: UInt16
    ) {
        server.attachTestChannel(channel, masterSecret: secret)
        channel.onMessage?(.hello(HelloPayload(
            protocolVersion: version,
            deviceModel: "iPhone-Audio-Test",
            screenWidthPoints: 440,
            screenHeightPoints: 956,
            screenScale: 3,
            safeAreaInsets: SafeAreaInsetsPayload(top: 0, bottom: 0)
        )))
        guard case .authenticationChallenge(let challenge)? = channel.sentMessages.first(where: {
            $0.messageType == .authenticationChallenge
        }) else {
            XCTFail("预期认证挑战")
            return
        }
        do {
            let nonce = try PairingCrypto.generateRandomBytes(count: 32)
            let response = try PairingCrypto.makeClientAuthenticationResponse(
                masterSecret: secret,
                protocolVersion: version,
                serverNonce: challenge.serverNonce,
                clientNonce: nonce
            )
            channel.onMessage?(response)
        } catch {
            XCTFail("生成认证响应失败：\(error)")
        }
    }

    private func sineSamples(frameCount: Int) -> [Float] {
        (0..<frameCount).flatMap { index -> [Float] in
            let sample = Float(sin(Double(index) * 2 * Double.pi * 1000 / 48_000))
            return [sample, sample]
        }
    }
}
