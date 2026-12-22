import Foundation

public enum ProtocolConstants {
    public static let minimumSupportedProtocolVersion: UInt16 = 1
    public static let protocolVersion: UInt16 = 11
    /// From protocol 11 the phone appends its installation identifier to its authentication response, and the
    /// Mac sends `sessionTakenOver` to a phone whose session another device took over. The identifier lets the
    /// Mac tell another phone from the same phone connecting again or over another path.
    public static let sessionTakeoverMinimumProtocolVersion: UInt16 = 11
    /// The length of the installation identifier in the authentication response (a random UUID's bytes).
    public static let installationIdentifierByteCount: Int = 16
    /// 协议 9 起，Mac 在八种结果消息末尾附带原因代码（`ProtocolReason`），手机按代码显示本机语言的文字。
    public static let reasonCodeMinimumProtocolVersion: UInt16 = 9
    /// 协议 8 起，服务端在认证挑战末尾附带 8 字节 keyHint，供手机在 USB 上识别是哪台 Mac。
    public static let keyHintMinimumProtocolVersion: UInt16 = 8
    public static let keyHintByteCount: Int = 8
    public static let sessionEndingMinimumProtocolVersion: UInt16 = 3
    public static let atomicClipboardPasteMinimumProtocolVersion: UInt16 = 4
    public static let audioMinimumProtocolVersion: UInt16 = 5
    public static let maximumClipboardTextByteCount: Int = 2 * 1024 * 1024
    public static let maximumAudioConfigurationByteCount: Int = 4096
    public static let maximumAudioFrameByteCount: Int = 256 * 1024
    public static let frameMagic: UInt16 = 0x5053 // "PS"
    public static let frameHeaderByteCount: Int = 8
    public static let maximumPayloadByteCount: UInt32 = 16 * 1024 * 1024
    public static let defaultServerPort: UInt16 = 47800
    public static let defaultUSBDevicePort: UInt16 = 47801
    public static let bonjourServiceType: String = "_koala._tcp"
    public static let bonjourServiceDomain: String = "local."
}

public enum ProtocolMessageType: UInt8, Sendable {
    case hello = 0x01
    case authenticationChallenge = 0x02
    case authenticationResponse = 0x03
    case authenticationResult = 0x04
    case displayConfiguration = 0x05
    case updateViewport = 0x06
    case updateQualityPreset = 0x07

    case videoParameterSets = 0x10
    case videoFrame = 0x11
    case requestKeyframe = 0x12
    case receiverStatistics = 0x13

    case inputEvent = 0x20
    case cursorShape = 0x21
    case cursorPosition = 0x22

    case windowListRequest = 0x30
    case windowListResponse = 0x31
    case moveWindowRequest = 0x32
    case moveWindowResponse = 0x33
    case applicationListRequest = 0x34
    case applicationListResponse = 0x35
    case activateApplicationRequest = 0x36
    case activateApplicationResponse = 0x37

    case ping = 0x40
    case pong = 0x41

    case clipboardText = 0x50
    case clipboardPasteRequest = 0x51
    case clipboardPasteResult = 0x52

    case macStatus = 0x60
    case unlockMacRequest = 0x61
    case unlockMacResponse = 0x62
    case sessionEnding = 0x63
    case sessionTakenOver = 0x64

    case relayConfiguration = 0x70

    case audioStreamRequest = 0x80
    case audioConfiguration = 0x81
    case audioFrame = 0x82

    case fileTransferListRequest = 0x90
    case fileTransferListResult = 0x91
    case fileTransferDownloadRequest = 0x92
    case fileTransferStart = 0x93
    case fileTransferData = 0x94
    case fileTransferAcknowledgment = 0x95
    case fileTransferEnd = 0x96
    case fileTransferResult = 0x97
    case fileTransferCancel = 0x98

    case displaySourceListRequest = 0xA0
    case displaySourceListResult = 0xA1
    case displaySourceSelectionRequest = 0xA2
    case displaySourceSelectionResult = 0xA3
    case displaySourceReady = 0xA4
    case authenticationResponseWithInitialDisplaySource = 0xA5

    case systemAuthorizationPrompt = 0xB0

    /// The lowest protocol version whose peers can decode this message type, or nil for a type every
    /// version knows. A peer that receives a type code it does not know cannot decode the frame and closes
    /// the connection, so the Mac never sends a type to a peer below this version
    /// (`PeerVersionGatedChannel` in `Sources/KoalaMacKit`).
    public var minimumPeerProtocolVersion: UInt16? {
        switch self {
        case .relayConfiguration:
            // No named constant: the Mac checks `hello.protocolVersion >= 2` where it sends it.
            return 2
        case .sessionEnding:
            return ProtocolConstants.sessionEndingMinimumProtocolVersion
        case .sessionTakenOver:
            return ProtocolConstants.sessionTakeoverMinimumProtocolVersion
        case .clipboardPasteRequest, .clipboardPasteResult:
            return ProtocolConstants.atomicClipboardPasteMinimumProtocolVersion
        case .audioStreamRequest, .audioConfiguration, .audioFrame:
            return ProtocolConstants.audioMinimumProtocolVersion
        case .fileTransferListRequest, .fileTransferListResult, .fileTransferDownloadRequest,
             .fileTransferStart, .fileTransferData, .fileTransferAcknowledgment, .fileTransferEnd,
             .fileTransferResult, .fileTransferCancel:
            return ProtocolConstants.fileTransferMinimumProtocolVersion
        case .displaySourceListRequest, .displaySourceListResult, .displaySourceSelectionRequest,
             .displaySourceSelectionResult, .displaySourceReady, .authenticationResponseWithInitialDisplaySource:
            return ProtocolConstants.displaySourceMinimumProtocolVersion
        case .systemAuthorizationPrompt:
            return ProtocolConstants.systemAuthorizationPromptMinimumProtocolVersion
        case .hello, .authenticationChallenge, .authenticationResponse, .authenticationResult,
             .displayConfiguration, .updateViewport, .updateQualityPreset,
             .videoParameterSets, .videoFrame, .requestKeyframe, .receiverStatistics,
             .inputEvent, .cursorShape, .cursorPosition,
             .windowListRequest, .windowListResponse, .moveWindowRequest, .moveWindowResponse,
             .applicationListRequest, .applicationListResponse,
             .activateApplicationRequest, .activateApplicationResponse,
             .ping, .pong, .clipboardText, .macStatus, .unlockMacRequest, .unlockMacResponse:
            return nil
        }
    }

    /// Whether a peer that announced `peerProtocolVersion` in its `hello` can decode this type. Before a
    /// `hello` the version is unknown, and only types every version knows are allowed.
    public func isDecodable(byPeerProtocolVersion peerProtocolVersion: UInt16?) -> Bool {
        guard let minimum = minimumPeerProtocolVersion else { return true }
        guard let peerProtocolVersion else { return false }
        return peerProtocolVersion >= minimum
    }

    public var isDisplaySourceProtocolMessage: Bool {
        switch self {
        case .displaySourceListRequest,
             .displaySourceListResult,
             .displaySourceSelectionRequest,
             .displaySourceSelectionResult,
             .displaySourceReady,
             .authenticationResponseWithInitialDisplaySource:
            return true
        default:
            return false
        }
    }
}

public enum AudioCodecKind: UInt8, Equatable, Sendable, Codable {
    case aacELD = 1
    case aacLC = 2
}

public struct AudioStreamRequestPayload: Equatable, Sendable {
    public var isEnabled: Bool

    public init(isEnabled: Bool) {
        self.isEnabled = isEnabled
    }

    func encode(into encoder: inout BinaryEncoder) {
        encoder.writeBool(isEnabled)
    }

    static func decode(from decoder: inout BinaryDecoder) throws -> AudioStreamRequestPayload {
        AudioStreamRequestPayload(isEnabled: try decoder.readBool())
    }
}

public struct AudioConfigurationPayload: Equatable, Sendable {
    public var codec: AudioCodecKind?
    public var sampleRate: Double
    public var channelCount: UInt16
    public var framesPerPacket: UInt32
    public var configurationData: Data
    public var unavailableReason: String?

    public init(
        codec: AudioCodecKind,
        sampleRate: Double,
        channelCount: UInt16,
        framesPerPacket: UInt32,
        configurationData: Data
    ) {
        self.codec = codec
        self.sampleRate = sampleRate
        self.channelCount = channelCount
        self.framesPerPacket = framesPerPacket
        self.configurationData = configurationData
        self.unavailableReason = nil
    }

    public init(unavailableReason: String) {
        self.codec = nil
        self.sampleRate = 0
        self.channelCount = 0
        self.framesPerPacket = 0
        self.configurationData = Data()
        self.unavailableReason = unavailableReason
    }

    public var isAvailable: Bool { codec != nil }

    func encode(into encoder: inout BinaryEncoder) {
        encoder.writeBool(isAvailable)
        if let codec {
            encoder.writeUInt8(codec.rawValue)
            encoder.writeDouble(sampleRate)
            encoder.writeUInt16(channelCount)
            encoder.writeUInt32(framesPerPacket)
            encoder.writeData(configurationData)
        } else {
            encoder.writeString(unavailableReason ?? "Mac 声音不可用")
        }
    }

    static func decode(from decoder: inout BinaryDecoder) throws -> AudioConfigurationPayload {
        if try decoder.readBool() {
            let rawCodec = try decoder.readUInt8()
            guard let codec = AudioCodecKind(rawValue: rawCodec) else {
                throw BinaryCodecError.invalidEnumRawValue(typeName: "AudioCodecKind", rawValue: Int(rawCodec))
            }
            return AudioConfigurationPayload(
                codec: codec,
                sampleRate: try decoder.readDouble(),
                channelCount: try decoder.readUInt16(),
                framesPerPacket: try decoder.readUInt32(),
                configurationData: try decoder.readData(
                    maximumBytes: ProtocolConstants.maximumAudioConfigurationByteCount
                )
            )
        }
        return AudioConfigurationPayload(
            unavailableReason: try decoder.readString(maximumBytes: 2048)
        )
    }
}

public struct AudioFramePayload: Equatable, Sendable {
    public var sequenceNumber: UInt64
    public var captureTimestampNanoseconds: UInt64
    public var durationNanoseconds: UInt64
    public var encodedData: Data

    public init(
        sequenceNumber: UInt64,
        captureTimestampNanoseconds: UInt64,
        durationNanoseconds: UInt64,
        encodedData: Data
    ) {
        self.sequenceNumber = sequenceNumber
        self.captureTimestampNanoseconds = captureTimestampNanoseconds
        self.durationNanoseconds = durationNanoseconds
        self.encodedData = encodedData
    }

    func encode(into encoder: inout BinaryEncoder) {
        encoder.writeUInt64(sequenceNumber)
        encoder.writeUInt64(captureTimestampNanoseconds)
        encoder.writeUInt64(durationNanoseconds)
        encoder.writeData(encodedData)
    }

    static func decode(from decoder: inout BinaryDecoder) throws -> AudioFramePayload {
        AudioFramePayload(
            sequenceNumber: try decoder.readUInt64(),
            captureTimestampNanoseconds: try decoder.readUInt64(),
            durationNanoseconds: try decoder.readUInt64(),
            encodedData: try decoder.readData(maximumBytes: ProtocolConstants.maximumAudioFrameByteCount)
        )
    }
}

public enum ScreenOrientation: UInt8, Equatable, Sendable, Codable {
    case portrait = 1
    case landscape = 2
}

public enum DisplaySizeTier: UInt8, Equatable, Sendable, Codable, CaseIterable {
    case largeText = 1   // 大字
    case standard = 2    // 标准
    case moreSpace = 3   // 更多空间

    public var displayTitle: String {
        switch self {
        case .largeText: return "大字"
        case .standard: return "标准"
        case .moreSpace: return "更多空间"
        }
    }

    public var logicalScaleMultiplier: Double {
        switch self {
        case .largeText: return 1.0
        case .standard: return 1.25
        case .moreSpace: return 1.5
        }
    }
}

public enum VideoQualityPreset: UInt8, Equatable, Sendable, Codable, CaseIterable {
    case automatic = 1   // 自动
    case crispText = 2   // 文字更清晰
    case dataSaver = 3   // 省流量

    public var displayTitle: String {
        switch self {
        case .automatic: return "自动"
        case .crispText: return "文字更清晰"
        case .dataSaver: return "省流量"
        }
    }
}

public enum VideoCodecKind: UInt8, Equatable, Sendable, Codable {
    case hevc = 1
    case h264 = 2

    public var displayName: String {
        switch self {
        case .hevc: return "HEVC"
        case .h264: return "H.264"
        }
    }
}

public struct SafeAreaInsetsPayload: Equatable, Sendable {
    public var top: Double
    public var bottom: Double
    public var left: Double
    public var right: Double

    public init(top: Double, bottom: Double, left: Double = 0, right: Double = 0) {
        self.top = top
        self.bottom = bottom
        self.left = left
        self.right = right
    }

    func encode(into encoder: inout BinaryEncoder) {
        encoder.writeDouble(top)
        encoder.writeDouble(bottom)
        encoder.writeDouble(left)
        encoder.writeDouble(right)
    }

    static func decode(from decoder: inout BinaryDecoder) throws -> SafeAreaInsetsPayload {
        SafeAreaInsetsPayload(
            top: try decoder.readDouble(),
            bottom: try decoder.readDouble(),
            left: try decoder.readDouble(),
            right: try decoder.readDouble()
        )
    }
}

public struct ViewportConfigurationPayload: Equatable, Sendable {
    public var availableWidthPoints: Double
    public var availableHeightPoints: Double
    public var screenScale: Double
    public var orientation: ScreenOrientation
    public var displaySizeTier: DisplaySizeTier
    public var preferredRefreshRate: Double

    public init(
        availableWidthPoints: Double,
        availableHeightPoints: Double,
        screenScale: Double,
        orientation: ScreenOrientation,
        displaySizeTier: DisplaySizeTier = .standard,
        preferredRefreshRate: Double = 60.0
    ) {
        self.availableWidthPoints = availableWidthPoints
        self.availableHeightPoints = availableHeightPoints
        self.screenScale = screenScale
        self.orientation = orientation
        self.displaySizeTier = displaySizeTier
        self.preferredRefreshRate = preferredRefreshRate
    }

    func encode(into encoder: inout BinaryEncoder) {
        encoder.writeDouble(availableWidthPoints)
        encoder.writeDouble(availableHeightPoints)
        encoder.writeDouble(screenScale)
        encoder.writeUInt8(orientation.rawValue)
        encoder.writeUInt8(displaySizeTier.rawValue)
        encoder.writeDouble(preferredRefreshRate)
    }

    static func decode(from decoder: inout BinaryDecoder) throws -> ViewportConfigurationPayload {
        let width = try decoder.readDouble()
        let height = try decoder.readDouble()
        let scale = try decoder.readDouble()
        let rawOrientation = try decoder.readUInt8()
        guard let orientation = ScreenOrientation(rawValue: rawOrientation) else {
            throw BinaryCodecError.invalidEnumRawValue(typeName: "ScreenOrientation", rawValue: Int(rawOrientation))
        }
        let rawTier = try decoder.readUInt8()
        guard let tier = DisplaySizeTier(rawValue: rawTier) else {
            throw BinaryCodecError.invalidEnumRawValue(typeName: "DisplaySizeTier", rawValue: Int(rawTier))
        }
        let refreshRate = try decoder.readDouble()
        return ViewportConfigurationPayload(
            availableWidthPoints: width,
            availableHeightPoints: height,
            screenScale: scale,
            orientation: orientation,
            displaySizeTier: tier,
            preferredRefreshRate: refreshRate
        )
    }
}

public struct HelloPayload: Equatable, Sendable {
    public var protocolVersion: UInt16
    public var deviceModel: String
    public var screenWidthPoints: Double
    public var screenHeightPoints: Double
    public var screenScale: Double
    public var safeAreaInsets: SafeAreaInsetsPayload
    public var viewport: ViewportConfigurationPayload
    public var qualityPreset: VideoQualityPreset
    public var supportsHEVC: Bool

    public init(
        protocolVersion: UInt16 = ProtocolConstants.protocolVersion,
        deviceModel: String,
        screenWidthPoints: Double,
        screenHeightPoints: Double,
        screenScale: Double,
        safeAreaInsets: SafeAreaInsetsPayload,
        viewport: ViewportConfigurationPayload? = nil,
        qualityPreset: VideoQualityPreset = .automatic,
        supportsHEVC: Bool = true
    ) {
        self.protocolVersion = protocolVersion
        self.deviceModel = deviceModel
        self.screenWidthPoints = screenWidthPoints
        self.screenHeightPoints = screenHeightPoints
        self.screenScale = screenScale
        self.safeAreaInsets = safeAreaInsets
        let orientation: ScreenOrientation = screenWidthPoints > screenHeightPoints ? .landscape : .portrait
        let defaultViewport = ViewportConfigurationPayload(
            availableWidthPoints: orientation == .portrait
                ? screenWidthPoints
                : max(1, screenWidthPoints - safeAreaInsets.left - safeAreaInsets.right),
            availableHeightPoints: orientation == .portrait
                ? max(1, screenHeightPoints - safeAreaInsets.top)
                : screenHeightPoints,
            screenScale: screenScale,
            orientation: orientation,
            displaySizeTier: .standard,
            preferredRefreshRate: 120.0
        )
        self.viewport = viewport ?? defaultViewport
        self.qualityPreset = qualityPreset
        self.supportsHEVC = supportsHEVC
    }

    func encode(into encoder: inout BinaryEncoder) {
        encoder.writeUInt16(protocolVersion)
        encoder.writeString(deviceModel)
        encoder.writeDouble(screenWidthPoints)
        encoder.writeDouble(screenHeightPoints)
        encoder.writeDouble(screenScale)
        safeAreaInsets.encode(into: &encoder)
        viewport.encode(into: &encoder)
        encoder.writeUInt8(qualityPreset.rawValue)
        encoder.writeBool(supportsHEVC)
    }

    static func decode(from decoder: inout BinaryDecoder) throws -> HelloPayload {
        let version = try decoder.readUInt16()
        let model = try decoder.readString()
        let width = try decoder.readDouble()
        let height = try decoder.readDouble()
        let scale = try decoder.readDouble()
        let safeArea = try SafeAreaInsetsPayload.decode(from: &decoder)
        let viewport = try ViewportConfigurationPayload.decode(from: &decoder)
        let rawPreset = try decoder.readUInt8()
        guard let preset = VideoQualityPreset(rawValue: rawPreset) else {
            throw BinaryCodecError.invalidEnumRawValue(typeName: "VideoQualityPreset", rawValue: Int(rawPreset))
        }
        let supportsHEVC = try decoder.readBool()
        return HelloPayload(
            protocolVersion: version,
            deviceModel: model,
            screenWidthPoints: width,
            screenHeightPoints: height,
            screenScale: scale,
            safeAreaInsets: safeArea,
            viewport: viewport,
            qualityPreset: preset,
            supportsHEVC: supportsHEVC
        )
    }
}

public struct AuthenticationChallengePayload: Equatable, Sendable {
    public var serverNonce: Data
    /// 协议 8+ 的 8 字节 keyHint；协议 7 及更旧的服务端不下发，解码为 nil。
    public var keyHint: Data?

    public init(serverNonce: Data, keyHint: Data? = nil) {
        self.serverNonce = serverNonce
        self.keyHint = keyHint
    }

    func encode(into encoder: inout BinaryEncoder) {
        encoder.writeData(serverNonce)
        if let keyHint {
            encoder.writeData(keyHint)
        }
    }

    static func decode(from decoder: inout BinaryDecoder) throws -> AuthenticationChallengePayload {
        let serverNonce = try decoder.readData(maximumBytes: 256)
        var keyHint: Data?
        if decoder.remainingByteCount > 0 {
            let hint = try decoder.readData(maximumBytes: ProtocolConstants.keyHintByteCount)
            guard hint.count == ProtocolConstants.keyHintByteCount else {
                throw BinaryCodecError.invalidValue(field: "keyHint")
            }
            keyHint = hint
        }
        return AuthenticationChallengePayload(serverNonce: serverNonce, keyHint: keyHint)
    }
}

public struct AuthenticationResponsePayload: Equatable, Sendable {
    public var clientNonce: Data
    public var clientHMAC: Data

    public init(clientNonce: Data, clientHMAC: Data) {
        self.clientNonce = clientNonce
        self.clientHMAC = clientHMAC
    }

    func encode(into encoder: inout BinaryEncoder) {
        encoder.writeData(clientNonce)
        encoder.writeData(clientHMAC)
    }

    static func decode(from decoder: inout BinaryDecoder) throws -> AuthenticationResponsePayload {
        AuthenticationResponsePayload(
            clientNonce: try decoder.readData(maximumBytes: 256),
            clientHMAC: try decoder.readData(maximumBytes: 256)
        )
    }
}

public struct AuthenticationResultPayload: Equatable, Sendable {
    public var isAuthenticated: Bool
    public var serverHMAC: Data
    public var message: String
    /// From protocol 9, the reason as a code (`ProtocolReason`); `message` keeps the Chinese text for older phones.
    public var reason: ProtocolReason?

    public init(isAuthenticated: Bool, serverHMAC: Data = Data(), message: String = "") {
        self.isAuthenticated = isAuthenticated
        self.serverHMAC = serverHMAC
        self.message = message
    }

    /// A result whose `message` is the reason's Chinese text.
    public init(isAuthenticated: Bool, serverHMAC: Data = Data(), reason: ProtocolReason) {
        self.init(isAuthenticated: isAuthenticated, serverHMAC: serverHMAC, message: reason.chineseText)
        self.reason = reason
    }

    func encode(into encoder: inout BinaryEncoder) {
        encoder.writeBool(isAuthenticated)
        encoder.writeData(serverHMAC)
        encoder.writeString(message)
        reason?.encode(into: &encoder)
    }

    static func decode(from decoder: inout BinaryDecoder) throws -> AuthenticationResultPayload {
        var payload = AuthenticationResultPayload(
            isAuthenticated: try decoder.readBool(),
            serverHMAC: try decoder.readData(maximumBytes: 256),
            message: try decoder.readString()
        )
        payload.reason = try ProtocolReason.decodeIfPresent(from: &decoder)
        return payload
    }
}

public struct DisplayConfigurationPayload: Equatable, Sendable {
    public var displayIdentifier: UInt32
    public var logicalWidth: Double
    public var logicalHeight: Double
    public var pixelWidth: UInt32
    public var pixelHeight: UInt32
    public var backingScaleFactor: Double
    public var refreshRate: Double
    public var orientation: ScreenOrientation
    public var displaySizeTier: DisplaySizeTier
    public var activeCodec: VideoCodecKind

    public init(
        displayIdentifier: UInt32,
        logicalWidth: Double,
        logicalHeight: Double,
        pixelWidth: UInt32,
        pixelHeight: UInt32,
        backingScaleFactor: Double,
        refreshRate: Double,
        orientation: ScreenOrientation,
        displaySizeTier: DisplaySizeTier,
        activeCodec: VideoCodecKind
    ) {
        self.displayIdentifier = displayIdentifier
        self.logicalWidth = logicalWidth
        self.logicalHeight = logicalHeight
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
        self.backingScaleFactor = backingScaleFactor
        self.refreshRate = refreshRate
        self.orientation = orientation
        self.displaySizeTier = displaySizeTier
        self.activeCodec = activeCodec
    }

    func encode(into encoder: inout BinaryEncoder) {
        encoder.writeUInt32(displayIdentifier)
        encoder.writeDouble(logicalWidth)
        encoder.writeDouble(logicalHeight)
        encoder.writeUInt32(pixelWidth)
        encoder.writeUInt32(pixelHeight)
        encoder.writeDouble(backingScaleFactor)
        encoder.writeDouble(refreshRate)
        encoder.writeUInt8(orientation.rawValue)
        encoder.writeUInt8(displaySizeTier.rawValue)
        encoder.writeUInt8(activeCodec.rawValue)
    }

    static func decode(from decoder: inout BinaryDecoder) throws -> DisplayConfigurationPayload {
        let displayID = try decoder.readUInt32()
        let logicalW = try decoder.readDouble()
        let logicalH = try decoder.readDouble()
        let pixelW = try decoder.readUInt32()
        let pixelH = try decoder.readUInt32()
        let scale = try decoder.readDouble()
        let hz = try decoder.readDouble()
        let rawOrientation = try decoder.readUInt8()
        guard let orientation = ScreenOrientation(rawValue: rawOrientation) else {
            throw BinaryCodecError.invalidEnumRawValue(typeName: "ScreenOrientation", rawValue: Int(rawOrientation))
        }
        let rawTier = try decoder.readUInt8()
        guard let tier = DisplaySizeTier(rawValue: rawTier) else {
            throw BinaryCodecError.invalidEnumRawValue(typeName: "DisplaySizeTier", rawValue: Int(rawTier))
        }
        let rawCodec = try decoder.readUInt8()
        guard let codec = VideoCodecKind(rawValue: rawCodec) else {
            throw BinaryCodecError.invalidEnumRawValue(typeName: "VideoCodecKind", rawValue: Int(rawCodec))
        }
        return DisplayConfigurationPayload(
            displayIdentifier: displayID,
            logicalWidth: logicalW,
            logicalHeight: logicalH,
            pixelWidth: pixelW,
            pixelHeight: pixelH,
            backingScaleFactor: scale,
            refreshRate: hz,
            orientation: orientation,
            displaySizeTier: tier,
            activeCodec: codec
        )
    }
}

public struct VideoParameterSetsPayload: Equatable, Sendable {
    public var codec: VideoCodecKind
    public var parameterSets: [Data] // HEVC: [VPS, SPS, PPS], H.264: [SPS, PPS]
    public var nalUnitHeaderLength: UInt8

    public init(
        codec: VideoCodecKind,
        parameterSets: [Data],
        nalUnitHeaderLength: UInt8 = 4
    ) {
        self.codec = codec
        self.parameterSets = parameterSets
        self.nalUnitHeaderLength = nalUnitHeaderLength
    }

    func encode(into encoder: inout BinaryEncoder) {
        encoder.writeUInt8(codec.rawValue)
        encoder.writeArray(parameterSets) { enc, item in
            enc.writeData(item)
        }
        encoder.writeUInt8(nalUnitHeaderLength)
    }

    static func decode(from decoder: inout BinaryDecoder) throws -> VideoParameterSetsPayload {
        let rawCodec = try decoder.readUInt8()
        guard let codec = VideoCodecKind(rawValue: rawCodec) else {
            throw BinaryCodecError.invalidEnumRawValue(typeName: "VideoCodecKind", rawValue: Int(rawCodec))
        }
        let sets = try decoder.readArray(maximumCount: 32) { dec in
            try dec.readData(maximumBytes: 64 * 1024)
        }
        let nalLength = try decoder.readUInt8()
        return VideoParameterSetsPayload(
            codec: codec,
            parameterSets: sets,
            nalUnitHeaderLength: nalLength
        )
    }
}

public struct VideoFramePayload: Equatable, Sendable {
    public var codec: VideoCodecKind
    public var frameSequenceNumber: UInt64
    public var captureTimestampNanoseconds: UInt64
    public var presentationTimestampMicroseconds: UInt64
    public var isKeyframe: Bool
    public var isRefinementFrame: Bool
    public var avccOrHvccData: Data

    public init(
        codec: VideoCodecKind,
        frameSequenceNumber: UInt64,
        captureTimestampNanoseconds: UInt64,
        presentationTimestampMicroseconds: UInt64,
        isKeyframe: Bool,
        isRefinementFrame: Bool = false,
        avccOrHvccData: Data
    ) {
        self.codec = codec
        self.frameSequenceNumber = frameSequenceNumber
        self.captureTimestampNanoseconds = captureTimestampNanoseconds
        self.presentationTimestampMicroseconds = presentationTimestampMicroseconds
        self.isKeyframe = isKeyframe
        self.isRefinementFrame = isRefinementFrame
        self.avccOrHvccData = avccOrHvccData
    }

    func encode(into encoder: inout BinaryEncoder) {
        encoder.writeUInt8(codec.rawValue)
        encoder.writeUInt64(frameSequenceNumber)
        encoder.writeUInt64(captureTimestampNanoseconds)
        encoder.writeUInt64(presentationTimestampMicroseconds)
        encoder.writeBool(isKeyframe)
        encoder.writeBool(isRefinementFrame)
        encoder.writeData(avccOrHvccData)
    }

    static func decode(from decoder: inout BinaryDecoder) throws -> VideoFramePayload {
        let rawCodec = try decoder.readUInt8()
        guard let codec = VideoCodecKind(rawValue: rawCodec) else {
            throw BinaryCodecError.invalidEnumRawValue(typeName: "VideoCodecKind", rawValue: Int(rawCodec))
        }
        return VideoFramePayload(
            codec: codec,
            frameSequenceNumber: try decoder.readUInt64(),
            captureTimestampNanoseconds: try decoder.readUInt64(),
            presentationTimestampMicroseconds: try decoder.readUInt64(),
            isKeyframe: try decoder.readBool(),
            isRefinementFrame: try decoder.readBool(),
            avccOrHvccData: try decoder.readData(maximumBytes: Int(ProtocolConstants.maximumPayloadByteCount))
        )
    }
}

public struct ReceiverStatisticsPayload: Equatable, Sendable {
    public var intervalMilliseconds: UInt32
    public var receivedFrameCount: UInt32
    public var droppedFrameCount: UInt32
    public var averageDecodeMicroseconds: UInt32
    public var p95DecodeMicroseconds: UInt32
    public var rttMilliseconds: Double

    public init(
        intervalMilliseconds: UInt32,
        receivedFrameCount: UInt32,
        droppedFrameCount: UInt32,
        averageDecodeMicroseconds: UInt32,
        p95DecodeMicroseconds: UInt32,
        rttMilliseconds: Double
    ) {
        self.intervalMilliseconds = intervalMilliseconds
        self.receivedFrameCount = receivedFrameCount
        self.droppedFrameCount = droppedFrameCount
        self.averageDecodeMicroseconds = averageDecodeMicroseconds
        self.p95DecodeMicroseconds = p95DecodeMicroseconds
        self.rttMilliseconds = rttMilliseconds
    }

    func encode(into encoder: inout BinaryEncoder) {
        encoder.writeUInt32(intervalMilliseconds)
        encoder.writeUInt32(receivedFrameCount)
        encoder.writeUInt32(droppedFrameCount)
        encoder.writeUInt32(averageDecodeMicroseconds)
        encoder.writeUInt32(p95DecodeMicroseconds)
        encoder.writeDouble(rttMilliseconds)
    }

    static func decode(from decoder: inout BinaryDecoder) throws -> ReceiverStatisticsPayload {
        ReceiverStatisticsPayload(
            intervalMilliseconds: try decoder.readUInt32(),
            receivedFrameCount: try decoder.readUInt32(),
            droppedFrameCount: try decoder.readUInt32(),
            averageDecodeMicroseconds: try decoder.readUInt32(),
            p95DecodeMicroseconds: try decoder.readUInt32(),
            rttMilliseconds: try decoder.readDouble()
        )
    }
}

public struct CursorShapePayload: Equatable, Sendable {
    public var shapeIdentifier: UInt64
    public var pngData: Data
    public var widthPoints: Double
    public var heightPoints: Double
    public var hotspotX: Double
    public var hotspotY: Double
    public var isVisible: Bool

    public init(
        shapeIdentifier: UInt64,
        pngData: Data,
        widthPoints: Double,
        heightPoints: Double,
        hotspotX: Double,
        hotspotY: Double,
        isVisible: Bool = true
    ) {
        self.shapeIdentifier = shapeIdentifier
        self.pngData = pngData
        self.widthPoints = widthPoints
        self.heightPoints = heightPoints
        self.hotspotX = hotspotX
        self.hotspotY = hotspotY
        self.isVisible = isVisible
    }

    func encode(into encoder: inout BinaryEncoder) {
        encoder.writeUInt64(shapeIdentifier)
        encoder.writeData(pngData)
        encoder.writeDouble(widthPoints)
        encoder.writeDouble(heightPoints)
        encoder.writeDouble(hotspotX)
        encoder.writeDouble(hotspotY)
        encoder.writeBool(isVisible)
    }

    static func decode(from decoder: inout BinaryDecoder) throws -> CursorShapePayload {
        CursorShapePayload(
            shapeIdentifier: try decoder.readUInt64(),
            pngData: try decoder.readData(maximumBytes: 512 * 1024),
            widthPoints: try decoder.readDouble(),
            heightPoints: try decoder.readDouble(),
            hotspotX: try decoder.readDouble(),
            hotspotY: try decoder.readDouble(),
            isVisible: try decoder.readBool()
        )
    }
}

public struct CursorPositionPayload: Equatable, Sendable {
    public var x: Double
    public var y: Double
    public var isInsideVirtualDisplay: Bool

    public init(x: Double, y: Double, isInsideVirtualDisplay: Bool) {
        self.x = x
        self.y = y
        self.isInsideVirtualDisplay = isInsideVirtualDisplay
    }

    func encode(into encoder: inout BinaryEncoder) {
        encoder.writeDouble(x)
        encoder.writeDouble(y)
        encoder.writeBool(isInsideVirtualDisplay)
    }

    static func decode(from decoder: inout BinaryDecoder) throws -> CursorPositionPayload {
        CursorPositionPayload(
            x: try decoder.readDouble(),
            y: try decoder.readDouble(),
            isInsideVirtualDisplay: try decoder.readBool()
        )
    }
}

public enum MouseButton: UInt8, Equatable, Sendable {
    case left = 0
    case right = 1
    case middle = 2
}

public enum ScrollPhase: UInt8, Equatable, Sendable {
    case none = 0
    case began = 1
    case changed = 2
    case ended = 3
    case cancelled = 4
}

public enum DesktopSwipeDirection: UInt8, Equatable, Sendable {
    case previousSpace = 1
    case nextSpace = 2
    case missionControl = 3
    case applicationExpose = 4
}

public struct InputModifierFlags: OptionSet, Equatable, Sendable {
    public let rawValue: UInt8

    public init(rawValue: UInt8) {
        self.rawValue = rawValue
    }

    public static let command = InputModifierFlags(rawValue: 1 << 0)
    public static let option = InputModifierFlags(rawValue: 1 << 1)
    public static let control = InputModifierFlags(rawValue: 1 << 2)
    public static let shift = InputModifierFlags(rawValue: 1 << 3)
}

public enum SpecialKey: UInt8, Equatable, Sendable, CaseIterable {
    case escape = 1
    case tab = 2
    case returnKey = 3
    case deleteBackspace = 4
    case forwardDelete = 5
    case leftArrow = 6
    case rightArrow = 7
    case upArrow = 8
    case downArrow = 9
    case space = 10
}

public enum InputEventPayload: Equatable, Sendable {
    case pointerMove(x: Double, y: Double, modifierFlags: InputModifierFlags)
    case tap(button: MouseButton, x: Double, y: Double, modifierFlags: InputModifierFlags)
    case mouseDown(button: MouseButton, x: Double, y: Double, modifierFlags: InputModifierFlags)
    case mouseDragged(button: MouseButton, x: Double, y: Double, modifierFlags: InputModifierFlags)
    case mouseUp(button: MouseButton, x: Double, y: Double, modifierFlags: InputModifierFlags)
    case scroll(
        x: Double,
        y: Double,
        deltaX: Double,
        deltaY: Double,
        phase: ScrollPhase,
        momentumPhase: ScrollPhase
    )
    case unicodeText(String)
    case specialKey(key: SpecialKey, modifierFlags: InputModifierFlags)
    case modifiedCharacter(character: String, modifierFlags: InputModifierFlags)
    // Phase 2 reserved hooks
    case magnifyGesture(x: Double, y: Double, magnification: Double, phase: ScrollPhase)
    case desktopSwipeGesture(direction: DesktopSwipeDirection)

    private enum Kind: UInt8 {
        case pointerMove = 1
        case tap = 2
        case mouseDown = 3
        case mouseDragged = 4
        case mouseUp = 5
        case scroll = 6
        case unicodeText = 7
        case specialKey = 8
        case modifiedCharacter = 9
        case magnifyGesture = 10
        case desktopSwipeGesture = 11
    }

    func encode(into encoder: inout BinaryEncoder) {
        switch self {
        case .pointerMove(let x, let y, let modifiers):
            encoder.writeUInt8(Kind.pointerMove.rawValue)
            encoder.writeDouble(x)
            encoder.writeDouble(y)
            encoder.writeUInt8(modifiers.rawValue)
        case .tap(let button, let x, let y, let modifiers):
            encoder.writeUInt8(Kind.tap.rawValue)
            encoder.writeUInt8(button.rawValue)
            encoder.writeDouble(x)
            encoder.writeDouble(y)
            encoder.writeUInt8(modifiers.rawValue)
        case .mouseDown(let button, let x, let y, let modifiers):
            encoder.writeUInt8(Kind.mouseDown.rawValue)
            encoder.writeUInt8(button.rawValue)
            encoder.writeDouble(x)
            encoder.writeDouble(y)
            encoder.writeUInt8(modifiers.rawValue)
        case .mouseDragged(let button, let x, let y, let modifiers):
            encoder.writeUInt8(Kind.mouseDragged.rawValue)
            encoder.writeUInt8(button.rawValue)
            encoder.writeDouble(x)
            encoder.writeDouble(y)
            encoder.writeUInt8(modifiers.rawValue)
        case .mouseUp(let button, let x, let y, let modifiers):
            encoder.writeUInt8(Kind.mouseUp.rawValue)
            encoder.writeUInt8(button.rawValue)
            encoder.writeDouble(x)
            encoder.writeDouble(y)
            encoder.writeUInt8(modifiers.rawValue)
        case .scroll(let x, let y, let deltaX, let deltaY, let phase, let momentumPhase):
            encoder.writeUInt8(Kind.scroll.rawValue)
            encoder.writeDouble(x)
            encoder.writeDouble(y)
            encoder.writeDouble(deltaX)
            encoder.writeDouble(deltaY)
            encoder.writeUInt8(phase.rawValue)
            encoder.writeUInt8(momentumPhase.rawValue)
        case .unicodeText(let text):
            encoder.writeUInt8(Kind.unicodeText.rawValue)
            encoder.writeString(text)
        case .specialKey(let key, let modifiers):
            encoder.writeUInt8(Kind.specialKey.rawValue)
            encoder.writeUInt8(key.rawValue)
            encoder.writeUInt8(modifiers.rawValue)
        case .modifiedCharacter(let character, let modifiers):
            encoder.writeUInt8(Kind.modifiedCharacter.rawValue)
            encoder.writeString(character)
            encoder.writeUInt8(modifiers.rawValue)
        case .magnifyGesture(let x, let y, let magnification, let phase):
            encoder.writeUInt8(Kind.magnifyGesture.rawValue)
            encoder.writeDouble(x)
            encoder.writeDouble(y)
            encoder.writeDouble(magnification)
            encoder.writeUInt8(phase.rawValue)
        case .desktopSwipeGesture(let direction):
            encoder.writeUInt8(Kind.desktopSwipeGesture.rawValue)
            encoder.writeUInt8(direction.rawValue)
        }
    }

    static func decode(from decoder: inout BinaryDecoder) throws -> InputEventPayload {
        let rawKind = try decoder.readUInt8()
        guard let kind = Kind(rawValue: rawKind) else {
            throw BinaryCodecError.invalidEnumRawValue(typeName: "InputEventPayload.Kind", rawValue: Int(rawKind))
        }
        switch kind {
        case .pointerMove:
            let x = try decoder.readDouble()
            let y = try decoder.readDouble()
            let modifiers = InputModifierFlags(rawValue: try decoder.readUInt8())
            return .pointerMove(x: x, y: y, modifierFlags: modifiers)
        case .tap, .mouseDown, .mouseDragged, .mouseUp:
            let rawButton = try decoder.readUInt8()
            guard let button = MouseButton(rawValue: rawButton) else {
                throw BinaryCodecError.invalidEnumRawValue(typeName: "MouseButton", rawValue: Int(rawButton))
            }
            let x = try decoder.readDouble()
            let y = try decoder.readDouble()
            let modifiers = InputModifierFlags(rawValue: try decoder.readUInt8())
            switch kind {
            case .tap:
                return .tap(button: button, x: x, y: y, modifierFlags: modifiers)
            case .mouseDown:
                return .mouseDown(button: button, x: x, y: y, modifierFlags: modifiers)
            case .mouseDragged:
                return .mouseDragged(button: button, x: x, y: y, modifierFlags: modifiers)
            case .mouseUp:
                return .mouseUp(button: button, x: x, y: y, modifierFlags: modifiers)
            default:
                fatalError("Unreachable")
            }
        case .scroll:
            let x = try decoder.readDouble()
            let y = try decoder.readDouble()
            let deltaX = try decoder.readDouble()
            let deltaY = try decoder.readDouble()
            let rawPhase = try decoder.readUInt8()
            let rawMomentum = try decoder.readUInt8()
            guard let phase = ScrollPhase(rawValue: rawPhase),
                  let momentum = ScrollPhase(rawValue: rawMomentum) else {
                throw BinaryCodecError.invalidEnumRawValue(typeName: "ScrollPhase", rawValue: Int(rawPhase))
            }
            return .scroll(
                x: x,
                y: y,
                deltaX: deltaX,
                deltaY: deltaY,
                phase: phase,
                momentumPhase: momentum
            )
        case .unicodeText:
            return .unicodeText(try decoder.readString())
        case .specialKey:
            let rawKey = try decoder.readUInt8()
            guard let key = SpecialKey(rawValue: rawKey) else {
                throw BinaryCodecError.invalidEnumRawValue(typeName: "SpecialKey", rawValue: Int(rawKey))
            }
            let modifiers = InputModifierFlags(rawValue: try decoder.readUInt8())
            return .specialKey(key: key, modifierFlags: modifiers)
        case .modifiedCharacter:
            let character = try decoder.readString()
            let modifiers = InputModifierFlags(rawValue: try decoder.readUInt8())
            return .modifiedCharacter(character: character, modifierFlags: modifiers)
        case .magnifyGesture:
            let x = try decoder.readDouble()
            let y = try decoder.readDouble()
            let magnification = try decoder.readDouble()
            let rawPhase = try decoder.readUInt8()
            guard let phase = ScrollPhase(rawValue: rawPhase) else {
                throw BinaryCodecError.invalidEnumRawValue(typeName: "ScrollPhase", rawValue: Int(rawPhase))
            }
            return .magnifyGesture(x: x, y: y, magnification: magnification, phase: phase)
        case .desktopSwipeGesture:
            let rawDirection = try decoder.readUInt8()
            guard let direction = DesktopSwipeDirection(rawValue: rawDirection) else {
                throw BinaryCodecError.invalidEnumRawValue(
                    typeName: "DesktopSwipeDirection",
                    rawValue: Int(rawDirection)
                )
            }
            return .desktopSwipeGesture(direction: direction)
        }
    }
}

public struct WindowInformation: Equatable, Sendable, Identifiable {
    public var windowIdentifier: UInt32
    public var ownerProcessIdentifier: Int32
    public var applicationName: String
    public var windowTitle: String
    public var frameX: Double
    public var frameY: Double
    public var frameWidth: Double
    public var frameHeight: Double
    public var isOnVirtualDisplay: Bool

    public var id: UInt32 { windowIdentifier }

    public init(
        windowIdentifier: UInt32,
        ownerProcessIdentifier: Int32,
        applicationName: String,
        windowTitle: String,
        frameX: Double,
        frameY: Double,
        frameWidth: Double,
        frameHeight: Double,
        isOnVirtualDisplay: Bool
    ) {
        self.windowIdentifier = windowIdentifier
        self.ownerProcessIdentifier = ownerProcessIdentifier
        self.applicationName = applicationName
        self.windowTitle = windowTitle
        self.frameX = frameX
        self.frameY = frameY
        self.frameWidth = frameWidth
        self.frameHeight = frameHeight
        self.isOnVirtualDisplay = isOnVirtualDisplay
    }

    func encode(into encoder: inout BinaryEncoder) {
        encoder.writeUInt32(windowIdentifier)
        encoder.writeInt32(ownerProcessIdentifier)
        encoder.writeString(applicationName)
        encoder.writeString(windowTitle)
        encoder.writeDouble(frameX)
        encoder.writeDouble(frameY)
        encoder.writeDouble(frameWidth)
        encoder.writeDouble(frameHeight)
        encoder.writeBool(isOnVirtualDisplay)
    }

    static func decode(from decoder: inout BinaryDecoder) throws -> WindowInformation {
        WindowInformation(
            windowIdentifier: try decoder.readUInt32(),
            ownerProcessIdentifier: try decoder.readInt32(),
            applicationName: try decoder.readString(),
            windowTitle: try decoder.readString(),
            frameX: try decoder.readDouble(),
            frameY: try decoder.readDouble(),
            frameWidth: try decoder.readDouble(),
            frameHeight: try decoder.readDouble(),
            isOnVirtualDisplay: try decoder.readBool()
        )
    }
}

public enum WindowMoveTarget: UInt8, Equatable, Sendable {
    case toVirtualDisplay = 1
    case toMainDisplay = 2
}

public struct MoveWindowRequestPayload: Equatable, Sendable {
    public var windowIdentifier: UInt32
    public var ownerProcessIdentifier: Int32
    public var target: WindowMoveTarget

    public init(windowIdentifier: UInt32, ownerProcessIdentifier: Int32, target: WindowMoveTarget) {
        self.windowIdentifier = windowIdentifier
        self.ownerProcessIdentifier = ownerProcessIdentifier
        self.target = target
    }

    func encode(into encoder: inout BinaryEncoder) {
        encoder.writeUInt32(windowIdentifier)
        encoder.writeInt32(ownerProcessIdentifier)
        encoder.writeUInt8(target.rawValue)
    }

    static func decode(from decoder: inout BinaryDecoder) throws -> MoveWindowRequestPayload {
        let windowIdentifier = try decoder.readUInt32()
        let ownerPID = try decoder.readInt32()
        let rawTarget = try decoder.readUInt8()
        guard let target = WindowMoveTarget(rawValue: rawTarget) else {
            throw BinaryCodecError.invalidEnumRawValue(typeName: "WindowMoveTarget", rawValue: Int(rawTarget))
        }
        return MoveWindowRequestPayload(
            windowIdentifier: windowIdentifier,
            ownerProcessIdentifier: ownerPID,
            target: target
        )
    }
}

public struct MoveWindowResponsePayload: Equatable, Sendable {
    public var windowIdentifier: UInt32
    public var succeeded: Bool
    public var message: String
    /// From protocol 9, the reason as a code (`ProtocolReason`); `message` keeps the Chinese text for older phones.
    public var reason: ProtocolReason?

    public init(windowIdentifier: UInt32, succeeded: Bool, message: String = "") {
        self.windowIdentifier = windowIdentifier
        self.succeeded = succeeded
        self.message = message
    }

    /// A response whose `message` is the reason's Chinese text.
    public init(windowIdentifier: UInt32, succeeded: Bool, reason: ProtocolReason) {
        self.init(windowIdentifier: windowIdentifier, succeeded: succeeded, message: reason.chineseText)
        self.reason = reason
    }

    func encode(into encoder: inout BinaryEncoder) {
        encoder.writeUInt32(windowIdentifier)
        encoder.writeBool(succeeded)
        encoder.writeString(message)
        reason?.encode(into: &encoder)
    }

    static func decode(from decoder: inout BinaryDecoder) throws -> MoveWindowResponsePayload {
        var payload = MoveWindowResponsePayload(
            windowIdentifier: try decoder.readUInt32(),
            succeeded: try decoder.readBool(),
            message: try decoder.readString()
        )
        payload.reason = try ProtocolReason.decodeIfPresent(from: &decoder)
        return payload
    }
}

public struct RunningApplicationInfo: Equatable, Sendable, Identifiable {
    public var processIdentifier: Int32
    public var bundleIdentifier: String
    public var applicationName: String
    public var iconPNGData: Data
    public var isActive: Bool
    public var hasWindowOnVirtualDisplay: Bool

    public var id: Int32 { processIdentifier }

    public init(
        processIdentifier: Int32,
        bundleIdentifier: String,
        applicationName: String,
        iconPNGData: Data,
        isActive: Bool,
        hasWindowOnVirtualDisplay: Bool
    ) {
        self.processIdentifier = processIdentifier
        self.bundleIdentifier = bundleIdentifier
        self.applicationName = applicationName
        self.iconPNGData = iconPNGData
        self.isActive = isActive
        self.hasWindowOnVirtualDisplay = hasWindowOnVirtualDisplay
    }

    func encode(into encoder: inout BinaryEncoder) {
        encoder.writeInt32(processIdentifier)
        encoder.writeString(bundleIdentifier)
        encoder.writeString(applicationName)
        encoder.writeData(iconPNGData)
        encoder.writeBool(isActive)
        encoder.writeBool(hasWindowOnVirtualDisplay)
    }

    static func decode(from decoder: inout BinaryDecoder) throws -> RunningApplicationInfo {
        RunningApplicationInfo(
            processIdentifier: try decoder.readInt32(),
            bundleIdentifier: try decoder.readString(),
            applicationName: try decoder.readString(),
            iconPNGData: try decoder.readData(maximumBytes: 256 * 1024),
            isActive: try decoder.readBool(),
            hasWindowOnVirtualDisplay: try decoder.readBool()
        )
    }
}

public struct ActivateApplicationRequestPayload: Equatable, Sendable {
    public var processIdentifier: Int32
    public var bundleIdentifier: String

    public init(processIdentifier: Int32, bundleIdentifier: String) {
        self.processIdentifier = processIdentifier
        self.bundleIdentifier = bundleIdentifier
    }

    func encode(into encoder: inout BinaryEncoder) {
        encoder.writeInt32(processIdentifier)
        encoder.writeString(bundleIdentifier)
    }

    static func decode(from decoder: inout BinaryDecoder) throws -> ActivateApplicationRequestPayload {
        ActivateApplicationRequestPayload(
            processIdentifier: try decoder.readInt32(),
            bundleIdentifier: try decoder.readString()
        )
    }
}

public struct ActivateApplicationResponsePayload: Equatable, Sendable {
    public var processIdentifier: Int32
    public var succeeded: Bool
    public var message: String
    /// From protocol 9, the reason as a code (`ProtocolReason`); `message` keeps the Chinese text for older phones.
    public var reason: ProtocolReason?

    public init(processIdentifier: Int32, succeeded: Bool, message: String = "") {
        self.processIdentifier = processIdentifier
        self.succeeded = succeeded
        self.message = message
    }

    /// A response whose `message` is the reason's Chinese text.
    public init(processIdentifier: Int32, succeeded: Bool, reason: ProtocolReason) {
        self.init(processIdentifier: processIdentifier, succeeded: succeeded, message: reason.chineseText)
        self.reason = reason
    }

    func encode(into encoder: inout BinaryEncoder) {
        encoder.writeInt32(processIdentifier)
        encoder.writeBool(succeeded)
        encoder.writeString(message)
        reason?.encode(into: &encoder)
    }

    static func decode(from decoder: inout BinaryDecoder) throws -> ActivateApplicationResponsePayload {
        var payload = ActivateApplicationResponsePayload(
            processIdentifier: try decoder.readInt32(),
            succeeded: try decoder.readBool(),
            message: try decoder.readString()
        )
        payload.reason = try ProtocolReason.decodeIfPresent(from: &decoder)
        return payload
    }
}

public struct ClipboardTextPayload: Equatable, Sendable {
    public var text: String
    public var changeCount: UInt64

    public init(text: String, changeCount: UInt64) {
        self.text = text
        self.changeCount = changeCount
    }

    func encode(into encoder: inout BinaryEncoder) {
        encoder.writeString(text)
        encoder.writeUInt64(changeCount)
    }

    static func decode(from decoder: inout BinaryDecoder) throws -> ClipboardTextPayload {
        ClipboardTextPayload(
            text: try decoder.readString(maximumBytes: ProtocolConstants.maximumClipboardTextByteCount),
            changeCount: try decoder.readUInt64()
        )
    }
}

public struct ClipboardPasteRequestPayload: Equatable, Sendable {
    public var text: String
    public var sequenceNumber: UInt64

    public init(text: String, sequenceNumber: UInt64) {
        self.text = text
        self.sequenceNumber = sequenceNumber
    }

    func encode(into encoder: inout BinaryEncoder) {
        encoder.writeString(text)
        encoder.writeUInt64(sequenceNumber)
    }

    static func decode(from decoder: inout BinaryDecoder) throws -> ClipboardPasteRequestPayload {
        ClipboardPasteRequestPayload(
            text: try decoder.readString(maximumBytes: ProtocolConstants.maximumClipboardTextByteCount),
            sequenceNumber: try decoder.readUInt64()
        )
    }
}

public struct ClipboardPasteResultPayload: Equatable, Sendable {
    public var sequenceNumber: UInt64
    public var succeeded: Bool
    public var message: String
    /// From protocol 9, the reason as a code (`ProtocolReason`); `message` keeps the Chinese text for older phones.
    public var reason: ProtocolReason?

    public init(sequenceNumber: UInt64, succeeded: Bool, message: String = "") {
        self.sequenceNumber = sequenceNumber
        self.succeeded = succeeded
        self.message = message
    }

    /// A result whose `message` is the reason's Chinese text.
    public init(sequenceNumber: UInt64, succeeded: Bool, reason: ProtocolReason) {
        self.init(sequenceNumber: sequenceNumber, succeeded: succeeded, message: reason.chineseText)
        self.reason = reason
    }

    func encode(into encoder: inout BinaryEncoder) {
        encoder.writeUInt64(sequenceNumber)
        encoder.writeBool(succeeded)
        encoder.writeString(message)
        reason?.encode(into: &encoder)
    }

    static func decode(from decoder: inout BinaryDecoder) throws -> ClipboardPasteResultPayload {
        var payload = ClipboardPasteResultPayload(
            sequenceNumber: try decoder.readUInt64(),
            succeeded: try decoder.readBool(),
            message: try decoder.readString(maximumBytes: 1024)
        )
        payload.reason = try ProtocolReason.decodeIfPresent(from: &decoder)
        return payload
    }
}

public struct PingPongPayload: Equatable, Sendable {
    public var sequenceNumber: UInt64
    public var clientTimestampNanoseconds: UInt64
    public var serverTimestampNanoseconds: UInt64

    public init(
        sequenceNumber: UInt64,
        clientTimestampNanoseconds: UInt64,
        serverTimestampNanoseconds: UInt64 = 0
    ) {
        self.sequenceNumber = sequenceNumber
        self.clientTimestampNanoseconds = clientTimestampNanoseconds
        self.serverTimestampNanoseconds = serverTimestampNanoseconds
    }

    func encode(into encoder: inout BinaryEncoder) {
        encoder.writeUInt64(sequenceNumber)
        encoder.writeUInt64(clientTimestampNanoseconds)
        encoder.writeUInt64(serverTimestampNanoseconds)
    }

    static func decode(from decoder: inout BinaryDecoder) throws -> PingPongPayload {
        PingPongPayload(
            sequenceNumber: try decoder.readUInt64(),
            clientTimestampNanoseconds: try decoder.readUInt64(),
            serverTimestampNanoseconds: try decoder.readUInt64()
        )
    }
}

public struct MacStatusPayload: Equatable, Sendable {
    public var isScreenLocked: Bool
    public var isAccessibilityTrusted: Bool
    public var hasPostEventAccess: Bool

    public var hasInputControlPermission: Bool {
        isAccessibilityTrusted && hasPostEventAccess
    }

    public init(
        isScreenLocked: Bool,
        isAccessibilityTrusted: Bool,
        hasPostEventAccess: Bool
    ) {
        self.isScreenLocked = isScreenLocked
        self.isAccessibilityTrusted = isAccessibilityTrusted
        self.hasPostEventAccess = hasPostEventAccess
    }

    func encode(into encoder: inout BinaryEncoder) {
        encoder.writeBool(isScreenLocked)
        encoder.writeBool(isAccessibilityTrusted)
        encoder.writeBool(hasPostEventAccess)
    }

    static func decode(from decoder: inout BinaryDecoder) throws -> MacStatusPayload {
        MacStatusPayload(
            isScreenLocked: try decoder.readBool(),
            isAccessibilityTrusted: try decoder.readBool(),
            hasPostEventAccess: try decoder.readBool()
        )
    }
}

public enum SessionEndingReason: UInt8, Equatable, Sendable, Codable, CaseIterable {
    case systemSleep = 1
    case systemPowerOff = 2
    case serviceStopping = 3
    case screenCapturePermissionMissing = 4
}

/// Mac 在睡眠、关机、停止服务或采集权限不足导致会话结束前给出的明确原因。
public struct SessionEndingPayload: Equatable, Sendable {
    public var reason: SessionEndingReason

    public init(reason: SessionEndingReason) {
        self.reason = reason
    }

    func encode(into encoder: inout BinaryEncoder) {
        encoder.writeUInt8(reason.rawValue)
    }

    static func decode(from decoder: inout BinaryDecoder) throws -> SessionEndingPayload {
        let rawReason = try decoder.readUInt8()
        guard let reason = SessionEndingReason(rawValue: rawReason) else {
            throw BinaryCodecError.invalidEnumRawValue(typeName: "SessionEndingReason", rawValue: Int(rawReason))
        }
        return SessionEndingPayload(reason: reason)
    }
}

public struct UnlockMacRequestPayload: Equatable, Sendable {
    /// AES-GCM combined representation (`nonce || ciphertext || tag`), encrypted with the HKDF session key.
    public var sealedBoxData: Data

    public init(sealedBoxData: Data) {
        self.sealedBoxData = sealedBoxData
    }

    func encode(into encoder: inout BinaryEncoder) {
        encoder.writeData(sealedBoxData)
    }

    static func decode(from decoder: inout BinaryDecoder) throws -> UnlockMacRequestPayload {
        UnlockMacRequestPayload(
            sealedBoxData: try decoder.readData(maximumBytes: 4096)
        )
    }
}

public enum UnlockMacStatus: UInt8, Equatable, Sendable, CaseIterable {
    case succeeded = 1
    case stillLocked = 2
    case notLocked = 3
    case missingPermission = 4
    case busy = 5
    case rateLimited = 6
    case untypableCharacter = 7
    case decryptionFailed = 8

    public var logLabel: String {
        switch self {
        case .succeeded: return "解锁成功"
        case .stillLocked: return "仍处于锁屏状态"
        case .notLocked: return "Mac 当前未锁屏"
        case .missingPermission: return "缺少权限"
        case .busy: return "正在处理中"
        case .rateLimited: return "请求过于频繁"
        case .untypableCharacter: return "包含无法键入的字符"
        case .decryptionFailed: return "密文校验失败"
        }
    }
}

public struct UnlockMacResponsePayload: Equatable, Sendable {
    public var status: UnlockMacStatus
    public var message: String
    /// From protocol 9, the reason as a code (`ProtocolReason`); `message` keeps the Chinese text for older phones.
    public var reason: ProtocolReason?

    public init(status: UnlockMacStatus, message: String) {
        self.status = status
        self.message = message
    }

    /// A response whose `message` is the reason's Chinese text.
    public init(status: UnlockMacStatus, reason: ProtocolReason) {
        self.init(status: status, message: reason.chineseText)
        self.reason = reason
    }

    func encode(into encoder: inout BinaryEncoder) {
        encoder.writeUInt8(status.rawValue)
        encoder.writeString(message)
        reason?.encode(into: &encoder)
    }

    static func decode(from decoder: inout BinaryDecoder) throws -> UnlockMacResponsePayload {
        let rawStatus = try decoder.readUInt8()
        guard let status = UnlockMacStatus(rawValue: rawStatus) else {
            throw BinaryCodecError.invalidEnumRawValue(typeName: "UnlockMacStatus", rawValue: Int(rawStatus))
        }
        var payload = UnlockMacResponsePayload(
            status: status,
            message: try decoder.readString(maximumBytes: 4096)
        )
        payload.reason = try ProtocolReason.decodeIfPresent(from: &decoder)
        return payload
    }
}

public struct RelayConfigurationPayload: Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public var url: String
    public var token: String?

    public init(url: String, token: String? = nil) {
        self.url = url.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedToken = token?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.token = (trimmedToken?.isEmpty == false) ? trimmedToken : nil
    }

    public init(configuration: RelayConfiguration) {
        self.init(url: configuration.url, token: configuration.token)
    }

    public var description: String {
        "RelayConfigurationPayload(url: \(url), hasToken: \(token != nil))"
    }

    public var debugDescription: String {
        description
    }

    func encode(into encoder: inout BinaryEncoder) {
        encoder.writeString(url)
        if let token = token, !token.isEmpty {
            encoder.writeBool(true)
            encoder.writeString(token)
        } else {
            encoder.writeBool(false)
        }
    }

    static func decode(from decoder: inout BinaryDecoder) throws -> RelayConfigurationPayload {
        let url = try decoder.readString(maximumBytes: 2048)
        let hasToken = try decoder.readBool()
        let token = hasToken ? try decoder.readString(maximumBytes: 2048) : nil
        return RelayConfigurationPayload(url: url, token: token)
    }
}

public enum ProtocolMessage: Equatable, Sendable {
    case hello(HelloPayload)
    case authenticationChallenge(AuthenticationChallengePayload)
    case authenticationResponse(AuthenticationResponsePayload)
    case authenticationResponseWithInitialDisplaySource(AuthenticationResponseWithInitialDisplaySourcePayload)
    case authenticationResult(AuthenticationResultPayload)
    case displayConfiguration(DisplayConfigurationPayload)
    case updateViewport(ViewportConfigurationPayload)
    case updateQualityPreset(VideoQualityPreset)

    case videoParameterSets(VideoParameterSetsPayload)
    case videoFrame(VideoFramePayload)
    case requestKeyframe
    case receiverStatistics(ReceiverStatisticsPayload)

    case inputEvent(InputEventPayload)
    case cursorShape(CursorShapePayload)
    case cursorPosition(CursorPositionPayload)

    case windowListRequest
    case windowListResponse([WindowInformation])
    case moveWindowRequest(MoveWindowRequestPayload)
    case moveWindowResponse(MoveWindowResponsePayload)
    case applicationListRequest
    case applicationListResponse([RunningApplicationInfo])
    case activateApplicationRequest(ActivateApplicationRequestPayload)
    case activateApplicationResponse(ActivateApplicationResponsePayload)

    case ping(PingPongPayload)
    case pong(PingPongPayload)

    case clipboardText(ClipboardTextPayload)
    case clipboardPasteRequest(ClipboardPasteRequestPayload)
    case clipboardPasteResult(ClipboardPasteResultPayload)

    case macStatus(MacStatusPayload)
    case unlockMacRequest(UnlockMacRequestPayload)
    case unlockMacResponse(UnlockMacResponsePayload)
    case sessionEnding(SessionEndingPayload)
    /// From protocol 11: another device authenticated and took over this phone's session; the Mac closes the
    /// connection right after it. No payload.
    case sessionTakenOver

    case relayConfiguration(RelayConfigurationPayload)

    case audioStreamRequest(AudioStreamRequestPayload)
    case audioConfiguration(AudioConfigurationPayload)
    case audioFrame(AudioFramePayload)

    case fileTransferListRequest(FileTransferListRequestPayload)
    case fileTransferListResult(FileTransferListResultPayload)
    case fileTransferDownloadRequest(FileTransferDownloadRequestPayload)
    case fileTransferStart(FileTransferStartPayload)
    case fileTransferData(FileTransferDataPayload)
    case fileTransferAcknowledgment(FileTransferAcknowledgmentPayload)
    case fileTransferEnd(FileTransferEndPayload)
    case fileTransferResult(FileTransferResultPayload)
    case fileTransferCancel(FileTransferCancelPayload)

    case displaySourceListRequest(DisplaySourceListRequestPayload)
    case displaySourceListResult(DisplaySourceListResultPayload)
    case displaySourceSelectionRequest(DisplaySourceSelectionRequestPayload)
    case displaySourceSelectionResult(DisplaySourceSelectionResultPayload)
    case displaySourceReady(DisplaySourceReadyPayload)

    case systemAuthorizationPrompt(SystemAuthorizationPromptPayload)

    public var messageType: ProtocolMessageType {
        switch self {
        case .hello: return .hello
        case .authenticationChallenge: return .authenticationChallenge
        case .authenticationResponse: return .authenticationResponse
        case .authenticationResponseWithInitialDisplaySource: return .authenticationResponseWithInitialDisplaySource
        case .authenticationResult: return .authenticationResult
        case .displayConfiguration: return .displayConfiguration
        case .updateViewport: return .updateViewport
        case .updateQualityPreset: return .updateQualityPreset
        case .videoParameterSets: return .videoParameterSets
        case .videoFrame: return .videoFrame
        case .requestKeyframe: return .requestKeyframe
        case .receiverStatistics: return .receiverStatistics
        case .inputEvent: return .inputEvent
        case .cursorShape: return .cursorShape
        case .cursorPosition: return .cursorPosition
        case .windowListRequest: return .windowListRequest
        case .windowListResponse: return .windowListResponse
        case .moveWindowRequest: return .moveWindowRequest
        case .moveWindowResponse: return .moveWindowResponse
        case .applicationListRequest: return .applicationListRequest
        case .applicationListResponse: return .applicationListResponse
        case .activateApplicationRequest: return .activateApplicationRequest
        case .activateApplicationResponse: return .activateApplicationResponse
        case .ping: return .ping
        case .pong: return .pong
        case .clipboardText: return .clipboardText
        case .clipboardPasteRequest: return .clipboardPasteRequest
        case .clipboardPasteResult: return .clipboardPasteResult
        case .macStatus: return .macStatus
        case .unlockMacRequest: return .unlockMacRequest
        case .unlockMacResponse: return .unlockMacResponse
        case .sessionEnding: return .sessionEnding
        case .sessionTakenOver: return .sessionTakenOver
        case .relayConfiguration: return .relayConfiguration
        case .audioStreamRequest: return .audioStreamRequest
        case .audioConfiguration: return .audioConfiguration
        case .audioFrame: return .audioFrame
        case .fileTransferListRequest: return .fileTransferListRequest
        case .fileTransferListResult: return .fileTransferListResult
        case .fileTransferDownloadRequest: return .fileTransferDownloadRequest
        case .fileTransferStart: return .fileTransferStart
        case .fileTransferData: return .fileTransferData
        case .fileTransferAcknowledgment: return .fileTransferAcknowledgment
        case .fileTransferEnd: return .fileTransferEnd
        case .fileTransferResult: return .fileTransferResult
        case .fileTransferCancel: return .fileTransferCancel
        case .displaySourceListRequest: return .displaySourceListRequest
        case .displaySourceListResult: return .displaySourceListResult
        case .displaySourceSelectionRequest: return .displaySourceSelectionRequest
        case .displaySourceSelectionResult: return .displaySourceSelectionResult
        case .displaySourceReady: return .displaySourceReady
        case .systemAuthorizationPrompt: return .systemAuthorizationPrompt
        }
    }

    public func encodePayload() -> Data {
        var encoder = BinaryEncoder()
        switch self {
        case .hello(let payload):
            payload.encode(into: &encoder)
        case .authenticationChallenge(let payload):
            payload.encode(into: &encoder)
        case .authenticationResponse(let payload):
            payload.encode(into: &encoder)
        case .authenticationResponseWithInitialDisplaySource(let payload):
            payload.encode(into: &encoder)
        case .authenticationResult(let payload):
            payload.encode(into: &encoder)
        case .displayConfiguration(let payload):
            payload.encode(into: &encoder)
        case .updateViewport(let payload):
            payload.encode(into: &encoder)
        case .updateQualityPreset(let preset):
            encoder.writeUInt8(preset.rawValue)
        case .videoParameterSets(let payload):
            payload.encode(into: &encoder)
        case .videoFrame(let payload):
            payload.encode(into: &encoder)
        case .requestKeyframe:
            break
        case .receiverStatistics(let payload):
            payload.encode(into: &encoder)
        case .inputEvent(let payload):
            payload.encode(into: &encoder)
        case .cursorShape(let payload):
            payload.encode(into: &encoder)
        case .cursorPosition(let payload):
            payload.encode(into: &encoder)
        case .windowListRequest:
            break
        case .windowListResponse(let windows):
            encoder.writeArray(windows) { enc, window in
                window.encode(into: &enc)
            }
        case .moveWindowRequest(let payload):
            payload.encode(into: &encoder)
        case .moveWindowResponse(let payload):
            payload.encode(into: &encoder)
        case .applicationListRequest:
            break
        case .applicationListResponse(let apps):
            encoder.writeArray(apps) { enc, app in
                app.encode(into: &enc)
            }
        case .activateApplicationRequest(let payload):
            payload.encode(into: &encoder)
        case .activateApplicationResponse(let payload):
            payload.encode(into: &encoder)
        case .ping(let payload):
            payload.encode(into: &encoder)
        case .pong(let payload):
            payload.encode(into: &encoder)
        case .clipboardText(let payload):
            payload.encode(into: &encoder)
        case .clipboardPasteRequest(let payload):
            payload.encode(into: &encoder)
        case .clipboardPasteResult(let payload):
            payload.encode(into: &encoder)
        case .macStatus(let payload):
            payload.encode(into: &encoder)
        case .unlockMacRequest(let payload):
            payload.encode(into: &encoder)
        case .unlockMacResponse(let payload):
            payload.encode(into: &encoder)
        case .sessionEnding(let payload):
            payload.encode(into: &encoder)
        case .sessionTakenOver:
            break
        case .relayConfiguration(let payload):
            payload.encode(into: &encoder)
        case .audioStreamRequest(let payload):
            payload.encode(into: &encoder)
        case .audioConfiguration(let payload):
            payload.encode(into: &encoder)
        case .audioFrame(let payload):
            payload.encode(into: &encoder)
        case .fileTransferListRequest(let payload):
            payload.encode(into: &encoder)
        case .fileTransferListResult(let payload):
            payload.encode(into: &encoder)
        case .fileTransferDownloadRequest(let payload):
            payload.encode(into: &encoder)
        case .fileTransferStart(let payload):
            payload.encode(into: &encoder)
        case .fileTransferData(let payload):
            payload.encode(into: &encoder)
        case .fileTransferAcknowledgment(let payload):
            payload.encode(into: &encoder)
        case .fileTransferEnd(let payload):
            payload.encode(into: &encoder)
        case .fileTransferResult(let payload):
            payload.encode(into: &encoder)
        case .fileTransferCancel(let payload):
            payload.encode(into: &encoder)
        case .displaySourceListRequest(let payload):
            payload.encode(into: &encoder)
        case .displaySourceListResult(let payload):
            payload.encode(into: &encoder)
        case .displaySourceSelectionRequest(let payload):
            payload.encode(into: &encoder)
        case .displaySourceSelectionResult(let payload):
            payload.encode(into: &encoder)
        case .displaySourceReady(let payload):
            payload.encode(into: &encoder)
        case .systemAuthorizationPrompt(let payload):
            payload.encode(into: &encoder)
        }
        return encoder.data
    }

    public func encodeFrame() -> Data {
        let payload = encodePayload()
        var frameEncoder = BinaryEncoder(capacity: ProtocolConstants.frameHeaderByteCount + payload.count)
        frameEncoder.writeUInt16(ProtocolConstants.frameMagic)
        frameEncoder.writeUInt8(messageType.rawValue)
        frameEncoder.writeUInt8(0)
        frameEncoder.writeUInt32(UInt32(payload.count))
        var frame = frameEncoder.data
        frame.append(payload)
        return frame
    }

    public static func decodePayload(type: ProtocolMessageType, data: Data) throws -> ProtocolMessage {
        var decoder = BinaryDecoder(data: data)
        let message: ProtocolMessage
        switch type {
        case .hello:
            message = .hello(try HelloPayload.decode(from: &decoder))
        case .authenticationChallenge:
            message = .authenticationChallenge(try AuthenticationChallengePayload.decode(from: &decoder))
        case .authenticationResponse:
            message = .authenticationResponse(try AuthenticationResponsePayload.decode(from: &decoder))
        case .authenticationResponseWithInitialDisplaySource:
            message = .authenticationResponseWithInitialDisplaySource(
                try AuthenticationResponseWithInitialDisplaySourcePayload.decode(from: &decoder)
            )
        case .authenticationResult:
            message = .authenticationResult(try AuthenticationResultPayload.decode(from: &decoder))
        case .displayConfiguration:
            message = .displayConfiguration(try DisplayConfigurationPayload.decode(from: &decoder))
        case .updateViewport:
            message = .updateViewport(try ViewportConfigurationPayload.decode(from: &decoder))
        case .updateQualityPreset:
            let raw = try decoder.readUInt8()
            guard let preset = VideoQualityPreset(rawValue: raw) else {
                throw BinaryCodecError.invalidEnumRawValue(typeName: "VideoQualityPreset", rawValue: Int(raw))
            }
            message = .updateQualityPreset(preset)
        case .videoParameterSets:
            message = .videoParameterSets(try VideoParameterSetsPayload.decode(from: &decoder))
        case .videoFrame:
            message = .videoFrame(try VideoFramePayload.decode(from: &decoder))
        case .requestKeyframe:
            message = .requestKeyframe
        case .receiverStatistics:
            message = .receiverStatistics(try ReceiverStatisticsPayload.decode(from: &decoder))
        case .inputEvent:
            message = .inputEvent(try InputEventPayload.decode(from: &decoder))
        case .cursorShape:
            message = .cursorShape(try CursorShapePayload.decode(from: &decoder))
        case .cursorPosition:
            message = .cursorPosition(try CursorPositionPayload.decode(from: &decoder))
        case .windowListRequest:
            message = .windowListRequest
        case .windowListResponse:
            let windows = try decoder.readArray(maximumCount: 1024) { dec in
                try WindowInformation.decode(from: &dec)
            }
            message = .windowListResponse(windows)
        case .moveWindowRequest:
            message = .moveWindowRequest(try MoveWindowRequestPayload.decode(from: &decoder))
        case .moveWindowResponse:
            message = .moveWindowResponse(try MoveWindowResponsePayload.decode(from: &decoder))
        case .applicationListRequest:
            message = .applicationListRequest
        case .applicationListResponse:
            let apps = try decoder.readArray(maximumCount: 512) { dec in
                try RunningApplicationInfo.decode(from: &dec)
            }
            message = .applicationListResponse(apps)
        case .activateApplicationRequest:
            message = .activateApplicationRequest(try ActivateApplicationRequestPayload.decode(from: &decoder))
        case .activateApplicationResponse:
            message = .activateApplicationResponse(try ActivateApplicationResponsePayload.decode(from: &decoder))
        case .ping:
            message = .ping(try PingPongPayload.decode(from: &decoder))
        case .pong:
            message = .pong(try PingPongPayload.decode(from: &decoder))
        case .clipboardText:
            message = .clipboardText(try ClipboardTextPayload.decode(from: &decoder))
        case .clipboardPasteRequest:
            message = .clipboardPasteRequest(try ClipboardPasteRequestPayload.decode(from: &decoder))
        case .clipboardPasteResult:
            message = .clipboardPasteResult(try ClipboardPasteResultPayload.decode(from: &decoder))
        case .macStatus:
            message = .macStatus(try MacStatusPayload.decode(from: &decoder))
        case .unlockMacRequest:
            message = .unlockMacRequest(try UnlockMacRequestPayload.decode(from: &decoder))
        case .unlockMacResponse:
            message = .unlockMacResponse(try UnlockMacResponsePayload.decode(from: &decoder))
        case .sessionEnding:
            message = .sessionEnding(try SessionEndingPayload.decode(from: &decoder))
        case .sessionTakenOver:
            message = .sessionTakenOver
        case .relayConfiguration:
            message = .relayConfiguration(try RelayConfigurationPayload.decode(from: &decoder))
        case .audioStreamRequest:
            message = .audioStreamRequest(try AudioStreamRequestPayload.decode(from: &decoder))
        case .audioConfiguration:
            message = .audioConfiguration(try AudioConfigurationPayload.decode(from: &decoder))
        case .audioFrame:
            message = .audioFrame(try AudioFramePayload.decode(from: &decoder))
        case .fileTransferListRequest:
            message = .fileTransferListRequest(try FileTransferListRequestPayload.decode(from: &decoder))
        case .fileTransferListResult:
            message = .fileTransferListResult(try FileTransferListResultPayload.decode(from: &decoder))
        case .fileTransferDownloadRequest:
            message = .fileTransferDownloadRequest(try FileTransferDownloadRequestPayload.decode(from: &decoder))
        case .fileTransferStart:
            message = .fileTransferStart(try FileTransferStartPayload.decode(from: &decoder))
        case .fileTransferData:
            message = .fileTransferData(try FileTransferDataPayload.decode(from: &decoder))
        case .fileTransferAcknowledgment:
            message = .fileTransferAcknowledgment(try FileTransferAcknowledgmentPayload.decode(from: &decoder))
        case .fileTransferEnd:
            message = .fileTransferEnd(try FileTransferEndPayload.decode(from: &decoder))
        case .fileTransferResult:
            message = .fileTransferResult(try FileTransferResultPayload.decode(from: &decoder))
        case .fileTransferCancel:
            message = .fileTransferCancel(try FileTransferCancelPayload.decode(from: &decoder))
        case .displaySourceListRequest:
            message = .displaySourceListRequest(try DisplaySourceListRequestPayload.decode(from: &decoder))
        case .displaySourceListResult:
            message = .displaySourceListResult(try DisplaySourceListResultPayload.decode(from: &decoder))
        case .displaySourceSelectionRequest:
            message = .displaySourceSelectionRequest(try DisplaySourceSelectionRequestPayload.decode(from: &decoder))
        case .displaySourceSelectionResult:
            message = .displaySourceSelectionResult(try DisplaySourceSelectionResultPayload.decode(from: &decoder))
        case .displaySourceReady:
            message = .displaySourceReady(try DisplaySourceReadyPayload.decode(from: &decoder))
        case .systemAuthorizationPrompt:
            message = .systemAuthorizationPrompt(try SystemAuthorizationPromptPayload.decode(from: &decoder))
        }
        try decoder.ensureFullyConsumed()
        return message
    }

    public static func decodeSingleFrame(_ frameData: Data) throws -> ProtocolMessage {
        var decoder = ProtocolFrameStreamDecoder()
        let messages = try decoder.append(frameData)
        guard let first = messages.first, messages.count == 1 && decoder.bufferedByteCount == 0 else {
            throw BinaryCodecError.truncatedData(
                needed: ProtocolConstants.frameHeaderByteCount,
                remaining: decoder.bufferedByteCount
            )
        }
        return first
    }
}

public struct ProtocolFrameStreamDecoder {
    private var buffer = Data()

    public init() {}

    public var bufferedByteCount: Int {
        buffer.count
    }

    public mutating func append(_ chunk: Data) throws -> [ProtocolMessage] {
        guard !chunk.isEmpty else { return [] }
        buffer.append(chunk)
        var decodedMessages: [ProtocolMessage] = []

        while buffer.count >= ProtocolConstants.frameHeaderByteCount {
            let startIndex = buffer.startIndex
            let headerSlice = buffer[startIndex..<(startIndex + ProtocolConstants.frameHeaderByteCount)]
            var headerDecoder = BinaryDecoder(data: Data(headerSlice))
            let magic = try headerDecoder.readUInt16()
            guard magic == ProtocolConstants.frameMagic else {
                throw BinaryCodecError.invalidFrameMagic(magic)
            }
            let rawType = try headerDecoder.readUInt8()
            _ = try headerDecoder.readUInt8()
            let payloadLength = try headerDecoder.readUInt32()
            guard payloadLength <= ProtocolConstants.maximumPayloadByteCount else {
                throw BinaryCodecError.payloadTooLarge(payloadLength)
            }
            guard let messageType = ProtocolMessageType(rawValue: rawType) else {
                throw BinaryCodecError.invalidEnumRawValue(
                    typeName: "ProtocolMessageType",
                    rawValue: Int(rawType)
                )
            }
            let totalFrameLength = ProtocolConstants.frameHeaderByteCount + Int(payloadLength)
            guard buffer.count >= totalFrameLength else {
                break
            }
            let payloadStart = startIndex + ProtocolConstants.frameHeaderByteCount
            let payloadEnd = startIndex + totalFrameLength
            let payloadData = Data(buffer[payloadStart..<payloadEnd])
            buffer.removeSubrange(startIndex..<payloadEnd)
            if buffer.isEmpty {
                buffer = Data()
            }
            let message = try ProtocolMessage.decodePayload(type: messageType, data: payloadData)
            decodedMessages.append(message)
        }

        return decodedMessages
    }
}
